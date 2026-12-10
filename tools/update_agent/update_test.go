package main

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type fixture struct {
	t                 *testing.T
	private           ed25519.PrivateKey
	policy            Policy
	manifest          Manifest
	envelope, archive []byte
	server            *httptest.Server
	cache             string
	now               time.Time
	gets              atomic.Int32
	mode              string
}

func TestVerifyPreparedMetadataRechecksSignatureFilesAndExpiry(t *testing.T) {
	f := newFixture(t)
	if _, err := prepare(context.Background(), f.cache, f.server.URL+"/manifest", f.policy, f.server.Client(), f.now, nil); err != nil {
		t.Fatal(err)
	}
	metadata, err := inspectPrepared(f.cache, f.policy, f.now)
	if err != nil {
		t.Fatal(err)
	}
	if metadata.CanInstall || metadata.Manifest.Release != "0.4.0a41" || !hexDigest.MatchString(metadata.Digest) {
		t.Fatal(metadata)
	}
	if _, err = inspectPrepared(f.cache, f.policy, f.now.Add(2*time.Hour)); err == nil {
		t.Fatal("expired manifest accepted")
	}
	file := filepath.Join(f.cache, "packages", metadata.Digest, "files", "gmssh-agent.ps1")
	if err = os.WriteFile(file, []byte("tampered"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err = inspectPrepared(f.cache, f.policy, f.now); err == nil {
		t.Fatal("changed prepared files accepted")
	}
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	pub, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	f := &fixture{t: t, private: private, cache: filepath.Join(t.TempDir(), "cache"), now: time.Now()}
	f.server = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/manifest" {
			w.Write(f.envelope)
			return
		}
		f.gets.Add(1)
		switch f.mode {
		case "redirect":
			http.Redirect(w, r, "http://127.0.0.1/forbidden", http.StatusFound)
		case "truncated":
			w.Write(f.archive[:len(f.archive)/2])
		case "slow":
			w.WriteHeader(200)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		default:
			w.Write(f.archive)
		}
	}))
	t.Cleanup(f.server.Close)
	f.policy = Policy{Keys: map[string]string{"test-key": base64.RawStdEncoding.EncodeToString(pub)}, Origins: []string{f.server.URL}, Platform: "windows-amd64", Component: "windows-ui", InstalledVersion: "0.4.0a40", InstalledSequence: 40, Protocol: 2, ConfigSchema: 1}
	f.manifest = Manifest{Schema: 1, Product: "gmssh-windows-bridge", Release: "0.4.0a41", Sequence: 41, Platform: f.policy.Platform, Component: f.policy.Component, FromVersions: []string{"0.4.0a40"}, ProtocolMin: 2, ProtocolMax: 2, ConfigSchema: 1, Issued: f.now.Add(-time.Minute).Unix(), Expires: f.now.Add(time.Hour).Unix(), URL: f.server.URL + "/package"}
	f.pack(map[string]string{"gmssh-agent.ps1": "synthetic UI only", "controller-panel.ps1": "synthetic controller UI"})
	return f
}
func (f *fixture) sign() {
	payload, _ := json.Marshal(f.manifest)
	f.envelope, _ = json.Marshal(Envelope{"test-key", base64.RawStdEncoding.EncodeToString(payload), base64.RawStdEncoding.EncodeToString(ed25519.Sign(f.private, append([]byte(signatureDomain), payload...)))})
}
func (f *fixture) pack(files map[string]string) {
	var body bytes.Buffer
	archive := zip.NewWriter(&body)
	f.manifest.Files = nil
	for name, value := range files {
		w, _ := archive.Create(name)
		w.Write([]byte(value))
		f.manifest.Files = append(f.manifest.Files, FileSpec{name, int64(len(value)), digest([]byte(value))})
	}
	archive.Close()
	f.archive = body.Bytes()
	f.manifest.Size = int64(len(f.archive))
	f.manifest.SHA256 = digest(f.archive)
	f.sign()
}
func (f *fixture) prepare(ctx context.Context, checkpoint func(string)) (Status, error) {
	return prepare(ctx, f.cache, f.server.URL+"/manifest", f.policy, f.server.Client(), f.now, checkpoint)
}
func TestPreparationReusesVerifiedPackageWithoutInstalling(t *testing.T) {
	f := newFixture(t)
	first, err := f.prepare(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if first.Phase != "prepared" || first.CanInstall {
		t.Fatalf("bad result: %+v", first)
	}
	second, err := f.prepare(context.Background(), nil)
	if err != nil || first != second || f.gets.Load() != 1 {
		t.Fatalf("repeat: %+v %v gets=%d", second, err, f.gets.Load())
	}
	result, err := status(f.cache, f.policy, f.now)
	if err != nil || result != first {
		t.Fatalf("status: %+v %v", result, err)
	}
}
func TestManifestRejectsTamperingAndIncompatiblePolicies(t *testing.T) {
	cases := map[string]func(*fixture){
		"signature": func(f *fixture) {
			var e Envelope
			json.Unmarshal(f.envelope, &e)
			e.Signature = base64.RawStdEncoding.EncodeToString(make([]byte, 64))
			f.envelope, _ = json.Marshal(e)
		},
		"unknown-key":      func(f *fixture) { f.policy.Keys = map[string]string{"different": f.policy.Keys["test-key"]} },
		"expired":          func(f *fixture) { f.manifest.Expires = f.now.Unix(); f.sign() },
		"future":           func(f *fixture) { f.manifest.Issued = f.now.Add(time.Hour).Unix(); f.sign() },
		"wrong-base":       func(f *fixture) { f.manifest.FromVersions = []string{"0.4.0a38"}; f.sign() },
		"wrong-platform":   func(f *fixture) { f.manifest.Platform = "darwin-arm64"; f.sign() },
		"protocol":         func(f *fixture) { f.manifest.ProtocolMin = 3; f.manifest.ProtocolMax = 3; f.sign() },
		"config-migration": func(f *fixture) { f.manifest.ConfigSchema = 2; f.sign() },
		"same-version":     func(f *fixture) { f.manifest.Release = "0.4.0a40"; f.sign() },
		"rollback":         func(f *fixture) { f.manifest.Sequence = 39; f.sign() },
		"ui-core-mix": func(f *fixture) {
			f.pack(map[string]string{"gmssh-agent.ps1": "ui", "controller-panel.ps1": "ui", "gmssh-connect.exe": "must never be a UI update"})
		},
		"ui-missing-partner": func(f *fixture) { f.pack(map[string]string{"gmssh-agent.ps1": "ui"}) },
		"unexpected-host":    func(f *fixture) { f.manifest.URL = "https://updates.invalid/payload"; f.sign() },
		"credentials-in-url": func(f *fixture) {
			f.manifest.URL = strings.Replace(f.manifest.URL, "https://", "https://name:password@", 1)
			f.sign()
		},
		"http": func(f *fixture) { f.manifest.URL = strings.Replace(f.manifest.URL, "https://", "http://", 1); f.sign() },
		"same-sequence-changed": func(f *fixture) {
			_, err := f.prepare(context.Background(), nil)
			if err != nil {
				t.Fatal(err)
			}
			f.manifest.Release = "0.4.0a42"
			f.sign()
		},
	}
	for name, change := range cases {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			change(f)
			before := f.gets.Load()
			if _, err := f.prepare(context.Background(), nil); err == nil {
				t.Fatal("accepted")
			}
			if f.gets.Load() != before {
				t.Fatal("downloaded rejected payload")
			}
		})
	}
}
func TestNoImplicitProductionTrustOrSource(t *testing.T) {
	if err := run(nil); err == nil {
		t.Fatal("unconfigured execution")
	}
	for _, p := range []Policy{{}, {Keys: map[string]string{"key": "invalid"}}, {Origins: []string{"https://updates.invalid"}}} {
		if p.validate() == nil {
			t.Fatal("unconfigured policy accepted")
		}
	}
}
func TestArchiveGuards(t *testing.T) {
	cases := map[string]func(*fixture){
		"wrong-archive-hash": func(f *fixture) { f.archive[0] ^= 1 },
		"wrong-file-hash":    func(f *fixture) { f.manifest.Files[0].SHA256 = strings.Repeat("0", 64); f.sign() },
		"wrong-file-size":    func(f *fixture) { f.manifest.Files[0].Size++; f.sign() },
		"extra-entry": func(f *fixture) {
			f.manifest.Files = f.manifest.Files[:1]
			f.policy.Component = "windows-core"
			f.manifest.Component = "windows-core"
			f.sign()
		},
		"traversal": func(f *fixture) {
			f.policy.Component = "windows-core"
			f.manifest.Component = "windows-core"
			f.pack(map[string]string{"../escape": "bad"})
		},
		"absolute": func(f *fixture) {
			f.policy.Component = "windows-core"
			f.manifest.Component = "windows-core"
			f.pack(map[string]string{"/escape": "bad"})
		},
		"alternate-stream": func(f *fixture) {
			f.policy.Component = "windows-core"
			f.manifest.Component = "windows-core"
			f.pack(map[string]string{"file:stream": "bad"})
		},
		"device-name": func(f *fixture) {
			f.policy.Component = "windows-core"
			f.manifest.Component = "windows-core"
			f.pack(map[string]string{"NUL.txt": "bad"})
		},
		"case-collision": func(f *fixture) {
			f.policy.Component = "windows-core"
			f.manifest.Component = "windows-core"
			f.pack(map[string]string{"Name": "one", "name": "two"})
		},
		"symlink": func(f *fixture) {
			var b bytes.Buffer
			z := zip.NewWriter(&b)
			for _, spec := range f.manifest.Files {
				h := &zip.FileHeader{Name: spec.Path}
				h.SetMode(os.ModeSymlink | 0777)
				w, _ := z.CreateHeader(h)
				w.Write([]byte("bad"))
			}
			z.Close()
			f.archive = b.Bytes()
			f.manifest.Size = int64(len(f.archive))
			f.manifest.SHA256 = digest(f.archive)
			f.sign()
		},
		"duplicate-entry": func(f *fixture) {
			var b bytes.Buffer
			z := zip.NewWriter(&b)
			for i := 0; i < 2; i++ {
				w, _ := z.Create(f.manifest.Files[0].Path)
				w.Write([]byte("bad"))
			}
			z.Close()
			f.archive = b.Bytes()
			f.manifest.Size = int64(len(f.archive))
			f.manifest.SHA256 = digest(f.archive)
			f.sign()
		},
	}
	for name, change := range cases {
		t.Run(name, func(t *testing.T) {
			f := newFixture(t)
			change(f)
			if _, err := f.prepare(context.Background(), nil); err == nil {
				t.Fatal("unsafe archive prepared")
			}
			if _, err := os.Stat(filepath.Join(f.cache, "prepared.json")); !os.IsNotExist(err) {
				t.Fatal("invalid package promoted")
			}
		})
	}
}
func TestStrictJSONRejectsDuplicateAndUnknownFields(t *testing.T) {
	var e Envelope
	for _, raw := range []string{`{"keyId":"a","keyId":"b"}`, `{"keyId":"a","extra":true}`, `{} {}`, `{"keyId":1}`, `{"payload":{"a":1,"a":2}}`} {
		if strictJSON([]byte(raw), &e) == nil {
			t.Fatal(raw)
		}
	}
}
func TestCancellationAndRedirectAreNotReady(t *testing.T) {
	for _, mode := range []string{"slow", "redirect", "truncated"} {
		t.Run(mode, func(t *testing.T) {
			f := newFixture(t)
			f.mode = mode
			ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
			defer cancel()
			if _, err := f.prepare(ctx, nil); err == nil {
				t.Fatal("accepted")
			}
			s, err := status(f.cache, f.policy, f.now)
			if err != nil || s.Phase == "prepared" || s.CanInstall {
				t.Fatalf("%+v %v", s, err)
			}
			if mode == "slow" && (s.Phase != "failed" || s.Code != "UPDATE_TIMEOUT") {
				t.Fatalf("timeout mislabeled: %+v", s)
			}
		})
	}
}

