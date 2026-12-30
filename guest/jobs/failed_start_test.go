package main

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

type waitResponse struct {
	*httptest.ResponseRecorder
	onFlush func()
}

func (w waitResponse) Flush() {
	w.ResponseRecorder.Flush()
	if w.onFlush != nil {
		w.onFlush()
	}
}

func waitDuring(t *testing.T, j *job, condition string, code int, onFlush func()) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	w := waitResponse{httptest.NewRecorder(), onFlush}
	j.wait(w, httptest.NewRequestWithContext(ctx, "POST", "/wait?condition="+condition, nil))
	var result struct {
		StatusCode int
		Error      struct{ Message string }
	}
	if ctx.Err() != nil || w.Code != 200 || !w.Flushed || json.Unmarshal(w.Body.Bytes(), &result) != nil || result.StatusCode != code {
		t.Fatalf("%s wait: context %v, HTTP %d, body %s", condition, ctx.Err(), w.Code, w.Body)
	}
	return result.Error.Message
}

func newWaitJob(t *testing.T, autoRemove bool) (*job, int) {
	t.Helper()
	guest(t, jobsRoot, groups)
	before := allocated()
	var cfg config
	cfg.HostConfig.AutoRemove = autoRemove
	cfg.HostConfig.NetworkMode = "container:missing-wait-test-target"
	j, err := create(t.Context(), "", cfg, named(t.Name()), []string{"true"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := j.remove(true); err != nil {
			t.Error(err)
		}
	})
	return j, before
}

func TestFailedStartSurvivesRemovalRetry(t *testing.T) {
	j, before := newWaitJob(t, true)
	blocker := groups + j.id + "/child"
	if err := os.Mkdir(blocker, 0700); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if lookup(j.id) == j {
			os.Remove(blocker)
		}
	})
	var startErr error
	var removal string
	exit := waitDuring(t, j, "next-exit", 125, func() {
		removal = waitDuring(t, j, "removed", -1, func() { startErr = j.start() })
	})
	if startErr == nil || exit != startErr.Error() || !strings.Contains(removal, groups+j.id) || lookup(j.id) != j {
		t.Fatalf("start %v, next-exit %q, removal %q", startErr, exit, removal)
	}
	if got := waitDuring(t, j, "next-exit", 125, nil); got != exit {
		t.Fatalf("lost failed start during removal: %q", got)
	}
	var retryErr error
	retry := waitDuring(t, j, "removed", -1, func() { retryErr = j.remove(false) })
	if retryErr == nil || retry != retryErr.Error() {
		t.Fatalf("retry %v, removal %q", retryErr, retry)
	}
	if err := os.Remove(blocker); err != nil {
		t.Fatal(err)
	}
	final := waitDuring(t, j, "removed", 125, func() { retryErr = j.remove(false) })
	if retryErr != nil || final != exit || lookup(j.id) != nil || allocated() != before {
		t.Fatalf("final cleanup %v, removal %q", retryErr, final)
	}
}

func TestRetainedFailedStartCanRetry(t *testing.T) {
	j := &job{state: "created", mode: "container:missing-wait-test-target", next: pending()}
	for range 2 {
		var startErr error
		exit := waitDuring(t, j, "next-exit", 125, func() { startErr = j.start() })
		if startErr == nil || exit != startErr.Error() {
			t.Fatalf("start %v, next-exit %q", startErr, exit)
		}
	}
}

func TestAutoRemovedFailedStartReleasesBothWaits(t *testing.T) {
	j, before := newWaitJob(t, true)
	var startErr error
	var removal string
	exit := waitDuring(t, j, "next-exit", 125, func() {
		removal = waitDuring(t, j, "removed", 125, func() { startErr = j.start() })
	})
	if startErr == nil || exit != startErr.Error() || removal != exit || lookup(j.id) != nil || allocated() != before {
		t.Fatalf("start %v, next-exit %q, removal %q", startErr, exit, removal)
	}
}

func TestRemovalReleasesUnusedNextWait(t *testing.T) {
	j, before := newWaitJob(t, false)
	var removeErr error
	message := waitDuring(t, j, "next-exit", -1, func() { removeErr = j.remove(false) })
	if removeErr != nil || message != "" || lookup(j.id) != nil || allocated() != before {
		t.Fatalf("remove %v, next-exit error %q", removeErr, message)
	}
}
