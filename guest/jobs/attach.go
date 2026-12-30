package main

import (
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"syscall"
	"time"
)

type attachment struct {
	mu       sync.Mutex
	conn     net.Conn
	channels [3]bool
	expiry   *time.Timer
	err      error

	input     io.Reader
	stdin     io.WriteCloser
	inputDone sync.WaitGroup
	inputErr  error
}

func (a *attachment) copyInput() {
	defer a.stdin.Close()
	buf := make([]byte, 16<<10)
	for {
		n, err := a.input.Read(buf)
		if n > 0 {
			if _, writeErr := a.stdin.Write(buf[:n]); writeErr != nil {
				if !errors.Is(writeErr, syscall.EPIPE) && !errors.Is(writeErr, os.ErrClosed) {
					a.inputErr = fmt.Errorf("writing job stdin: %w", writeErr)
				}
				return
			}
		}
		if err != nil {
			if !errors.Is(err, io.EOF) && !errors.Is(err, net.ErrClosed) {
				a.inputErr = fmt.Errorf("reading attached stdin: %w", err)
			}
			return
		}
	}
}

func (a *attachment) close() {
	a.conn.Close()
	if a.stdin != nil {
		a.stdin.Close()
	}
}

func (a *attachment) send(parts ...[]byte) {
	if a.err != nil {
		return
	}
	err := a.conn.SetWriteDeadline(time.Now().Add(15 * time.Second))
	for _, part := range parts {
		if err != nil {
			break
		}
		_, err = a.conn.Write(part)
	}
	if err != nil {
		a.err = fmt.Errorf("attached output interrupted: %w", err)
		a.close()
	}
}

func (j *job) detach() error {
	a := j.live
	if a == nil {
		return nil
	}
	j.live = nil
	if a.expiry != nil {
		a.expiry.Stop()
	}
	a.close()
	a.inputDone.Wait()
	if a.err != nil {
		return a.err
	}
	return a.inputErr
}

func (j *job) attach(w http.ResponseWriter, r *http.Request) {
	if r.ContentLength != 0 || !strings.EqualFold(r.Header.Get("Connection"), "upgrade") ||
		!strings.EqualFold(r.Header.Get("Upgrade"), "tcp") {
		fail(w, 400, "attach requires a TCP upgrade")
		return
	}
	query, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		fail(w, 400, "invalid attach query")
		return
	}
	for key, values := range query {
		switch key {
		case "detachKeys":
			if len(values) == 1 {
				continue
			}
		case "stream", "stdout", "stderr", "stdin", "logs":
			if len(values) == 1 && (values[0] == "0" || values[0] == "1" || values[0] == "false" || values[0] == "true") {
				continue
			}
		}
		fail(w, 400, "unsupported attach option")
		return
	}
	stdout, stderr := yes(r, "stdout"), yes(r, "stderr")
	if !yes(r, "stream") || yes(r, "logs") || (!stdout && !stderr) {
		fail(w, 400, "attach requires live stdout or stderr")
		return
	}
	if yes(r, "stdin") != j.streams.AttachStdin {
		fail(w, 400, "stdin attachment must match job creation")
		return
	}
	j.mu.Lock()
	if j.live != nil || (j.state != "created" && j.state != "exited") {
		j.mu.Unlock()
		fail(w, 409, "attach once before starting the job")
		return
	}
	defer j.mu.Unlock()
	conn, rw, err := http.NewResponseController(w).Hijack()
	if err != nil {
		fail(w, 500, "cannot upgrade job connection")
		return
	}
	a := &attachment{conn: conn, channels: [3]bool{false, stdout, stderr}}
	j.live = a
	if j.streams.AttachStdin {
		a.input = rw.Reader
		a.err = conn.SetReadDeadline(time.Time{})
	}
	a.send([]byte("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Type: application/vnd.docker.multiplexed-stream\r\n\r\n"))
	if a.err != nil {
		j.failedStart(a.err)
		return
	}
	a.expiry = time.AfterFunc(time.Minute, func() {
		j.mu.Lock()
		defer j.mu.Unlock()
		if j.live == a && j.state != "running" {
			j.failedStart(errors.New("job was not started within a minute of attach"))
		}
	})
}
