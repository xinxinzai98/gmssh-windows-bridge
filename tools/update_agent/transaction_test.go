package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSwitchServiceFixture(t *testing.T) {
	root := os.Getenv("GMSSH_SWITCH_SERVICE_FIXTURE")
	if root == "" {
		t.Skip("synthetic subprocess only")
	}
	raw, err := os.ReadFile(filepath.Join(root, "installed.json"))
	if err != nil {
		os.Exit(3)
	}
	var i Installation
	if json.Unmarshal(raw, &i) != nil {
		os.Exit(4)
	}
	fmt.Println(i.Version)
	io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}

type liveRuntime struct {
	t                    *testing.T
	root                 string
	ui, core             *exec.Cmd
	uiIn, coreIn         io.WriteCloser
	gate                 *Gate
	lease                Lease
	fenced               bool
	failHealth, failStop bool
	events               []string
}

func newLiveRuntime(t *testing.T, root, component string) *liveRuntime {
	r := &liveRuntime{t: t, root: root, gate: newGate(component)}
	for _, source := range r.gate.required {
		r.gate.report(source, true, 0, time.Now())
	}
	t.Cleanup(func() { r.stopProcess("windows-ui"); r.stopProcess("windows-core") })
	if err := r.Start(context.Background(), "windows-core", ""); err != nil {
		t.Fatal(err)
	}
	if err := r.Start(context.Background(), "windows-ui", ""); err != nil {
		t.Fatal(err)
	}
	r.events = nil
	return r
}
func (r *liveRuntime) Acquire(_ context.Context, component string, recovery bool) (string, error) {
	r.events = append(r.events, "acquire:"+component)
	if recovery {
		r.gate.release(r.lease.ID)
		r.fenced = false
	}
	lease, err := r.gate.reserve(time.Now(), time.Now().Add(-time.Second), time.Now().Add(time.Minute))
	r.lease = lease
	return lease.ID, err
}
func (r *liveRuntime) Fence(_ context.Context, lease string) error {
	if lease != r.lease.ID {
		return errLease
	}
	if err := r.gate.commitLease(r.lease, time.Now()); err != nil {
		return err
	}
	r.fenced = true
	r.events = append(r.events, "fence")
	return nil
}
func (r *liveRuntime) stopProcess(component string) error {
	command, input := r.core, r.coreIn
	if component == "windows-ui" {
		command, input = r.ui, r.uiIn
	}
	if command == nil {
		return nil
	}
	input.Close()
	err := command.Wait()
	if component == "windows-ui" {
		r.ui = nil
		r.uiIn = nil
	} else {
		r.core = nil
		r.coreIn = nil
	}
	return err
}
func (r *liveRuntime) Stop(_ context.Context, component string) error {
	if !r.fenced {
		return errDeferred
	}
	r.events = append(r.events, "stop:"+component)
	if r.failStop {
		return errors.New("stop failed")
	}
	return r.stopProcess(component)
}
func (r *liveRuntime) Start(_ context.Context, component, version string) error {
	r.events = append(r.events, "start:"+component+":"+version)
	command := exec.Command(os.Args[0], "-test.run=^TestSwitchServiceFixture$")
	command.Env = append(os.Environ(), "GMSSH_SWITCH_SERVICE_FIXTURE="+r.root)
	input, err := command.StdinPipe()
	if err != nil {
		return err
	}
	output, err := command.StdoutPipe()
	if err != nil {
		return err
	}
	if err = command.Start(); err != nil {
		return err
	}
	line, err := bufio.NewReader(output).ReadString('\n')
	if err != nil || version != "" && strings.TrimSpace(line) != version {
		input.Close()
		command.Wait()
		return errInvalid
	}
	if component == "windows-ui" {
		r.ui = command
		r.uiIn = input
	} else {
		r.core = command
		r.coreIn = input
	}
	return nil
}
func (r *liveRuntime) Health(_ context.Context, component, version string) error {
	r.events = append(r.events, "health:"+component+":"+version)
	if r.failHealth && version == "0.4.0a41" {
		return errors.New("health failed")
	}
	return nil
}
func (r *liveRuntime) Release(_ context.Context, lease string) error {
	r.events = append(r.events, "release")
	r.gate.release(lease)
	r.fenced = false
	return nil
}
func developmentInstall(t *testing.T, f *fixture) string {
	root := t.TempDir()
	i := Installation{1, digest([]byte(root)), f.policy.Platform, f.policy.Component, f.policy.InstalledVersion, f.policy.InstalledSequence, f.policy.Protocol, f.policy.ConfigSchema, nil}
	for _, next := range f.manifest.Files {
		body := []byte("old synthetic " + next.Path)
		i.Files = append(i.Files, FileSpec{next.Path, int64(len(body)), digest(body)})
		if err := os.WriteFile(filepath.Join(root, next.Path), body, 0600); err != nil {
			t.Fatal(err)
		}
	}
	raw, _ := json.Marshal(i)
	for name, body := range map[string][]byte{"installed.json": raw, "development-kind": []byte(developmentMarker), "user-config.json": []byte("synthetic identity/permissions unchanged")} {
		if err := os.WriteFile(filepath.Join(root, name), body, 0600); err != nil {
			t.Fatal(err)
		}
	}
	return root
}
func TestDevelopmentSwitchUsesRealFilesAndSeparateProcesses(t *testing.T) {
	for _, component := range []string{"windows-ui", "windows-core"} {
		t.Run(component, func(t *testing.T) {
			f := newFixture(t)
			if component == "windows-core" {
				f.policy.Component = component
				f.manifest.Component = component
				f.pack(map[string]string{"gmssh-connect.exe": "synthetic new core", "connect-payload.json": "synthetic metadata"})
			}
			if _, err := f.prepare(context.Background(), nil); err != nil {
				t.Fatal(err)
			}
			root := developmentInstall(t, f)
			r := newLiveRuntime(t, root, component)
			corePID, uiPID := r.core.Process.Pid, r.ui.Process.Pid
			result, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil)
			if err != nil || result.Phase != "committed" {
				t.Fatal(result, err)
			}
			if component == "windows-ui" && r.core.Process.Pid != corePID {
				t.Fatal("UI update restarted core")
			}
			if component == "windows-core" && r.ui.Process.Pid != uiPID {
				t.Fatal("core update restarted UI")
			}
			if r.fenced {
				t.Fatal("successful health didn't release")
			}
			calls := len(r.events)
			repeat, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil)
			if err != nil || repeat != result || len(r.events) != calls {
				t.Fatal("repeat restarted", repeat, err, r.events)
			}
			rollback, err := recoverDevelopment(context.Background(), root, r, nil)
			if err != nil || rollback.Phase != "rolled-back" {
				t.Fatal(rollback, err)
			}
			calls = len(r.events)
			if _, err = recoverDevelopment(context.Background(), root, r, nil); err != nil || len(r.events) != calls {
				t.Fatal("repeat rollback restarted", err)
			}
			body, _ := os.ReadFile(filepath.Join(root, "user-config.json"))
			if string(body) != "synthetic identity/permissions unchanged" {
				t.Fatal("config changed")
			}
		})
	}
}
func TestDevelopmentHealthFailureRestoresVerifiedBackup(t *testing.T) {
	f := newFixture(t)
	f.prepare(context.Background(), nil)
	root := developmentInstall(t, f)
	r := newLiveRuntime(t, root, "windows-ui")
	r.failHealth = true
	result, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil)
	if err == nil || result.Phase != "rolled-back" || r.fenced {
		t.Fatal(result, err, r.events)
	}
	raw, _ := os.ReadFile(filepath.Join(root, "gmssh-agent.ps1"))
	if string(raw) != "old synthetic gmssh-agent.ps1" {
		t.Fatal("old UI not restored")
	}
}
func TestDevelopmentDefersActiveWorkThenRetriesSameStaging(t *testing.T) {
	f := newFixture(t)
	f.prepare(context.Background(), nil)
	root := developmentInstall(t, f)
	r := newLiveRuntime(t, root, "windows-ui")
	done, err := r.gate.begin("permissions", time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if _, err = switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil); err == nil {
		t.Fatal("busy accepted")
	}
	done()
	result, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil)
	if err != nil || result.Phase != "committed" {
		t.Fatal(result, err)
	}
}
func TestDevelopmentRejectsUnmarkedTargetAndTamperingBeforeStopping(t *testing.T) {
	for _, fault := range []string{"unmarked", "installed", "package", "signature", "configuration", "backup"} {
		t.Run(fault, func(t *testing.T) {
			f := newFixture(t)
			prepared, _ := f.prepare(context.Background(), nil)
			root := developmentInstall(t, f)
			r := newLiveRuntime(t, root, "windows-ui")
			switch fault {
			case "unmarked":
				os.Remove(filepath.Join(root, "development-kind"))
			case "installed":
				os.WriteFile(filepath.Join(root, "gmssh-agent.ps1"), []byte("changed"), 0600)
			case "package":
				os.WriteFile(filepath.Join(f.cache, "packages", prepared.Digest, "files", "gmssh-agent.ps1"), []byte("changed"), 0600)
			case "signature":
				name := filepath.Join(f.cache, "packages", prepared.Digest, "receipt.json")
				raw, _ := os.ReadFile(name)
				var receipt Receipt
				json.Unmarshal(raw, &receipt)
				var envelope Envelope
				json.Unmarshal(receipt.Envelope, &envelope)
				envelope.KeyID = "untrusted-key"
				receipt.Envelope, _ = json.Marshal(envelope)
				raw, _ = json.Marshal(receipt)
				os.WriteFile(name, raw, 0600)
			case "configuration":
				f.policy.ConfigSchema++
			case "backup":
				result, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil)
				if err != nil || result.Phase != "committed" {
					t.Fatal(result, err)
				}
				os.WriteFile(filepath.Join(root, ".gmssh-update", "backup", "gmssh-agent.ps1"), []byte("changed"), 0600)
				r.events = nil
				if _, err = recoverDevelopment(context.Background(), root, r, nil); err == nil {
					t.Fatal("corrupt backup accepted")
				}
				return
			}
			if _, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil); err == nil {
				t.Fatal("fault accepted")
			}
			if len(r.events) != 0 {
				t.Fatal("stopped before verification", r.events)
			}
		})
	}
}
func TestStoppedBaselineChangeIsPreservedForExplicitRecovery(t *testing.T) {
	f := newFixture(t)
	f.prepare(context.Background(), nil)
	root := developmentInstall(t, f)
	r := newLiveRuntime(t, root, "windows-ui")
	_, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, func(phase string) {
		if phase == "stopping" {
			os.WriteFile(filepath.Join(root, "gmssh-agent.ps1"), []byte("concurrent developer edit"), 0600)
		}
	})
	if err == nil || err.Error() != "UPDATE_RECOVERY_REQUIRED" || !r.fenced {
		t.Fatal(err, r.events)
	}
	body, _ := os.ReadFile(filepath.Join(root, "gmssh-agent.ps1"))
	if string(body) != "concurrent developer edit" {
		t.Fatal("concurrent edit overwritten")
	}
	status, err := developmentStatus(root)
	if err != nil || status.Phase != "recovery-required" {
		t.Fatal(status, err)
	}
}
func TestRecoveryKeepsFenceOnFailureAndCanRetryWithoutTaskReplay(t *testing.T) {
	f := newFixture(t)
	f.prepare(context.Background(), nil)
	root := developmentInstall(t, f)
	r := newLiveRuntime(t, root, "windows-ui")
	r.failStop = true
	_, err := switchDevelopment(context.Background(), root, f.cache, f.policy, r, f.now, nil)
	if err == nil || err.Error() != "UPDATE_RECOVERY_REQUIRED" || !r.fenced {
		t.Fatal(err, r.events)
	}
	r.failStop = false
	result, err := recoverDevelopment(context.Background(), root, r, nil)
	if err != nil || result.Phase != "rolled-back" || r.fenced {
		t.Fatal(result, err, r.events)
	}
	state, err := developmentStatus(root)
	if err != nil || state.Phase != "rolled-back" || state.Code != "" {
		t.Fatal(state, err)
	}
}
func TestCommittedGateStaysClosedAfterReservationDeadline(t *testing.T) {
	g := newGate("windows-ui")
	now := time.Now()
	for _, source := range g.required {
		g.report(source, true, 0, now)
	}
	lease, err := g.reserve(now, now.Add(-time.Second), now.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if err = g.commitLease(lease, now); err != nil {
		t.Fatal(err)
	}
	if _, err = g.begin("permissions", now.Add(time.Hour)); err == nil {
		t.Fatal("lease expiry reopened active transaction")
	}
	g.release(lease.ID)
	done, err := g.begin("permissions", now.Add(time.Hour))
	if err != nil {
		t.Fatal(err)
	}
	done()
}
