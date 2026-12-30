package main

import (
	"encoding/json"
	"fmt"
	"net/http/httptest"
	"os"
	"slices"
	"strings"
	"testing"
)

func TestJobProcessOptions(t *testing.T) {
	image := imageConfig{Env: []string{"PATH=/bin", "A=old", "B=old"}, WorkingDir: "/app"}
	for _, tc := range []struct {
		name, request, dir string
		inspect, launch    []string
	}{
		{"defaults", `{"Image":"app"}`, "/app", image.Env, image.Env},
		{"empty overrides", `{"Image":"app","Env":[],"WorkingDir":""}`, "/app", image.Env, image.Env},
		{"directory only", `{"Image":"app","WorkingDir":"/tmp"}`, "/tmp", image.Env, image.Env},
		{"clean request", `{"Image":"app","WorkingDir":"//tmp///./sub/."}`, "/tmp/sub", image.Env, image.Env},
		{"clean root", `{"Image":"app","WorkingDir":"///./"}`, "/", image.Env, image.Env},
		{"override and unset", `{"Image":"app","WorkingDir":"/tmp","Env":["A=x=y","B","C="]}`, "/tmp",
			[]string{"A=x=y", "B", "C=", "PATH=/bin"}, []string{"A=x=y", "C=", "PATH=/bin"}},
		{"bare ordinary names", `{"Image":"app","Env":["A","A=1","B=2","B","PATH"]}`, "/app",
			[]string{"A", "A=1", "B=2", "B", "PATH"}, []string{"A=1", "B=2"}},
		{"last assignments", `{"Image":"app","Env":["A=1","A=2","A","B=","B"]}`, "/app",
			[]string{"A=1", "A=2", "A", "B=", "B", "PATH=/bin"}, []string{"A=2", "B=", "PATH=/bin"}},
		{"clear runtime defaults", `{"Image":"app","Env":["PATH=/new","PATH","HOSTNAME=job","HOSTNAME"]}`, "/app",
			[]string{"PATH=/new", "PATH", "HOSTNAME=job", "HOSTNAME", "A=old", "B=old"}, []string{"A=old", "B=old"}},
		{"restore runtime defaults", `{"Image":"app","Env":["PATH","PATH=/new","HOSTNAME","HOSTNAME=job"]}`, "/app",
			[]string{"PATH", "PATH=/new", "HOSTNAME", "HOSTNAME=job", "A=old", "B=old"},
			[]string{"PATH=/new", "HOSTNAME=job", "A=old", "B=old"}},
		{"clear all", `{"Image":"app","Env":["PATH","A","B"]}`, "/app",
			[]string{"PATH", "A", "B"}, []string{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := decode(strings.NewReader(tc.request))
			if err != nil {
				t.Fatal(err)
			}
			if err := cfg.inherit(&image); err != nil {
				t.Fatal(err)
			}
			j := job{args: []string{"app"}, options: cfg.processOptions}
			data, err := json.Marshal(j.inspect())
			if err != nil {
				t.Fatal(err)
			}
			var result struct{ Config processOptions }
			if err := json.Unmarshal(data, &result); err != nil {
				t.Fatal(err)
			}
			if got := result.Config; got.WorkingDir != tc.dir || !slices.Equal(got.Env, tc.inspect) {
				t.Errorf("inspect returned %+v", got)
			}
			if got := cfg.sandbox(); got.WorkingDir != tc.dir || got.Env == nil || !slices.Equal(got.Env, tc.launch) {
				t.Errorf("sandbox received %+v", got)
			}
		})
	}
	image.WorkingDir = "/app//."
	var opts processOptions
	if err := opts.inherit(&image); err != nil || opts.custom || opts.WorkingDir != "/app//." {
		t.Errorf("changed image working directory: %+v, %v", opts, err)
	}
	if got := (processOptions{}).sandbox(); got.WorkingDir != "/" || got.Env == nil {
		t.Errorf("missing defaults: %+v", got)
	}
}

func TestInvalidJobOptions(t *testing.T) {
	for _, field := range []string{
		`"WorkingDir":"relative"`, `"WorkingDir":"/tmp/./..//data"`, `"WorkingDir":"` + strings.Repeat("/", 4096) + `"`,
		`"WorkingDir":"/` + strings.Repeat("a", 4095) + `"`, `"WorkingDir":"/tmp/../etc"`, `"WorkingDir":"/tmp\u0000etc"`,
		`"Env":[""]`, `"Env":["=value"]`, `"Env":["KEY=bad\u0000value"]`, `"Env":[null]`, `"Env":{}`,
		`"User":"node:"`, `"User":7`, `"HostConfig":{"ExtraHosts":["example.test:host-gateway"]}`,
		`"HostConfig":{"Privileged":true}`, `"HostConfig":{"NetworkMode":"host"}`, `"Tty":true`,
	} {
		if _, err := decode(strings.NewReader(`{"Image":"app",` + field + `}`)); err == nil {
			t.Errorf("accepted %s", field)
		}
	}
	image := imageConfig{User: "node"}
	if image.admit("linux", "arm64") == nil {
		t.Error("admitted a non-root image")
	}
}

