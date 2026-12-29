package main

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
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
}

func (s stream) Write(data []byte) (int, error) {
	s.out.Lock()
	defer s.out.Unlock()
	b := &s.out.data
	for b.Len() > 0 && b.Len()+len(data)+8 > 1<<20 {
		b.Next(8 + int(binary.BigEndian.Uint32(b.Bytes()[4:8])))
	}
	header := [8]byte{s.channel}
	binary.BigEndian.PutUint32(header[4:], uint32(len(data)))
	b.Write(header[:])
	return b.Write(data)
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
}

func pending() *attempt { return &attempt{done: make(chan struct{}), code: -1} }

type job struct {
	id, name, image, ref, mode string
	args                       []string
	created                    time.Time
	output                     output
	mu                         sync.Mutex
	state                      string
	current, next              *attempt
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

func create(name string, cfg config, image string, args []string) (*job, error) {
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
	if err != nil {
		os.Remove(groups + id)
		os.RemoveAll(dir)
		return nil, err
	}
	j := &job{
		id: id, name: name, ref: cfg.Image, image: image, args: args, mode: cfg.HostConfig.NetworkMode,
		created: time.Now().UTC(), state: "created", next: pending(),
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

func (j *job) network() (*os.File, error) {
	if !strings.HasPrefix(j.mode, "container:") {
		return nil, nil
	}
	key := j.mode[10:]
	target := lookup(key)
	if target == nil {
		if len(key) == 64 {
			return nil, nil
		}
		return nil, errors.New("unknown network target")
	}
	target.mu.Lock()
	defer target.mu.Unlock()
	if target.init == nil {
		return nil, errors.New("network target is not running")
	}
	pid := target.init.Pid
	fd, err := os.Open(fmt.Sprintf("/proc/%d/ns/net", pid))
	if err != nil {
		return nil, err
	}
	host, hostErr := os.Stat("/proc/self/ns/net")
	peer, peerErr := fd.Stat()
	if !target.checkPID(pid) || hostErr != nil || peerErr != nil || os.SameFile(host, peer) {
		fd.Close()
		return nil, errors.New("network target exited")
	}
	return fd, nil
}

func (j *job) start() error {
	netns, err := j.network()
	if err != nil {
		return err
	}
	mode := j.mode
	if netns != nil {
		defer netns.Close()
		mode = "inherited"
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.state != "created" && j.state != "exited" {
		return errors.New("job is running or removed")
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
	args := append([]string{j.id, j.image, mode}, j.args...)
	cmd := exec.Command("/sbin/tasks", args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{UseCgroupFD: true, CgroupFD: int(group.Fd())}
	cmd.Stdout = stream{&j.output, 1}
	cmd.Stderr = stream{&j.output, 2}
	cmd.ExtraFiles = []*os.File{w}
	if netns != nil {
		cmd.ExtraFiles = append(cmd.ExtraFiles, netns)
	}
	err = cmd.Start()
	w.Close()
	if err != nil {
		return err
	}
	var info struct {
		PID int `json:"child-pid"`
	}
	r.SetReadDeadline(time.Now().Add(10 * time.Second))
	if err := json.NewDecoder(r).Decode(&info); err != nil {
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
	j.state = "running"
	j.started = time.Now().UTC()
	j.finished = time.Time{}
	j.current, j.next = j.next, pending()
	go j.reap(cmd)
	return nil
}

func (j *job) reap(cmd *exec.Cmd) {
	cmd.Wait()
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.init != nil {
		j.init.Release()
		j.init = nil
	}
	j.finished = time.Now().UTC()
	j.state = "exited"
	j.current.code = cmd.ProcessState.ExitCode()
	if status, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		j.current.code = 128 + int(status.Signal())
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
		if err := j.stop(0); err != nil {
			return err
		}
	}
	j.mu.Lock()
	defer j.mu.Unlock()
	if j.state == "running" || j.state == "removed" {
		return errors.New("job is running or removed")
	}
	if err := os.RemoveAll(jobsRoot + j.id); err != nil {
		return err
	}
	if err := os.Remove(groups + j.id); err != nil {
		return err
	}
	j.state = "removed"
	close(j.next.done)
	registry.Lock()
	delete(registry.jobs, j.id)
	registry.Unlock()
	return nil
}
