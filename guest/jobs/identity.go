package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"iter"
	"os"
	"slices"
	"strconv"
	"strings"
)

const (
	maxAccountID   = 1<<31 - 1
	unmappedID     = 65534
	maxAccountFile = 1 << 20
)

type account struct {
	Uid, Gid uint32
	home     string
}

type userLaunch struct {
	processOptions
	Identity account
}

func defaultUser(spec string) bool {
	switch spec {
	case "", "0", "root", "0:0", "root:root":
		return true
	}
	return false
}

func splitUser(spec string) (string, string, error) {
	user, group, grouped := strings.Cut(spec, ":")
	malformed := func(part string) bool {
		return part == "" || len(part) > 255 ||
			strings.ContainsFunc(part, func(r rune) bool { return r <= ' ' || r == ':' || r == 0x7f })
	}
	if malformed(user) || grouped && malformed(group) {
		return "", "", errors.New("expected a user as name, ID, name:group or ID:group")
	}
	return user, group, nil
}

func accountID(text string) (uint32, bool, error) {
	if text == "" || strings.TrimLeft(text, "0123456789") != "" {
		return 0, false, nil
	}
	id, err := strconv.ParseUint(text, 10, 32)
	if err != nil || id > maxAccountID {
		return 0, true, fmt.Errorf("user and group IDs must not exceed %d", maxAccountID)
	}
	return uint32(id), true, nil
}

func records(data []byte, least int) iter.Seq2[[]string, uint32] {
	return func(yield func([]string, uint32) bool) {
		for line := range bytes.Lines(data) {
			text := strings.TrimSpace(string(line))
			if text == "" || text[0] == '#' {
				continue
			}
			fields := strings.Split(text, ":")
			if len(fields) < least {
				continue
			}
			id, numeric, err := accountID(fields[2])
			if !numeric || err != nil {
				continue
			}
			if !yield(fields, id) {
				return
			}
		}
	}
}

func execUser(spec string, passwd, group []byte) (*account, error) {
	user, groupName, err := splitUser(spec)
	if err != nil {
		return nil, err
	}
	uid, numeric, err := accountID(user)
	if err != nil {
		return nil, err
	}
	who, name := account{Uid: uid}, ""
	listed := false
	for entry, id := range records(passwd, 4) {
		gid, valid, err := accountID(entry[3])
		if !valid || err != nil || numeric && id != uid || !numeric && entry[0] != user {
			continue
		}
		who.Uid, who.Gid, name, listed = id, gid, entry[0], true
		if len(entry) > 5 {
			who.home = entry[5]
		}
		break
	}
	switch {
	case !listed && !numeric:
		return nil, fmt.Errorf("unable to find user %s in the image", user)
	case groupName != "":
		gid, found, err := accountID(groupName)
		if err != nil {
			return nil, err
		}
		if !found {
			for entry, id := range records(group, 3) {
				if entry[0] == groupName {
					gid, found = id, true
					break
				}
			}
		}
		if !found {
			return nil, fmt.Errorf("unable to find group %s in the image", groupName)
		}
		who.Gid = gid
	case listed:
		for entry, id := range records(group, 4) {
			for member := range strings.SplitSeq(entry[3], ",") {
				if id != who.Gid && strings.TrimLeft(member, " \t\n\v\f\r") == name {
					return nil, fmt.Errorf("user %s belongs to additional groups, use the Docker socket or name one group", name)
				}
			}
		}
	}
	if who.Uid == 0 {
		if who.Gid == 0 {
			return nil, nil
		}
		return nil, errors.New("root with another group requires the Docker socket")
	}
	if who.Uid == unmappedID || who.Gid == unmappedID {
		return nil, errors.New("ID 65534 marks unmapped owners inside a job, use the Docker socket")
	}
	if who.home == "" {
		who.home = "/"
	}
	if len(who.home) > 4096 || strings.IndexByte(who.home, 0) >= 0 {
		return nil, fmt.Errorf("user %s has an invalid home directory", user)
	}
	return &who, nil
}

func accountFile(image *os.Root, name string) ([]byte, error) {
	info, err := image.Stat(name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxAccountFile {
		return nil, fmt.Errorf("cannot look up users in the image's /%s, use the Docker socket", name)
	}
	file, err := image.Open(name)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	return io.ReadAll(io.LimitReader(file, maxAccountFile))
}

func resolveUser(spec, root string) (*account, error) {
	if defaultUser(spec) {
		return nil, nil
	}
	image, err := os.OpenRoot(root)
	if err != nil {
		return nil, err
	}
	defer image.Close()
	passwd, err := accountFile(image, "etc/passwd")
	if err != nil {
		return nil, err
	}
	group, err := accountFile(image, "etc/group")
	if err != nil {
		return nil, err
	}
	return execUser(spec, passwd, group)
}

func (who *account) launch(options processOptions) (*userLaunch, error) {
	home := func(pair string) bool { return strings.HasPrefix(pair, "HOME=") && pair != "HOME=" }
	if !slices.ContainsFunc(options.Env, home) {
		options.Env = append(options.Env, "HOME="+who.home)
	}
	return &userLaunch{options, *who}, options.validate(true)
}

func (cfg config) launch() any {
	if cfg.user != nil {
		return cfg.user
	}
	return cfg.sandbox()
}
