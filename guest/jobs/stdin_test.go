package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"testing"
	"testing/iotest"
	"time"

	"golang.org/x/sys/unix"
)

func TestForegroundStdinOptions(t *testing.T) {
	base := object{
		"Image": "app", "AttachStdin": true, "OpenStdin": true, "StdinOnce": true,
		"AttachStdout": true, "HostConfig": object{"AutoRemove": true, "NetworkMode": "none"},
	}
	parse := func(changes object) (config, error) {
		fields := maps.Clone(base)
		maps.Copy(fields, changes)
		data, err := json.Marshal(fields)
		if err != nil {
			t.Fatal(err)
		}
		return decode(bytes.NewReader(data))
	}
	for _, change := range []object{
		{"OpenStdin": false}, {"AttachStdin": false}, {"StdinOnce": false}, {"OpenStdin": 1},
		{"AttachStdin": false, "StdinOnce": false, "AttachStdout": false},
		{"AttachStdout": false}, {"Tty": true}, {"User": "node"}, {"User": "0:1"},
		{"HostConfig": object{}}, {"HostConfig": object{"AutoRemove": true, "Privileged": true}},
	} {
		if _, err := parse(change); err == nil {
			t.Errorf("accepted %v", change)
		}
	}
	for _, change := range []object{{}, {"User": "root:root", "AttachStderr": true}, {"AttachStdout": false, "AttachStderr": true}} {
		cfg, err := parse(change)
		if err != nil {
			t.Fatal(err)
		}
		j := job{args: []string{"cat"}, streams: cfg.attachOptions}
		got := j.inspect()["Config"].(object)
		if got["OpenStdin"] != true || got["AttachStdin"] != true || got["StdinOnce"] != true ||
			got["AttachStdout"] != (change["AttachStdout"] != false) || got["AttachStderr"] != (change["AttachStderr"] == true) {
			t.Errorf("wrong stream flags for %v: %v", change, got)
		}
	}
}

func TestRejectMismatchedStdin(t *testing.T) {
	for _, tc := range []struct {
		input bool
		query string
	}{
		{false, "stdin=1&stdout=1"}, {true, "stdout=1"}, {true, "stdin=1"},
		{true, "stdin=1&stdout=1&logs=1"}, {true, "stdin=1&stdin=0&stdout=1"},
		{true, "stdin=1&stderr=1&stdin=%zz"},
	} {
		j := job{state: "created", streams: attachOptions{AttachStdin: tc.input}}
		r := httptest.NewRequest("POST", "/attach?stream=1&"+tc.query, nil)
		r.Header.Set("Connection", "Upgrade")
		r.Header.Set("Upgrade", "tcp")
		w := httptest.NewRecorder()
		j.attach(w, r)
		if w.Code != 400 {
			t.Errorf("attach %q returned %d", tc.query, w.Code)
		}
	}
}

type bufferedUpgrade struct {
	http.ResponseWriter
	size int
}

func (w bufferedUpgrade) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(w.ResponseWriter).Hijack()
	if err == nil && w.size > 0 {
		conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		if _, err = rw.Peek(w.size); err != nil {
			conn.Close()
		}
	}
	return conn, rw, err
}

func inputConnection(t *testing.T, j *job, channels, early string) (*net.TCPConn, *bufio.Reader) {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		j.attach(bufferedUpgrade{w, len(early)}, r)
	}))
	t.Cleanup(server.Close)
	conn, err := net.DialTimeout("tcp", server.Listener.Addr().String(), 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		conn.Close()
		j.mu.Lock()
		defer j.mu.Unlock()
		if j.state == "created" {
			j.detach()
		}
	})
	if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
		t.Fatal(err)
	}
	request := "POST /attach?stream=1&stdin=1&" + channels + " HTTP/1.1\r\nHost: jobs\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n"
	if _, err := io.WriteString(conn, request+early); err != nil {
		t.Fatal(err)
	}
	r := bufio.NewReader(conn)
	reply, err := http.ReadResponse(r, nil)
	if err != nil || reply.StatusCode != 101 || reply.Header.Get("Content-Type") != "application/vnd.docker.multiplexed-stream" {
		t.Fatalf("upgrade: %v, %v", reply, err)
	}
	reply.Body.Close()
	return conn.(*net.TCPConn), r
}

