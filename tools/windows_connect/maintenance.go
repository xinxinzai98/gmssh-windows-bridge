package main

// Maintenance enters the same local-owner authenticated boundary as controller
// management. No remote controller can submit idle reports or acquire a fence.
import (
	"encoding/json"
	"os"
	"strings"
	"time"
)

type maintenanceObservation struct {
	Known  bool `json:"known"`
	Active int  `json:"active"`
}
type maintenanceState struct {
	inflight, pairing int
	lease             string
	expires           time.Time
	committed         bool
	loaded, corrupt   bool
	// Tests can supply independent observers. Production never fills missing
	// observations from configuration, HTTP input, or an 'assume idle' flag.
	observe func() map[string]maintenanceObservation
}

// This DPAPI-protected record is loaded before accepting controller work. An
// unreadable fence never becomes an empty/idle installation after a restart.
const maintenanceFile = "maintenance-fence.dat"

type maintenanceRecord struct {
	Schema  int     `json:"schema"`
	Binding binding `json:"binding"`
	Lease   string  `json:"lease"`
	Closed  bool    `json:"closed"`
}

func (b *controllerBroker) loadMaintenanceFence() {
	m := &b.maintenance
	if m.loaded {
		return
	}
	m.loaded = true
	name, err := b.store.privatePath(maintenanceFile)
	if err != nil {
		m.corrupt = true
		return
	}
	if _, err = os.Lstat(name); os.IsNotExist(err) {
		return
	} else if err != nil {
		m.corrupt = true
		return
	}
	raw, err := b.store.read(maintenanceFile)
	if err != nil {
		m.corrupt = true
		return
	}
	defer clear(raw)
	var record maintenanceRecord
	metadata, e := b.store.meta()
	if decodeJSON(raw, &record) != nil || e != nil || record.Schema != 1 || record.Binding != metadata.Binding || !validControllerID(record.Lease) {
		m.corrupt = true
		return
	}
	if record.Closed {
		m.lease = record.Lease
		m.committed = true
	}
}
func (b *controllerBroker) saveMaintenanceFence(lease string, closed bool) error {
	metadata, err := b.store.meta()
	if err != nil {
		return err
	}
	raw, err := json.Marshal(maintenanceRecord{1, metadata.Binding, lease, closed})
	if err != nil {
		return err
	}
	_, err = b.store.write(maintenanceFile, raw)
	return err
}

func (b *controllerBroker) maintenanceBlocked() bool {
	b.loadMaintenanceFence()
	m := &b.maintenance
	if m.corrupt {
		return true
	}
	if !m.committed && !m.expires.After(time.Now()) {
		m.lease = ""
	}
	return m.lease != ""
}
func (b *controllerBroker) maintenanceSources() map[string]maintenanceObservation {
	sources := map[string]maintenanceObservation{
		"terminal": {true, 0}, "transfer": {true, 0}, "desktop": {true, 0},
		"requests": {true, b.maintenance.inflight}, "pairing": {true, b.maintenance.pairing},
		"permissions": {true, 0}, "ai-command": {true, 0}, "ai-desktop": {},
		"backup": {}, "configuration": {}, "ui": {}, "external-sessions": {}, "experiment": {},
	}
	for _, s := range b.sessions {
		source := map[string]string{"terminal": "terminal", "files": "transfer", "desktop": "desktop", "power": "requests"}[s.Kind]
		if source == "" {
			source = "requests"
		}
		v := sources[source]
		v.Active++
		sources[source] = v
	}
	// Include durable jobs never queried after startup. A crashed command is
	// outcome-unknown, not idle, and is never automatically replayed.
	ai := sources["ai-command"]
	folder, err := b.store.privatePath(".")
	if err != nil {
		ai.Known = false
	} else if entries, e := os.ReadDir(folder); e != nil {
		ai.Known = false
	} else {
		count := 0
		for _, entry := range entries {
			if !strings.HasPrefix(entry.Name(), "ai-job-") || !strings.HasSuffix(entry.Name(), ".dat") {
				continue
			}
			count++
			if count > 256 {
				ai.Known = false
				break
			}
			id := strings.TrimSuffix(strings.TrimPrefix(entry.Name(), "ai-job-"), ".dat")
			j, e := b.loadAIJob(id)
			if e != nil {
				ai.Known = false
				continue
			}
			if j.cancel != nil {
				ai.Active++
			} else if j.State == "interrupted" || j.Code == "OUTCOME_UNKNOWN" {
				ai.Known = false
			}
		}
	}
	sources["ai-command"] = ai
	if b.maintenance.observe != nil {
		// Only fill otherwise-unimplemented observers; never replace live counters.
		for key, v := range b.maintenance.observe() {
			if _, ok := sources[key]; ok && !sources[key].Known && key != "ai-command" {
				sources[key] = v
			}
		}
	}
	return sources
}
func idleMaintenance(sources map[string]maintenanceObservation) bool {
	for _, v := range sources {
		if !v.Known || v.Active != 0 {
			return false
		}
	}
	return true
}
func (b *controllerBroker) manageMaintenance(r controllerRequest) (any, error) {
	m := &b.maintenance
	b.maintenanceBlocked()
	switch r.Action {
	case "maintenance-status":
		return map[string]any{"schema": 1, "fenceProtocol": 1, "observedAt": time.Now().UnixMilli(), "sources": b.maintenanceSources(), "fenced": m.lease != "" || m.corrupt, "recoveryRequired": m.corrupt || m.committed, "automaticInstall": false, "canInstall": false,
			"observationLimits": map[string]string{"experiment": "external-experiments-not-observed", "external-sessions": "non-gmssh-sessions-not-observed", "ai-desktop": "worker-completion-not-observed"}}, nil
	case "maintenance-reserve":
		var args struct {
			Start int64 `json:"start"`
			End   int64 `json:"end"`
		}
		if decodeJSON(r.Args, &args) != nil {
			return nil, errDenied
		}
		now := time.Now()
		end := time.UnixMilli(args.End)
		if m.corrupt || m.lease != "" || now.Before(time.UnixMilli(args.Start)) || !now.Before(end) || !idleMaintenance(b.maintenanceSources()) {
			return nil, aiFailure("UPDATE_DEFERRED")
		}
		m.lease = randomID()
		m.expires = now.Add(5 * time.Second)
		if end.Before(m.expires) {
			m.expires = end
		}
		return map[string]any{"lease": m.lease, "expires": m.expires.UnixMilli()}, nil
	case "maintenance-commit", "maintenance-release":
		var args struct {
			Lease string `json:"lease"`
		}
		if m.corrupt || decodeJSON(r.Args, &args) != nil || args.Lease == "" || args.Lease != m.lease {
			return nil, aiFailure("UPDATE_LEASE_INVALID")
		}
		if r.Action == "maintenance-release" {
			if m.committed {
				if err := b.saveMaintenanceFence(args.Lease, false); err != nil {
					return nil, aiFailure("UPDATE_FENCE_WRITE_FAILED")
				}
			}
			m.lease = ""
			m.committed = false
			return map[string]bool{"released": true}, nil
		}
		if m.committed || !idleMaintenance(b.maintenanceSources()) {
			return nil, aiFailure("UPDATE_DEFERRED")
		}
		if err := b.saveMaintenanceFence(args.Lease, true); err != nil {
			return nil, aiFailure("UPDATE_FENCE_WRITE_FAILED")
		}
		m.committed = true // No expiry may reopen admission during an in-flight switch.
		return map[string]bool{"fenced": true}, nil
	}
	return nil, errDenied
}
