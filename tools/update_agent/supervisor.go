package main

// Transient parent/child protocol over inherited pipes. It accepts no network
// address, command line, download source, or caller-supplied idle observation.
// The application/native supervisor is responsible for its actual process fence.
import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"regexp"
	"time"
)

type runtimeReply struct {
	ID    int    `json:"id"`
	OK    bool   `json:"ok"`
	Lease string `json:"lease,omitempty"`
}
type supervisedRuntime struct {
	input  chan []byte
	output io.Writer
	id     int
}

func newSupervisedRuntime(input io.Reader, output io.Writer) *supervisedRuntime {
	r := &supervisedRuntime{input: make(chan []byte, 1), output: output}
	go func() {
		defer close(r.input)
		scan := bufio.NewScanner(input)
		scan.Buffer(make([]byte, 4096), 65536)
		for scan.Scan() {
			r.input <- append([]byte(nil), scan.Bytes()...)
		}
	}()
	return r
}
func (r *supervisedRuntime) call(ctx context.Context, operation, component, version, lease string, recovery bool) (string, error) {
	r.id++
	id := r.id
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := json.NewEncoder(r.output).Encode(map[string]any{"type": "runtime", "id": id, "operation": operation, "component": component, "version": version, "lease": lease, "recovery": recovery}); err != nil {
		return "", err
	}
	select {
	case raw, ok := <-r.input:
		var reply runtimeReply
		if !ok || strictJSON(raw, &reply) != nil || reply.ID != id || !reply.OK {
			return "", errDeferred
		}
		if operation == "acquire" && !regexp.MustCompile(`^[a-f0-9]{32}$`).MatchString(reply.Lease) {
			return "", errLease
		}
		return reply.Lease, nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}
func (r *supervisedRuntime) Acquire(c context.Context, component string, recovery bool) (string, error) {
	return r.call(c, "acquire", component, "", "", recovery)
}
func (r *supervisedRuntime) Fence(c context.Context, lease string) error {
	_, e := r.call(c, "fence", "", "", lease, false)
	return e
}
func (r *supervisedRuntime) Stop(c context.Context, component string) error {
	_, e := r.call(c, "stop", component, "", "", false)
	return e
}
func (r *supervisedRuntime) Start(c context.Context, component, version string) error {
	_, e := r.call(c, "start", component, version, "", false)
	return e
}
func (r *supervisedRuntime) Health(c context.Context, component, version string) error {
	_, e := r.call(c, "health", component, version, "", false)
	return e
}
func (r *supervisedRuntime) Release(c context.Context, lease string) error {
	_, e := r.call(c, "release", "", "", lease, false)
	return e
}
