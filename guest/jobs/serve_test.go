package main

import (
	"context"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"
)

func TestReferencePinsAtMostOneImage(t *testing.T) {
	a := "sha256:" + strings.Repeat("a", 64)
	cases := map[string]string{
		a:                         a,
		"local/proof:cur@" + a:    a,
		"local/proof@" + a:        a,
		a[7:]:                     a,
		"local/proof:cur":         "",
		"x" + a:                   "",
		"sha256:abcdef":           "",
		a + "0":                   "",
		"sha256:" + a[7:70] + "g": "",
	}
	for ref, want := range cases {
		if got := pinned(ref); got != want {
			t.Errorf("%s pins %q, want %q", ref, got, want)
		}
	}
}

func ask(t *testing.T, request string, resolve func(context.Context, string) (string, error)) (net.Conn, chan struct{}) {
	client, server := net.Pipe()
	done := make(chan struct{})
	go func() {
		answer(server, resolve)
		close(done)
	}()
	client.SetDeadline(time.Now().Add(5 * time.Second))
	sent := make(chan struct{})
	go func() {
		io.WriteString(client, request)
		close(sent)
	}()
	t.Cleanup(func() { <-sent })
	return client, done
}

func TestImageRepliesCarryAnIDOrAReason(t *testing.T) {
	id := "sha256:" + strings.Repeat("b", 64)
	replies := map[string]string{"local/app:1": "I" + id, "local/gone:1": "Eneed an image with the default root user"}
	for ref, want := range replies {
		client, done := ask(t, ref+"\n", func(_ context.Context, asked string) (string, error) {
			if asked != ref {
				t.Errorf("resolved %q, want %q", asked, ref)
			}
			if strings.Contains(asked, "gone") {
				return "", errors.New("need an image with the default root user")
			}
			return id, nil
		})
		reply, err := io.ReadAll(client)
		if err != nil || string(reply) != want {
			t.Errorf("%s answered %q %v, want %q", ref, reply, err, want)
		}
		<-done
	}
}

func TestIncompleteImageRequestsAreDropped(t *testing.T) {
	for _, request := range []string{"local/app:1", strings.Repeat("a", maxReference+1) + "\n"} {
		client, done := ask(t, request, func(context.Context, string) (string, error) {
			t.Error("resolved an incomplete request")
			return "", nil
		})
		if len(request) <= maxReference {
			client.Close()
		} else if reply, _ := io.ReadAll(client); len(reply) != 0 {
			t.Errorf("incomplete request answered %q", reply)
		}
		<-done
	}
}

func TestLeavingCallerCancelsPreparation(t *testing.T) {
	started := make(chan struct{})
	client, done := ask(t, "local/slow:1\n", func(ctx context.Context, _ string) (string, error) {
		close(started)
		<-ctx.Done()
		return "", ctx.Err()
	})
	<-started
	client.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("preparation outlived its caller")
	}
}
