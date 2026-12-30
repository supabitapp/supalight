package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"regexp"
	"sync/atomic"
	"time"

	"github.com/containerd/containerd/v2/core/mount"
	"github.com/distribution/reference"
	digest "github.com/opencontainers/go-digest"
	"github.com/opencontainers/image-spec/identity"
	"golang.org/x/sys/unix"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type imageConfig struct {
	Env              []string
	WorkingDir, User string
	Volumes          map[string]struct{}
}

var engine = http.Client{
	Timeout: 10 * time.Second,
	Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", "/run/docker.sock")
	}},
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}

var engineReady atomic.Bool

func ensureEngine(ctx context.Context) error {
	if engineReady.Load() {
		return nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://localhost/_ping", nil)
	if err != nil {
		return err
	}
	res, err := engine.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	body, err := io.ReadAll(io.LimitReader(res.Body, 3))
	if err != nil || res.StatusCode != 200 || string(body) != "OK" {
		return errors.New("Docker engine unavailable")
	}
	engineReady.Store(true)
	return nil
}

func inspect(id string) (*imageConfig, string, error) {
	res, err := engine.Get("http://localhost/images/" + id + "/json")
	if err != nil {
		return nil, "", err
	}
	defer res.Body.Close()
	if res.StatusCode != 200 {
		return nil, "", fmt.Errorf("cannot inspect %s: %s", id, res.Status)
	}
	var info struct {
		ID, Architecture, Os string
		Config               imageConfig
		RootFS               struct{ Layers []digest.Digest }
	}
	if err := json.NewDecoder(io.LimitReader(res.Body, 4<<20)).Decode(&info); err != nil {
		return nil, "", err
	}
	if info.ID != id {
		return nil, "", errors.New("need a local Linux ARM64 image without declared volumes")
	}
	if err := info.Config.admit(info.Os, info.Architecture); err != nil {
		return nil, "", err
	}
	return &info.Config, identity.ChainID(info.RootFS.Layers).String(), nil
}

func (image *imageConfig) admit(system, architecture string) error {
	if system != "linux" || architecture != "arm64" || len(image.Volumes) > 0 {
		return errors.New("need a local Linux ARM64 image without declared volumes")
	}
	if !defaultUser(image.User) {
		return errors.New("need an image with the default root user")
	}
	if image.Env == nil {
		image.Env = []string{}
	}
	return nil
}

func readImage(path string) (*mountedImage, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var image mountedImage
	if err := json.Unmarshal(data, &image); err != nil {
		return nil, err
	}
	return &image, nil
}

const pins = "/var/lib/supalight/task-images/"

func mark(id string) error {
	if err := os.MkdirAll(pins, 0700); err != nil {
		return err
	}
	if !realPath("/var/lib/supalight", true) || !realPath("/var/lib/supalight/task-images", true) {
		return errors.New("image markers need a real directory")
	}
	marker, err := os.OpenFile(pins+id, os.O_WRONLY|os.O_CREATE|os.O_TRUNC|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	_, err = marker.WriteString("view-v1")
	return errors.Join(err, marker.Close())
}

var preparing *os.File

func hold() error {
	file, err := os.OpenFile("/run/tasks/preparing", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	preparing = file
	if err := unix.Flock(int(file.Fd()), unix.LOCK_SH); err != nil {
		return err
	}
	if closed, err := file.Stat(); err != nil || closed.Size() != 0 {
		return errors.New("Supalight is stopping")
	}
	return nil
}

func loadImage(id string, mountImage func(root string, lock *os.File) (*mountedImage, error)) (*mountedImage, error) {
	if !imageID.MatchString(id) {
		return nil, errors.New("invalid image ID")
	}
	dir := "/run/tasks/" + id
	path := dir + "/config"
	if image, err := readImage(path); !os.IsNotExist(err) {
		return image, err
	}
	if err := os.MkdirAll(dir+"/root", 0700); err != nil {
		return nil, err
	}
	lock, err := os.OpenFile(dir+"/lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	defer lock.Close()
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX); err != nil {
		return nil, err
	}
	if image, err := readImage(path); !os.IsNotExist(err) {
		return image, err
	}
	if err := mount.UnmountAll(dir+"/root", 0); err != nil {
		return nil, err
	}
	image, err := mountImage(dir+"/root", lock)
	if err != nil {
		return nil, errors.Join(err, mount.UnmountAll(dir+"/root", 0))
	}
	data, err := json.Marshal(image)
	if err == nil {
		err = os.WriteFile(dir+"/new", data, 0600)
	}
	if err == nil {
		err = os.Rename(dir+"/new", path)
	}
	if err != nil {
		return nil, errors.Join(err, mount.UnmountAll(dir+"/root", 0))
	}
	return image, nil
}

func pin(id string) func(root string, lock *os.File) (*mountedImage, error) {
	return func(root string, lock *os.File) (*mountedImage, error) {
		image, parent, err := inspect(id)
		if err != nil {
			return nil, err
		}
		if err := mark(id); err != nil {
			return nil, err
		}
		err = mountView(id, parent)
		if status.Code(err) == codes.NotFound {
			helper := exec.Command("/sbin/task-image", id, parent)
			helper.Stderr = os.Stderr
			helper.ExtraFiles = []*os.File{preparing, lock}
			err = helper.Run()
		}
		if err != nil {
			cleanup := exec.Command("ctr", "--address", "/run/docker/containerd/containerd.sock", "--namespace", "moby", "images", "unmount", "--rm", root)
			cleanup.Stderr = os.Stderr
			cleanup.ExtraFiles = []*os.File{preparing, lock}
			if cleanup.Run() == nil {
				os.Remove(pins + id)
			}
			return nil, err
		}
		if realPath(sameStore, false) {
			ctx, cancel := moby(context.Background(), 3*time.Second)
			defer cancel()
			if target, err := imageTarget(running{ctx}, id); err == nil {
				chosen, err := selectARM64(target, blobs{ctx, contents})
				if err == nil && chosen.chain == parent && chosen.image.same(image) {
					return chosen.mounted(), nil
				}
			}
		}
		return &mountedImage{imageConfig: *image, Chain: parent}, nil
	}
}

var imageID = regexp.MustCompile("^sha256:[0-9a-f]{64}$")

func defaultUser(spec string) bool {
	switch spec {
	case "", "0", "root", "0:0", "root:root":
		return true
	}
	return false
}

type unknownImage struct{ error }

func prepareImage(ctx context.Context, ref string) (string, *mountedImage, error) {
	if err := ctx.Err(); err != nil {
		return "", nil, err
	}
	if id, image, cached := offline(ref); cached {
		return id, image, nil
	}
	if _, err := reference.ParseAnyReference(ref); err != nil {
		return "", nil, unknownImage{err}
	}
	if err := ensureEngine(ctx); err != nil {
		return "", nil, err
	}
	id, err := imageDigest(ctx, ref)
	if err != nil {
		if _, lookup := status.FromError(err); !lookup || status.Code(err) == codes.NotFound {
			err = unknownImage{err}
		}
		return "", nil, err
	}
	image, err := loadImage(id, pin(id))
	if err != nil {
		return "", nil, err
	}
	return id, image, current(ctx, id, image)
}
