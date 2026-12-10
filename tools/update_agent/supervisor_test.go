package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type switchFixture struct {
	Target, Cache, Policy, Crash string
	Recovery                     bool
}

func TestSupervisedSwitchChild(t *testing.T) {
	name := os.Getenv("GMSSH_SUPERVISED_SWITCH_FIXTURE")
	if name == "" {
		t.Skip("subprocess fixture only")
	}
	raw, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	var f switchFixture
	if json.Unmarshal(raw, &f) != nil {
		t.Fatal("fixture")
	}
	if f.Crash == "" {
		args := []string{"switch-development", "--target", f.Target, "--cache", f.Cache, "--policy", f.Policy}
		if f.Recovery {
			args = []string{"recover-development", "--target", f.Target}
		}
		if err = run(args); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(22)
		}
		os.Exit(0)
	}
	raw, err = os.ReadFile(f.Policy)
	if err != nil {
		t.Fatal(err)
	}
	var p Policy
	if strictJSON(raw, &p) != nil {
		t.Fatal("policy")
	}
	runtime := newSupervisedRuntime(os.Stdin, os.Stdout)
	_, err = switchDevelopment(context.Background(), f.Target, f.Cache, p, runtime, time.Now(), func(phase string) {
		if phase == f.Crash {
			os.Exit(37)
		}
	})
	t.Fatal("crash not reached", err)
}
func runSupervisorFixture(t *testing.T, f switchFixture, r *liveRuntime) (Status, int) {
	t.Helper()
	raw, _ := json.Marshal(f)
	file := filepath.Join(t.TempDir(), "fixture.json")
	os.WriteFile(file, raw, 0600)
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	child := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestSupervisedSwitchChild$")
	child.Env = append(os.Environ(), "GMSSH_SUPERVISED_SWITCH_FIXTURE="+file)
	input, err := child.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	output, err := child.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var stderr strings.Builder
	child.Stderr = &stderr
	if err = child.Start(); err != nil {
		t.Fatal(err)
	}
	var result Status
	scanner := bufio.NewScanner(output)
	for scanner.Scan() {
		var request struct {
			Type      string `json:"type"`
			ID        int    `json:"id"`
			Operation string `json:"operation"`
			Component string `json:"component"`
			Version   string `json:"version"`
			Lease     string `json:"lease"`
			Recovery  bool   `json:"recovery"`
		}
		if json.Unmarshal(scanner.Bytes(), &request) != nil {
			t.Fatal("invalid child reply")
		}
		if request.Type != "runtime" {
			if json.Unmarshal(scanner.Bytes(), &result) != nil {
				t.Fatal("invalid result")
			}
			continue
		}
		var lease string
		var callErr error
		switch request.Operation {
		case "acquire":
			lease, callErr = r.Acquire(ctx, request.Component, request.Recovery)
		case "fence":
			callErr = r.Fence(ctx, request.Lease)
		case "stop":
			callErr = r.Stop(ctx, request.Component)
		case "start":
			callErr = r.Start(ctx, request.Component, request.Version)
		case "health":
			callErr = r.Health(ctx, request.Component, request.Version)
		case "release":
			callErr = r.Release(ctx, request.Lease)
		default:
			t.Fatal("unexpected supervisor operation", request.Operation)
		}
		json.NewEncoder(input).Encode(runtimeReply{request.ID, callErr == nil, lease})
	}
	input.Close()
	err = child.Wait()
	if err == nil {
		return result, 0
	}
	if exit, ok := err.(*exec.ExitError); ok {
		return result, exit.ExitCode()
	}
	t.Fatal(err, stderr.String())
	return result, -1
}
func TestActualWorkerExitRecoversHalfSwitchedFilesAndNativeProcessFence(t *testing.T) {
	for _, phase := range []string{"staged", "stopping", "switching", "switched:gmssh-agent.ps1", "starting", "committed"} {
		t.Run(phase, func(t *testing.T) {
			f := newFixture(t)
			if _, err := f.prepare(context.Background(), nil); err != nil {
				t.Fatal(err)
			}
			target := developmentInstall(t, f)
			r := newLiveRuntime(t, target, "windows-ui")
			corePID := r.core.Process.Pid
			raw, _ := json.Marshal(f.policy)
			policy := filepath.Join(t.TempDir(), "policy.json")
			os.WriteFile(policy, raw, 0600)
			fixture := switchFixture{Target: target, Cache: f.cache, Policy: policy, Crash: phase}
			_, code := runSupervisorFixture(t, fixture, r)
			if code != 37 {
				t.Fatal("didn't crash", code)
			}
			fixture.Crash = ""
			fixture.Recovery = true
			result, code := runSupervisorFixture(t, fixture, r)
			if code != 0 || result.Phase != "rolled-back" || r.fenced {
				t.Fatal(result, code, r.events)
			}
			if r.core.Process.Pid != corePID {
				t.Fatal("UI recovery restarted core")
			}
			content, _ := os.ReadFile(filepath.Join(target, "gmssh-agent.ps1"))
			if string(content) != "old synthetic gmssh-agent.ps1" {
				t.Fatal("backup not restored")
			}
		})
	}
}
func TestSupervisedCLISwitchAndRollback(t *testing.T) {
	f := newFixture(t)
	f.prepare(context.Background(), nil)
	target := developmentInstall(t, f)
	r := newLiveRuntime(t, target, "windows-ui")
	raw, _ := json.Marshal(f.policy)
	policy := filepath.Join(t.TempDir(), "policy.json")
	os.WriteFile(policy, raw, 0600)
	fixture := switchFixture{Target: target, Cache: f.cache, Policy: policy}
	result, code := runSupervisorFixture(t, fixture, r)
	if code != 0 || result.Phase != "committed" {
		t.Fatal(result, code)
	}
	fixture.Recovery = true
	result, code = runSupervisorFixture(t, fixture, r)
	if code != 0 || result.Phase != "rolled-back" {
		t.Fatal(result, code)
	}
}