func TestExplicitCancellationIsDistinctFromTimeout(t *testing.T) {
	f := newFixture(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if _, err := f.prepare(ctx, func(phase string) {
		if phase == "preparing" {
			cancel()
		}
	}); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	result, err := status(f.cache, f.policy, f.now)
	if err != nil || result.Phase != "cancelled" || result.Code != "UPDATE_CANCELLED" || result.CanInstall {
		t.Fatalf("%+v %v", result, err)
	}
}
func TestInterruptedStagesCanBeRetriedWithoutOverwritingAHealthyPackage(t *testing.T) {
	for _, phase := range []string{"floor", "preparing", "downloaded", "promoted", "receipt"} {
		t.Run(phase, func(t *testing.T) {
			f := newFixture(t)
			func() {
				defer func() {
					if r := recover(); r != "crash" {
						t.Fatalf("expected crash: %v", r)
					}
				}()
				_, _ = f.prepare(context.Background(), func(step string) {
					if step == phase {
						panic("crash")
					}
				})
			}()
			if phase != "floor" {
				s, err := status(f.cache, f.policy, f.now)
				if err != nil || s.Phase != "interrupted" || s.CanInstall {
					t.Fatalf("status %+v %v", s, err)
				}
			}
			s, err := f.prepare(context.Background(), nil)
			if err != nil || s.Phase != "prepared" || s.CanInstall {
				t.Fatalf("retry %+v %v", s, err)
			}
		})
	}
}
func TestLastVerifiedReceiptSurvivesNewDownloadFailure(t *testing.T) {
	f := newFixture(t)
	first, err := f.prepare(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(filepath.Join(f.cache, "prepared.json"))
	f.manifest.Sequence++
	f.manifest.Release = "0.4.0a42"
	f.sign()
	f.mode = "truncated"
	if _, err = f.prepare(context.Background(), nil); err == nil {
		t.Fatal("unexpected success")
	}
	after, _ := os.ReadFile(filepath.Join(f.cache, "prepared.json"))
	if !bytes.Equal(before, after) {
		t.Fatal("healthy receipt changed")
	}
	s, err := openStore(f.cache, false)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if _, err = s.verifiedDirectory(first.Digest, f.policy, f.now); err != nil {
		t.Fatal(err)
	}
	// Network replay of an earlier manifest cannot lower the accepted sequence.
	f.manifest.Sequence--
	f.manifest.Release = "0.4.0a41"
	f.sign()
	f.mode = ""
	raw, _ := os.ReadFile(filepath.Join(f.cache, "floor.json"))
	var floor Floor
	json.Unmarshal(raw, &floor)
	if _, _, err = verifyEnvelope(f.envelope, f.policy, floor, f.now); !errors.Is(err, errReplay) {
		t.Fatal(err)
	}
}
func TestTamperedCacheIsNeverTreatedAsPrepared(t *testing.T) {
	f := newFixture(t)
	s, err := f.prepare(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	os.WriteFile(filepath.Join(f.cache, "packages", s.Digest, "files", "gmssh-agent.ps1"), []byte("tampered"), 0600)
	if _, err = status(f.cache, f.policy, f.now); err == nil {
		t.Fatal("tampering ignored")
	}
	if _, err = f.prepare(context.Background(), nil); err == nil {
		t.Fatal("tampered directory silently replaced")
	}
}
func TestCacheOwnershipAndParallelPrepare(t *testing.T) {
	f := newFixture(t)
	foreign := t.TempDir()
	os.WriteFile(filepath.Join(foreign, "keep"), []byte("keep"), 0600)
	if _, err := openStore(foreign, true); err == nil {
		t.Fatal("foreign cache accepted")
	}
	first, err := openStore(f.cache, true)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = openStore(f.cache, false); err == nil {
		t.Fatal("concurrent cache lock accepted")
	}
	first.Close()
	second, err := openStore(f.cache, false)
	if err != nil {
		t.Fatal(err)
	}
	second.Close()
}
func readyGate(component string, now time.Time) *Gate {
	g := newGate(component)
	for _, source := range coreSources {
		g.report(source, true, 0, now)
	}
	return g
}
func TestGateRequiresKnownExperimentAndAllActivitySources(t *testing.T) {
	now := time.Now()
	g := newGate("windows-core")
	if _, err := g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute)); err == nil {
		t.Fatal("unknown activity allowed")
	}
	for _, source := range coreSources {
		g.report(source, true, 0, now)
	}
	for _, source := range coreSources {
		g.report(source, true, 1, now)
		if _, err := g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute)); err == nil {
			t.Fatal(source)
		}
		g.report(source, true, 0, now)
	}
	g.report("experiment", false, 0, now)
	if _, err := g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute)); err == nil {
		t.Fatal("unknown experiment allowed")
	}
}
func TestGateClosesCheckToSwitchRaceAndNeverReplaysCallback(t *testing.T) {
	now := time.Now()
	g := readyGate("mac-client", now)
	lease, err := g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = g.begin("transfer", now); err == nil {
		t.Fatal("transfer entered reserved interval")
	}
	calls := 0
	if err = g.withLease(lease, now, func() error { calls++; return errors.New("synthetic health failure") }); err == nil || calls != 1 {
		t.Fatal(err, calls)
	}
	if err = g.withLease(lease, now, func() error { calls++; return nil }); err == nil || calls != 1 {
		t.Fatal("callback replay")
	}
	end, err := g.begin("transfer", now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute)); err == nil {
		t.Fatal("active commit allowed")
	}
	end()
	end()
	if _, err = g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
}
func TestGateRejectsStaleObservationExpiredLeaseAndChangedGeneration(t *testing.T) {
	now := time.Now()
	g := readyGate("windows-core", now)
	if _, err := g.reserve(now.Add(11*time.Second), now, now.Add(time.Minute)); err == nil {
		t.Fatal("stale allowed")
	}
	if _, err := g.reserve(now, now.Add(time.Second), now.Add(time.Minute)); err == nil {
		t.Fatal("outside window")
	}
	lease, err := g.reserve(now, now.Add(-time.Second), now.Add(time.Second))
	if err != nil {
		t.Fatal(err)
	}
	if err = g.withLease(lease, now.Add(time.Second), func() error { t.Fatal("expired executed"); return nil }); err == nil {
		t.Fatal("expired accepted")
	}
	g.release(lease.ID)
	lease, err = g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	g.report("experiment", true, 1, now)
	if err = g.withLease(lease, now, func() error { t.Fatal("experiment race executed"); return nil }); err == nil {
		t.Fatal("changed lease accepted")
	}
}
func TestUIPlanDoesNotRequireStoppingCoreSessions(t *testing.T) {
	now := time.Now()
	g := readyGate("windows-ui", now)
	g.report("terminal", true, 1, now)
	g.report("external-sessions", true, 1, now)
	lease, err := g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute))
	if err != nil {
		t.Fatal(err)
	}
	g.release(lease.ID)
	g.report("ai-desktop", true, 1, now)
	if _, err = g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute)); err == nil {
		t.Fatal("UI-owned desktop worker ignored")
	}
}
func TestConcurrentGateAdmission(t *testing.T) {
	for i := 0; i < 100; i++ {
		now := time.Now()
		g := readyGate("windows-core", now)
		var wg sync.WaitGroup
		wg.Add(2)
		start := make(chan struct{})
		var admitted bool
		var lease Lease
		var release func()
		go func() {
			defer wg.Done()
			<-start
			var err error
			release, err = g.begin("transfer", now)
			admitted = err == nil
		}()
		go func() {
			defer wg.Done()
			<-start
			lease, _ = g.reserve(now, now.Add(-time.Minute), now.Add(time.Minute))
		}()
		close(start)
		wg.Wait()
		if admitted && lease.ID != "" {
			t.Fatal("both admitted")
		}
		if release != nil {
			release()
		}
		g.release(lease.ID)
	}
}

