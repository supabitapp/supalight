package main

import (
	"context"
	_ "crypto/sha256"
	"errors"
	"fmt"
	"time"

	images "github.com/containerd/containerd/api/services/images/v1"
	snapshots "github.com/containerd/containerd/api/services/snapshots/v1"
	"github.com/containerd/containerd/v2/core/mount"
	"github.com/distribution/reference"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"
)

var store images.ImagesClient
var views snapshots.SnapshotsClient

func connect() error {
	conn, err := grpc.NewClient("unix:///run/docker/containerd/containerd.sock", grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		return err
	}
	store = images.NewImagesClient(conn)
	views = snapshots.NewSnapshotsClient(conn)
	return nil
}

func imageDigest(ctx context.Context, ref string) (string, error) {
	parsed, err := reference.ParseAnyReference(ref)
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	ctx = metadata.AppendToOutgoingContext(ctx, "containerd-namespace", "moby")
	named, hasName := parsed.(reference.Named)
	if digest, ok := parsed.(reference.Digested); ok {
		id := digest.Digest().String()
		rows, err := store.List(ctx, &images.ListImagesRequest{Filters: []string{"target.digest==" + id}})
		if err != nil {
			return "", err
		}
		for _, row := range rows.Images {
			if !hasName {
				return id, nil
			}
			if n, err := reference.ParseNormalizedNamed(row.Name); err == nil && n.Name() == named.Name() {
				return id, nil
			}
		}
		return "", errors.New("image digest not found locally")
	}
	if !hasName {
		return "", errors.New("expected an image name or full digest")
	}
	name := reference.TagNameOnly(named).String()
	img, err := store.Get(ctx, &images.GetImageRequest{Name: name})
	if err != nil {
		return "", fmt.Errorf("cannot resolve local image %s, pull it on the Docker socket first: %w", name, err)
	}
	return img.GetImage().GetTarget().GetDigest(), nil
}

func mountView(id, parent string) error {
	if !imageID.MatchString(id) || !imageID.MatchString(parent) {
		return errors.New("invalid image or layer chain")
	}
	root := "/run/tasks/" + id + "/root"
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ctx = metadata.AppendToOutgoingContext(ctx, "containerd-namespace", "moby")
	view, err := views.View(ctx, &snapshots.ViewSnapshotRequest{
		Snapshotter: "overlayfs", Key: root, Parent: parent,
		Labels: map[string]string{"containerd.io/gc.root": time.Now().UTC().Format(time.RFC3339)},
	})
	if err != nil {
		return err
	}
	mounts := mount.FromProto(view.Mounts)
	if len(mounts) != 1 || !mounts[0].ReadOnly() {
		return errors.New("expected one read-only image mount")
	}
	return mount.All(mounts, root)
}
