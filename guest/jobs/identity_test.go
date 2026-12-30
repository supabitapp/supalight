package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

const alpinePasswd = `root:x:0:0:root:/root:/bin/sh
bin:x:1:1:bin:/bin:/sbin/nologin
daemon:x:2:2:daemon:/sbin:/sbin/nologin
lp:x:4:7:lp:/var/spool/lpd:/sbin/nologin
sync:x:5:0:sync:/sbin:/bin/sync
shutdown:x:6:0:shutdown:/sbin:/sbin/shutdown
halt:x:7:0:halt:/sbin:/sbin/halt
mail:x:8:12:mail:/var/mail:/sbin/nologin
news:x:9:13:news:/usr/lib/news:/sbin/nologin
uucp:x:10:14:uucp:/var/spool/uucppublic:/sbin/nologin
cron:x:16:16:cron:/var/spool/cron:/sbin/nologin
ftp:x:21:21::/var/lib/ftp:/sbin/nologin
sshd:x:22:22:sshd:/dev/null:/sbin/nologin
games:x:35:35:games:/usr/games:/sbin/nologin
ntp:x:123:123:NTP:/var/empty:/sbin/nologin
guest:x:405:100:guest:/dev/null:/sbin/nologin
nobody:x:65534:65534:nobody:/:/sbin/nologin
`

const alpineGroup = `root:x:0:root
bin:x:1:root,bin,daemon
daemon:x:2:root,bin,daemon
sys:x:3:root,bin
adm:x:4:root,daemon
tty:x:5:
disk:x:6:root
lp:x:7:lp
kmem:x:9:
wheel:x:10:root
floppy:x:11:root
mail:x:12:mail
news:x:13:news
uucp:x:14:uucp
cron:x:16:cron
audio:x:18:
cdrom:x:19:
dialout:x:20:root
ftp:x:21:
sshd:x:22:
input:x:23:
tape:x:26:root
video:x:27:root
netdev:x:28:
kvm:x:34:kvm
games:x:35:
shadow:x:42:
www-data:x:82:
users:x:100:games
ntp:x:123:
abuild:x:300:
utmp:x:406:
ping:x:999:
nogroup:x:65533:
nobody:x:65534:
`

const nodePasswd = "# Debian layout with the Node image's account\r\n\n" +
	"root:x:0:0:root:/root:/bin/bash\n" +
	"toor:x:0:0::/root:/bin/sh\n" +
	"operator:x:0:37::/root:/bin/sh\n" +
	"evil:x:abc:0::/:/bin/sh\n" +
	"signed:x:+0:0::/:/bin/sh\n" +
	"short:x:1001\n" +
	"  node:x:1000:1000::/home/node:/bin/bash  \r\n" +
	"node:x:0:0::/root:/bin/sh\n" +
	"twin:x:1000:0::/twin:/bin/sh\n" +
	"postgres:x:999:999::/var/lib/postgresql:/bin/bash\n" +
	"nohome:x:1002:1002\n" +
	"spaced:x:1003:1003::/:/bin/sh\n" +
	"nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n"

const nodeGroup = "root:x:0:\nstaff:x:50:\nnode:x:1000:node\nssl-cert:x:101:postgres\npostgres:x:999:\nadm:x:4:root, spaced\n" +
	"broken:x:x:node\nnogroup:x:65534:\n"

