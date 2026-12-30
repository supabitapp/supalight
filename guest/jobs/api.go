package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/containerd/containerd/v2/core/mount"
	"golang.org/x/sys/unix"
)

type object = map[string]any

func reply(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, code int, why string) { reply(w, code, object{"message": why}) }

func yes(r *http.Request, key string) bool {
	v := r.URL.Query().Get(key)
	return v == "true" || v == "1"
}

func createJob(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	for key := range query {
		if key != "name" && key != "platform" {
			fail(w, 400, "job creation supports only name and platform")
			return
		}
	}
	name, platform := query.Get("name"), query.Get("platform")
	if name != "" && !namePattern.MatchString(name) {
		fail(w, 400, "invalid job name")
		return
	}
	if platform != "" && platform != "linux/arm64" && platform != "linux/arm64/v8" {
		fail(w, 400, "jobs require linux/arm64")
		return
	}
	cfg, err := decode(http.MaxBytesReader(w, r.Body, 128<<10))
	if err != nil {
		fail(w, 400, err.Error())
		return
	}
	image, args, err := resolve(r.Context(), &cfg)
	if err != nil {
		fail(w, 400, err.Error())
		return
	}
	j, err := create(r.Context(), name, cfg, image, args)
	if err != nil {
		fail(w, 409, err.Error())
		return
	}
	reply(w, 201, object{"Id": j.id, "Warnings": []string{}})
}

func prepareTask(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	ref, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4096))
	id := ""
	if err == nil {
		id, _, err = prepareImage(ctx, string(ref))
	}
	var unknown unknownImage
	switch {
	case ctx.Err() != nil:
		http.Error(w, "image preparation timed out", 504)
	case errors.As(err, &unknown):
		http.Error(w, fmt.Sprintf("%.500s", err), 404)
	case err != nil:
		http.Error(w, fmt.Sprintf("%.500s", err), 400)
	default:
		io.WriteString(w, id)
	}
}

func (j *job) inspect() object {
	j.mu.Lock()
	defer j.mu.Unlock()
	code, pid := 0, 0
	if j.state == "exited" {
		code = j.current.code
	}
	if j.init != nil {
		pid = j.init.Pid
	}
	cfg := object{"Image": j.ref, "Cmd": j.args, "Env": j.options.Env, "WorkingDir": j.options.WorkingDir, "User": j.user, "Tty": false}
	if j.streams.AttachStdin {
		cfg["OpenStdin"], cfg["AttachStdin"], cfg["StdinOnce"] = true, true, true
		cfg["AttachStdout"], cfg["AttachStderr"] = j.streams.AttachStdout, j.streams.AttachStderr
	}
	return object{
		"Id": j.id, "Image": j.image, "Name": "/" + j.name, "Path": j.args[0], "Args": j.args[1:], "Created": j.created,
		"Config":          cfg,
		"HostConfig":      object{"NetworkMode": j.mode, "AutoRemove": j.autoRemove, "ExtraHosts": j.extraHosts},
		"State":           object{"Status": j.state, "Running": j.state == "running", "ExitCode": code, "Pid": pid, "StartedAt": j.started, "FinishedAt": j.finished},
		"NetworkSettings": object{"Networks": object{}},
	}
}

func listJobs(w http.ResponseWriter, r *http.Request) {
	for key := range r.URL.Query() {
		if key != "all" {
			fail(w, 400, "job lists support only the all option")
			return
		}
	}
	all := yes(r, "all")
	registry.Lock()
	jobs := make([]*job, 0, len(registry.jobs))
	for _, j := range registry.jobs {
		jobs = append(jobs, j)
	}
	registry.Unlock()
	rows := []object{}
	for _, j := range jobs {
		j.mu.Lock()
		if j.state == "running" || (j.state != "removed" && all) {
			status := j.state
			if j.state == "exited" {
				status = "Exited (" + strconv.Itoa(j.current.code) + ")"
			}
			rows = append(rows, object{"Id": j.id, "Names": []string{"/" + j.name}, "Image": j.ref, "ImageID": j.image,
				"Command": strings.Join(j.args, " "), "State": j.state, "Status": status, "Created": j.created.Unix()})
		}
		j.mu.Unlock()
	}
	reply(w, 200, rows)
}

