package main

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

func TestFenceProcessFixture(t *testing.T) {
	root := os.Getenv("GMSSH_FENCE_FIXTURE_ROOT")
	if root == "" {
		t.Skip("subprocess helper")
	}
	// Synthetic encoding only; Windows DPAPI is a separate native acceptance.
	s := store{root: root, protect: func(b []byte) ([]byte, error) { return append([]byte(nil), b...), nil }, unprotect: func(b []byte) ([]byte, error) { return append([]byte(nil), b...), nil }}
	b := newControllerBroker(s)
	if !b.maintenanceBlocked() {
		t.Fatal("fresh process admitted work through durable fence")
	}
	if _, err := b.request(controller{}, controllerRequest{Action: "open"}, ""); err == nil {
		t.Fatal("fresh process admitted request")
	}
}
func TestFencePersistsAcrossActualProcessExit(t *testing.T) {
	s, password := fixture(t)
	s.protect = func(b []byte) ([]byte, error) { return append([]byte(nil), b...), nil }
	s.unprotect = s.protect
	if err := s.initialize(*password); err != nil {
		t.Fatal(err)
	}
	b := newControllerBroker(s)
	b.maintenance.observe = fixtureObservers
	value, err := b.manage(reserveRequest())
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(map[string]string{"lease": value.(map[string]any)["lease"].(string)})
	if _, err = b.manage(controllerRequest{Action: "maintenance-commit", Args: raw}); err != nil {
		t.Fatal(err)
	}
	command := exec.Command(os.Args[0], "-test.run=^TestFenceProcessFixture$")
	command.Env = append(os.Environ(), "GMSSH_FENCE_FIXTURE_ROOT="+s.root)
	if output, err := command.CombinedOutput(); err != nil {
		t.Fatalf("new broker process: %v %s", err, output)
	}
}