func TestUserResolutionMirrorsMobySysUser051(t *testing.T) {
	for _, tc := range []struct {
		spec, passwd, group string
		uid, gid            uint32
		home                string
	}{
		{"node", nodePasswd, nodeGroup, 1000, 1000, "/home/node"},
		{"1000", nodePasswd, nodeGroup, 1000, 1000, "/home/node"},
		{"node:staff", nodePasswd, nodeGroup, 1000, 50, "/home/node"},
		{"node:1000", nodePasswd, nodeGroup, 1000, 1000, "/home/node"},
		{"1000:1000", "", "", 1000, 1000, "/"},
		{"1234", nodePasswd, nodeGroup, 1234, 0, "/"},
		{"1234:5678", nodePasswd, nodeGroup, 1234, 5678, "/"},
		{"postgres:postgres", nodePasswd, nodeGroup, 999, 999, "/var/lib/postgresql"},
		{"nohome", nodePasswd, nodeGroup, 1002, 1002, "/"},
		{"ftp", alpinePasswd, alpineGroup, 21, 21, "/var/lib/ftp"},
		{"lp", alpinePasswd, alpineGroup, 4, 7, "/var/spool/lpd"},
		{"mail", alpinePasswd, alpineGroup, 8, 12, "/var/mail"},
		{"guest", alpinePasswd, alpineGroup, 405, 100, "/dev/null"},
		{"sync", alpinePasswd, alpineGroup, 5, 0, "/sbin"},
		{"games:games", alpinePasswd, alpineGroup, 35, 35, "/usr/games"},
		{"35:users", alpinePasswd, alpineGroup, 35, 100, "/usr/games"},
	} {
		who, err := execUser(tc.spec, []byte(tc.passwd), []byte(tc.group))
		if err != nil || who == nil || who.Uid != tc.uid || who.Gid != tc.gid || who.home != tc.home {
			t.Errorf("%s resolved to %+v, %v", tc.spec, who, err)
		}
	}
	for _, spec := range []string{"root:0", "0:root", "toor", "toor:root"} {
		if who, err := execUser(spec, []byte(nodePasswd), []byte(nodeGroup)); who != nil || err != nil {
			t.Errorf("%s must select the default launch, got %+v, %v", spec, who, err)
		}
	}
	for spec, files := range map[string][2]string{
		"root:staff": {nodePasswd, nodeGroup}, "0:50": {nodePasswd, nodeGroup}, "operator": {nodePasswd, nodeGroup},
		"nobody": {nodePasswd, nodeGroup}, "65534": {nodePasswd, nodeGroup}, "1000:65534": {nodePasswd, nodeGroup},
		"node:nogroup": {nodePasswd, nodeGroup}, "postgres": {nodePasswd, nodeGroup}, "999": {nodePasswd, nodeGroup},
		"games": {alpinePasswd, alpineGroup}, "35": {alpinePasswd, alpineGroup}, "bin": {alpinePasswd, alpineGroup},
		"daemon": {alpinePasswd, alpineGroup}, "missing": {nodePasswd, nodeGroup}, "node:missing": {nodePasswd, nodeGroup},
		"node:broken": {nodePasswd, nodeGroup}, "evil": {nodePasswd, nodeGroup}, "signed": {nodePasswd, nodeGroup},
		"spaced": {nodePasswd, nodeGroup},
		"short":  {nodePasswd, nodeGroup}, "node": {"", ""}, "2147483648": {nodePasswd, nodeGroup},
		"1000:4294967296": {nodePasswd, nodeGroup}, "99999999999999999999": {nodePasswd, nodeGroup},
		"node:": {nodePasswd, nodeGroup}, ":node": {nodePasswd, nodeGroup}, "node:staff:extra": {nodePasswd, nodeGroup},
		"no de": {nodePasswd, nodeGroup}, "node\t": {nodePasswd, nodeGroup}, "+1000": {nodePasswd, nodeGroup},
		"-1": {nodePasswd, nodeGroup}, strings.Repeat("a", 256): {nodePasswd, nodeGroup},
	} {
		if who, err := execUser(spec, []byte(files[0]), []byte(files[1])); err == nil {
			t.Errorf("%q must be refused, got %+v", spec, who)
		}
	}
	for _, spec := range []string{"", "0", "root", "0:0", "root:root"} {
		if who, err := resolveUser(spec, filepath.Join(t.TempDir(), "absent")); who != nil || err != nil {
			t.Errorf("%q must not read the image, got %+v, %v", spec, who, err)
		}
	}
}

