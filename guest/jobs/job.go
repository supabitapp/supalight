package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

const jobsRoot = "/run/jobs/"
const groups = "/sys/fs/cgroup/supalight/"

type output struct {
	sync.Mutex
	data bytes.Buffer
}

type stream struct {
	out     *output
	channel byte
	live    *attachment
}

func (s stream) Write(data []byte) (int, error) {
	if s.live != nil {
		s.live.mu.Lock()
		defer s.live.mu.Unlock()
	}
	s.out.Lock()
	b := &s.out.data
	for b.Len() > 0 && b.Len()+len(data)+8 > 1<<20 {
		b.Next(8 + int(binary.BigEndian.Uint32(b.Bytes()[4:8])))
	}
	header := [8]byte{s.channel}
	binary.BigEndian.PutUint32(header[4:], uint32(len(data)))
	b.Write(header[:])
	b.Write(data)
	s.out.Unlock()
	if s.live != nil && s.live.channels[s.channel] {
		s.live.send(header[:], data)
	}
	return len(data), nil
}

func (o *output) logs(stdout, stderr bool) []byte {
	o.Lock()
	defer o.Unlock()
	var out []byte
	for data := o.data.Bytes(); len(data) > 0; {
		n := 8 + int(binary.BigEndian.Uint32(data[4:8]))
		if (data[0] == 1 && stdout) || (data[0] == 2 && stderr) {
			out = append(out, data[:n]...)
		}
		data = data[n:]
	}
	return out
}

type attempt struct {
	done chan struct{}
	code int
	err  error
}

func pending() *attempt { return &attempt{done: make(chan struct{}), code: -1} }

type job struct {
	id, name, image, ref, mode string
	user                       string
	args                       []string
	options                    processOptions
	extraHosts, runningHosts   []string
	created                    time.Time
	output                     output
	mu                         sync.Mutex
	state                      string
	current, next, removed     *attempt
	autoRemove                 bool
	streams                    attachOptions
	live                       *attachment
	init                       *os.Process
	started, finished          time.Time
}

var registry = struct {
	sync.Mutex
	jobs map[string]*job
}{jobs: make(map[string]*job)}

func lookupLocked(key string) *job {
	if j := registry.jobs[key]; j != nil {
		return j
	}
	var match *job
	for _, j := range registry.jobs {
		if j.name == key {
			return j
		}
		if len(key) >= 12 && strings.HasPrefix(j.id, key) {
			match = j
		}
	}
	return match
}

func lookup(key string) *job {
	registry.Lock()
	defer registry.Unlock()
	return lookupLocked(key)
}

