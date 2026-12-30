package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path"
	"regexp"
	"slices"
	"strings"

	"github.com/distribution/reference"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const maxEnv = 512

type processOptions struct {
	Env        []string
	WorkingDir string
	custom     bool
}

type attachOptions struct {
	AttachStdin  bool
	AttachStdout bool
	AttachStderr bool
}

type config struct {
	processOptions
	attachOptions
	OpenStdin  bool
	StdinOnce  bool
	user       *userLaunch
	User       string
	Image      string
	Cmd        []string
	Entrypoint []string
	HostConfig struct {
		NetworkMode string
		ExtraHosts  []string
		AutoRemove  bool
	}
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
	case "NetworkMode", "AutoRemove", "ExtraHosts":
		return true
	case "RestartPolicy":
		if policy, ok := val.(map[string]any); ok && policy["Name"] == "no" {
			delete(policy, "Name")
		}
		return defaults(val)
	case "LogConfig":
		return defaults(val)
	case "ConsoleSize":
		size, ok := val.([]any)
		if !ok || len(size) != 2 {
			return false
		}
		for _, value := range size {
			n, ok := value.(float64)
			if !ok || n != float64(uint16(n)) {
				return false
			}
		}
		return true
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
		case "Image", "Cmd", "Entrypoint", "Env", "WorkingDir", "User",
			"AttachStdout", "AttachStderr", "AttachStdin", "OpenStdin", "StdinOnce":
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
	if cfg.OpenStdin || cfg.AttachStdin || cfg.StdinOnce {
		if !cfg.OpenStdin || !cfg.AttachStdin || !cfg.StdinOnce || !cfg.HostConfig.AutoRemove ||
			(!cfg.AttachStdout && !cfg.AttachStderr) || !defaultUser(cfg.User) {
			return cfg, errors.New("job stdin requires --rm -i, the default root user and attached stdout or stderr")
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
	if len(cfg.HostConfig.ExtraHosts) > 0 {
		if strings.HasPrefix(mode, "container:") {
			return cfg, errors.New("shared networks inherit host entries from their target")
		}
		if err := validateHosts(cfg.HostConfig.ExtraHosts); err != nil {
			return cfg, err
		}
	}
	if !defaultUser(cfg.User) {
		if _, _, err := splitUser(cfg.User); err != nil {
			return cfg, err
		}
	}
	if err := cfg.processOptions.validate(true); err != nil {
		return cfg, err
	}
	if cfg.WorkingDir != "" {
		cfg.WorkingDir = path.Clean(cfg.WorkingDir)
	}
	return cfg, nil
}

func (opts processOptions) validate(allowUnset bool) error {
	dir := opts.WorkingDir
	if dir != "" && (!path.IsAbs(dir) || len(dir) >= 4096 || strings.IndexByte(dir, 0) >= 0 ||
		strings.HasSuffix(dir, "/..") || strings.Contains(dir, "/../")) {
		return errors.New("expected an absolute working directory without parent traversal")
	}
	if len(opts.Env) > maxEnv {
		return errors.New("too many environment variables")
	}
	size := 0
	for _, pair := range opts.Env {
		size += len(pair) + 1
		if size > 65536 || pair == "" || pair[0] == '=' || strings.IndexByte(pair, 0) >= 0 {
			return errors.New("invalid or oversized environment")
		}
		if !allowUnset && !strings.Contains(pair, "=") {
			return errors.New("invalid image environment")
		}
	}
	return nil
}

func (opts *processOptions) inherit(image *imageConfig) error {
	defaults := processOptions{Env: image.Env, WorkingDir: image.WorkingDir}
	if err := defaults.validate(false); err != nil {
		return err
	}
	if len(opts.Env) == 0 && opts.WorkingDir == "" {
		*opts = defaults
		return nil
	}
	opts.custom = true
	if opts.WorkingDir == "" {
		opts.WorkingDir = image.WorkingDir
	}
	supplied := make(map[string]bool, len(opts.Env))
	for _, pair := range opts.Env {
		key, _, _ := strings.Cut(pair, "=")
		supplied[key] = true
	}
	for _, pair := range image.Env {
		key, _, _ := strings.Cut(pair, "=")
		if !supplied[key] {
			opts.Env = append(opts.Env, pair)
		}
	}
	return opts.validate(true)
}

func (opts processOptions) sandbox() processOptions {
	env := make([]string, 0, len(opts.Env))
	seen := make(map[string]bool, len(opts.Env))
	for _, pair := range slices.Backward(opts.Env) {
		key, _, set := strings.Cut(pair, "=")
		if set && !seen[key] {
			env = append(env, pair)
		}
		if set || key == "PATH" || key == "HOSTNAME" {
			seen[key] = true
		}
	}
	slices.Reverse(env)
	opts.Env = env
	if opts.WorkingDir == "" {
		opts.WorkingDir = "/"
	}
	return opts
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

func resolve(ctx context.Context, cfg *config) (string, []string, error) {
	id, image, err := prepareImage(ctx, cfg.Image)
	if err != nil {
		return "", nil, err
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
	args := slices.Concat(prefix, cmd)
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
	who, err := resolveUser(cfg.User, "/run/tasks/"+id+"/root")
	if err == nil {
		err = cfg.inherit(&image.imageConfig)
	}
	if err == nil && who != nil {
		cfg.custom = true
		cfg.user, err = who.launch(cfg.sandbox())
	}
	return id, args, err
}
