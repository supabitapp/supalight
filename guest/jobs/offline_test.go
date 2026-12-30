package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/containerd/containerd/v2/core/mount"
	"github.com/distribution/reference"
	digest "github.com/opencontainers/go-digest"
	ocispec "github.com/opencontainers/image-spec/specs-go/v1"
)

func entry(name, os, arch, variant string) ocispec.Descriptor {
	desc := ocispec.Descriptor{MediaType: ocispec.MediaTypeImageManifest, Digest: digest.FromString(name)}
	if os != "" {
		desc.Platform = &ocispec.Platform{OS: os, Architecture: arch, Variant: variant}
	}
	return desc
}

func TestOnlyOneBaselineARM64ImageIsServedOffline(t *testing.T) {
	arm := entry("arm", "linux", "arm64", "v8")
	amd := entry("amd", "linux", "amd64", "")
	old := entry("armv7", "linux", "arm", "v7")
	proof := entry("proof", "unknown", "unknown", "")
	proof.Annotations = map[string]string{"vnd.docker.reference.type": "attestation-manifest"}
	spelled := entry("spelled", "linux", "aarch64", "")
	nested := entry("nested", "linux", "arm64", "")
	nested.MediaType = ocispec.MediaTypeImageIndex
	versioned := entry("versioned", "linux", "arm64", "")
	versioned.Platform.OSVersion = "6.1"
	cases := []struct {
		name      string
		manifests []ocispec.Descriptor
		want      digest.Digest
	}{
		{"flat index with attestations", []ocispec.Descriptor{amd, old, arm, proof}, arm.Digest},
		{"alternate architecture spelling", []ocispec.Descriptor{spelled, amd}, spelled.Digest},
		{"no ARM64 image", []ocispec.Descriptor{amd, proof}, ""},
		{"two ARM64 images", []ocispec.Descriptor{arm, spelled}, ""},
		{"newer ARM64 variant", []ocispec.Descriptor{entry("v9", "linux", "arm64", "v9")}, ""},
		{"ARM64 image with an OS version", []ocispec.Descriptor{versioned}, ""},
		{"entry without a platform", []ocispec.Descriptor{arm, entry("bare", "", "", "")}, ""},
		{"nested index", []ocispec.Descriptor{arm, nested}, ""},
	}
	for _, c := range cases {
		got, err := arm64Child(ocispec.Index{Manifests: c.manifests})
		if got != c.want || (err == nil) != (c.want != "") {
			t.Errorf("%s: selected %q with error %v, want %q", c.name, got, err, c.want)
		}
	}
}

func TestOnlyShippedReadOnlyLayerMountsAreReplayed(t *testing.T) {
	layer := layerRoot + "/snapshots/1/fs"
	lower := "lowerdir=" + layer + ":" + layerRoot + "/snapshots/2/fs"
	cases := map[string][]mount.Mount{
		"no mount":            nil,
		"two mounts":          {{Type: "bind", Source: layer, Options: []string{"ro", "rbind"}}, {Type: "bind", Source: layer, Options: []string{"ro", "rbind"}}},
		"mount with a target": {{Type: "bind", Source: layer, Target: "/etc", Options: []string{"ro", "rbind"}}},
		"writable bind":       {{Type: "bind", Source: layer, Options: []string{"rbind"}}},
		"bind outside store":  {{Type: "bind", Source: "/etc", Options: []string{"ro", "rbind"}}},
		"traversal":           {{Type: "bind", Source: layerRoot + "/snapshots/1/../../../fs", Options: []string{"ro", "rbind"}}},
		"writable overlay":    {{Type: "overlay", Source: "overlay", Options: []string{lower, "upperdir=" + layer, "workdir=" + layer}}},
		"unknown option":      {{Type: "overlay", Source: "overlay", Options: []string{lower, "userxattr"}}},
		"second lowerdir":     {{Type: "overlay", Source: "overlay", Options: []string{lower, lower}}},
		"overlay elsewhere":   {{Type: "overlay", Source: "overlay", Options: []string{"lowerdir=/etc:/usr", "index=off"}}},
		"other filesystem":    {{Type: "tmpfs", Source: "tmpfs", Options: []string{"ro"}}},
		"absent layer":        {{Type: "overlay", Source: "overlay", Options: []string{"lowerdir=" + layerRoot + "/snapshots/18446744073709551615/fs", "index=off"}}},
	}
	for name, mounts := range cases {
		if imageMount(mounts) == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestOnlyTheNewestPinsSurviveTheLimit(t *testing.T) {
	dir := t.TempDir()
	start := time.Unix(1_800_000_000, 0)
	for i, name := range []string{"newest", "oldest", "middle"} {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("view-v1"), 0600); err != nil {
			t.Fatal(err)
		}
		age := []time.Duration{3, 1, 2}[i] * time.Hour
		if err := os.Chtimes(path, start.Add(age), start.Add(age)); err != nil {
			t.Fatal(err)
		}
	}
	markers, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	if excess := oldestBeyond(markers, 3); len(excess) != 0 {
		t.Errorf("dropped %v within the limit", excess)
	}
	if excess := oldestBeyond(markers, 1); len(excess) != 2 || !excess["oldest"] || !excess["middle"] {
		t.Errorf("dropped %v, want the two oldest", excess)
	}
}

type table map[string]string

func (r table) target(name string) (string, error) {
	if id, ok := r[name]; ok {
		return id, nil
	}
	return "", errors.New("not found")
}

func (r table) rows(id string) ([]string, []ocispec.Descriptor, error) {
	var names []string
	for name, target := range r {
		if target == id {
			names = append(names, name)
		}
	}
	return names, nil, nil
}

func TestReferencesResolveOnlyThroughSurvivingRows(t *testing.T) {
	first, second := digest.FromString("first").String(), digest.FromString("second").String()
	store := table{
		"docker.io/library/alpine:latest": first,
		"docker.io/local/app:1":           second,
		"moby-dangling@" + second:         second,
	}
	cases := map[string]string{
		"alpine":                           first,
		"alpine:latest":                    first,
		"alpine@" + first:                  first,
		first:                              first,
		second:                             second,
		"local/app:1":                      second,
		"local/app@" + second:              second,
		"alpine:3":                         "",
		"alpine@" + second:                 "",
		"local/app@" + first:               "",
		"other/app@" + second:              "",
		digest.FromString("gone").String(): "",
	}
	for ref, want := range cases {
		parsed, err := reference.ParseAnyReference(ref)
		if err != nil {
			t.Fatalf("%s: %v", ref, err)
		}
		if got, _ := bind(parsed, store); got != want {
			t.Errorf("%s resolved to %q, want %q", ref, got, want)
		}
	}
}
