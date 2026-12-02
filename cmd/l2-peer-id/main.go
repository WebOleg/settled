// Command l2-peer-id prints the libp2p peer ID of an op-node peer-to-peer key file, or with
// -enode the node ID of an execution client's (op-reth) key file. The file must be
// readable by its owner only; the key itself is never printed.
package main

import (
	"fmt"
	"os"

	"github.com/WebOleg/settled/internal/p2pid"
)

func main() {
	args := os.Args[1:]
	enode := len(args) == 2 && args[0] == "-enode"
	if enode {
		args = args[1:]
	}
	if len(args) != 1 {
		fmt.Fprintln(os.Stderr, "usage: l2-peer-id [-enode] <key file>")
		os.Exit(2)
	}
	path := args[0]
	info, err := os.Stat(path)
	if err != nil {
		fail(err)
	}
	if info.Mode().Perm()&0o077 != 0 {
		fail(fmt.Errorf("%s has mode %o, want 600", path, info.Mode().Perm()))
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		fail(err)
	}
	derive := p2pid.FromPrivateKeyHex
	if enode {
		derive = p2pid.EnodeIDFromPrivateKeyHex
	}
	id, err := derive(string(raw))
	if err != nil {
		fail(err)
	}
	fmt.Println(id)
}

func fail(err error) {
	fmt.Fprintf(os.Stderr, "l2-peer-id: FAIL: %v\n", err)
	os.Exit(1)
}
