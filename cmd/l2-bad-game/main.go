// Command l2-bad-game makes a wrong proposal on purpose, for the drill of a proposer that
// lies (scripts/drills/bad-proposal.sh): with the proposer's own key, as a stolen key or
// a broken proposer would, it creates a dispute game of the respected type whose super
// root claims the verifier's safe L2 block with a wrong output root. The game resolves
// for the proposer at once, as every game of this type does, and would count as final
// after the registry's finality delay. It prints the game and the root it should have
// claimed. The proposer service must be stopped first: its key's nonces are shared.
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

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/ethereum/go-ethereum/rpc"

	"github.com/WebOleg/settled/internal/chaincall"
	"github.com/WebOleg/settled/internal/disputegame"
	"github.com/WebOleg/settled/internal/outputroot"
	"github.com/WebOleg/settled/internal/rolekeys"
	"github.com/WebOleg/settled/internal/txsend"
)

// GameType is the respected game type, SUPER_PERMISSIONED_CANNON.
const GameType = 5

const factoryABI = `[{"type":"function","name":"create","stateMutability":"payable","inputs":[
 {"name":"_gameType","type":"uint32"},{"name":"_rootClaim","type":"bytes32"},{"name":"_extraData","type":"bytes"}],
 "outputs":[{"name":"proxy_","type":"address"}]}]`

func main() {
	l1URL := flag.String("l1", "http://127.0.0.1:8545", "L1 execution JSON-RPC")
	l2URL := flag.String("l2", "http://127.0.0.1:28545", "verifier execution JSON-RPC on the L2")
	dir := flag.String("deployer-dir", ".devnet/l2/deployer", "files of the L2 deployment, written by make l2-up")
	keys := flag.String("keys", ".devnet/l2/keys", "role keys written by make l2-keys")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	if err := run(ctx, *l1URL, *l2URL, *dir, *keys); err != nil {
		fmt.Fprintf(os.Stderr, "l2-bad-game: FAIL: %v\n", err)
		os.Exit(1)
	}
	fmt.Println("l2-bad-game: ok, a wrong game is on the L1")
}

func run(ctx context.Context, l1URL, l2URL, dir, keys string) error {
	contracts := map[string]common.Address{}
	if err := readJSON(filepath.Join(dir, "l1-addresses.json"), &contracts); err != nil {
		return err
	}
	factory, ok := contracts["DisputeGameFactoryProxy"]
	if !ok {
		return errors.New("no DisputeGameFactoryProxy in l1-addresses.json")
	}
	var rollup disputegame.Rollup
	if err := readJSON(filepath.Join(dir, "rollup.json"), &rollup); err != nil {
		return err
	}
	key, err := rolekeys.Load(keys, rolekeys.Proposer)
	if err != nil {
		return err
	}
	proposer := crypto.PubkeyToAddress(key.PublicKey)

	l1, err := ethclient.DialContext(ctx, l1URL)
	if err != nil {
		return fmt.Errorf("connect to the L1: %w", err)
	}
	defer l1.Close()
	l2, err := rpc.DialContext(ctx, l2URL)
	if err != nil {
		return fmt.Errorf("connect to the L2: %w", err)
	}
	defer l2.Close()

	// The block: the verifier's safe head, a real L2 time later than any game's anchor.
	var safe struct {
		Number    hexutil.Uint64 `json:"number"`
		Timestamp hexutil.Uint64 `json:"timestamp"`
	}
	if err := l2.CallContext(ctx, &safe, "eth_getBlockByNumber", "safe", false); err != nil {
		return fmt.Errorf("read the verifier's safe block: %w", err)
	}
	out, err := disputegame.OutputAt(ctx, l2, uint64(safe.Number))
	if err != nil {
		return err
	}
	ts := uint64(safe.Timestamp)
	truth := rollup.SuperRoot(ts, out)
	// The lie: the right output root with its last byte changed.
	bad := out.Root
	bad[31] ^= 0xff
	extra := disputegame.SuperExtraData(ts, rollup.L2ChainID, bad)
	claim := outputroot.SuperV1(ts, []outputroot.ChainOutput{{ChainID: rollup.L2ChainID, Output: bad}})
	if crypto.Keccak256Hash(extra) != claim {
		return errors.New("the extra data does not hash to the claim")
	}

	bond, err := chaincall.Words(ctx, l1, factory, "initBonds(uint32)", chaincall.UintWord(GameType))
	if err != nil {
		return err
	}
	parsed, err := abi.JSON(strings.NewReader(factoryABI))
	if err != nil {
		return err
	}
	data, err := parsed.Pack("create", uint32(GameType), [32]byte(claim), extra)
	if err != nil {
		return err
	}
	before, err := disputegame.Count(ctx, l1, factory)
	if err != nil {
		return err
	}
	receipt, err := txsend.Send(ctx, l1, key, factory, chaincall.UintOf(bond[0]), data)
	if err != nil {
		return fmt.Errorf("create the game as the proposer %s: %w", proposer, err)
	}
	after, err := disputegame.Count(ctx, l1, factory)
	if err != nil {
		return err
	}
	if after != before+1 {
		return fmt.Errorf("the factory went from %d to %d games", before, after)
	}
	g, err := disputegame.Read(ctx, l1, factory, before)
	if err != nil {
		return err
	}
	if g.RootClaim != claim || g.Creator != proposer {
		return fmt.Errorf("game %d claims %s by %s, not the wrong root by the proposer", before, g.RootClaim, g.Creator)
	}
	registry, err := disputegame.Registry(ctx, l1, g.Proxy)
	if err != nil {
		return err
	}
	window, err := disputegame.ReadWindow(ctx, l1, registry, g.Proxy)
	if err != nil {
		return err
	}
	fmt.Printf("proposer key     %s, used outside the proposer service\n", proposer)
	fmt.Printf("game             %d at %s, L1 block %s, %s\n", before, g.Proxy, receipt.BlockNumber, disputegame.StatusName(g.Status))
	fmt.Printf("claims           L2 block %d (time %d): root %s\n", uint64(safe.Number), ts, claim)
	fmt.Printf("the chain's      root %s\n", truth)
	fmt.Printf("counts as final  from L1 time %d, %d s after it resolved, unless the guardian blacklists it\n", window.Closes(), window.FinalityDelay+1)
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
