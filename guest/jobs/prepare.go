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
	"time"

	digest "github.com/opencontainers/go-digest"
	"github.com/opencontainers/image-spec/identity"
	"golang.org/x/sys/unix"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type imageConfig struct {
	Env, Entrypoint, Cmd         []string
	WorkingDir, StopSignal, User string
	Healthcheck                  json.RawMessage
	Volumes                      map[string]struct{}
}

var engine = http.Client{
	Timeout: 10 * time.Second,
	Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", "/run/docker.sock")
	}},
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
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
	if info.ID != id || info.Os != "linux" || info.Architecture != "arm64" || len(info.Config.Volumes) > 0 {
		return nil, "", errors.New("need a local Linux ARM64 image without declared volumes")
	}
	switch info.Config.User {
	case "", "0", "root", "0:0", "root:root":
	default:
		return nil, "", errors.New("need an image with the default root user")
	}
	if info.Config.Env == nil {
		info.Config.Env = []string{}
	}
	return &info.Config, identity.ChainID(info.RootFS.Layers).String(), nil
}

func readImage(path string) (*imageConfig, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var image imageConfig
	if err := json.Unmarshal(data, &image); err != nil {
		return nil, err
	}
	return &image, nil
}

func loadImage(id string) (*imageConfig, error) {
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
	image, parent, err := inspect(id)
	if err != nil {
		return nil, err
	}
	data, err := json.Marshal(image)
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(dir+"/new", data, 0600); err != nil {
		return nil, err
	}
	const state = "/var/lib/supalight/task-images/"
	if err := os.MkdirAll(state, 0700); err != nil {
		return nil, err
	}
	if err := os.WriteFile(state+id, nil, 0600); err != nil {
		return nil, err
	}
	err = mountView(id, parent)
	if status.Code(err) == codes.NotFound {
		helper := exec.Command("/sbin/task-image", id, parent)
		helper.Stderr = os.Stderr
		err = helper.Run()
	}
	if err == nil {
		err = os.Rename(dir+"/new", path)
	}
	if err != nil {
		cleanup := exec.Command("ctr", "--address", "/run/docker/containerd/containerd.sock", "--namespace", "moby", "images", "unmount", "--rm", dir+"/root")
		cleanup.Stderr = os.Stderr
		if cleanup.Run() == nil {
			os.Remove(state + id)
		}
		return nil, err
	}
	return image, nil
}
