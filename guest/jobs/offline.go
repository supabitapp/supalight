package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"os"
	"regexp"
	"slices"
	"strings"
	"time"

	"github.com/containerd/containerd/v2/core/content"
	coreimages "github.com/containerd/containerd/v2/core/images"
	"github.com/containerd/containerd/v2/core/metadata"
	"github.com/containerd/containerd/v2/core/mount"
	coresnapshots "github.com/containerd/containerd/v2/core/snapshots"
	"github.com/containerd/containerd/v2/core/snapshots/storage"
	"github.com/containerd/containerd/v2/pkg/namespaces"
	"github.com/containerd/containerd/v2/plugins/snapshots/overlay"
	"github.com/containerd/errdefs"
	"github.com/containerd/platforms"
	"github.com/distribution/reference"
	digest "github.com/opencontainers/go-digest"
	"github.com/opencontainers/image-spec/identity"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
	bolt "go.etcd.io/bbolt"
	"golang.org/x/sys/unix"
)

const (
	daemonRoot = "/var/lib/docker/containerd/daemon/"
	catalog    = daemonRoot + "io.containerd.metadata.v1.bolt/meta.db"
	layerRoot  = daemonRoot + "io.containerd.snapshotter.v1.overlayfs"
	blobRoot   = daemonRoot + "io.containerd.content.v1.content/blobs/sha256/"
	gcRoot     = "containerd.io/gc.root"
	sameStore  = "/etc/offline-images"
)

var layerDir = regexp.MustCompile("^" + regexp.QuoteMeta(layerRoot) + "/snapshots/[0-9]+/fs$")

var errMiss = errors.New("image needs the Docker engine")

type quiescent struct {
	ctx   context.Context
	store coreimages.Store
}

func (q quiescent) target(name string) (string, error) {
	row, err := q.store.Get(q.ctx, name)
	return row.Target.Digest.String(), err
}

func (q quiescent) rows(id string) ([]string, []ocispec.Descriptor, error) {
	rows, err := q.store.List(q.ctx, "target.digest=="+id)
	names, targets := make([]string, len(rows)), make([]ocispec.Descriptor, len(rows))
	for i, row := range rows {
		names[i], targets[i] = row.Name, row.Target
	}
	return names, targets, err
}

type mountedImage struct {
	imageConfig
	Chain    string
	Manifest string
	Config   string
}

func (image *imageConfig) same(other *imageConfig) bool {
	mine, first := json.Marshal(image)
	theirs, second := json.Marshal(other)
	return first == nil && second == nil && bytes.Equal(mine, theirs)
}

type coldImage struct {
	id     string
	image  *mountedImage
	mounts []mount.Mount
}

func dormant() bool {
	waiting, err := os.Stat("/run/docker.waiting")
	return err == nil && waiting.IsDir()
}

func realPath(path string, directory bool) bool {
	info, err := os.Lstat(path)
	return err == nil && (info.IsDir() == directory) && (directory || info.Mode().IsRegular())
}

func imageMount(mounts []mount.Mount) error {
	if len(mounts) != 1 || mounts[0].Target != "" {
		return errMiss
	}
	var layers []string
	switch view := mounts[0]; {
	case view.Type == "bind" && slices.Equal(view.Options, []string{"ro", "rbind"}):
		layers = []string{view.Source}
	case view.Type == "overlay" && view.Source == "overlay":
		for _, option := range view.Options {
			if lower, found := strings.CutPrefix(option, "lowerdir="); found && layers == nil {
				layers = strings.Split(lower, ":")
			} else if option != "index=off" {
				return errMiss
			}
		}
	}
	if len(layers) == 0 {
		return errMiss
	}
	for _, layer := range layers {
		if !layerDir.MatchString(layer) || !realPath(strings.TrimSuffix(layer, "/fs"), true) || !realPath(layer, true) {
			return errMiss
		}
	}
	return nil
}

type blobs struct {
	ctx   context.Context
	store content.Store
}

