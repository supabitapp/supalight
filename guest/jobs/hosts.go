package main

import (
	"bytes"
	"errors"
	"net/netip"
	"regexp"
	"strings"
)

var hostLabel = regexp.MustCompile("^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$")

func validateHosts(entries []string) error {
	if len(entries) > 64 {
		return errors.New("too many extra hosts")
	}
	for _, entry := range entries {
		name, literal, _ := strings.Cut(entry, ":")
		ip, err := netip.ParseAddr(literal)
		if err != nil || ip.Zone() != "" || len(name) > 253 {
			return errors.New("expected a hostname and a literal IP address")
		}
		for label := range strings.SplitSeq(name, ".") {
			if !hostLabel.MatchString(label) {
				return errors.New("invalid extra host name")
			}
		}
	}
	return nil
}

func hostsFile(entries []string) []byte {
	var data bytes.Buffer
	data.WriteString("127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n")
	for _, entry := range entries {
		name, ip, _ := strings.Cut(entry, ":")
		data.WriteString(ip)
		data.WriteByte('\t')
		data.WriteString(name)
		data.WriteByte('\n')
	}
	return data.Bytes()
}
