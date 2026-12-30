package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http/httptest"
	"os"
	"strings"
	"testing"

	images "github.com/containerd/containerd/api/services/images/v1"
	"github.com/containerd/containerd/api/types"
	"github.com/containerd/containerd/v2/core/content"
	digest "github.com/opencontainers/go-digest"
	"google.golang.org/grpc"
)

type tagged struct {
	images.ImagesClient
	id string
}

func (t tagged) Get(context.Context, *images.GetImageRequest, ...grpc.CallOption) (*images.GetImageResponse, error) {
	return &images.GetImageResponse{Image: &images.Image{Target: &types.Descriptor{Digest: t.id}}}, nil
}

type registered struct {
	content.Store
	last     digest.Digest
	resolved chan struct{}
}

func (r registered) Info(_ context.Context, blob digest.Digest) (content.Info, error) {
	if blob == r.last {
		close(r.resolved)
	}
	return content.Info{}, nil
}

func named(name string) string {
	sum := sha256.Sum256([]byte(name))
	return "sha256:" + hex.EncodeToString(sum[:])
}

func allocated() int {
	registry.Lock()
	defer registry.Unlock()
	jobs, _ := os.ReadDir(jobsRoot)
	cgroups, _ := os.ReadDir(groups)
	return len(registry.jobs) + len(jobs) + len(cgroups)
}

func guest(t *testing.T, paths ...string) {
	for _, path := range paths {
		if _, err := os.Stat(path); err != nil {
			t.Skip("needs a Supalight guest: ", err)
		}
	}
}

func cached(t *testing.T) chan struct{} {
	guest(t, jobsRoot, groups, "/run/tasks")
	id := named(t.Name())
	image := mountedImage{imageConfig: imageConfig{Cmd: []string{"true"}}, Chain: id, Manifest: named("manifest"), Config: named("config")}
	data, err := json.Marshal(image)
	if err == nil {
		err = os.Mkdir("/run/tasks/"+id, 0700)
	}
	if err == nil {
		err = os.WriteFile("/run/tasks/"+id+"/config", data, 0600)
	}
	if err != nil {
		t.Fatal(err)
	}
	resolved := make(chan struct{})
	oldStore, oldContents, oldReady := store, contents, engineReady.Swap(true)
	store, contents = tagged{id: id}, registered{last: digest.Digest(image.Config), resolved: resolved}
	t.Cleanup(func() {
		store, contents = oldStore, oldContents
		engineReady.Store(oldReady)
		os.RemoveAll("/run/tasks/" + id)
	})
	return resolved
}

func TestAbandonedCreateAllocatesNothing(t *testing.T) {
	resolved := cached(t)
	before := allocated()
	ctx, cancel := context.WithCancel(context.Background())
	request := httptest.NewRequestWithContext(ctx, "POST", "/containers/create?name=abandoned", strings.NewReader(`{"Image":"local/cached:1"}`))
	response := httptest.NewRecorder()
	done := make(chan struct{})
	registry.Lock()
	go func() {
		createJob(response, request)
		close(done)
	}()
	select {
	case <-resolved:
	case <-done:
	}
	cancel()
	registry.Unlock()
	<-done
	if response.Code != 409 || lookup("abandoned") != nil || allocated() != before {
		t.Fatalf("abandoned create answered %d %s and left %d allocations", response.Code, response.Body, allocated()-before)
	}
}

type leaving struct {
	context.Context
	checks int
}

func (l *leaving) Err() error {
	if l.checks++; l.checks > 1 {
		return context.Canceled
	}
	return nil
}

func TestCreateRollsBackWhenItsCallerLeaves(t *testing.T) {
	guest(t, jobsRoot, groups)
	before := allocated()
	_, err := create(&leaving{Context: context.Background()}, "leaving", config{}, named(t.Name()), []string{"true"})
	if !errors.Is(err, context.Canceled) || lookup("leaving") != nil || allocated() != before {
		t.Fatalf("create returned %v and left %d allocations", err, allocated()-before)
	}
}

type hangup struct {
	*httptest.ResponseRecorder
	leave context.CancelFunc
}

func (h hangup) WriteHeader(code int) {
	if code == 201 {
		h.leave()
	}
	h.ResponseRecorder.WriteHeader(code)
}

func TestCommittedJobSurvivesALostReply(t *testing.T) {
	cached(t)
	before := allocated()
	ctx, cancel := context.WithCancel(context.Background())
	request := httptest.NewRequestWithContext(ctx, "POST", "/containers/create?name=committed", strings.NewReader(`{"Image":"local/cached:1"}`))
	response := hangup{httptest.NewRecorder(), cancel}
	createJob(response, request)
	var created struct{ Id string }
	if err := json.Unmarshal(response.Body.Bytes(), &created); err != nil || response.Code != 201 || ctx.Err() == nil {
		t.Fatalf("create answered %d %s", response.Code, response.Body)
	}
	committed := lookup(created.Id)
	if committed == nil || committed != lookup("committed") {
		t.Fatalf("job %s is gone after its reply was lost", created.Id)
	}
	if err := committed.remove(false); err != nil || allocated() != before {
		t.Fatalf("committed job could not be removed: %v", err)
	}
}
