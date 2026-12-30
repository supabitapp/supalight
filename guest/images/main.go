package main

import (
	"log"
	"net"
	"os"

	"github.com/containerd/containerd/v2/core/mount"
)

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
	listener, err := net.FileListener(os.Stdin)
	if err != nil {
		log.Fatal(err)
	}
	os.Stdin.Close()
	log.Fatal(serve(listener))
}
