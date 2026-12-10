package main

// Development-copy transactions. The marker is intentionally never created by
// a product, installer or this CLI. Production/native activation is separate.
import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"reflect"
	"time"
)

const developmentMarker = "gmssh-isolated-development-installation-v1\n"

type Installation struct {
	Schema       int        `json:"schema"`
	ID           string     `json:"id"`
	Platform     string     `json:"platform"`
	Component    string     `json:"component"`
	Version      string     `json:"version"`
	Sequence     int64      `json:"sequence"`
	Protocol     int        `json:"protocol"`
	ConfigSchema int        `json:"configSchema"`
	Files        []FileSpec `json:"files"`
}
type Transaction struct {
	Schema   int          `json:"schema"`
	Phase    string       `json:"phase"`
	Digest   string       `json:"digest"`
	Before   Installation `json:"before"`
	After    Installation `json:"after"`
	Released bool         `json:"released"`
}

// The supervisor must own the processes it controls. Acquire/Fence perform
// actual admission locking, not just a sampled 'idle' boolean. Start must keep
// admission fenced through Health/Release. Recovery must establish a fresh
// fence, including verifying any previous worker really stopped.
type SwitchRuntime interface {
	Acquire(context.Context, string, bool) (string, error)
	Fence(context.Context, string) error
	Stop(context.Context, string) error
	Start(context.Context, string, string) error
	Health(context.Context, string, string) error
	Release(context.Context, string) error
}

