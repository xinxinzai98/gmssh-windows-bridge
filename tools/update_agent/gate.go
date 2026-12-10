package main

// Cooperative gate for future adapters. No production task registry is claimed complete.
import (
	"errors"
	"sync"
	"time"
)

var errDeferred = errors.New("UPDATE_DEFERRED")
var errLease = errors.New("UPDATE_LEASE_INVALID")
var coreSources = []string{"terminal", "transfer", "backup", "pairing", "permissions", "ai-command", "ai-desktop", "configuration", "ui", "external-sessions", "experiment"}
var uiSources = []string{"ui", "permissions", "ai-desktop", "configuration", "experiment"}

type Observation struct {
	Known  bool
	Active int
	At     time.Time
}
type Lease struct {
	ID         string
	Expires    time.Time
	Generation uint64
}
type Gate struct {
	mu         sync.Mutex
	sources    map[string]Observation
	activities map[string]int
	generation uint64
	lease      Lease
	committed  bool
	required   []string
}

func newGate(component string) *Gate {
	required := coreSources
	if component == "windows-ui" {
		required = uiSources
	}
	return &Gate{sources: map[string]Observation{}, activities: map[string]int{}, required: required}
}
func (g *Gate) report(source string, known bool, active int, now time.Time) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.sources[source] = Observation{known, active, now}
	g.generation++
}

// begin and reserve share the same lock. A fresh task cannot enter between the
// idle check and the reserved switch. A task ending cannot grant a missing source.
func (g *Gate) begin(source string, now time.Time) (func(), error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.lease.ID != "" && (g.committed || now.Before(g.lease.Expires)) {
		return nil, errDeferred
	}
	g.activities[source]++
	g.generation++
	var once sync.Once
	return func() { once.Do(func() { g.mu.Lock(); defer g.mu.Unlock(); g.activities[source]--; g.generation++ }) }, nil
}
func (g *Gate) idle(now time.Time) error {
	for _, source := range g.required {
		v, ok := g.sources[source]
		if !ok || !v.Known || v.Active != 0 || now.Sub(v.At) < 0 || now.Sub(v.At) > 10*time.Second {
			return errDeferred
		}
	}
	for _, n := range g.activities {
		if n != 0 {
			return errDeferred
		}
	}
	return nil
}
func (g *Gate) reserve(now, start, end time.Time) (Lease, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if !now.Before(end) || now.Before(start) || !end.After(start) {
		return Lease{}, errDeferred
	}
	if g.lease.ID != "" && (g.committed || now.Before(g.lease.Expires)) {
		return Lease{}, errDeferred
	}
	if err := g.idle(now); err != nil {
		return Lease{}, err
	}
	expires := now.Add(5 * time.Second)
	if end.Before(expires) {
		expires = end
	}
	g.lease = Lease{nonce(), expires, g.generation}
	return g.lease, nil
}
func (g *Gate) release(id string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.lease.ID == id {
		g.lease = Lease{}
		g.committed = false
	}
}

// Native supervisors keep this fence until health or recovery is complete.
// A reservation deadline never reopens admission in the middle of a switch.
func (g *Gate) commitLease(lease Lease, now time.Time) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.committed || lease.ID == "" || lease != g.lease || lease.Generation != g.generation || !now.Before(lease.Expires) {
		return errLease
	}
	if err := g.idle(now); err != nil {
		return err
	}
	g.committed = true
	return nil
}

// The callback is an in-process adapter boundary, not a shell command. This is
// deliberately not wired to an installed program or exposed as a CLI apply action.
func (g *Gate) withLease(lease Lease, now time.Time, callback func() error) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.committed || lease.ID == "" || lease != g.lease || lease.Generation != g.generation || !now.Before(lease.Expires) {
		return errLease
	}
	if err := g.idle(now); err != nil {
		return err
	}
	defer func() { g.lease = Lease{} }()
	return callback()
}