func TestAccountFilesStayInsideImage(t *testing.T) {
	outside := t.TempDir()
	trap := "node:x:1000:1000::/outside:/bin/sh\n"
	if err := os.WriteFile(filepath.Join(outside, "passwd"), []byte(trap), 0644); err != nil {
		t.Fatal(err)
	}
	image := func(prepare func(root string)) string {
		root := filepath.Join(t.TempDir(), "root")
		if err := os.MkdirAll(filepath.Join(root, "etc"), 0755); err != nil {
			t.Fatal(err)
		}
		prepare(root)
		return root
	}
	must := func(err error) {
		if err != nil {
			t.Fatal(err)
		}
	}
	write := func(root, name, text string) {
		must(os.MkdirAll(filepath.Dir(filepath.Join(root, name)), 0755))
		must(os.WriteFile(filepath.Join(root, name), []byte(text), 0644))
	}
	plain := image(func(root string) {
		write(root, "etc/passwd", nodePasswd)
		write(root, "etc/group", nodeGroup)
	})
	if who, err := resolveUser("node", plain); err != nil || who == nil || who.Uid != 1000 || who.Gid != 1000 || who.home != "/home/node" {
		t.Fatalf("image accounts resolved to %+v, %v", who, err)
	}
	inside := image(func(root string) {
		write(root, "usr/lib/passwd", nodePasswd)
		must(os.Symlink("../usr/lib/passwd", filepath.Join(root, "etc/passwd")))
	})
	if who, err := resolveUser("node", inside); err != nil || who == nil || who.home != "/home/node" {
		t.Errorf("a link inside the image resolved to %+v, %v", who, err)
	}
	bare := image(func(string) {})
	if who, err := resolveUser("1234", bare); err != nil || who == nil || who.Uid != 1234 || who.Gid != 0 {
		t.Errorf("a numeric user without account files resolved to %+v, %v", who, err)
	}
	if who, err := resolveUser("node", bare); err == nil {
		t.Errorf("a name without account files resolved to %+v", who)
	}
	relative, err := filepath.Rel(filepath.Join(plain, "etc"), filepath.Join(outside, "passwd"))
	must(err)
	for name, prepare := range map[string]func(root string){
		"absolute link": func(root string) {
			must(os.Symlink(filepath.Join(outside, "passwd"), filepath.Join(root, "etc/passwd")))
		},
		"relative link": func(root string) { must(os.Symlink(relative, filepath.Join(root, "etc/passwd"))) },
		"linked parent": func(root string) {
			must(os.Remove(filepath.Join(root, "etc")))
			must(os.Symlink(outside, filepath.Join(root, "etc")))
		},
		"directory": func(root string) { must(os.Mkdir(filepath.Join(root, "etc/passwd"), 0755)) },
		"pipe":      func(root string) { must(syscall.Mkfifo(filepath.Join(root, "etc/passwd"), 0644)) },
		"oversized": func(root string) { write(root, "etc/passwd", trap+strings.Repeat("#", 1<<20)) },
		"linked group": func(root string) {
			write(root, "etc/passwd", trap)
			must(os.Symlink(filepath.Join(outside, "passwd"), filepath.Join(root, "etc/group")))
		},
		"group as a dir": func(root string) {
			write(root, "etc/passwd", trap)
			must(os.Mkdir(filepath.Join(root, "etc/group"), 0755))
		},
	} {
		root := image(prepare)
		done := make(chan string, 1)
		go func() {
			who, err := resolveUser("node", root)
			done <- fmt.Sprintf("%+v %v", who, err)
		}()
		select {
		case result := <-done:
			if !strings.HasPrefix(result, "<nil> ") || strings.HasSuffix(result, " <nil>") {
				t.Errorf("%s must be refused, got %s", name, result)
			}
		case <-time.After(5 * time.Second):
			t.Errorf("%s blocked the lookup", name)
		}
	}
}

