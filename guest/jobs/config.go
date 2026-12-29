package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"strings"
)

type config struct {
	Image      string
	Cmd        []string
	Entrypoint []string
	HostConfig struct{ NetworkMode string }
}

var namePattern = regexp.MustCompile("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$")
var imageID = regexp.MustCompile("^sha256:[0-9a-f]{64}$")

func empty(v any) bool {
	switch x := v.(type) {
	case nil:
		return true
	case bool:
		return !x
	case string:
		return x == ""
	case float64:
		return x == 0
	case []any:
		return len(x) == 0
	case map[string]any:
		return len(x) == 0
	}
	return false
}

func defaults(v any) bool {
	obj, ok := v.(map[string]any)
	if !ok {
		return empty(v)
	}
	for _, child := range obj {
		if !empty(child) {
			return false
		}
	}
	return true
}

func allowedHostOption(key string, val any) bool {
	switch key {
	case "NetworkMode":
		return true
	case "RestartPolicy":
		if policy, ok := val.(map[string]any); ok && policy["Name"] == "no" {
			delete(policy, "Name")
		}
		return defaults(val)
	case "LogConfig":
		return defaults(val)
	case "ConsoleSize":
		if a, ok := val.([]any); ok && len(a) == 2 {
			return empty(a[0]) && empty(a[1])
		}
	case "MemorySwappiness":
		return val == nil || val == float64(-1)
	case "MaskedPaths", "ReadonlyPaths":
		return val == nil
	}
	return empty(val)
}

func defaultEndpoints(mode string, val any) bool {
	if empty(val) {
		return true
	}
	network, ok := val.(map[string]any)
	if !ok || len(network) != 1 {
		return false
	}
	endpoints := network["EndpointsConfig"]
	if empty(endpoints) {
		return true
	}
	entries, ok := endpoints.(map[string]any)
	if !ok || len(entries) != 1 {
		return false
	}
	settings, exists := entries[mode]
	return exists && defaults(settings)
}

func decode(r io.Reader) (config, error) {
	var cfg config
	data, err := io.ReadAll(r)
	if err != nil {
		return cfg, err
	}
	var fields map[string]any
	if json.Unmarshal(data, &fields) != nil || json.Unmarshal(data, &cfg) != nil || cfg.Image == "" {
		return cfg, errors.New("expected a container config with an Image")
	}
	for key, v := range fields {
		switch key {
		case "Image", "Cmd", "Entrypoint", "AttachStdout", "AttachStderr":
			continue
		case "NetworkingConfig":
			if defaultEndpoints(cfg.HostConfig.NetworkMode, v) {
				continue
			}
		case "HostConfig":
			options, _ := v.(map[string]any)
			for k, val := range options {
				if !allowedHostOption(k, val) {
					return cfg, fmt.Errorf("unsupported HostConfig.%s", k)
				}
			}
			continue
		}
		if !empty(v) {
			return cfg, fmt.Errorf("unsupported option %s", key)
		}
	}
	mode := cfg.HostConfig.NetworkMode
	switch mode {
	case "", "default":
		cfg.HostConfig.NetworkMode = "bridge"
	case "bridge", "none":
	default:
		if !strings.HasPrefix(mode, "container:") || !namePattern.MatchString(mode[10:]) {
			return cfg, errors.New("expected bridge, none or container:<id> networking")
		}
	}
	return cfg, nil
}

func resolve(ctx context.Context, cfg config) (string, []string, error) {
	id, err := imageDigest(ctx, cfg.Image)
	if err != nil {
		return "", nil, err
	}
	if !imageID.MatchString(id) {
		return "", nil, errors.New("invalid image ID")
	}
	path := "/run/tasks/" + id + "/config"
	metadata, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		helper := exec.Command("/sbin/task-image", id)
		helper.Stderr = os.Stderr
		if err := helper.Run(); err != nil {
			return "", nil, errors.New("need a local Linux ARM64 image with the default root user and no volumes")
		}
		metadata, err = os.ReadFile(path)
	}
	var image struct {
		Entrypoint, Cmd []string
		StopSignal      string
		Healthcheck     json.RawMessage
	}
	if err != nil || json.Unmarshal(metadata, &image) != nil {
		return "", nil, errors.New("cannot load image config")
	}
	if image.StopSignal != "" && image.StopSignal != "SIGTERM" && image.StopSignal != "15" {
		return "", nil, errors.New("image stop signals require the Docker socket")
	}
	if h := string(image.Healthcheck); h != "" && h != "null" {
		return "", nil, errors.New("image health checks require the Docker socket")
	}
	prefix, cmd := cfg.Entrypoint, cfg.Cmd
	if len(prefix) == 0 {
		prefix = image.Entrypoint
		if len(cmd) == 0 {
			cmd = image.Cmd
		}
	} else if len(prefix) == 1 && prefix[0] == "" {
		prefix = nil
	}
	args := append(prefix, cmd...)
	if len(args) == 0 || args[0] == "" || len(args) > 1022 {
		return "", nil, errors.New("missing command or too many arguments")
	}
	size := 0
	for _, arg := range args {
		size += len(arg) + 1
		if size > 65536 || strings.IndexByte(arg, 0) >= 0 {
			return "", nil, errors.New("invalid or oversized command")
		}
	}
	return id, args, nil
}
