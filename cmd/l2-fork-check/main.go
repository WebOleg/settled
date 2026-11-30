// Command l2-fork-check shows the Karst network upgrade activate on the devnet L2, a hard
// fork scheduled after genesis (internal/l2intent, docs/upgrades/karst.md). It reads the
// activation time from rollup.json, which op-node follows, and from genesis.json, which
// op-reth follows, and refuses if they differ or if the fork was active from genesis.
// Then it waits until the activation block is final on the verifier and checks, at the
// block before it (K-1), the block itself (K) and the one after (K+1):
//   - the sequencer and the verifier hold the same three blocks: both forked together,
//     and the verifier derived K from the L1;
//   - K carries the fork's upgrade transactions, deposits after the L1 attributes one,
//     and its gas limit is the system's plus the upgrade's gas, back to the system's at
//     K+1;
//   - the L2's system contracts the upgrade changed: each predeploy whose
//     implementation (its EIP-1967 slot) differs between K-1 and K.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/rpc"

	"github.com/WebOleg/settled/internal/disputegame"
)

// implementationSlot is the EIP-1967 slot a proxy keeps its implementation in.
var implementationSlot = common.HexToHash("0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc")

// predeploys are the L2's system contracts, 0x4200...0000 to 0x4200...00ff.
func predeploys() []common.Address {
	var out []common.Address
	for i := 0; i < 0x100; i++ {
		a := common.HexToAddress("0x4200000000000000000000000000000000000000")
		a[19] = byte(i)
		out = append(out, a)
	}
	return out
}

type block struct {
	Number       hexutil.Uint64 `json:"number"`
	Hash         common.Hash    `json:"hash"`
	Timestamp    hexutil.Uint64 `json:"timestamp"`
	GasLimit     hexutil.Uint64 `json:"gasLimit"`
	Transactions []struct {
		Type string          `json:"type"`
		From common.Address  `json:"from"`
		To   *common.Address `json:"to"`
		Hash common.Hash     `json:"hash"`
	} `json:"transactions"`
}

func main() {
	seqURL := flag.String("sequencer", "http://127.0.0.1:18545", "sequencer execution JSON-RPC on the L2")
	verURL := flag.String("l2", "http://127.0.0.1:28545", "verifier execution JSON-RPC on the L2")
	nodeURL := flag.String("node", "http://127.0.0.1:29545", "verifier op-node RPC")
	dir := flag.String("deployer-dir", ".devnet/l2/deployer", "files of the L2 deployment, written by make l2-up")
	wait := flag.Duration("wait", 40*time.Minute, "how long to wait for the activation block to be final")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), *wait+2*time.Minute)
	defer cancel()
	if err := run(ctx, *seqURL, *verURL, *nodeURL, *dir, *wait); err != nil {
		fmt.Fprintf(os.Stderr, "l2-fork-check: FAIL: %v\n", err)
		os.Exit(1)
	}
	fmt.Println("l2-fork-check: ok, Karst activated on both nodes at the scheduled block")
}

