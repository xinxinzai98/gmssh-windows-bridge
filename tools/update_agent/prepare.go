package main

import (
	"archive/zip"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path"
	"time"
)

const marker = "gmssh-preparation-cache-v1\n"

type Store struct {
	root *os.Root
	lock *os.File
}
type Receipt struct {
	Schema   int             `json:"schema"`
	Digest   string          `json:"digest"`
	Envelope json.RawMessage `json:"envelope"`
}
type State struct {
	Schema  int    `json:"schema"`
	Phase   string `json:"phase"`
	Digest  string `json:"digest"`
	Release string `json:"release"`
	Code    string `json:"code"`
}
type Status struct {
	Phase      string `json:"phase"`
	Release    string `json:"release,omitempty"`
	Digest     string `json:"digest,omitempty"`
	Code       string `json:"code,omitempty"`
	CanInstall bool   `json:"canInstall"`
}

// A native supervisor gets signed, compatibility-checked metadata, never an
// unsigned install plan. It must hash bytes again while copying to private staging.
type PreparedMetadata struct {
	Digest     string   `json:"digest"`
	Manifest   Manifest `json:"manifest"`
	CanInstall bool     `json:"canInstall"`
}

func inspectPrepared(directory string, p Policy, now time.Time) (PreparedMetadata, error) {
	var result PreparedMetadata
	if err := p.validate(); err != nil {
		return result, err
	}
	s, err := openStore(directory, false)
	if err != nil {
		return result, err
	}
	defer s.Close()
	if err = s.bind(p, false); err != nil {
		return result, err
	}
	raw, err := s.read("prepared.json", 4096)
	if err != nil {
		return result, err
	}
	var state State
	if strictJSON(raw, &state) != nil || state.Schema != 1 || state.Phase != "prepared" || !hexDigest.MatchString(state.Digest) {
		return result, errInvalid
	}
	m, err := s.verifiedDirectory(state.Digest, p, now)
	if err != nil {
		return result, err
	}
	floor, err := s.floor()
	if err != nil {
		return result, err
	}
	if m.Sequence != floor.Sequence || state.Digest != floor.Digest {
		return result, errReplay
	}
	return PreparedMetadata{state.Digest, m, false}, nil
}

func nonce() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		panic(err)
	}
	return hex.EncodeToString(raw)
}
func openStore(directory string, create bool) (*Store, error) {
	made := false
	if create {
		err := os.Mkdir(directory, 0700)
		if err == nil {
			made = true
		} else if !os.IsExist(err) {
			return nil, err
		}
	}
	st, err := os.Lstat(directory)
	if err != nil || !st.IsDir() || st.Mode()&os.ModeSymlink != 0 {
		return nil, errInvalid
	}
	root, err := os.OpenRoot(directory)
	if err != nil {
		return nil, err
	}
	s := &Store{root: root}
	if made {
		if err = root.WriteFile("cache-kind", []byte(marker), 0600); err != nil {
			s.Close()
			return nil, err
		}
	}
	body, err := s.read("cache-kind", 1024)
	if err != nil || string(body) != marker {
		s.Close()
		return nil, errInvalid
	}
	if existing, e := root.Lstat("operation.lock"); e == nil && !existing.Mode().IsRegular() {
		s.Close()
		return nil, errInvalid
	} else if e != nil && !os.IsNotExist(e) {
		s.Close()
		return nil, e
	}
	lock, err := root.OpenFile("operation.lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		s.Close()
		return nil, err
	}
	if err = lockFile(lock); err != nil {
		lock.Close()
		s.Close()
		return nil, errors.New("UPDATE_BUSY")
	}
	s.lock = lock
	return s, nil
}

