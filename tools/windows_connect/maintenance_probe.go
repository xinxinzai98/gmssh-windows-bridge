package main

// Native acceptance only: load this exact executable in a confined copy while
// its admission fence is closed. No credentials, network listener, controller
// request, desktop action or terminal command is available in this mode.
import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"regexp"
)

func maintenanceProbe(directory, token string) error {
	if !regexp.MustCompile(`^[a-f0-9]{32}$`).MatchString(token) {
		return errUnavailable
	}
	root, err := os.OpenRoot(directory)
	if err != nil {
		return err
	}
	defer root.Close()
	read := func(name string) ([]byte, error) {
		st, e := root.Lstat(name)
		if e != nil || !st.Mode().IsRegular() || st.Size() > 65536 {
			return nil, errUnavailable
		}
		return root.ReadFile(name)
	}
	marker, err := read("native-isolation-kind")
	if err != nil || string(marker) != "gmssh-native-isolation-v1\n" {
		return errUnavailable
	}
	for _, name := range []string{"agent.json", "connection.json", "private"} {
		if _, e := root.Lstat(name); !os.IsNotExist(e) {
			return errUnavailable
		}
	}
	raw, err := read("native-state.json")
	if err != nil {
		return err
	}
	var fence struct {
		Schema    int    `json:"schema"`
		Token     string `json:"token"`
		Closed    bool   `json:"closed"`
		Component string `json:"component"`
	}
	if json.Unmarshal(raw, &fence) != nil || fence.Schema != 1 || fence.Token != token || !fence.Closed || fence.Component != "windows-core" {
		return errUnavailable
	}
	raw, err = read("installed.json")
	if err != nil {
		return err
	}
	var installed struct {
		Version      string `json:"version"`
		Protocol     int    `json:"protocol"`
		ConfigSchema int    `json:"configSchema"`
		Files        []struct {
			Path   string `json:"path"`
			SHA256 string `json:"sha256"`
		} `json:"files"`
	}
	if json.Unmarshal(raw, &installed) != nil || !regexp.MustCompile(`^[0-9A-Za-z][0-9A-Za-z.+-]{0,63}$`).MatchString(installed.Version) || installed.Protocol <= 0 || installed.ConfigSchema <= 0 {
		return errUnavailable
	}
	executable, e := os.Executable()
	if e != nil {
		return e
	}
	executable, e = filepath.EvalSymlinks(executable)
	if e != nil {
		return e
	}
	expected, e := filepath.EvalSymlinks(filepath.Join(directory, "gmssh-connect.exe"))
	if e != nil || executable != expected {
		return errUnavailable
	}
	body, e := os.ReadFile(executable)
	if e != nil {
		return e
	}
	digest := sha256.Sum256(body)
	matched := false
	for _, f := range installed.Files {
		if f.Path == "gmssh-connect.exe" && f.SHA256 == hex.EncodeToString(digest[:]) {
			matched = true
		}
	}
	if !matched {
		return errUnavailable
	}
	health, _ := json.Marshal(map[string]any{"schema": 1, "token": token, "pid": os.Getpid(), "version": installed.Version, "protocol": installed.Protocol, "configSchema": installed.ConfigSchema, "probeOnly": true, "networking": false})
	file, e := root.OpenFile("native-health-"+token+".json", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if e != nil {
		return e
	}
	_, e = file.Write(health)
	if e == nil {
		e = file.Sync()
	}
	closeErr := file.Close()
	if e != nil {
		return e
	}
	if closeErr != nil {
		return closeErr
	}
	// The transient supervisor owns stdin. EOF is a graceful stop, including a
	// parent crash; no persistent service or polling task is registered.
	_, err = io.Copy(io.Discard, os.Stdin)
	return err
}