func TestUserLaunchSettings(t *testing.T) {
	plain := []string{"PATH=/bin", "NODE_VERSION=22"}
	homed := []string{"PATH=/bin", "HOME=/image"}
	node := account{Uid: 1000, Gid: 1000, home: "/home/node"}
	for _, tc := range []struct {
		request string
		image   []string
		who     *account
		launch  string
		inspect []string
	}{
		{`{"Image":"app","WorkingDir":"/tmp","Env":["NODE_ENV=production"]}`, plain, nil,
			`{"Env":["NODE_ENV=production","PATH=/bin","NODE_VERSION=22"],"WorkingDir":"/tmp"}`,
			[]string{"NODE_ENV=production", "PATH=/bin", "NODE_VERSION=22"}},
		{`{"Image":"app","User":"node","WorkingDir":"/tmp","Env":["NODE_ENV=production"]}`, plain, &node,
			`{"Env":["NODE_ENV=production","PATH=/bin","NODE_VERSION=22","HOME=/home/node"],"WorkingDir":"/tmp","Identity":{"Uid":1000,"Gid":1000}}`,
			[]string{"NODE_ENV=production", "PATH=/bin", "NODE_VERSION=22"}},
		{`{"Image":"app","User":"node"}`, plain, &node,
			`{"Env":["PATH=/bin","NODE_VERSION=22","HOME=/home/node"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			plain},
		{`{"Image":"app","User":"node","Env":["HOME=/tmp/home"]}`, plain, &node,
			`{"Env":["HOME=/tmp/home","PATH=/bin","NODE_VERSION=22"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			[]string{"HOME=/tmp/home", "PATH=/bin", "NODE_VERSION=22"}},
		{`{"Image":"app","User":"node","Env":["HOME"]}`, plain, &node,
			`{"Env":["PATH=/bin","NODE_VERSION=22","HOME=/home/node"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			[]string{"HOME", "PATH=/bin", "NODE_VERSION=22"}},
		{`{"Image":"app","User":"node","Env":["HOME="]}`, plain, &node,
			`{"Env":["HOME=","PATH=/bin","NODE_VERSION=22","HOME=/home/node"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			[]string{"HOME=", "PATH=/bin", "NODE_VERSION=22"}},
		{`{"Image":"app","User":"node","Env":["HOME=/x","HOME"]}`, plain, &node,
			`{"Env":["HOME=/x","PATH=/bin","NODE_VERSION=22"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			[]string{"HOME=/x", "HOME", "PATH=/bin", "NODE_VERSION=22"}},
		{`{"Image":"app","User":"node"}`, homed, &node,
			`{"Env":["PATH=/bin","HOME=/image"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			homed},
		{`{"Image":"app","User":"node","Env":["HOME"]}`, homed, &node,
			`{"Env":["PATH=/bin","HOME=/home/node"],"WorkingDir":"/app","Identity":{"Uid":1000,"Gid":1000}}`,
			[]string{"HOME", "PATH=/bin"}},
		{`{"Image":"app","User":"1234","Identity":{}}`, plain, &account{Uid: 1234, home: "/"},
			`{"Env":["PATH=/bin","NODE_VERSION=22","HOME=/"],"WorkingDir":"/app","Identity":{"Uid":1234,"Gid":0}}`,
			plain},
	} {
		cfg, err := decode(strings.NewReader(tc.request))
		if err != nil || cfg.user != nil {
			t.Fatalf("%s decoded to %+v, %v", tc.request, cfg.user, err)
		}
		if err := cfg.inherit(&imageConfig{Env: tc.image, WorkingDir: "/app"}); err != nil {
			t.Fatal(err)
		}
		if tc.who != nil {
			if cfg.user, err = tc.who.launch(cfg.sandbox()); err != nil {
				t.Fatal(err)
			}
		}
		data, err := json.Marshal(cfg.launch())
		if err != nil || string(data) != tc.launch {
			t.Errorf("%s launches %s, %v", tc.request, data, err)
		}
		if !slices.Equal(cfg.Env, tc.inspect) {
			t.Errorf("%s reports %q", tc.request, cfg.Env)
		}
	}
	full := make([]string, 512)
	for i := range full {
		full[i] = fmt.Sprintf("K%d=1", i)
	}
	var crowded config
	if err := crowded.inherit(&imageConfig{Env: full}); err != nil {
		t.Fatal(err)
	}
	if _, err := node.launch(crowded.sandbox()); err == nil {
		t.Error("accepted a launch environment over the limit")
	}
	for _, request := range []string{
		`{"Image":"app","User":"node:"}`, `{"Image":"app","User":":1000"}`, `{"Image":"app","User":"a:b:c"}`,
		`{"Image":"app","User":"no de"}`, `{"Image":"app","User":"node\n"}`, `{"Image":"app","User":1000}`,
		`{"Image":"app","User":["node"]}`, `{"Image":"app","Identity":{"Uid":0,"Gid":0}}`,
		`{"Image":"app","User":"node","HostConfig":{"GroupAdd":["staff"]}}`,
	} {
		if cfg, err := decode(strings.NewReader(request)); err == nil {
			t.Errorf("accepted %s as %+v", request, cfg)
		}
	}
	for _, user := range []string{"", "root", "0:0", "node", "1000", "node:staff", "1000:50"} {
		request, err := json.Marshal(map[string]string{"Image": "app", "User": user})
		if err != nil {
			t.Fatal(err)
		}
		if cfg, err := decode(strings.NewReader(string(request))); err != nil || cfg.User != user || cfg.user != nil {
			t.Errorf("user %q decoded to %+v, %v", user, cfg, err)
		}
	}
	if (&imageConfig{User: "node"}).admit("linux", "arm64") == nil || (&imageConfig{User: "root:root"}).admit("linux", "arm64") != nil {
		t.Error("image users other than root must stay unsupported")
	}
}