func componentFiles(component string, files []FileSpec) bool {
	expected := map[string]bool{}
	switch component {
	case "windows-ui":
		expected = map[string]bool{"gmssh-agent.ps1": false, "controller-panel.ps1": false}
	case "windows-core":
		expected = map[string]bool{"gmssh-connect.exe": false, "connect-payload.json": false}
	default:
		return false // Signed Mac app/runtime replacement remains macos_update.py.
	}
	if len(files) != len(expected) {
		return false
	}
	for _, f := range files {
		seen, ok := expected[f.Path]
		if !ok || seen || f.Size < 0 || f.Size > maxPackage || !hexDigest.MatchString(f.SHA256) {
			return false
		}
		expected[f.Path] = true
	}
	return true
}
func validInstallation(i Installation) bool {
	return i.Schema == 1 && hexDigest.MatchString(i.ID) && i.Platform == "windows-amd64" && versionName.MatchString(i.Version) && i.Sequence >= 0 && i.Protocol > 0 && i.ConfigSchema > 0 && componentFiles(i.Component, i.Files)
}
func openInstallation(directory string) (*Store, *Store, Installation, error) {
	var i Installation
	info, err := os.Lstat(directory)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, nil, i, errInvalid
	}
	root, err := os.OpenRoot(directory)
	if err != nil {
		return nil, nil, i, err
	}
	s := &Store{root: root}
	marker, err := s.read("development-kind", 1024)
	if err != nil || string(marker) != developmentMarker {
		s.Close()
		return nil, nil, i, errInvalid
	}
	// Root confinement plus this lock serialize all component transactions in a copy.
	journal, err := openStore(directory+string(os.PathSeparator)+".gmssh-update", true)
	if err != nil {
		s.Close()
		return nil, nil, i, err
	}
	raw, err := s.read("installed.json", 65536)
	if err != nil || strictJSON(raw, &i) != nil || !validInstallation(i) {
		journal.Close()
		s.Close()
		return nil, nil, i, errInvalid
	}
	return s, journal, i, nil
}
func copyVerified(source *Store, from string, target *Store, to string, spec FileSpec) error {
	stat, err := source.root.Lstat(from)
	if err != nil || !stat.Mode().IsRegular() || stat.Size() != spec.Size {
		return errInvalid
	}
	input, err := source.root.Open(from)
	if err != nil {
		return err
	}
	defer input.Close()
	output, err := target.root.OpenFile(to, os.O_CREATE|os.O_EXCL|os.O_WRONLY, stat.Mode().Perm())
	if err != nil {
		return err
	}
	hash := sha256.New()
	n, err := io.Copy(io.MultiWriter(output, hash), io.LimitReader(input, spec.Size+1))
	if err == nil {
		err = output.Sync()
	}
	closeErr := output.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if n != spec.Size || hex.EncodeToString(hash.Sum(nil)) != spec.SHA256 {
		return errInvalid
	}
	return nil
}
func verifiedInstallation(s *Store, i Installation) error {
	for _, f := range i.Files {
		if err := s.verifyFile(f.Path, f); err != nil {
			return err
		}
	}
	return nil
}
func readTransaction(j *Store) (Transaction, error) {
	var t Transaction
	raw, err := j.read("transaction.json", 128*1024)
	if err != nil {
		return t, err
	}
	if strictJSON(raw, &t) != nil || t.Schema != 1 || !hexDigest.MatchString(t.Digest) || !validInstallation(t.Before) || !validInstallation(t.After) || t.Before.ID != t.After.ID || t.Before.Component != t.After.Component || t.Before.Protocol != t.After.Protocol || t.Before.ConfigSchema != t.After.ConfigSchema || t.After.Sequence <= t.Before.Sequence {
		return t, errInvalid
	}
	switch t.Phase {
	case "staged", "stopping", "switching", "starting", "committed", "rolling-back", "rolled-back":
	default:
		return t, errInvalid
	}
	return t, nil
}
func checkpoint(hook func(string), phase string) {
	if hook != nil {
		hook(phase)
	}
}
func savePhase(j *Store, t *Transaction, phase string, hook func(string)) error {
	t.Phase = phase
	if err := j.save("transaction.json", t); err != nil {
		return err
	}
	checkpoint(hook, phase)
	return nil
}
func restoreTransaction(ctx context.Context, s, j *Store, t *Transaction, r SwitchRuntime, hook func(string)) error {
	// Verify every backup before stopping or writing anything. Missing or corrupt
	// backup is a visible recovery failure; never guess a replacement baseline.
	for _, f := range t.Before.Files {
		if err := j.verifyFile("backup/"+f.Path, f); err != nil {
			return err
		}
	}
	t.Released = false
	if err := savePhase(j, t, "rolling-back", hook); err != nil {
		return err
	}
	if err := r.Stop(ctx, t.Before.Component); err != nil {
		return err
	}
	for _, f := range t.Before.Files {
		temp := ".restore-" + nonce()
		if err := copyVerified(j, "backup/"+f.Path, s, temp, f); err != nil {
			return err
		}
		if err := s.root.Rename(temp, f.Path); err != nil {
			return err
		}
		checkpoint(hook, "restored:"+f.Path)
	}
	if err := s.save("installed.json", t.Before); err != nil {
		return err
	}
	if err := verifiedInstallation(s, t.Before); err != nil {
		return err
	}
	if err := r.Start(ctx, t.Before.Component, t.Before.Version); err != nil {
		return err
	}
	if err := r.Health(ctx, t.Before.Component, t.Before.Version); err != nil {
		return err
	}
	return savePhase(j, t, "rolled-back", hook)
}
func reconcileFence(ctx context.Context, j *Store, t *Transaction, r SwitchRuntime, version string) error {
	if t.Released {
		return nil
	}
	lease, err := r.Acquire(ctx, t.Before.Component, true)
	if err != nil {
		return err
	}
	if err = r.Fence(ctx, lease); err != nil {
		return err
	}
	if err = r.Health(ctx, t.Before.Component, version); err != nil {
		return err
	}
	if err = r.Release(ctx, lease); err != nil {
		return err
	}
	t.Released = true
	return j.save("transaction.json", t)
}
func switchDevelopment(ctx context.Context, directory, cache string, p Policy, r SwitchRuntime, now time.Time, hook func(string)) (result Status, err error) {
	started := time.Now()
	result = Status{CanInstall: false}
	if r == nil || p.validate() != nil {
		return result, errInvalid
	}
	s, j, before, err := openInstallation(directory)
	if err != nil {
		return result, err
	}
	defer s.Close()
	defer j.Close()
	var staged *Transaction
	if previous, e := readTransaction(j); e == nil {
		if previous.Phase == "committed" {
			prepared, e := openStore(cache, false)
			if e != nil {
				return result, e
			}
			defer prepared.Close()
			raw, e := prepared.read("prepared.json", 4096)
			var receipt State
			if e != nil || strictJSON(raw, &receipt) != nil || receipt.Digest != previous.Digest {
				return result, errors.New("UPDATE_RECOVERY_REQUIRED")
			}
			if !reflect.DeepEqual(before, previous.After) {
				return result, errInvalid
			}
			if err = verifiedInstallation(s, previous.After); err != nil {
				return result, err
			}
			if err = reconcileFence(ctx, j, &previous, r, before.Version); err != nil {
				return result, err
			}
			return Status{Phase: "committed", Release: before.Version, Digest: previous.Digest, CanInstall: false}, nil
		}
		// Explicit recovery/rollback first. Never overwrite evidence of an interrupted switch.
		if previous.Phase != "staged" {
			return result, errors.New("UPDATE_RECOVERY_REQUIRED")
		}
		staged = &previous
	} else if !os.IsNotExist(e) {
		return result, e
	}
	if before.Platform != p.Platform || before.Component != p.Component || before.Version != p.InstalledVersion || before.Sequence != p.InstalledSequence || before.Protocol != p.Protocol || before.ConfigSchema != p.ConfigSchema {
		return result, errIncompatible
	}
	if err = verifiedInstallation(s, before); err != nil {
		return result, err
	}
	prepared, err := openStore(cache, false)
	if err != nil {
		return result, err
	}
	defer prepared.Close()
	if err = prepared.bind(p, false); err != nil {
		return result, err
	}
	raw, err := prepared.read("prepared.json", 4096)
	if err != nil {
		return result, err
	}
	var state State
	if strictJSON(raw, &state) != nil || state.Phase != "prepared" || !hexDigest.MatchString(state.Digest) {
		return result, errInvalid
	}
	m, err := prepared.verifiedDirectory(state.Digest, p, now)
	if err != nil {
		return result, err
	}
	floor, err := prepared.floor()
	if err != nil {
		return result, err
	}
	if m.Sequence != floor.Sequence || state.Digest != floor.Digest {
		return result, errReplay
	}
	if !componentFiles(m.Component, m.Files) {
		return result, errIncompatible
	}
	after := Installation{1, before.ID, m.Platform, m.Component, m.Release, m.Sequence, before.Protocol, before.ConfigSchema, m.Files}
	t := Transaction{1, "staged", state.Digest, before, after, false}
	// Staging does not close an app or alter configuration/permissions/data files.
	if staged != nil {
		if staged.Digest != t.Digest || staged.Before.ID != before.ID || staged.Before.Version != before.Version {
			return result, errInvalid
		}
		for _, f := range before.Files {
			if err = j.verifyFile("backup/"+f.Path, f); err != nil {
				return result, err
			}
		}
		for _, f := range after.Files {
			if err = j.verifyFile("next/"+f.Path, f); err != nil {
				return result, err
			}
		}
	} else {
		for _, dir := range []string{"backup", "next"} {
			if err = j.root.Mkdir(dir, 0700); err != nil {
				return result, err
			}
		}
		for _, f := range before.Files {
			if err = copyVerified(s, f.Path, j, "backup/"+f.Path, f); err != nil {
				return result, err
			}
		}
		for _, f := range after.Files {
			if err = copyVerified(prepared, "packages/"+state.Digest+"/files/"+f.Path, j, "next/"+f.Path, f); err != nil {
				return result, err
			}
		}
		if err = savePhase(j, &t, "staged", hook); err != nil {
			return result, err
		}
	}
	lease, err := r.Acquire(ctx, m.Component, false)
	if err != nil {
		return result, err
	}
	// Release only after successful health or successful recovery. A failed
	// rollback leaves admission closed and the journal intact for an operator.
	release := false
	defer func() {
		if release {
			if releaseErr := r.Release(context.WithoutCancel(ctx), lease); releaseErr != nil {
				result.Code = "UPDATE_FENCE_HELD"
				if err == nil {
					err = releaseErr
				}
			} else if t.Phase == "committed" || t.Phase == "rolled-back" {
				t.Released = true
				if saveErr := j.save("transaction.json", t); saveErr != nil && err == nil {
					err = saveErr
				}
			}
		}
	}()
	if err = r.Fence(ctx, lease); err != nil {
		release = true
		return result, err
	}
	if _, err = prepared.verifiedDirectory(state.Digest, p, now.Add(time.Since(started))); err != nil {
		release = true
		return result, err
	}
	if err = savePhase(j, &t, "stopping", hook); err != nil {
		return result, err
	}
	changedBaseline := false
	perform := func() error {
		if e := r.Stop(ctx, m.Component); e != nil {
			return e
		}
		if e := ctx.Err(); e != nil {
			return e
		}
		// A core may have changed files during preparation; check again after stop.
		if e := verifiedInstallation(s, before); e != nil {
			changedBaseline = true
			return e
		}
		if e := savePhase(j, &t, "switching", hook); e != nil {
			return e
		}
		for _, f := range after.Files {
			if e := j.verifyFile("next/"+f.Path, f); e != nil {
				return e
			}
			if e := s.root.Rename(".gmssh-update/next/"+f.Path, f.Path); e != nil {
				return e
			}
			checkpoint(hook, "switched:"+f.Path)
		}
		if e := s.save("installed.json", after); e != nil {
			return e
		}
		if e := savePhase(j, &t, "starting", hook); e != nil {
			return e
		}
		if e := r.Start(ctx, m.Component, m.Release); e != nil {
			return e
		}
		if e := r.Health(ctx, m.Component, m.Release); e != nil {
			return e
		}
		if e := verifiedInstallation(s, after); e != nil {
			return e
		}
		return savePhase(j, &t, "committed", hook)
	}
	if err = perform(); err != nil {
		if changedBaseline {
			return result, errors.New("UPDATE_RECOVERY_REQUIRED")
		}
		recovery, cancel := context.WithTimeout(context.WithoutCancel(ctx), time.Minute)
		defer cancel()
		if restoreErr := restoreTransaction(recovery, s, j, &t, r, hook); restoreErr != nil {
			return result, errors.New("UPDATE_RECOVERY_REQUIRED")
		}
		release = true
		return Status{Phase: "rolled-back", Release: before.Version, Code: "UPDATE_SWITCH_FAILED", CanInstall: false}, err
	}
	release = true
	return Status{Phase: "committed", Release: m.Release, Digest: state.Digest, CanInstall: false}, nil
}