func startInputChild(t *testing.T, j *job, script string) *exec.Cmd {
	t.Helper()
	j.mu.Lock()
	defer j.mu.Unlock()
	cmd := exec.CommandContext(t.Context(), "/bin/sh", "-c", script)
	if err := j.startProcess(cmd); err != nil {
		t.Fatal(err)
	}
	j.state, j.current = "running", pending()
	go j.reap(cmd)
	return cmd
}

func checkInputExit(t *testing.T, j *job, code int) {
	t.Helper()
	select {
	case <-j.current.done:
		if j.current.err != nil || j.current.code != code {
			t.Fatalf("exit %d, error %v", j.current.code, j.current.err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("still waiting for input after child exit")
	}
}

func readJobOutput(t *testing.T, r io.Reader) (string, string) {
	t.Helper()
	var streams [3]strings.Builder
	var header [8]byte
	for {
		_, err := io.ReadFull(r, header[:])
		if err == io.EOF {
			return streams[1].String(), streams[2].String()
		}
		if err != nil || (header[0] != 1 && header[0] != 2) || header[1] != 0 || header[2] != 0 || header[3] != 0 {
			t.Fatalf("bad stream header %x: %v", header, err)
		}
		if _, err := io.CopyN(&streams[header[0]], r, int64(binary.BigEndian.Uint32(header[4:]))); err != nil {
			t.Fatal(err)
		}
	}
}

func TestStdinBeforeStart(t *testing.T) {
	const data = "early\x00\xff\x10\x11"
	for _, tc := range []struct{ query, input, stdout, stderr string }{
		{"stdout=1", data, data, ""}, {"stderr=1", data, "", "tail"},
		{"stdout=1&stderr=1", "", "", "tail"},
		{"stdout=1&stderr=1&detachKeys=ctrl-p,ctrl-q", data, data, "tail"},
	} {
		j := &job{state: "created", streams: attachOptions{AttachStdin: true, AttachStdout: true, AttachStderr: true}}
		conn, r := inputConnection(t, j, tc.query, tc.input)
		if err := conn.CloseWrite(); err != nil {
			t.Fatal(err)
		}
		startInputChild(t, j, "cat; printf tail >&2; exit 37")
		out, errOut := readJobOutput(t, r)
		checkInputExit(t, j, 37)
		if out != tc.stdout || errOut != tc.stderr {
			t.Fatalf("%s: stdout %q, stderr %q", tc.query, out, errOut)
		}
		logOut, logErr := readJobOutput(t, bytes.NewReader(j.output.logs(true, true)))
		if logOut != tc.input || logErr != "tail" {
			t.Fatalf("snapshot %q %q", logOut, logErr)
		}
	}
}

func TestDuplexStdin(t *testing.T) {
	j := &job{state: "created", streams: attachOptions{AttachStdin: true, AttachStdout: true, AttachStderr: true}}
	conn, r := inputConnection(t, j, "stdout=1&stderr=1", "")
	startInputChild(t, j, "printf R; tee /proc/self/fd/2; printf O; printf E >&2")
	var ready [9]byte
	if _, err := io.ReadFull(r, ready[:]); err != nil || ready != [9]byte{1, 0, 0, 0, 0, 0, 0, 1, 'R'} {
		t.Fatalf("missing output before stdin: %x, %v", ready, err)
	}
	data := strings.Repeat("a\x00\xffb", 1<<20) + "!"
	sent := make(chan error, 1)
	go func() {
		_, err := io.WriteString(conn, data)
		if err == nil {
			err = conn.CloseWrite()
		}
		sent <- err
	}()
	out, errOut := readJobOutput(t, r)
	if err := <-sent; err != nil || out != data+"O" || errOut != data+"E" {
		t.Fatalf("duplex transfer: %v, got %d stdout and %d stderr bytes", err, len(out), len(errOut))
	}
	checkInputExit(t, j, 0)
}

func TestStdinProducerStillOpen(t *testing.T) {
	for _, script := range []string{
		"exit 37",
		"exec 3<&0; cat <&3 >/dev/null 2>&1 & exit 37",
	} {
		j := &job{state: "created", streams: attachOptions{AttachStdin: true, AttachStdout: true}}
		_, r := inputConnection(t, j, "stdout=1", "")
		startInputChild(t, j, script)
		checkInputExit(t, j, 37)
		if _, err := r.ReadByte(); err != io.EOF {
			t.Fatalf("expected attach EOF: %v", err)
		}
	}
}

func TestStdinDisconnect(t *testing.T) {
	j := &job{state: "created", streams: attachOptions{AttachStdin: true, AttachStderr: true}}
	conn, _ := inputConnection(t, j, "stderr=1", "")
	startInputChild(t, j, "cat; printf after; exit 41")
	conn.Close()
	checkInputExit(t, j, 41)
	out, _ := readJobOutput(t, bytes.NewReader(j.output.logs(true, true)))
	if out != "after" {
		t.Fatalf("job did not continue after EOF: %q", out)
	}
}

func TestStdinReadFailureReachesWait(t *testing.T) {
	server, client := net.Pipe()
	defer client.Close()
	defer server.Close()
	j := &job{
		state:   "created",
		streams: attachOptions{AttachStdin: true, AttachStdout: true},
		live:    &attachment{conn: server, input: iotest.ErrReader(errors.New("input lost"))},
	}
	startInputChild(t, j, "cat; exit 37")
	select {
	case <-j.current.done:
	case <-time.After(5 * time.Second):
		t.Fatal("stdin failure did not close the pipe")
	}
	w := httptest.NewRecorder()
	j.wait(w, httptest.NewRequest("POST", "/wait", nil))
	var result struct {
		StatusCode int
		Error      struct{ Message string }
	}
	if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil || result.StatusCode != 37 || !strings.Contains(result.Error.Message, "input lost") {
		t.Fatalf("wait returned %s", w.Body)
	}
}

func TestKillWithOpenStdin(t *testing.T) {
	j := &job{state: "created", streams: attachOptions{AttachStdin: true, AttachStdout: true}}
	_, r := inputConnection(t, j, "stdout=1", "")
	cmd := startInputChild(t, j, "printf R; read line")
	var ready [9]byte
	if _, err := io.ReadFull(r, ready[:]); err != nil || ready[8] != 'R' {
		t.Fatalf("job did not start: %v", err)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	checkInputExit(t, j, 137)
}

func TestFailedOutputCancelsFullStdinPipe(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	size, err := unix.FcntlInt(r.Fd(), unix.F_GETPIPE_SZ, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write(make([]byte, size)); err != nil {
		t.Fatal(err)
	}
	server, client := net.Pipe()
	defer server.Close()
	defer client.Close()
	client.SetDeadline(time.Now().Add(5 * time.Second))
	a := &attachment{conn: server, input: server, stdin: w}
	a.inputDone.Go(a.copyInput)
	if _, err := client.Write([]byte("x")); err != nil {
		t.Fatal(err)
	}
	client.Close()
	done := make(chan struct{})
	go func() {
		a.send([]byte("output"))
		a.inputDone.Wait()
		close(done)
	}()
	select {
	case <-done:
		if a.err == nil || a.inputErr != nil {
			t.Fatalf("output failure %v, stdin cancellation %v", a.err, a.inputErr)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("failed output left a writer blocked on child stdin")
	}
}

func TestStdinFailedStartRemovesJob(t *testing.T) {
	guest(t, jobsRoot, groups)
	before := allocated()
	cfg, err := decode(strings.NewReader(`{"Image":"app","OpenStdin":true,"AttachStdin":true,"StdinOnce":true,"AttachStdout":true,"HostConfig":{"AutoRemove":true}}`))
	if err != nil {
		t.Fatal(err)
	}
	j, err := create(t.Context(), "", cfg, named(t.Name()), []string{"true"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { j.remove(true) })
	removed := j.removed
	if err := j.start(); err == nil || !strings.Contains(err.Error(), "attach stdin") {
		t.Fatalf("unattached start: %v", err)
	}
	select {
	case <-removed.done:
		if removed.code != 125 || removed.err == nil || lookup(j.id) != nil || allocated() != before {
			t.Fatal("failed start did not report failure and remove the job")
		}
	default:
		t.Fatal("removal waiter was stranded")
	}
}
