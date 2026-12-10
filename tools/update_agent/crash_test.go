package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

type processFixture struct {
	Cache, Feed, Phase string
	Policy             Policy
	Certificate        []byte
	Now                time.Time
}

func TestCrashChildFixture(t *testing.T) {
	file := os.Getenv("GMSSH_UPDATE_CRASH_FIXTURE")
	if file == "" {
		t.Skip("subprocess entry only")
	}
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	var f processFixture
	if err = json.Unmarshal(raw, &f); err != nil {
		t.Fatal(err)
	}
	certificate, err := x509.ParseCertificate(f.Certificate)
	if err != nil {
		t.Fatal(err)
	}
	roots := x509.NewCertPool()
	roots.AddCert(certificate)
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}}}
	_, err = prepare(context.Background(), f.Cache, f.Feed, f.Policy, client, f.Now, func(phase string) {
		if phase == f.Phase {
			os.Exit(37)
		}
	})
	t.Fatal("crash point not reached", err)
}
func TestProcessExitReleasesLockAndKeepsRecoverablePreparation(t *testing.T) {
	for _, phase := range []string{"preparing", "promoted", "receipt"} {
		t.Run(phase, func(t *testing.T) {
			f := newFixture(t)
			spec := processFixture{f.cache, f.server.URL + "/manifest", phase, f.policy, f.server.Certificate().Raw, f.now}
			raw, _ := json.Marshal(spec)
			file := filepath.Join(t.TempDir(), "fixture.json")
			if err := os.WriteFile(file, raw, 0600); err != nil {
				t.Fatal(err)
			}
			command := exec.Command(os.Args[0], "-test.run=^TestCrashChildFixture$")
			command.Env = append(os.Environ(), "GMSSH_UPDATE_CRASH_FIXTURE="+file)
			if err := command.Run(); err == nil {
				t.Fatal("child did not exit")
			} else if exit, ok := err.(*exec.ExitError); !ok || exit.ExitCode() != 37 {
				t.Fatal(err)
			}
			state, err := status(f.cache, f.policy, f.now)
			if err != nil || state.Phase != "interrupted" || state.CanInstall {
				t.Fatalf("%+v %v", state, err)
			}
			result, err := f.prepare(context.Background(), nil)
			if err != nil || result.Phase != "prepared" || result.CanInstall {
				t.Fatalf("%+v %v", result, err)
			}
		})
	}
}
func TestExtraCachedFileAndDifferentComponentFailClosed(t *testing.T) {
	f := newFixture(t)
	result, err := f.prepare(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if err = os.WriteFile(filepath.Join(f.cache, "packages", result.Digest, "files", "gmssh-connect.exe"), []byte("unexpected core file"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = status(f.cache, f.policy, f.now); err == nil {
		t.Fatal("extra file ignored")
	}
	f.policy.Component = "windows-core"
	if _, err = f.prepare(context.Background(), nil); err == nil {
		t.Fatal("component reused another component's floor")
	}
}