func (b blobs) open(id digest.Digest) (*os.File, error) {
	if id.Validate() != nil || id.Algorithm() != digest.SHA256 {
		return nil, errMiss
	}
	row, err := b.store.Info(b.ctx, id)
	if err != nil {
		return nil, err
	}
	file, err := os.OpenFile(blobRoot+id.Encoded(), os.O_RDONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	stat, err := file.Stat()
	if err == nil && (!stat.Mode().IsRegular() || stat.Size() != row.Size) {
		err = errMiss
	}
	if err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

func (b blobs) read(id digest.Digest, into any) error {
	file, err := b.open(id)
	if err != nil {
		return err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, 4<<20+1))
	if err != nil {
		return err
	}
	if len(data) > 4<<20 || digest.FromBytes(data) != id || json.Unmarshal(data, into) != nil {
		return errMiss
	}
	return nil
}

func arm64Child(index ocispec.Index) (digest.Digest, error) {
	var selected digest.Digest
	for _, entry := range index.Manifests {
		if entry.Annotations["vnd.docker.reference.type"] == "attestation-manifest" {
			continue
		}
		if !coreimages.IsManifestType(entry.MediaType) || entry.Platform == nil {
			return "", errMiss
		}
		platform := platforms.Normalize(*entry.Platform)
		if platform.OS != "linux" || platform.Architecture != "arm64" {
			continue
		}
		if selected != "" || platform.Variant != "" || platform.OSVersion != "" || len(platform.OSFeatures) > 0 {
			return "", errMiss
		}
		selected = entry.Digest
	}
	if selected == "" {
		return "", errMiss
	}
	return selected, nil
}

func unusable(err error) bool {
	return errors.Is(err, errMiss) || errors.Is(err, os.ErrNotExist) || errdefs.IsNotFound(err)
}

func imageTarget(rows imageRows, id string) (ocispec.Descriptor, error) {
	_, targets, err := rows.rows(id)
	if err != nil {
		return ocispec.Descriptor{}, err
	}
	if len(targets) == 0 {
		return ocispec.Descriptor{}, errMiss
	}
	for _, target := range targets {
		if target.MediaType != targets[0].MediaType || target.Size != targets[0].Size {
			return ocispec.Descriptor{}, errMiss
		}
	}
	return targets[0], nil
}

type selection struct {
	manifest digest.Digest
	config   digest.Digest
	layers   []ocispec.Descriptor
	image    imageConfig
	chain    string
}

func (chosen *selection) mounted() *mountedImage {
	return &mountedImage{chosen.image, chosen.chain, chosen.manifest.String(), chosen.config.String()}
}

func selectARM64(target ocispec.Descriptor, store blobs) (*selection, error) {
	selected := target.Digest
	if coreimages.IsIndexType(target.MediaType) {
		var index ocispec.Index
		err := store.read(target.Digest, &index)
		if err == nil {
			selected, err = arm64Child(index)
		}
		if err != nil {
			return nil, err
		}
	} else if !coreimages.IsManifestType(target.MediaType) {
		return nil, errMiss
	}
	var manifest ocispec.Manifest
	if err := store.read(selected, &manifest); err != nil {
		return nil, err
	}
	if !coreimages.IsConfigType(manifest.Config.MediaType) {
		return nil, errMiss
	}
	var spec struct {
		ocispec.Platform
		Config imageConfig
		RootFS ocispec.RootFS
	}
	if err := store.read(manifest.Config.Digest, &spec); err != nil {
		return nil, err
	}
	if (spec.Variant != "" && spec.Variant != "v8") || spec.OSVersion != "" || len(spec.OSFeatures) > 0 ||
		spec.RootFS.Type != "layers" || len(spec.RootFS.DiffIDs) != len(manifest.Layers) {
		return nil, errMiss
	}
	for _, layer := range spec.RootFS.DiffIDs {
		if layer.Validate() != nil {
			return nil, errMiss
		}
	}
	if spec.Config.admit(spec.OS, spec.Architecture) != nil {
		return nil, errMiss
	}
	chain := identity.ChainID(spec.RootFS.DiffIDs).String()
	return &selection{selected, manifest.Config.Digest, manifest.Layers, spec.Config, chain}, nil
}

func (b blobs) complete(chosen *selection) error {
	for _, layer := range chosen.layers {
		file, err := b.open(layer.Digest)
		if err != nil {
			return err
		}
		file.Close()
	}
	return nil
}

func retainedView(ctx context.Context, db *bolt.DB, id, chain string) ([]mount.Mount, error) {
	if !realPath(layerRoot, true) || !realPath(layerRoot+"/snapshots", true) || !realPath(layerRoot+"/metadata.db", false) {
		return nil, errMiss
	}
	state, err := storage.NewMetaStore(layerRoot+"/metadata.db", func(options *bolt.Options) error {
		options.ReadOnly = true
		options.Timeout = time.Millisecond
		return nil
	})
	if err != nil {
		return nil, err
	}
	defer state.Close()
	layers, err := overlay.NewSnapshotter(layerRoot, overlay.WithMetaStore(state))
	if err != nil {
		return nil, err
	}
	views := metadata.NewDB(db, nil, map[string]coresnapshots.Snapshotter{"overlayfs": layers}).Snapshotter("overlayfs")
	key := "/run/tasks/" + id + "/root"
	view, err := views.Stat(ctx, key)
	if err != nil {
		return nil, err
	}
	if view.Kind != coresnapshots.KindView || view.Parent != chain || view.Labels[gcRoot] == "" {
		return nil, errMiss
	}
	mounts, err := views.Mounts(ctx, key)
	if err != nil {
		return nil, err
	}
	return mounts, imageMount(mounts)
}

func resolveCold(ref string) (*coldImage, error) {
	parsed, err := reference.ParseAnyReference(ref)
	if err != nil || !dormant() || !realPath(sameStore, false) || !realPath(catalog, false) {
		return nil, errMiss
	}
	db, err := bolt.Open(catalog, 0600, &bolt.Options{ReadOnly: true, Timeout: time.Millisecond})
	if err != nil {
		return nil, err
	}
	defer db.Close()
	if !dormant() {
		return nil, errMiss
	}
	err = db.View(func(tx *bolt.Tx) error {
		if schema := tx.Bucket([]byte("v1")); schema != nil {
			if version, size := binary.Varint(schema.Get([]byte("version"))); size > 0 && version == 4 {
				return nil
			}
		}
		return errMiss
	})
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(namespaces.WithNamespace(context.Background(), "moby"), 2*time.Second)
	defer cancel()
	store := metadata.NewDB(db, nil, nil)
	rows := quiescent{ctx, metadata.NewImageStore(store)}
	id, err := bind(parsed, rows)
	if err != nil {
		return nil, err
	}
	if image, err := readImage("/run/tasks/" + id + "/config"); err == nil {
		return &coldImage{id: id, image: image}, nil
	}
	target, err := imageTarget(rows, id)
	if err != nil {
		return nil, err
	}
	files := blobs{ctx, store.ContentStore()}
	chosen, err := selectARM64(target, files)
	if err == nil {
		err = files.complete(chosen)
	}
	if err != nil {
		return nil, err
	}
	mounts, err := retainedView(ctx, db, id, chosen.chain)
	if err != nil {
		return nil, err
	}
	return &coldImage{id, chosen.mounted(), mounts}, nil
}

func offline(ref string) (string, *mountedImage, bool) {
	cold, err := resolveCold(ref)
	if err != nil {
		return "", nil, false
	}
	image, err := loadImage(cold.id, func(root string, _ *os.File) (*mountedImage, error) {
		if cold.mounts == nil {
			return nil, errMiss
		}
		return cold.image, mount.All(cold.mounts, root)
	})
	return cold.id, image, err == nil
}
