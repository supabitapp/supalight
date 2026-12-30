package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"
)

const maxReference = 4096

var pinnedID = regexp.MustCompile("(?:^|@)(sha256:[0-9a-f]{64})$")
var bareID = regexp.MustCompile("^[0-9a-f]{64}$")

func pinned(ref string) string {
	if bareID.MatchString(ref) {
		return "sha256:" + ref
	}
	if found := pinnedID.FindStringSubmatch(ref); found != nil {
		return found[1]
	}
	return ""
}

func engineID(ctx context.Context, ref string) string {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://localhost/images/"+url.PathEscape(ref)+"/json", nil)
	if err != nil {
		return ""
	}
	res, err := engine.Do(request)
	if err != nil {
		return ""
	}
	defer res.Body.Close()
	var info struct{ ID string }
	if res.StatusCode != 200 || json.NewDecoder(io.LimitReader(res.Body, 4<<20)).Decode(&info) != nil || !imageID.MatchString(info.ID) {
		return ""
	}
	return info.ID
}

func resolveImage(ctx context.Context, ref string) (string, error) {
	id, _, err := prepareImage(ctx, ref)
	var unknown unknownImage
	if errors.As(err, &unknown) && ctx.Err() == nil {
		if found := engineID(ctx, ref); found != "" {
			id, _, err = prepareImage(ctx, found)
		}
	}
	if errors.As(err, &unknown) {
		return "", fmt.Errorf("Cannot resolve local image %.200s. Pull or build it first.", ref)
	}
	if err != nil {
		return "", err
	}
	if want := pinned(ref); want != "" && want != id {
		return "", errors.New("image does not match the digest in its reference")
	}
	return id, nil
}

func answer(conn net.Conn, resolve func(context.Context, string) (string, error)) {
	defer conn.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
	defer cancel()
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	line, err := bufio.NewReader(io.LimitReader(conn, maxReference+1)).ReadString('\n')
	if err != nil {
		return
	}
	conn.SetReadDeadline(time.Time{})
	go func() {
		conn.Read(make([]byte, 1))
		cancel()
	}()
	id, err := resolve(ctx, strings.TrimSuffix(line, "\n"))
	conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	switch {
	case ctx.Err() != nil:
		io.WriteString(conn, "Eimage preparation timed out")
	case err != nil:
		fmt.Fprintf(conn, "E%.500s", err)
	default:
		io.WriteString(conn, "I"+id)
	}
}

func serve(listener net.Listener) error {
	for {
		conn, err := listener.Accept()
		if err != nil {
			return err
		}
		go answer(conn, resolveImage)
	}
}