func maintenanceFixture(t *testing.T) *controllerBroker {
	s, password := fixture(t)
	if err := s.initialize(*password); err != nil {
		t.Fatal(err)
	}
	return newControllerBroker(s)
}
func TestDurableMaintenanceFenceSurvivesBrokerRestartAndCorruption(t *testing.T) {
	b := maintenanceFixture(t)
	b.maintenance.observe = fixtureObservers
	value, err := b.manage(reserveRequest())
	if err != nil {
		t.Fatal(err)
	}
	lease := value.(map[string]any)["lease"].(string)
	raw, _ := json.Marshal(map[string]string{"lease": lease})
	if _, err = b.manage(controllerRequest{Action: "maintenance-commit", Args: raw}); err != nil {
		t.Fatal(err)
	}
	restarted := newControllerBroker(b.store)
	if !restarted.maintenanceBlocked() {
		t.Fatal("restart opened admissions")
	}
	if _, err = restarted.request(controller{}, controllerRequest{Action: "open"}, ""); err == nil {
		t.Fatal("work admitted before recovery")
	}
	wrong, _ := json.Marshal(map[string]string{"lease": strings.Repeat("f", 32)})
	if _, err = restarted.manage(controllerRequest{Action: "maintenance-release", Args: wrong}); err == nil {
		t.Fatal("wrong lease released")
	}
	if _, err = restarted.manage(controllerRequest{Action: "maintenance-release", Args: raw}); err != nil {
		t.Fatal(err)
	}
	if newControllerBroker(b.store).maintenanceBlocked() {
		t.Fatal("released tombstone was not durable")
	}
	name, _ := b.store.privatePath(maintenanceFile)
	if err = os.WriteFile(name, []byte("incomplete write"), 0600); err != nil {
		t.Fatal(err)
	}
	corrupt := newControllerBroker(b.store)
	if !corrupt.maintenanceBlocked() {
		t.Fatal("corrupt fence interpreted as open")
	}
	if _, err = corrupt.manage(controllerRequest{Action: "maintenance-release", Args: raw}); err == nil {
		t.Fatal("corrupt fence bypassed")
	}
}
func fixtureObservers() map[string]maintenanceObservation {
	m := map[string]maintenanceObservation{}
	for _, k := range []string{"ai-desktop", "backup", "configuration", "ui", "external-sessions", "experiment"} {
		m[k] = maintenanceObservation{true, 0}
	}
	return m
}
func reserveRequest() controllerRequest {
	raw, _ := json.Marshal(map[string]int64{"start": time.Now().Add(-time.Second).UnixMilli(), "end": time.Now().Add(time.Minute).UnixMilli()})
	return controllerRequest{Action: "maintenance-reserve", Args: raw}
}
func TestMaintenanceOwnerBoundaryAndUnknownExperiment(t *testing.T) {
	b := maintenanceFixture(t)
	m, _ := b.store.meta()
	code, reply := controllerCall(t, b, "/v2/manage", map[string]any{"action": "maintenance-status"}, "", m.Token)
	if code != 200 || reply["ok"] != true {
		t.Fatal(code, reply)
	}
	sources := reply["result"].(map[string]any)["sources"].(map[string]any)
	if sources["experiment"].(map[string]any)["known"] != false || sources["external-sessions"].(map[string]any)["known"] != false {
		t.Fatal(sources)
	}
	if _, err := b.manage(reserveRequest()); err == nil {
		t.Fatal("unknown accepted")
	}
	code, _ = controllerCall(t, b, "/v2/manage", map[string]any{"action": "maintenance-status"}, "", "wrong")
	if code != 403 {
		t.Fatal("unauthenticated observation", code)
	}
	code, _ = controllerCall(t, b, "/v2/controller", reserveRequest(), strings.Repeat("a", 32), m.Token)
	if code != 403 {
		t.Fatal("owner token accepted as a controller", code)
	}
}
func TestMaintenanceFenceBlocksAdmissionsAndPermissionEditsUntilRelease(t *testing.T) {
	b := maintenanceFixture(t)
	b.maintenance.observe = fixtureObservers
	value, err := b.manage(reserveRequest())
	if err != nil {
		t.Fatal(err)
	}
	lease := value.(map[string]any)["lease"].(string)
	body, _ := json.Marshal(map[string]string{"lease": lease})
	if _, err = b.manage(controllerRequest{Action: "maintenance-commit", Args: body}); err != nil {
		t.Fatal(err)
	}
	b.maintenance.expires = time.Now().Add(-time.Minute)
	for _, action := range []string{"open", "info", "ai-task-start"} {
		if _, err = b.request(controller{}, controllerRequest{Action: action}, ""); err == nil {
			t.Fatal("admitted", action)
		}
	}
	for _, action := range []string{"grant", "permissions", "revoke"} {
		if _, err = b.manage(controllerRequest{Action: action}); err == nil {
			t.Fatal("edit admitted", action)
		}
	}
	if _, err = b.manage(controllerRequest{Action: "maintenance-release", Args: body}); err != nil {
		t.Fatal(err)
	}
	if b.maintenanceBlocked() {
		t.Fatal("release failed")
	}
}
func TestMaintenanceCountsUnlockedRequestAndClosingSession(t *testing.T) {
	b := maintenanceFixture(t)
	b.maintenance.observe = fixtureObservers
	entered, finish := make(chan struct{}), make(chan struct{})
	b.readInfo = func(context.Context, string, string) ([]byte, error) {
		close(entered)
		<-finish
		return []byte("{}"), nil
	}
	done := make(chan struct{})
	go func() {
		b.mu.Lock()
		defer b.mu.Unlock()
		defer close(done)
		b.request(controller{}, controllerRequest{Action: "info", Args: json.RawMessage(`{"tool":"system","options":{}}`)}, "")
	}()
	select {
	case <-entered:
	case <-done:
		t.Fatal("fixture didn't enter info")
	case <-time.After(time.Second):
		t.Fatal("request timeout")
	}
	b.mu.Lock()
	if b.maintenanceSources()["requests"].Active != 1 {
		t.Fatal("unlocked request missing")
	}
	if _, err := b.manage(reserveRequest()); err == nil {
		t.Fatal("reserved during request")
	}
	b.mu.Unlock()
	close(finish)
	<-done
	s := &controllerSession{Kind: "files"}
	s.closed.Store(true)
	b.sessions["closing"] = s
	if b.maintenanceSources()["transfer"].Active != 1 {
		t.Fatal("closing upload treated idle")
	}
	if _, err := b.manage(reserveRequest()); err == nil {
		t.Fatal("closing file session ignored")
	}
}
func TestMaintenanceDiscoversDurableUnknownAIWithoutReplaying(t *testing.T) {
	b := maintenanceFixture(t)
	b.maintenance.observe = fixtureObservers
	job := &aiJob{ID: strings.Repeat("a", 32), Controller: strings.Repeat("b", 32), Digest: strings.Repeat("c", 64), State: "running", Code: "RUNNING"}
	if err := b.saveAIJob(job); err != nil {
		t.Fatal(err)
	}
	if b.maintenanceSources()["ai-command"].Known {
		t.Fatal("unqueried crashed job treated idle")
	}
	if b.aiJobs[job.ID].Code != "OUTCOME_UNKNOWN" {
		t.Fatal("lost recovery state")
	}
	if _, err := b.manage(reserveRequest()); err == nil {
		t.Fatal("unknown outcome accepted")
	}
}
