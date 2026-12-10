package main

// No production key or feed is built in. Packages are data, never executable here.
import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"path"
	"regexp"
	"strings"
	"time"
)

const maxManifest = 512 * 1024
const maxPackage = 512 * 1024 * 1024
const signatureDomain = "GMSSH-UPDATE-MANIFEST-v1\n"

var errInvalid = errors.New("UPDATE_INVALID")
var errUntrusted = errors.New("UPDATE_UNTRUSTED")
var errIncompatible = errors.New("UPDATE_INCOMPATIBLE")
var errReplay = errors.New("UPDATE_REPLAY")
var hexDigest = regexp.MustCompile(`^[a-f0-9]{64}$`)
var versionName = regexp.MustCompile(`^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$`)

type Envelope struct {
	KeyID     string `json:"keyId"`
	Payload   string `json:"payload"`
	Signature string `json:"signature"`
}
type FileSpec struct {
	Path   string `json:"path"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}
type Manifest struct {
	Schema       int        `json:"schema"`
	Product      string     `json:"product"`
	Release      string     `json:"release"`
	Sequence     int64      `json:"sequence"`
	Platform     string     `json:"platform"`
	Component    string     `json:"component"`
	FromVersions []string   `json:"fromVersions"`
	ProtocolMin  int        `json:"protocolMin"`
	ProtocolMax  int        `json:"protocolMax"`
	ConfigSchema int        `json:"configSchema"`
	Issued       int64      `json:"issued"`
	Expires      int64      `json:"expires"`
	URL          string     `json:"url"`
	Size         int64      `json:"size"`
	SHA256       string     `json:"sha256"`
	Files        []FileSpec `json:"files"`
}
type Policy struct {
	Keys              map[string]string `json:"keys"`
	Origins           []string          `json:"origins"`
	Platform          string            `json:"platform"`
	Component         string            `json:"component"`
	InstalledVersion  string            `json:"installedVersion"`
	InstalledSequence int64             `json:"installedSequence"`
	Protocol          int               `json:"protocol"`
	ConfigSchema      int               `json:"configSchema"`
}
type Floor struct {
	Sequence int64  `json:"sequence"`
	Digest   string `json:"digest"`
}

// Disallow duplicates as well as unknown fields. Signature verification uses the exact
// payload bytes, not a cross-language JSON canonicalization or an unsigned hash.
func strictJSON(raw []byte, target any) error {
	d := json.NewDecoder(bytes.NewReader(raw))
	var walk func(int) error
	walk = func(depth int) error {
		if depth > 16 {
			return errInvalid
		}
		token, err := d.Token()
		if err != nil {
			return err
		}
		delim, ok := token.(json.Delim)
		if !ok {
			return nil
		}
		switch delim {
		case '{':
			seen := map[string]bool{}
			for d.More() {
				key, err := d.Token()
				if err != nil {
					return err
				}
				s, ok := key.(string)
				if !ok || seen[s] {
					return errInvalid
				}
				seen[s] = true
				if err = walk(depth + 1); err != nil {
					return err
				}
			}
		case '[':
			for d.More() {
				if err = walk(depth + 1); err != nil {
					return err
				}
			}
		default:
			return errInvalid
		}
		_, err = d.Token()
		return err
	}
	if err := walk(0); err != nil {
		return errInvalid
	}
	if _, err := d.Token(); err != io.EOF {
		return errInvalid
	}
	d = json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if d.Decode(target) != nil {
		return errInvalid
	}
	return nil
}
func digest(raw []byte) string { h := sha256.Sum256(raw); return hex.EncodeToString(h[:]) }
func origin(raw string) (string, error) {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Fragment != "" || u.Opaque != "" {
		return "", errUntrusted
	}
	return "https://" + strings.ToLower(u.Host), nil
}
func (p Policy) allows(raw string) bool {
	o, err := origin(raw)
	if err != nil {
		return false
	}
	for _, allowed := range p.Origins {
		if o == allowed {
			return true
		}
	}
	return false
}
func (p Policy) validate() error {
	if len(p.Keys) == 0 || len(p.Keys) > 8 || len(p.Origins) == 0 || len(p.Origins) > 8 || !versionName.MatchString(p.InstalledVersion) || p.InstalledSequence < 0 || p.Protocol < 1 || p.ConfigSchema < 1 {
		return errUntrusted
	}
	if p.Platform != "darwin-arm64" && p.Platform != "darwin-amd64" && p.Platform != "windows-amd64" {
		return errIncompatible
	}
	if p.Component != "windows-ui" && p.Component != "windows-core" && p.Component != "mac-client" {
		return errIncompatible
	}
	if strings.HasPrefix(p.Platform, "windows-") != (strings.HasPrefix(p.Component, "windows-")) {
		return errIncompatible
	}
	for key, value := range p.Keys {
		raw, err := base64.RawStdEncoding.DecodeString(value)
		if !versionName.MatchString(key) || err != nil || len(raw) != ed25519.PublicKeySize {
			return errUntrusted
		}
	}
	for _, allowed := range p.Origins {
		u, err := url.Parse(allowed)
		o, e := origin(allowed)
		if err != nil || e != nil || o != allowed || u.Path != "" || u.RawQuery != "" {
			return errUntrusted
		}
	}
	return nil
}
func safeFile(name string) bool {
	if name == "" || len(name) > 240 || path.Clean(name) != name || strings.HasPrefix(name, "/") || strings.ContainsAny(name, "\\:\x00<>\"|?*") {
		return false
	}
	for _, part := range strings.Split(name, "/") {
		if part == "." || part == ".." || strings.TrimRight(part, " .") != part {
			return false
		}
		for _, r := range part {
			if r < 32 || r > 126 {
				return false
			}
		}
		base := strings.ToUpper(strings.TrimRight(strings.SplitN(part, ".", 2)[0], " ."))
		if base == "CON" || base == "PRN" || base == "AUX" || base == "NUL" || regexp.MustCompile(`^(COM|LPT)[0-9]$`).MatchString(base) {
			return false
		}
	}
	return true
}
func verifyEnvelope(raw []byte, p Policy, floor Floor, now time.Time) (Manifest, string, error) {
	var e Envelope
	var m Manifest
	if len(raw) > maxManifest || strictJSON(raw, &e) != nil {
		return m, "", errInvalid
	}
	if err := p.validate(); err != nil {
		return m, "", err
	}
	key, err := base64.RawStdEncoding.DecodeString(p.Keys[e.KeyID])
	if err != nil || len(key) != ed25519.PublicKeySize {
		return m, "", errUntrusted
	}
	payload, err := base64.RawStdEncoding.DecodeString(e.Payload)
	if err != nil {
		return m, "", errInvalid
	}
	sig, err := base64.RawStdEncoding.DecodeString(e.Signature)
	if err != nil || !ed25519.Verify(key, append([]byte(signatureDomain), payload...), sig) {
		return m, "", errUntrusted
	}
	if strictJSON(payload, &m) != nil {
		return m, "", errInvalid
	}
	id := digest(payload)
	if m.Schema != 1 || m.Product != "gmssh-windows-bridge" || !versionName.MatchString(m.Release) || m.Size < 1 || m.Size > maxPackage || !hexDigest.MatchString(m.SHA256) || len(m.Files) < 1 || len(m.Files) > 2000 {
		return m, "", errInvalid
	}
	if m.Sequence <= p.InstalledSequence || m.Sequence < floor.Sequence || m.Sequence == floor.Sequence && id != floor.Digest {
		return m, "", errReplay
	}
	if m.Release == p.InstalledVersion || m.Platform != p.Platform || m.Component != p.Component || m.ConfigSchema != p.ConfigSchema || m.ProtocolMin < 1 || m.ProtocolMax < m.ProtocolMin || p.Protocol < m.ProtocolMin || p.Protocol > m.ProtocolMax {
		return m, "", errIncompatible
	}
	matches := false
	for _, v := range m.FromVersions {
		if !versionName.MatchString(v) {
			return m, "", errInvalid
		}
		if v == p.InstalledVersion {
			matches = true
		}
	}
	if !matches || len(m.FromVersions) > 16 {
		return m, "", errIncompatible
	}
	if m.Issued <= 0 || m.Issued > now.Add(5*time.Minute).Unix() || m.Expires <= now.Unix() || m.Expires <= m.Issued || m.Expires-m.Issued > 31*86400 {
		return m, "", errors.New("UPDATE_EXPIRED")
	}
	if !p.allows(m.URL) {
		return m, "", errUntrusted
	}
	total := int64(0)
	seen := map[string]bool{}
	for _, f := range m.Files {
		lower := strings.ToLower(f.Path)
		if !safeFile(f.Path) || seen[lower] || f.Size < 0 || f.Size > maxPackage || !hexDigest.MatchString(f.SHA256) {
			return m, "", errInvalid
		}
		seen[lower] = true
		total += f.Size
		if total > maxPackage {
			return m, "", errInvalid
		}
		if m.Component == "windows-ui" && f.Path != "gmssh-agent.ps1" && f.Path != "controller-panel.ps1" {
			return m, "", fmt.Errorf("%w: UI component contains a non-UI file", errIncompatible)
		}
	}
	if m.Component == "windows-ui" && (!seen["gmssh-agent.ps1"] || !seen["controller-panel.ps1"] || len(seen) != 2) {
		return m, "", errIncompatible
	}
	return m, id, nil
}