func TestInheritedJobOptions(t *testing.T) {
	entries := make([]string, 513)
	for i := range entries {
		entries[i] = fmt.Sprintf("K%d=1", i)
	}
	value := strings.Repeat("v", 32765)
	limit := []string{"A=" + value, "B=" + value}
	invalid := map[string]imageConfig{
		"bare key":         {Env: []string{"A"}},
		"empty key":        {Env: []string{"=value"}},
		"NUL in key":       {Env: []string{"A\x00B=value"}},
		"NUL in value":     {Env: []string{"A=1\x002"}},
		"513 entries":      {Env: entries},
		"65537 bytes":      {Env: []string{limit[0], limit[1] + "x"}},
		"relative path":    {WorkingDir: "relative"},
		"parent component": {WorkingDir: "/tmp/.."},
		"NUL in path":      {WorkingDir: "/tmp\x00suffix"},
		"long path":        {WorkingDir: "/" + strings.Repeat("a", 4095)},
	}
	for _, request := range []string{
		`{"Image":"app"}`,
		`{"Image":"app","Env":[],"WorkingDir":""}`,
		`{"Image":"app","HostConfig":{"ExtraHosts":["npm.internal:127.0.0.1"]}}`,
	} {
		cfg, err := decode(strings.NewReader(request))
		if err != nil {
			t.Fatal(err)
		}
		for name, image := range invalid {
			opts := cfg.processOptions
			if opts.inherit(&image) == nil {
				t.Errorf("%s accepted %s", request, name)
			}
		}
		for _, env := range [][]string{entries[:512], limit} {
			image := imageConfig{Env: env, WorkingDir: "/app"}
			opts := cfg.processOptions
			if err := opts.inherit(&image); err != nil || opts.custom || opts.WorkingDir != "/app" || !slices.Equal(opts.Env, env) {
				t.Errorf("%s rejected or changed valid image defaults: %v", request, err)
			}
			override := processOptions{Env: []string{"NEW=1"}}
			if override.inherit(&image) == nil {
				t.Error("accepted oversized merged environment")
			}
		}
	}
}

func TestConcurrentJobOptions(t *testing.T) {
	image := imageConfig{WorkingDir: "/app", Env: []string{"PATH=/bin", "NODE_ENV=default"}}
	for i := range 16 {
		t.Run(fmt.Sprint(i), func(t *testing.T) {
			t.Parallel()
			value := fmt.Sprintf("NODE_ENV=job%d", i)
			dir := fmt.Sprintf("/job%d", i)
			opts := processOptions{Env: []string{value}, WorkingDir: dir}
			if err := opts.inherit(&image); err != nil {
				t.Fatal(err)
			}
			got := opts.sandbox()
			if got.WorkingDir != dir || !slices.Equal(got.Env, []string{value, "PATH=/bin"}) {
				t.Errorf("wrong job options: %+v", got)
			}
			if image.WorkingDir != "/app" || !slices.Equal(image.Env, []string{"PATH=/bin", "NODE_ENV=default"}) {
				t.Error("changed image defaults")
			}
		})
	}
}

func TestPrivateConfigOnlyForOverrides(t *testing.T) {
	for i, tc := range []struct {
		body   string
		custom bool
	}{
		{`{"Image":"local/cached:1"}`, false},
		{`{"Image":"local/cached:1","Env":[],"WorkingDir":""}`, false},
		{`{"Image":"local/cached:1","HostConfig":{"ExtraHosts":["npm.internal:127.0.0.1"]}}`, false},
		{`{"Image":"local/cached:1","Env":["DELETE","EMPTY="]}`, true},
		{`{"Image":"local/cached:1","WorkingDir":"/tmp"}`, true},
	} {
		t.Run(fmt.Sprint(i), func(t *testing.T) {
			cached(t)
			request := httptest.NewRequest("POST", "/containers/create", strings.NewReader(tc.body))
			response := httptest.NewRecorder()
			createJob(response, request)
			var created struct{ Id string }
			if response.Code != 201 || json.Unmarshal(response.Body.Bytes(), &created) != nil {
				t.Fatalf("create answered %d %s", response.Code, response.Body)
			}
			j := lookup(created.Id)
			if j == nil {
				t.Fatal("missing job")
			}
			info, err := os.Stat(jobsRoot + created.Id + "/config")
			if tc.custom && (err != nil || info.Mode().Perm() != 0600) || !tc.custom && !os.IsNotExist(err) {
				t.Errorf("unexpected private config for %s: %v %v", tc.body, info, err)
			}
			if err := j.remove(false); err != nil {
				t.Fatal(err)
			}
		})
	}
}
