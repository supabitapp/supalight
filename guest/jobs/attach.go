package main

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

type attachment struct {
	mu       sync.Mutex
	conn     net.Conn
	channels [3]bool
	expiry   *time.Timer
	err      error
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
		a.conn.Close()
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
	a.conn.Close()
	return a.err
}

func (j *job) attach(w http.ResponseWriter, r *http.Request) {
	if r.ContentLength != 0 || !strings.EqualFold(r.Header.Get("Connection"), "upgrade") ||
		!strings.EqualFold(r.Header.Get("Upgrade"), "tcp") {
		fail(w, 400, "attach requires a TCP upgrade")
		return
	}
	for key, values := range r.URL.Query() {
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
	if !yes(r, "stream") || yes(r, "stdin") || yes(r, "logs") || (!stdout && !stderr) {
		fail(w, 400, "attach supports live stdout and stderr only")
		return
	}
	j.mu.Lock()
	if j.live != nil || (j.state != "created" && j.state != "exited") {
		j.mu.Unlock()
		fail(w, 409, "attach once before starting the job")
		return
	}
	defer j.mu.Unlock()
	conn, _, err := http.NewResponseController(w).Hijack()
	if err != nil {
		fail(w, 500, "cannot upgrade job connection")
		return
	}
	a := &attachment{conn: conn, channels: [3]bool{false, stdout, stderr}}
	j.live = a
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