func create(ctx context.Context, name string, cfg config, image string, args []string) (*job, error) {
	var data []byte
	if cfg.custom {
		var err error
		data, err = json.Marshal(cfg.launch())
		if err != nil {
			return nil, err
		}
	}
	var random [32]byte
	rand.Read(random[:])
	id := hex.EncodeToString(random[:])
	if name == "" {
		name = id[:12]
	}
	registry.Lock()
	defer registry.Unlock()
	if lookupLocked(name) != nil {
		return nil, errors.New("job name in use")
	}
	if len(registry.jobs) >= 256 {
		return nil, errors.New("remove unused jobs before creating more")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	dir := jobsRoot + id
	if err := os.Mkdir(dir, 0700); err != nil {
		return nil, err
	}
	if err := os.Mkdir(groups+id, 0700); err != nil {
		os.Remove(dir)
		return nil, err
	}
	err := os.WriteFile(groups+id+"/pids.max", []byte("512"), 0600)
	for _, root := range []string{"/upper", "/work"} {
		if err == nil {
			err = os.Mkdir(dir+root, 0700)
		}
	}
	if err == nil && data != nil {
		err = os.WriteFile(dir+"/config", data, 0600)
	}
	if err == nil {
		err = ctx.Err()
	}
	if err != nil {
		os.Remove(groups + id)
		os.RemoveAll(dir)
		return nil, err
	}
	j := &job{
		id: id, name: name, ref: cfg.Image, image: image, args: args, mode: cfg.HostConfig.NetworkMode,
		options: cfg.processOptions, user: cfg.User, extraHosts: cfg.HostConfig.ExtraHosts, streams: cfg.attachOptions,
		created: time.Now().UTC(), state: "created", next: pending(), removed: pending(), autoRemove: cfg.HostConfig.AutoRemove,
	}
	registry.jobs[id] = j
	return j, nil
}

func (j *job) checkPID(pid int) bool {
	if pid < 2 {
		return false
	}
	data, err := os.ReadFile(fmt.Sprintf("/proc/%d/cgroup", pid))
	return err == nil && string(data) == "0::/supalight/"+j.id+"\n"
}

func (j *job) network() (*os.File, []string, error) {
	if !strings.HasPrefix(j.mode, "container:") {
		return nil, j.extraHosts, nil
	}
	key := j.mode[10:]
	target := lookup(key)
	if target == nil {
		if len(key) == 64 {
			return nil, nil, nil
		}
		return nil, nil, errors.New("unknown network target")
	}
	target.mu.Lock()
	defer target.mu.Unlock()
	if target.init == nil {
		return nil, nil, errors.New("network target is not running")
	}
	pid := target.init.Pid
	fd, err := os.Open(fmt.Sprintf("/proc/%d/ns/net", pid))
	if err != nil {
		return nil, nil, err
	}
	host, hostErr := os.Stat("/proc/self/ns/net")
	peer, peerErr := fd.Stat()
	if !target.checkPID(pid) || hostErr != nil || peerErr != nil || os.SameFile(host, peer) {
		fd.Close()
		return nil, nil, errors.New("network target exited")
	}
	return fd, target.runningHosts, nil
}

func (j *job) start() error {
	netns, hosts, err := j.network()
	if netns != nil {
		defer netns.Close()
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.state != "created" && j.state != "exited" {
		return errors.New("job is running or removed")
	}
	if err == nil {
		err = j.launch(netns, hosts)
	}
	if err != nil {
		j.failedStart(err)
	}
	return err
}

func (j *job) failedStart(err error) {
	j.detach()
	failed := j.next
	failed.code, failed.err = 125, err
	if j.autoRemove {
		j.discard()
	} else {
		j.next = pending()
	}
	close(failed.done)
}

func (j *job) startProcess(cmd *exec.Cmd) error {
	a := j.live
	if j.streams.AttachStdin {
		if a == nil {
			return errors.New("attach stdin before starting the job")
		}
		w, err := cmd.StdinPipe()
		if err != nil {
			return err
		}
		a.stdin = w
	}
	cmd.Stdout = stream{&j.output, 1, a}
	cmd.Stderr = stream{&j.output, 2, a}
	return cmd.Start()
}

func (j *job) launch(netns *os.File, hosts []string) error {
	if len(hosts) > 0 {
		if err := os.WriteFile(jobsRoot+j.id+"/hosts", hostsFile(hosts), 0644); err != nil {
			return err
		}
	}
	mode := j.mode
	if netns != nil {
		mode = "inherited"
	}
	group, err := os.Open(groups + j.id)
	if err != nil {
		return err
	}
	defer group.Close()
	r, w, err := os.Pipe()
	if err != nil {
		return err
	}
	defer r.Close()
	args := make([]string, 0, len(j.args)+5)
	if j.options.custom {
		args = append(args, "--job-config")
	}
	if len(hosts) > 0 {
		args = append(args, "--job-hosts")
	}
	args = append(args, j.id, j.image, mode)
	args = append(args, j.args...)
	cmd := exec.Command("/sbin/tasks", args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{UseCgroupFD: true, CgroupFD: int(group.Fd())}
	cmd.ExtraFiles = []*os.File{w}
	if netns != nil {
		cmd.ExtraFiles = append(cmd.ExtraFiles, netns)
	}
	err = j.startProcess(cmd)
	w.Close()
	if err != nil {
		return err
	}
	var info struct {
		PID int `json:"child-pid"`
	}
	r.SetReadDeadline(time.Now().Add(10 * time.Second))
	if err := json.NewDecoder(r).Decode(&info); err != nil {
		if j.streams.AttachStdin {
			j.live.stdin.Close()
		}
		cmd.Process.Kill()
		cmd.Wait()
		return errors.New("sandbox did not start, check job logs")
	}
	if pid := info.PID; pid >= 2 {
		init, err := os.FindProcess(pid)
		if err == nil {
			if j.checkPID(pid) {
				j.init = init
			} else {
				init.Release()
			}
		}
	}
	j.runningHosts = hosts
	j.state = "running"
	j.started = time.Now().UTC()
	j.finished = time.Time{}
	j.current, j.next = j.next, pending()
	go j.reap(cmd)
	return nil
}

func (j *job) reap(cmd *exec.Cmd) {
	if a := j.live; a != nil && a.stdin != nil {
		a.inputDone.Go(a.copyInput)
	}
	cmd.Wait()
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.init != nil {
		j.init.Release()
		j.init = nil
	}
	j.finished = time.Now().UTC()
	j.runningHosts = nil
	j.state = "exited"
	j.current.code = cmd.ProcessState.ExitCode()
	if status, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		j.current.code = 128 + int(status.Signal())
	}
	j.current.err = j.detach()
	if j.autoRemove {
		j.discard()
	}
	close(j.current.done)
}

func (j *job) signal(sig syscall.Signal) error {
	if sig == syscall.SIGKILL {
		return os.WriteFile(groups+j.id+"/cgroup.kill", []byte("1"), 0600)
	}
	if j.init == nil {
		return errors.New("job process exited")
	}
	return j.init.Signal(sig)
}

func (j *job) stop(timeout time.Duration) error {
	j.mu.Lock()
	if j.state != "running" {
		j.mu.Unlock()
		return nil
	}
	run := j.current
	if timeout > 0 {
		j.signal(syscall.SIGTERM)
		j.mu.Unlock()
		select {
		case <-run.done:
			return nil
		case <-time.After(timeout):
		}
		j.mu.Lock()
	}
	if j.current == run && j.state == "running" {
		if err := j.signal(syscall.SIGKILL); err != nil {
			j.mu.Unlock()
			return err
		}
	}
	j.mu.Unlock()
	<-run.done
	return nil
}

func (j *job) remove(force bool) error {
	if force {
		j.mu.Lock()
		if j.state == "running" && j.live != nil {
			j.live.close()
		}
		j.mu.Unlock()
		if err := j.stop(0); err != nil {
			return err
		}
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	return j.removeLocked()
}

func (j *job) discard() {
	if err := j.removeLocked(); err != nil {
		log.Printf("cannot remove job %s: %v", j.id, err)
	}
}

func (j *job) removeLocked() error {
	if j.state == "removed" {
		return nil
	}
	if j.state == "running" {
		return errors.New("job is running")
	}
	j.state = "removing"
	j.detach()
	err := os.RemoveAll(jobsRoot + j.id)
	if err == nil {
		for i := 0; ; i++ {
			err = os.Remove(groups + j.id)
			if !errors.Is(err, syscall.EBUSY) || i == 100 {
				break
			}
			time.Sleep(time.Millisecond)
		}
	}
	if err != nil && !os.IsNotExist(err) {
		j.removed.err = err
		close(j.removed.done)
		j.removed = pending()
		return err
	}
	j.state = "removed"
	registry.Lock()
	delete(registry.jobs, j.id)
	registry.Unlock()
	j.removed.code = 0
	if j.current != nil {
		j.removed.code = j.current.code
		j.removed.err = j.current.err
	} else if j.next.err != nil {
		j.removed.code, j.removed.err = j.next.code, j.next.err
	}
	if j.next.err == nil {
		close(j.next.done)
	}
	close(j.removed.done)
	return nil
}
