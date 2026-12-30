package main

import (
	"context"
	_ "crypto/sha256"
	"errors"
	"fmt"
	"time"

	blobsapi "github.com/containerd/containerd/api/services/content/v1"
	images "github.com/containerd/containerd/api/services/images/v1"
	leases "github.com/containerd/containerd/api/services/leases/v1"
	snapshots "github.com/containerd/containerd/api/services/snapshots/v1"
	"github.com/containerd/containerd/v2/core/content"
	"github.com/containerd/containerd/v2/core/content/proxy"
	"github.com/containerd/containerd/v2/core/mount"
	"github.com/containerd/errdefs"
	"github.com/distribution/reference"
	digest "github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

var store images.ImagesClient
var views snapshots.SnapshotsClient
var grants leases.LeasesClient
var contents content.Store

func connect() error {
	conn, err := grpc.NewClient("unix:///run/docker/containerd/containerd.sock", grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return err
	}
	store = images.NewImagesClient(conn)
	views = snapshots.NewSnapshotsClient(conn)
	grants = leases.NewLeasesClient(conn)
	contents = proxy.NewContentStore(blobsapi.NewContentClient(conn))
	return nil
}

type imageRows interface {
	target(name string) (string, error)
	rows(id string) ([]string, []ocispec.Descriptor, error)
}

type running struct{ ctx context.Context }

func (r running) target(name string) (string, error) {
	row, err := store.Get(r.ctx, &images.GetImageRequest{Name: name})
	return row.GetImage().GetTarget().GetDigest(), err
}

func (r running) rows(id string) ([]string, []ocispec.Descriptor, error) {
	rows, err := store.List(r.ctx, &images.ListImagesRequest{Filters: []string{"target.digest==" + id}})
	names, targets := make([]string, len(rows.GetImages())), make([]ocispec.Descriptor, len(rows.GetImages()))
	for i, row := range rows.GetImages() {
		names[i], targets[i] = row.Name, descriptor(row)
	}
	return names, targets, err
}

func descriptor(row *images.Image) ocispec.Descriptor {
	target := row.GetTarget()
	return ocispec.Descriptor{MediaType: target.GetMediaType(), Digest: digest.Digest(target.GetDigest()), Size: target.GetSize()}
}

func moby(ctx context.Context, limit time.Duration) (context.Context, context.CancelFunc) {
	ctx, cancel := context.WithTimeout(ctx, limit)
	return metadata.AppendToOutgoingContext(ctx, "containerd-namespace", "moby"), cancel
}

func current(ctx context.Context, id string, image *mountedImage) error {
	changed := errors.New("this image's ARM64 files changed or left Docker after its first task, restart Supalight to use it again")
	if image.Manifest != "" {
		ctx, cancel := moby(ctx, 3*time.Second)
		defer cancel()
		registered := true
		for _, blob := range []string{image.Manifest, image.Config} {
			if _, err := contents.Info(ctx, digest.Digest(blob)); errdefs.IsNotFound(err) {
				registered = false
			} else if err != nil {
				return err
			}
		}
		if registered {
			return nil
		}
	}
	if fresh, chain, err := inspect(id); err != nil || chain != image.Chain || !fresh.same(&image.imageConfig) {
		return changed
	}
	return nil
}

func bind(parsed reference.Reference, rows imageRows) (string, error) {
	named, hasName := parsed.(reference.Named)
	if digested, ok := parsed.(reference.Digested); ok {
		id := digested.Digest().String()
		names, _, err := rows.rows(id)
		if err != nil {
			return "", err
		}
		for _, name := range names {
			if !hasName {
				return id, nil
			}
			if n, err := reference.ParseNormalizedNamed(name); err == nil && n.Name() == named.Name() {
				return id, nil
			}
		}
		return "", errors.New("image digest not found locally")
	}
	if !hasName {
		return "", errors.New("expected an image name or full digest")
	}
	name := reference.TagNameOnly(named).String()
	id, err := rows.target(name)
	if err != nil {
		return "", fmt.Errorf("cannot resolve local image %s, pull it on the Docker socket first: %w", name, err)
	}
	return id, nil
}

func imageDigest(ctx context.Context, ref string) (string, error) {
	parsed, err := reference.ParseAnyReference(ref)
	if err != nil {
		return "", err
	}
	if err := ensureEngine(ctx); err != nil {
		return "", err
	}
	ctx, cancel := moby(ctx, 3*time.Second)
	defer cancel()
	return bind(parsed, running{ctx})
}

func retained(ctx context.Context, root, parent string) (bool, error) {
	view, err := views.Stat(ctx, &snapshots.StatSnapshotRequest{Snapshotter: "overlayfs", Key: root})
	if err != nil {
		return false, missing(err)
	}
	return view.Info.Kind == snapshots.Kind_VIEW && view.Info.Parent == parent && view.Info.Labels[gcRoot] != "", nil
}

func mountView(id, parent string) error {
	if !imageID.MatchString(id) || !imageID.MatchString(parent) {
		return errors.New("invalid image or layer chain")
	}
	root := "/run/tasks/" + id + "/root"
	ctx, cancel := moby(context.Background(), 10*time.Second)
	defer cancel()
	request := &snapshots.ViewSnapshotRequest{
		Snapshotter: "overlayfs", Key: root, Parent: parent,
		Labels: map[string]string{gcRoot: time.Now().UTC().Format(time.RFC3339)},
	}
	view, err := views.View(ctx, request)
	if status.Code(err) == codes.AlreadyExists {
		var kept bool
		if kept, err = retained(ctx, root, parent); err == nil && kept {
			var found *snapshots.MountsResponse
			if found, err = views.Mounts(ctx, &snapshots.MountsRequest{Snapshotter: "overlayfs", Key: root}); err == nil {
				view = &snapshots.ViewSnapshotResponse{Mounts: found.Mounts}
			}
		} else if err == nil {
			if _, err = views.Remove(ctx, &snapshots.RemoveSnapshotRequest{Snapshotter: "overlayfs", Key: root}); err == nil {
				view, err = views.View(ctx, request)
			}
		}
	}
	if err != nil {
		return err
	}
	mounts := mount.FromProto(view.Mounts)
	if len(mounts) != 1 || !mounts[0].ReadOnly() {
		return errors.New("expected one read-only image mount")
	}
	return mount.All(mounts, root)
}