func TestCoreAndMacComponentsOnlyPrepareCompatibleData(t *testing.T) {
	for _, platform := range []string{"windows-amd64", "darwin-arm64", "darwin-amd64"} {
		t.Run(platform, func(t *testing.T) {
			f := newFixture(t)
			f.policy.Platform = platform
			f.manifest.Platform = platform
			if strings.HasPrefix(platform, "darwin-") {
				f.policy.Component = "mac-client"
				f.manifest.Component = "mac-client"
				f.pack(map[string]string{"gmssh_windows_bridge/__init__.py": "synthetic Mac source"})
			} else {
				f.policy.Component = "windows-core"
				f.manifest.Component = "windows-core"
				f.pack(map[string]string{"gmssh-connect.exe": "synthetic executable bytes; never executed"})
			}
			state, err := f.prepare(context.Background(), nil)
			if err != nil || state.Phase != "prepared" || state.CanInstall {
				t.Fatalf("%+v %v", state, err)
			}
		})
	}
}
func TestAcceptedSequenceAndOldConfigurationAreNeverReset(t *testing.T) {
	f := newFixture(t)
	before, err := f.prepare(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	f.manifest.Sequence++
	f.manifest.Release = "0.4.0a42"
	f.sign()
	func() {
		defer func() {
			if recover() != "crash" {
				t.Fatal("missing interruption")
			}
		}()
		_, _ = f.prepare(context.Background(), func(phase string) {
			if phase == "floor" {
				panic("crash")
			}
		})
	}()
	state, err := status(f.cache, f.policy, f.now)
	if err != nil || state.Phase != "superseded" || state.Digest != before.Digest || state.CanInstall {
		t.Fatalf("%+v %v", state, err)
	}
	os.WriteFile(filepath.Join(f.cache, "floor.json"), []byte(`{"sequence":0,"digest":"bad"}`), 0600)
	if _, err = f.prepare(context.Background(), nil); err == nil {
		t.Fatal("corrupt floor reset")
	}
	if f.policy.ConfigSchema != 1 || f.policy.InstalledVersion != "0.4.0a40" {
		t.Fatal("installed policy changed")
	}
}
func TestWriteFailureCannotPublishAReadyReceipt(t *testing.T) {
	f := newFixture(t)
	s, err := openStore(f.cache, true)
	if err != nil {
		t.Fatal(err)
	}
	s.Close()
	if err = os.Mkdir(filepath.Join(f.cache, "prepared.json"), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err = f.prepare(context.Background(), nil); err == nil {
		t.Fatal("receipt failure reported success")
	}
	state, err := status(f.cache, f.policy, f.now)
	if err != nil || state.Phase != "failed" || state.CanInstall {
		t.Fatalf("%+v %v", state, err)
	}
}
func TestExpiryDuringPreparationRequiresNewMetadata(t *testing.T) {
	f := newFixture(t)
	f.manifest.Expires = f.now.Unix() + 1
	f.sign()
	if _, err := f.prepare(context.Background(), func(phase string) {
		if phase == "promoted" {
			time.Sleep(1100 * time.Millisecond)
		}
	}); err == nil {
		t.Fatal("expired preparation reported ready")
	}
	if _, err := os.Stat(filepath.Join(f.cache, "prepared.json")); !os.IsNotExist(err) {
		t.Fatal("expired receipt promoted")
	}
}
