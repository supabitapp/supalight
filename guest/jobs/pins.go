package main

import (
	"context"
	"errors"
	"io"
	"log"
	"os"
	"regexp"
	"slices"
	"time"

	leases "github.com/containerd/containerd/api/services/leases/v1"
	snapshots "github.com/containerd/containerd/api/services/snapshots/v1"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const pinLimit = 512

var pinnedRoot = regexp.MustCompile("^/run/tasks/(sha256:[0-9a-f]{64})/root$")

func missing(err error) error {
	if status.Code(err) == codes.NotFound {
		return nil
	}
	return err
}

func oldestBeyond(markers []os.DirEntry, limit int) map[string]bool {
	type aged struct {
		id string
		at time.Time
	}
	var pins []aged
	for _, marker := range markers {
		if info, err := marker.Info(); err == nil {
			pins = append(pins, aged{marker.Name(), info.ModTime()})
		}
	}
	slices.SortFunc(pins, func(a, b aged) int { return a.at.Compare(b.at) })
	excess := map[string]bool{}
	for i := 0; i < len(pins)-limit; i++ {
		excess[pins[i].id] = true
	}
	return excess
}

func pinnedViews(ctx context.Context) (map[string]*snapshots.Info, error) {
	list, err := views.List(ctx, &snapshots.ListSnapshotsRequest{Snapshotter: "overlayfs"})
	if err != nil {
		return nil, err
	}
	found := map[string]*snapshots.Info{}
	for {
		page, err := list.Recv()
		if errors.Is(err, io.EOF) {
			return found, nil
		}
		if err != nil {
			return nil, err
		}
		for _, view := range page.Info {
			if owned := pinnedRoot.FindStringSubmatch(view.Name); owned != nil {
				found[owned[1]] = view
			}
		}
	}
}

func ownedMarkers() ([]os.DirEntry, error) {
	if _, err := os.Lstat(pins); os.IsNotExist(err) {
		return nil, nil
	}
	if !realPath("/var/lib/supalight", true) || !realPath("/var/lib/supalight/task-images", true) {
		return nil, errors.New("image markers need a real directory")
	}
	entries, err := os.ReadDir(pins)
	return slices.DeleteFunc(entries, func(entry os.DirEntry) bool {
		return !imageID.MatchString(entry.Name()) || !entry.Type().IsRegular()
	}), err
}

func usable(ctx context.Context, id string, view *snapshots.Info) (bool, error) {
	target, err := imageTarget(running{ctx}, id)
	var chosen *selection
	if err == nil {
		chosen, err = selectARM64(target, blobs{ctx, contents})
	}
	if err == nil {
		err = blobs{ctx, contents}.complete(chosen)
	}
	if err != nil {
		if unusable(err) {
			err = nil
		}
		return false, err
	}
	return view.Kind == snapshots.Kind_VIEW && view.Parent == chosen.chain && view.Labels[gcRoot] != "", nil
}

func reconcile() error {
	time.AfterFunc(5*time.Second, func() { log.Fatal("image cleanup ran out of time") })
	ctx, cancel := moby(context.Background(), 5*time.Second)
	defer cancel()
	if err := ensureEngine(ctx); err != nil {
		return err
	}
	markers, err := ownedMarkers()
	if err != nil {
		return err
	}
	found, err := pinnedViews(ctx)
	if err != nil {
		return err
	}
	dropped := false
	drop := func(id string) error {
		root := "/run/tasks/" + id + "/root"
		if _, err := os.Stat("/run/tasks/" + id + "/config"); err == nil {
			return nil
		}
		if _, err := grants.Delete(ctx, &leases.DeleteRequest{ID: root}); missing(err) != nil {
			return err
		}
		if found[id] != nil {
			if _, err := views.Remove(ctx, &snapshots.RemoveSnapshotRequest{Snapshotter: "overlayfs", Key: root}); missing(err) != nil {
				return err
			}
			dropped = true
		}
		if err := os.Remove(pins + id); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	}
	marked := map[string]bool{}
	for _, marker := range markers {
		marked[marker.Name()] = true
	}
	paired := slices.DeleteFunc(markers, func(marker os.DirEntry) bool { return found[marker.Name()] == nil })
	excess := oldestBeyond(paired, pinLimit)
	verified := realPath(sameStore, false)
	for id := range marked {
		if found[id] == nil || excess[id] || !verified {
			if err := drop(id); err != nil {
				return err
			}
		}
	}
	for id := range found {
		if !marked[id] {
			if err := drop(id); err != nil {
				return err
			}
		}
	}
	for _, marker := range paired {
		id := marker.Name()
		if excess[id] || !verified {
			continue
		}
		keep, err := usable(ctx, id, found[id])
		if err != nil {
			return err
		}
		if !keep {
			if err := drop(id); err != nil {
				return err
			}
		} else if content, err := os.ReadFile(pins + id); err != nil || string(content) != "view-v1" {
			if err := mark(id); err != nil {
				return err
			}
		}
	}
	if !dropped {
		return nil
	}
	const sweep = "supalight-reconcile"
	if _, err := grants.Delete(ctx, &leases.DeleteRequest{ID: sweep}); missing(err) != nil {
		return err
	}
	expiry := map[string]string{"containerd.io/gc.expire": time.Now().Add(time.Minute).UTC().Format(time.RFC3339)}
	if _, err := grants.Create(ctx, &leases.CreateRequest{ID: sweep, Labels: expiry}); err != nil {
		return err
	}
	_, err = grants.Delete(ctx, &leases.DeleteRequest{ID: sweep, Sync: true})
	return err
}