func (s *Store) bind(p Policy, create bool) error {
	want := struct {
		Platform  string `json:"platform"`
		Component string `json:"component"`
	}{p.Platform, p.Component}
	raw, err := s.read("binding.json", 4096)
	if os.IsNotExist(err) && create {
		return s.save("binding.json", want)
	}
	if err != nil {
		return err
	}
	var existing struct {
		Platform  string `json:"platform"`
		Component string `json:"component"`
	}
	if strictJSON(raw, &existing) != nil || existing != want {
		return errIncompatible
	}
	return nil
}
func (s *Store) Close() {
	if s.lock != nil {
		s.lock.Close()
	}
	if s.root != nil {
		s.root.Close()
	}
}
func (s *Store) read(name string, limit int64) ([]byte, error) {
	st, err := s.root.Lstat(name)
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() || st.Size() > limit {
		return nil, errInvalid
	}
	file, err := s.root.Open(name)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	raw, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil || int64(len(raw)) > limit {
		return nil, errInvalid
	}
	return raw, nil
}
func (s *Store) save(name string, value any) error {
	raw, err := json.Marshal(value)
	if err != nil {
		return err
	}
	temporary := ".record-" + nonce()
	file, err := s.root.OpenFile(temporary, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer s.root.Remove(temporary)
	if _, err = file.Write(raw); err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if err = s.root.Rename(temporary, name); err != nil {
		return err
	}
	// The native durability boundary still needs Windows filesystem acceptance.
	if dir, e := s.root.Open("."); e == nil {
		_ = dir.Sync()
		dir.Close()
	}
	return nil
}
func (s *Store) floor() (Floor, error) {
	raw, err := s.read("floor.json", 4096)
	if os.IsNotExist(err) {
		return Floor{}, nil
	}
	if err != nil {
		return Floor{}, err
	}
	var f Floor
	if strictJSON(raw, &f) != nil || f.Sequence < 1 || !hexDigest.MatchString(f.Digest) {
		return f, errInvalid
	}
	return f, nil
}
func (s *Store) verifiedDirectory(id string, p Policy, now time.Time) (Manifest, error) {
	var m Manifest
	if !hexDigest.MatchString(id) {
		return m, errInvalid
	}
	base := "packages/" + id
	for _, name := range []string{"packages", base, base + "/files"} {
		info, e := s.root.Lstat(name)
		if e != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return m, errInvalid
		}
	}
	raw, err := s.read(base+"/receipt.json", maxManifest+4096)
	if err != nil {
		return m, err
	}
	var r Receipt
	if strictJSON(raw, &r) != nil || r.Schema != 1 || r.Digest != id {
		return m, errInvalid
	}
	// Verify receipt identity independently of the higher floor for a later failed attempt.
	m, actual, err := verifyEnvelope(r.Envelope, p, Floor{}, now)
	if err != nil || actual != id {
		return m, errInvalid
	}
	for _, spec := range m.Files {
		if err = s.verifyFile(base+"/files/"+spec.Path, spec); err != nil {
			return m, err
		}
	}
	allowed := map[string]bool{".": true}
	for _, spec := range m.Files {
		allowed[spec.Path] = true
		for parent := path.Dir(spec.Path); parent != "."; parent = path.Dir(parent) {
			allowed[parent] = true
		}
	}
	files, err := s.root.OpenRoot(base + "/files")
	if err != nil {
		return m, err
	}
	defer files.Close()
	if err = fs.WalkDir(files.FS(), ".", func(name string, entry fs.DirEntry, e error) error {
		if e != nil {
			return e
		}
		if !allowed[name] || entry.Type()&os.ModeSymlink != 0 {
			return errInvalid
		}
		return nil
	}); err != nil {
		return m, err
	}
	return m, nil
}
func (s *Store) verifyFile(name string, spec FileSpec) error {
	st, err := s.root.Lstat(name)
	if err != nil || !st.Mode().IsRegular() || st.Size() != spec.Size {
		return errInvalid
	}
	f, err := s.root.Open(name)
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(f, spec.Size+1))
	if err != nil || n != spec.Size || hex.EncodeToString(h.Sum(nil)) != spec.SHA256 {
		return errInvalid
	}
	return nil
}
func clientFor(p Policy, base *http.Client) *http.Client {
	var client http.Client
	if base != nil {
		client = *base
	} else {
		transport := http.DefaultTransport.(*http.Transport).Clone()
		transport.DisableCompression = true
		transport.ResponseHeaderTimeout = 20 * time.Second
		client.Transport = transport
	}
	client.Timeout = 5 * time.Minute
	client.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) > 3 || !p.allows(req.URL.String()) {
			return errUntrusted
		}
		return nil
	}
	return &client
}
func get(ctx context.Context, client *http.Client, p Policy, url string) (*http.Response, error) {
	if !p.allows(url) {
		return nil, errUntrusted
	}
	req, err := http.NewRequestWithContext(ctx, "GET", url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept-Encoding", "identity")
	response, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != 200 || response.Header.Get("Content-Encoding") != "" && response.Header.Get("Content-Encoding") != "identity" {
		response.Body.Close()
		return nil, errInvalid
	}
	return response, nil
}
func extract(s *Store, stage string, m Manifest) error {
	f, err := s.root.Open(stage + "/package.zip")
	if err != nil {
		return err
	}
	defer f.Close()
	archive, err := zip.NewReader(f, m.Size)
	if err != nil {
		return errInvalid
	}
	if len(archive.File) != len(m.Files) {
		return errInvalid
	}
	specs := map[string]FileSpec{}
	for _, spec := range m.Files {
		specs[spec.Path] = spec
	}
	seen := map[string]bool{}
	for _, entry := range archive.File {
		spec, ok := specs[entry.Name]
		if !ok || seen[entry.Name] || !entry.Mode().IsRegular() || entry.UncompressedSize64 != uint64(spec.Size) {
			return errInvalid
		}
		seen[entry.Name] = true
		target := stage + "/files/" + entry.Name
		if err = s.root.MkdirAll(path.Dir(target), 0700); err != nil {
			return err
		}
		output, err := s.root.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			return err
		}
		input, err := entry.Open()
		if err != nil {
			output.Close()
			return err
		}
		h := sha256.New()
		n, copyErr := io.Copy(io.MultiWriter(output, h), io.LimitReader(input, spec.Size+1))
		input.Close()
		if copyErr == nil {
			copyErr = output.Sync()
		}
		closeErr := output.Close()
		if copyErr == nil {
			copyErr = closeErr
		}
		if copyErr != nil {
			return copyErr
		}
		if n != spec.Size || hex.EncodeToString(h.Sum(nil)) != spec.SHA256 {
			return errInvalid
		}
	}
	return nil
}