func recoverDevelopment(ctx context.Context, directory string, r SwitchRuntime, hook func(string)) (Status, error) {
	result := Status{CanInstall: false}
	if r == nil {
		return result, errInvalid
	}
	s, j, current, err := openInstallation(directory)
	if err != nil {
		return result, err
	}
	defer s.Close()
	defer j.Close()
	t, err := readTransaction(j)
	if err != nil {
		return result, err
	}
	if !reflect.DeepEqual(current, t.Before) && !reflect.DeepEqual(current, t.After) {
		return result, errInvalid
	}
	if t.Phase == "rolled-back" {
		if err = verifiedInstallation(s, t.Before); err != nil {
			return result, err
		}
		if err = reconcileFence(ctx, j, &t, r, t.Before.Version); err != nil {
			return result, err
		}
		return Status{Phase: "rolled-back", Release: t.Before.Version, CanInstall: false}, nil
	}
	lease, err := r.Acquire(ctx, t.Before.Component, true)
	if err != nil {
		return result, err
	}
	if err = r.Fence(ctx, lease); err != nil {
		return result, err
	}
	if err = restoreTransaction(ctx, s, j, &t, r, hook); err != nil {
		return result, errors.New("UPDATE_RECOVERY_REQUIRED")
	}
	if err = r.Release(ctx, lease); err != nil {
		return result, err
	}
	t.Released = true
	if err = j.save("transaction.json", t); err != nil {
		return result, err
	}
	return Status{Phase: "rolled-back", Release: t.Before.Version, CanInstall: false}, nil
}

func developmentStatus(directory string) (Status, error) {
	s, j, current, err := openInstallation(directory)
	if err != nil {
		return Status{}, err
	}
	defer s.Close()
	defer j.Close()
	t, err := readTransaction(j)
	if err != nil {
		return Status{}, err
	}
	if current.ID != t.Before.ID {
		return Status{}, errInvalid
	}
	result := Status{Phase: t.Phase, Release: current.Version, Digest: t.Digest, CanInstall: false}
	if t.Phase == "committed" && reflect.DeepEqual(current, t.After) || t.Phase == "rolled-back" && reflect.DeepEqual(current, t.Before) {
		if err = verifiedInstallation(s, current); err != nil {
			return Status{}, err
		}
		if !t.Released {
			result.Code = "UPDATE_FENCE_HELD"
		}
	} else {
		result.Phase = "recovery-required"
		result.Code = "UPDATE_RECOVERY_REQUIRED"
	}
	return result, nil
}