func (j *job) wait(w http.ResponseWriter, r *http.Request) {
	condition := r.URL.Query().Get("condition")
	j.mu.Lock()
	run := j.current
	switch condition {
	case "", "not-running":
	case "next-exit":
		if j.state != "running" {
			run = j.next
		}
	case "removed":
		run = j.removed
	default:
		j.mu.Unlock()
		fail(w, 400, "unsupported wait condition")
		return
	}
	j.mu.Unlock()
	if run == nil {
		reply(w, 200, object{"StatusCode": 0})
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(200)
	if condition == "next-exit" || condition == "removed" {
		w.(http.Flusher).Flush()
	}
	select {
	case <-r.Context().Done():
		return
	case <-run.done:
		result := object{"StatusCode": run.code}
		if run.err != nil {
			result["Error"] = object{"Message": run.err.Error()}
		}
		json.NewEncoder(w).Encode(result)
	}
}

func jobSignal(raw string) syscall.Signal {
	if raw == "" {
		return syscall.SIGKILL
	}
	if n, err := strconv.ParseUint(raw, 10, 8); err == nil && n <= 64 {
		return syscall.Signal(n)
	}
	name := strings.TrimPrefix(strings.ToUpper(raw), "SIG")
	switch name {
	case "IOT":
		return syscall.SIGABRT
	case "CLD":
		return syscall.SIGCHLD
	case "POLL":
		return syscall.SIGIO
	}
	return unix.SignalNum("SIG" + name)
}

func action(w http.ResponseWriter, r *http.Request) {
	j := lookup(r.PathValue("id"))
	if j == nil {
		fail(w, 404, "unknown job")
		return
	}
	query := r.URL.Query()
	var err error
	switch r.Method + " " + r.PathValue("action") {
	case "GET json":
		if yes(r, "size") {
			fail(w, 400, "job filesystem size is unavailable")
			return
		}
		reply(w, 200, j.inspect())
		return
	case "GET logs":
		tail := query.Get("tail")
		if yes(r, "follow") || yes(r, "timestamps") || yes(r, "details") ||
			query.Get("since") != "" || query.Get("until") != "" || (tail != "" && tail != "all") {
			fail(w, 400, "only snapshot logs are supported")
			return
		}
		w.Header().Set("Content-Type", "application/vnd.docker.multiplexed-stream")
		w.Write(j.output.logs(yes(r, "stdout"), yes(r, "stderr")))
		return
	case "POST attach":
		j.attach(w, r)
		return
	case "POST start":
		if r.ContentLength != 0 || len(query) != 0 {
			fail(w, 400, "set job options at creation")
			return
		}
		err = j.start()
	case "POST wait":
		j.wait(w, r)
		return
	case "POST stop":
		if query.Has("signal") {
			fail(w, 400, "use kill to send a specific signal")
			return
		}
		timeout := 10
		if query.Has("t") {
			timeout, err = strconv.Atoi(query.Get("t"))
		}
		if err != nil || timeout < 0 || timeout > 3600 {
			fail(w, 400, "invalid stop timeout")
			return
		}
		err = j.stop(time.Duration(timeout) * time.Second)
	case "POST kill":
		sig := jobSignal(query.Get("signal"))
		if sig == 0 {
			fail(w, 400, "unsupported signal")
			return
		}
		j.mu.Lock()
		if j.state != "running" {
			j.mu.Unlock()
			fail(w, 409, "job is not running")
			return
		}
		err = j.signal(sig)
		j.mu.Unlock()
	case "DELETE ":
		if yes(r, "link") {
			fail(w, 400, "jobs do not support links")
			return
		}
		err = j.remove(yes(r, "force"))
	default:
		fail(w, 501, "use the Docker socket for this operation")
		return
	}
	if err != nil {
		fail(w, 409, err.Error())
		return
	}
	w.WriteHeader(204)
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "unmount" {
		for _, root := range []string{"/run/tasks", "/var/lib/docker"} {
			if err := mount.UnmountRecursive(root, 0); err != nil {
				log.Fatal(err)
			}
		}
		return
	}
	if err := connect(); err != nil {
		log.Fatal(err)
	}
	if len(os.Args) == 2 && os.Args[1] == "reconcile" {
		if err := reconcile(); err != nil {
			log.Fatal(err)
		}
		return
	}
	if err := hold(); err != nil {
		log.Fatal(err)
	}
	if len(os.Args) == 3 && os.Args[1] == "prepare" {
		id := os.Args[2]
		if _, _, cached := offline(id); cached {
			return
		}
		err := ensureEngine(context.Background())
		if err == nil {
			_, err = loadImage(id, pin(id))
		}
		if err != nil {
			log.Fatal(err)
		}
		return
	}
	listener, err := net.FileListener(os.Stdin)
	if err != nil {
		log.Fatal(err)
	}
	os.Stdin.Close()
	api := http.NewServeMux()
	api.HandleFunc("GET /_ping", func(w http.ResponseWriter, _ *http.Request) {
		if owner, err := os.Stat("/run/docker.waiting"); err == nil && owner.IsDir() {
			w.Header().Set("Supalight-Engine", "dormant")
		}
		w.Header().Set("API-Version", "1.48")
		w.Header().Set("OSType", "linux")
		w.Write([]byte("OK"))
	})
	api.HandleFunc("POST /containers/create", createJob)
	api.HandleFunc("POST /_supalight/prepare", prepareTask)
	api.HandleFunc("GET /containers/json", listJobs)
	api.HandleFunc("DELETE /containers/{id}", action)
	api.HandleFunc("/containers/{id}/{action}", action)
	api.HandleFunc("/", func(w http.ResponseWriter, _ *http.Request) { fail(w, 501, "use the Docker socket for this operation") })
	prefix := regexp.MustCompile("^/v[0-9]+[.][0-9]+/")
	server := http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if version := prefix.FindString(r.URL.Path); version != "" {
				r.URL.Path = r.URL.Path[len(version)-1:]
			}
			api.ServeHTTP(w, r)
		}),
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       15 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    32 << 10,
	}
	log.Fatal(server.Serve(listener))
}