// checkpoint is only supplied by the fault-injection fixture; it cannot execute payloads.
func prepare(ctx context.Context, directory, feed string, p Policy, base *http.Client, now time.Time, checkpoint func(string)) (result Status, err error) {
	started := time.Now()
	result.CanInstall = false
	if err = p.validate(); err != nil {
		return result, err
	}
	s, err := openStore(directory, true)
	if err != nil {
		return result, err
	}
	defer s.Close()
	if err = s.bind(p, true); err != nil {
		return result, err
	}
	floor, err := s.floor()
	if err != nil {
		return result, err
	}
	client := clientFor(p, base)
	response, err := get(ctx, client, p, feed)
	if err != nil {
		return result, err
	}
	raw, err := io.ReadAll(io.LimitReader(response.Body, maxManifest+1))
	response.Body.Close()
	if err != nil {
		return result, err
	}
	m, id, err := verifyEnvelope(raw, p, floor, now)
	if err != nil {
		return result, err
	}
	if err = s.save("floor.json", Floor{m.Sequence, id}); err != nil {
		return result, err
	}
	if checkpoint != nil {
		checkpoint("floor")
	}
	state := State{Schema: 1, Phase: "preparing", Digest: id, Release: m.Release}
	if err = s.save("state.json", state); err != nil {
		return result, err
	}
	if checkpoint != nil {
		checkpoint("preparing")
	}
	defer func() {
		if err != nil {
			state.Phase = "failed"
			state.Code = "UPDATE_PREPARE_FAILED"
			if errors.Is(err, context.Canceled) {
				state.Phase = "cancelled"
				state.Code = "UPDATE_CANCELLED"
			}
			if errors.Is(err, context.DeadlineExceeded) {
				state.Code = "UPDATE_TIMEOUT"
			}
			_ = s.save("state.json", state)
		}
	}()
	packageName := "packages/" + id
	if _, e := s.root.Lstat(packageName); e == nil {
		if _, err = s.verifiedDirectory(id, p, now); err != nil {
			return result, err
		}
	} else if !os.IsNotExist(e) {
		return result, e
	} else {
		stage := ".stage-" + nonce()
		if err = s.root.Mkdir(stage, 0700); err != nil {
			return result, err
		}
		defer func() {
			if err != nil {
				_ = s.root.RemoveAll(stage)
			}
		}()
		response, err = get(ctx, client, p, m.URL)
		if err != nil {
			return result, err
		}
		if response.ContentLength >= 0 && response.ContentLength != m.Size {
			response.Body.Close()
			return result, errInvalid
		}
		output, e := s.root.OpenFile(stage+"/package.zip", os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if e != nil {
			response.Body.Close()
			return result, e
		}
		h := sha256.New()
		n, e := io.Copy(io.MultiWriter(output, h), io.LimitReader(response.Body, m.Size+1))
		response.Body.Close()
		if e == nil {
			e = output.Sync()
		}
		closeErr := output.Close()
		if e == nil {
			e = closeErr
		}
		if e != nil {
			return result, e
		}
		if n != m.Size || hex.EncodeToString(h.Sum(nil)) != m.SHA256 {
			return result, errInvalid
		}
		if checkpoint != nil {
			checkpoint("downloaded")
		}
		if err = extract(s, stage, m); err != nil {
			return result, err
		}
		if err = s.save(stage+"/receipt.json", Receipt{1, id, raw}); err != nil {
			return result, err
		}
		if err = s.root.MkdirAll("packages", 0700); err != nil {
			return result, err
		}
		if err = s.root.Rename(stage, packageName); err != nil {
			return result, err
		}
		if checkpoint != nil {
			checkpoint("promoted")
		}
	}
	if ctx.Err() != nil {
		return result, ctx.Err()
	}
	if _, _, err = verifyEnvelope(raw, p, floor, now.Add(time.Since(started))); err != nil {
		return result, err
	}
	state.Phase = "prepared"
	state.Code = ""
	if err = s.save("prepared.json", state); err != nil {
		return result, err
	}
	if checkpoint != nil {
		checkpoint("receipt")
	}
	if err = s.save("state.json", state); err != nil {
		return result, err
	}
	return Status{Phase: "prepared", Release: m.Release, Digest: id, CanInstall: false}, nil
}
func status(directory string, p Policy, now time.Time) (Status, error) {
	if err := p.validate(); err != nil {
		return Status{}, err
	}
	s, err := openStore(directory, false)
	if err != nil {
		if err.Error() == "UPDATE_BUSY" {
			return Status{Phase: "busy", Code: "UPDATE_BUSY", CanInstall: false}, nil
		}
		return Status{}, err
	}
	defer s.Close()
	if err = s.bind(p, false); err != nil {
		return Status{}, err
	}
	raw, err := s.read("state.json", 4096)
	if err != nil {
		return Status{}, err
	}
	var state State
	if strictJSON(raw, &state) != nil || state.Schema != 1 || !hexDigest.MatchString(state.Digest) || !versionName.MatchString(state.Release) || (state.Phase != "preparing" && state.Phase != "prepared" && state.Phase != "failed" && state.Phase != "cancelled") {
		return Status{}, errInvalid
	}
	if state.Phase == "preparing" {
		state.Phase = "interrupted"
		state.Code = "UPDATE_INTERRUPTED"
	}
	if state.Phase == "prepared" {
		var m Manifest
		if m, err = s.verifiedDirectory(state.Digest, p, now); err != nil {
			return Status{}, fmt.Errorf("%w: staged files failed verification", errInvalid)
		}
		floor, e := s.floor()
		if e != nil {
			return Status{}, e
		}
		if m.Sequence < floor.Sequence {
			state.Phase = "superseded"
			state.Code = "UPDATE_SUPERSEDED"
		}
	}
	return Status{Phase: state.Phase, Release: state.Release, Digest: state.Digest, Code: state.Code, CanInstall: false}, nil
}
