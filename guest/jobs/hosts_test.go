package main

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func TestJobExtraHosts(t *testing.T) {
	cfg, err := decode(strings.NewReader(`{"Image":"app","HostConfig":{"NetworkMode":"bridge","ExtraHosts":["npm.internal:127.0.0.1","db-1.test:::1"]}}`))
	if err != nil {
		t.Fatal(err)
	}
	j := job{mode: cfg.HostConfig.NetworkMode, extraHosts: cfg.HostConfig.ExtraHosts, args: []string{"app"}}
	fd, hosts, err := j.network()
	if err != nil || fd != nil {
		t.Fatalf("unexpected network result: %v %v", fd, err)
	}
	want := []string{"npm.internal:127.0.0.1", "db-1.test:::1"}
	if !slices.Equal(hosts, want) {
		t.Fatalf("launch got %q", hosts)
	}
	file := string(hostsFile(hosts))
	if !strings.Contains(file, "127.0.0.1\tlocalhost\n") || !strings.HasSuffix(file, "127.0.0.1\tnpm.internal\n::1\tdb-1.test\n") {
		t.Fatalf("unexpected hosts file %q", file)
	}
	for _, tc := range []struct {
		j       *job
		entries []string
	}{
		{&j, want},
		{&job{mode: "container:sidecar", runningHosts: hosts, args: []string{"app"}}, nil},
	} {
		data, err := json.Marshal(tc.j.inspect())
		if err != nil {
			t.Fatal(err)
		}
		var got struct{ HostConfig struct{ ExtraHosts []string } }
		if err := json.Unmarshal(data, &got); err != nil || !slices.Equal(got.HostConfig.ExtraHosts, tc.entries) {
			t.Errorf("unexpected inspect: %s", data)
		}
	}
}

func TestUnsupportedHosts(t *testing.T) {
	for _, entry := range []string{
		"", ":127.0.0.1", "a:host-gateway", "a:127.0.0.1:1", "a:[::1]", "a:fe80::1%eth0", "a:192.0.2.256",
		"a:\n127.0.0.1", "bad\nname:127.0.0.1", "bad\tname:127.0.0.1", "bad#name:127.0.0.1",
		"bad..name:127.0.0.1", ".bad:127.0.0.1", "-bad:127.0.0.1", "bad-:127.0.0.1",
		strings.Repeat("a", 64) + ":127.0.0.1", strings.Repeat("a.", 127) + "a:127.0.0.1",
	} {
		data, err := json.Marshal(object{"Image": "app", "HostConfig": object{"ExtraHosts": []string{entry}}})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := decode(strings.NewReader(string(data))); err == nil {
			t.Errorf("accepted %q", entry)
		}
	}
	entries := make([]string, 65)
	for i := range entries {
		entries[i] = "app:127.0.0.1"
	}
	if validateHosts(entries) == nil {
		t.Error("accepted more than 64 entries")
	}
	if _, err := decode(strings.NewReader(`{"Image":"app","HostConfig":{"NetworkMode":"container:peer","ExtraHosts":["a:127.0.0.1"]}}`)); err == nil {
		t.Error("accepted extra hosts from a job joining another network")
	}
}
