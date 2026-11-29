// Package egressrole names a client of the devnet's egress proxy by its address on the
// closed network (infra/egress/roles). The script that starts a client gives it the
// address of its role, and a client cannot send from another: it runs with every
// capability dropped, so it can neither forge a packet nor change its own address. An
// address with no role gets no role, and the proxy refuses it.
package egressrole

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/netip"
	"regexp"
	"strings"
)

var roleName = regexp.MustCompile(`^[a-z][a-z0-9-]*$`)

// Roles maps a client's address to its role.
type Roles struct {
	byAddr map[netip.Addr]string
}

// Parse reads one "<address> <role>" per line; blank lines and lines starting with #
// are skipped. An address listed twice, a malformed line or an empty list is an error.
func Parse(r io.Reader) (*Roles, error) {
	byAddr := map[netip.Addr]string{}
	sc := bufio.NewScanner(r)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		f := strings.Fields(line)
		if len(f) != 2 {
			return nil, fmt.Errorf("line %d: want an address and a role, got %q", n, line)
		}
		addr, err := netip.ParseAddr(f[0])
		if err != nil {
			return nil, fmt.Errorf("line %d: %v", n, err)
		}
		addr = addr.Unmap()
		if !roleName.MatchString(f[1]) {
			return nil, fmt.Errorf("line %d: role %q is not lower-case letters, digits and hyphens", n, f[1])
		}
		if prev, dup := byAddr[addr]; dup {
			return nil, fmt.Errorf("line %d: %s is already %s", n, addr, prev)
		}
		byAddr[addr] = f[1]
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	if len(byAddr) == 0 {
		return nil, fmt.Errorf("no roles")
	}
	return &Roles{byAddr: byAddr}, nil
}

// Role is the role of the client at remoteAddr, as http.Request.RemoteAddr gives it
// ("host:port").
func (r *Roles) Role(remoteAddr string) (string, error) {
	host, _, err := net.SplitHostPort(remoteAddr)
	if err != nil {
		return "", fmt.Errorf("client address %q: %v", remoteAddr, err)
	}
	addr, err := netip.ParseAddr(host)
	if err != nil {
		return "", fmt.Errorf("client address %q: %v", remoteAddr, err)
	}
	role, ok := r.byAddr[addr.Unmap()]
	if !ok {
		return "", fmt.Errorf("no role for client address %s", addr.Unmap())
	}
	return role, nil
}