func run(ctx context.Context, seqURL, verURL, nodeURL, dir string, wait time.Duration) error {
	var rollupFile map[string]json.RawMessage
	if err := readJSON(filepath.Join(dir, "rollup.json"), &rollupFile); err != nil {
		return err
	}
	var karst *uint64
	if raw, ok := rollupFile["karst_time"]; ok {
		if err := json.Unmarshal(raw, &karst); err != nil {
			return fmt.Errorf("rollup.json karst_time: %w", err)
		}
	}
	var rollup disputegame.Rollup
	if err := readJSON(filepath.Join(dir, "rollup.json"), &rollup); err != nil {
		return err
	}
	var genesis struct {
		Config struct {
			KarstTime *uint64 `json:"karstTime"`
		} `json:"config"`
	}
	if err := readJSON(filepath.Join(dir, "genesis.json"), &genesis); err != nil {
		return err
	}
	switch {
	case karst == nil:
		return errors.New("rollup.json schedules no Karst")
	case genesis.Config.KarstTime == nil || *genesis.Config.KarstTime != *karst:
		return fmt.Errorf("op-node activates Karst at %d, op-reth at %v", *karst, genesis.Config.KarstTime)
	case *karst <= rollup.Genesis.L2Time:
		return fmt.Errorf("Karst is active from genesis (%d), not scheduled after it", *karst)
	}
	k, err := rollup.BlockAt(*karst)
	if err != nil {
		return fmt.Errorf("Karst at %d: %w", *karst, err)
	}
	fmt.Printf("scheduled        Karst at L2 time %d, %d s after genesis: block %d; op-node and op-reth agree\n",
		*karst, *karst-rollup.Genesis.L2Time, k)

	seq, err := rpc.DialContext(ctx, seqURL)
	if err != nil {
		return err
	}
	defer seq.Close()
	ver, err := rpc.DialContext(ctx, verURL)
	if err != nil {
		return err
	}
	defer ver.Close()
	node, err := rpc.DialContext(ctx, nodeURL)
	if err != nil {
		return err
	}
	defer node.Close()

	deadline := time.Now().Add(wait)
	next := time.Now()
	for {
		var status struct {
			Finalized struct {
				Number uint64 `json:"number"`
			} `json:"finalized_l2"`
			Unsafe struct {
				Number uint64 `json:"number"`
			} `json:"unsafe_l2"`
		}
		if err := node.CallContext(ctx, &status, "optimism_syncStatus"); err != nil {
			return fmt.Errorf("verifier sync status: %w", err)
		}
		if status.Finalized.Number > k {
			fmt.Printf("final            block %d is final on the verifier (finalized head %d)\n", k, status.Finalized.Number)
			break
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("block %d is not final after %s (finalized %d, unsafe %d)", k, wait, status.Finalized.Number, status.Unsafe.Number)
		}
		if !time.Now().Before(next) {
			fmt.Printf("waiting          for block %d to be final: unsafe %d, finalized %d\n", k, status.Unsafe.Number, status.Finalized.Number)
			next = time.Now().Add(time.Minute)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(10 * time.Second):
		}
	}

	get := func(c *rpc.Client, n uint64) (block, error) {
		var b block
		err := c.CallContext(ctx, &b, "eth_getBlockByNumber", hexutil.Uint64(n), true)
		return b, err
	}
	var blocks [3]block
	for i, n := range []uint64{k - 1, k, k + 1} {
		s, err := get(seq, n)
		if err != nil {
			return fmt.Errorf("sequencer block %d: %w", n, err)
		}
		v, err := get(ver, n)
		if err != nil {
			return fmt.Errorf("verifier block %d: %w", n, err)
		}
		if s.Hash != v.Hash {
			return fmt.Errorf("block %d: the sequencer has %s, the verifier %s", n, s.Hash, v.Hash)
		}
		blocks[i] = s
	}
	if uint64(blocks[0].Timestamp) >= *karst || uint64(blocks[1].Timestamp) != *karst {
		return fmt.Errorf("block %d has time %d, block %d time %d; Karst is at %d", k-1, blocks[0].Timestamp, k, blocks[1].Timestamp, *karst)
	}
	fmt.Printf("same blocks      %d, %d, %d on the sequencer and the verifier; %d at %s\n", k-1, k, k+1, k, time.Unix(int64(*karst), 0).UTC().Format(time.RFC3339))

	upgrades := 0
	for i, tx := range blocks[1].Transactions {
		if i == 0 || !strings.EqualFold(tx.Type, "0x7e") {
			continue // the L1 attributes deposit comes first in every block
		}
		upgrades++
	}
	if upgrades == 0 {
		return fmt.Errorf("block %d carries no deposit after the L1 attributes one: no upgrade transactions", k)
	}
	before, at, after := uint64(blocks[0].GasLimit), uint64(blocks[1].GasLimit), uint64(blocks[2].GasLimit)
	if at <= before || after != before {
		return fmt.Errorf("gas limit %d, %d, %d at blocks %d, %d, %d: want the upgrade's gas on %d alone", before, at, after, k-1, k, k+1, k)
	}
	fmt.Printf("upgrade txs      %d deposits after the L1 attributes one in block %d\n", upgrades, k)
	fmt.Printf("gas limit        %d, then %d (+%d for the upgrade), then %d again\n", before, at, at-before, after)

	changed := 0
	for _, a := range predeploys() {
		var was, is common.Hash
		if err := seq.CallContext(ctx, &was, "eth_getStorageAt", a, implementationSlot, hexutil.Uint64(k-1)); err != nil {
			return fmt.Errorf("implementation of %s at %d: %w", a, k-1, err)
		}
		if err := seq.CallContext(ctx, &is, "eth_getStorageAt", a, implementationSlot, hexutil.Uint64(k)); err != nil {
			return fmt.Errorf("implementation of %s at %d: %w", a, k, err)
		}
		if was != is {
			changed++
			fmt.Printf("upgraded         %s: implementation %s -> %s\n", a, common.BytesToAddress(was[12:]), common.BytesToAddress(is[12:]))
		}
	}
	if changed == 0 {
		return fmt.Errorf("no predeploy changed its implementation at block %d", k)
	}
	fmt.Printf("system contracts %d predeploys upgraded by the fork, the same on both nodes\n", changed)
	return nil
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		return fmt.Errorf("parse %s: %w", path, err)
	}
	return nil
}
