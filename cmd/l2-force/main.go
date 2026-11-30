// Command l2-force moves ETH on the L2 without the sequencer, for the drill of a
// sequencer that will not take a user's transactions (scripts/drills/forced-tx.sh). The
// devnet user sends, on the L1, a call to OptimismPortal.depositTransaction that pays
// 0.01 ETH of its L2 balance to a new address, minting nothing. The sequencer must
// include every deposit within the sequencing window, and every node derives it from
// the L1, so it runs on the L2 whatever the sequencer's RPC accepts. It checks, each
// exactly:
//   - the L2 executes it as a deposit transaction (type 0x7e) from the user to the new
//     address, minting nothing, in one block;
//   - the new address holds exactly the amount, and the user holds exactly that less:
//     a deposit pays its L2 gas on the L1;
//   - the user's L2 nonce rose by one in that block, for the deposit itself, as the
//     OP Stack counts a deposit as its sender's transaction; a deposit carries no
//     signature and no node takes one over RPC: it reaches the L2 only from the L1;
//   - the block becomes safe on the verifier, which derives it from the L1 alone.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/ethereum/go-ethereum/rpc"

	"github.com/WebOleg/settled/internal/devkeys"
	"github.com/WebOleg/settled/internal/funding"
	"github.com/WebOleg/settled/internal/portal"
	"github.com/WebOleg/settled/internal/txsend"
)

const (
	mnemonicEnv = "SETTLED_DEVNET_MNEMONIC"
	// UserIndex is the devnet user, as in l2-deposit.
	UserIndex = 2
	// GasLimit is the L2 gas the deposit buys on the L1 for a plain transfer.
	GasLimit      = 100_000
	depositTxType = "0x7e"
)

// Amount is what is moved: 0.01 ETH.
var Amount = new(big.Int).Div(funding.Ether(1), big.NewInt(100))

func main() {
	l1URL := flag.String("l1", "http://127.0.0.1:8545", "L1 execution JSON-RPC")
	l2URL := flag.String("l2", "http://127.0.0.1:28545", "verifier execution JSON-RPC on the L2")
	nodeURL := flag.String("node", "http://127.0.0.1:29545", "verifier op-node RPC")
	dir := flag.String("deployer-dir", ".devnet/l2/deployer", "files of the L2 deployment, written by make l2-up")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Minute)
	defer cancel()
	if err := run(ctx, *l1URL, *l2URL, *nodeURL, *dir); err != nil {
		fmt.Fprintf(os.Stderr, "l2-force: FAIL: %v\n", err)
		os.Exit(1)
	}
	fmt.Println("l2-force: ok, moved on the L2 through the L1 alone")
}

func run(ctx context.Context, l1URL, l2URL, nodeURL, dir string) error {
	mnemonic := os.Getenv(mnemonicEnv)
	if mnemonic == "" {
		return fmt.Errorf("%s is not set", mnemonicEnv)
	}
	key, err := devkeys.FromMnemonic(mnemonic, UserIndex)
	if err != nil {
		return fmt.Errorf("derive the devnet user key: %w", err)
	}
	user := crypto.PubkeyToAddress(key.PublicKey)
	toKey, err := crypto.GenerateKey()
	if err != nil {
		return err
	}
	to := crypto.PubkeyToAddress(toKey.PublicKey)

	contracts := map[string]common.Address{}
	if err := readJSON(filepath.Join(dir, "l1-addresses.json"), &contracts); err != nil {
		return err
	}
	portalAddr := contracts["OptimismPortalProxy"]
	if portalAddr == (common.Address{}) {
		return errors.New("l1-addresses.json lacks OptimismPortalProxy")
	}

	l1, err := ethclient.DialContext(ctx, l1URL)
	if err != nil {
		return fmt.Errorf("connect to the L1: %w", err)
	}
	defer l1.Close()
	l2raw, err := rpc.DialContext(ctx, l2URL)
	if err != nil {
		return fmt.Errorf("connect to the L2: %w", err)
	}
	defer l2raw.Close()
	l2 := ethclient.NewClient(l2raw)
	node, err := rpc.DialContext(ctx, nodeURL)
	if err != nil {
		return fmt.Errorf("connect to op-node: %w", err)
	}
	defer node.Close()

	start, err := l2.BlockNumber(ctx)
	if err != nil {
		return err
	}
	at := new(big.Int).SetUint64(start)
	userBefore, err := l2.BalanceAt(ctx, user, at)
	if err != nil {
		return err
	}
	if userBefore.Cmp(Amount) < 0 {
		return fmt.Errorf("the user holds %s wei on the L2, less than %s", userBefore, Amount)
	}
	fmt.Printf("user             %s: %s ETH on the L2\n", user, funding.FormatEther(userBefore))
	fmt.Printf("to               %s, a new address\n", to)

	// The same call as a deposit, sent with no ETH: _value is then paid from the user's
	// own L2 balance, not minted.
	data, err := portal.Deposit(to, Amount, GasLimit)
	if err != nil {
		return err
	}
	sent := time.Now()
	receipt, err := txsend.Send(ctx, l1, key, portalAddr, new(big.Int), data)
	if err != nil {
		return fmt.Errorf("depositTransaction on the L1: %w", err)
	}
	fmt.Printf("L1               tx %s in L1 block %s: depositTransaction(to, %s wei, gas %d), nothing minted\n",
		receipt.TxHash, receipt.BlockNumber, Amount, GasLimit)

	block, err := waitForBalance(ctx, l2, to, Amount, start)
	if err != nil {
		return err
	}
	if err := checkDepositTx(ctx, l2raw, block, user, to, Amount); err != nil {
		return err
	}
	fmt.Printf("L2               block %d, %.0f s after the L1 call: a deposit transaction from the user, minting nothing\n",
		block, time.Since(sent).Seconds())

	b := new(big.Int).SetUint64(block)
	prev := new(big.Int).SetUint64(block - 1)
	before, err := l2.BalanceAt(ctx, user, prev)
	if err != nil {
		return err
	}
	after, err := l2.BalanceAt(ctx, user, b)
	if err != nil {
		return err
	}
	if d := new(big.Int).Sub(before, after); d.Cmp(Amount) != 0 {
		return fmt.Errorf("the user's L2 balance fell by %s wei in block %d, want exactly %s", d, block, Amount)
	}
	nonceBefore, err := l2.NonceAt(ctx, user, prev)
	if err != nil {
		return err
	}
	nonceAfter, err := l2.NonceAt(ctx, user, b)
	if err != nil {
		return err
	}
	if nonceAfter != nonceBefore+1 {
		return fmt.Errorf("the user's L2 nonce went from %d to %d in block %d, want one more, for the deposit", nonceBefore, nonceAfter, block)
	}
	fmt.Printf("balances         the user -%s wei, the new address +%s wei\n", Amount, Amount)
	fmt.Printf("nonce            the user's L2 nonce %d -> %d, for the deposit alone\n", nonceBefore, nonceAfter)

	safe, err := waitForSafe(ctx, node, block)
	if err != nil {
		return err
	}
	fmt.Printf("safe             block %d is safe on the verifier (safe head %d): derived from the L1\n", block, safe)
	return nil
}

// waitForBalance waits until addr holds want on the L2 and returns the first block in
// which it does.
func waitForBalance(ctx context.Context, l2 *ethclient.Client, addr common.Address, want *big.Int, from uint64) (uint64, error) {
	var head uint64
	for {
		n, err := l2.BlockNumber(ctx)
		if err != nil {
			return 0, err
		}
		b, err := l2.BalanceAt(ctx, addr, new(big.Int).SetUint64(n))
		if err != nil {
			return 0, err
		}
		if b.Cmp(want) == 0 {
			head = n
			break
		}
		if b.Cmp(want) > 0 {
			return 0, fmt.Errorf("the new address holds %s, more than %s", b, want)
		}
		select {
		case <-ctx.Done():
			return 0, fmt.Errorf("not executed on the L2: %w", ctx.Err())
		case <-time.After(2 * time.Second):
		}
	}
	lo, hi := from, head
	for hi-lo > 1 {
		mid := lo + (hi-lo)/2
		b, err := l2.BalanceAt(ctx, addr, new(big.Int).SetUint64(mid))
		if err != nil {
			return 0, err
		}
		if b.Cmp(want) == 0 {
			hi = mid
		} else {
			lo = mid
		}
	}
	return hi, nil
}

// checkDepositTx finds, in the L2 block, the deposit transaction from user to to and
// checks it minted nothing and moved amount.
func checkDepositTx(ctx context.Context, l2 *rpc.Client, number uint64, user, to common.Address, amount *big.Int) error {
	var block struct {
		Transactions []struct {
			Type  string          `json:"type"`
			From  common.Address  `json:"from"`
			To    *common.Address `json:"to"`
			Mint  *hexutil.Big    `json:"mint"`
			Value *hexutil.Big    `json:"value"`
		} `json:"transactions"`
	}
	if err := l2.CallContext(ctx, &block, "eth_getBlockByNumber", hexutil.Uint64(number), true); err != nil {
		return fmt.Errorf("read L2 block %d: %w", number, err)
	}
	for _, tx := range block.Transactions {
		if !strings.EqualFold(tx.Type, depositTxType) || tx.To == nil || *tx.To != to {
			continue
		}
		if tx.From != user {
			return fmt.Errorf("the deposit transaction in L2 block %d is from %s, not the user", number, tx.From)
		}
		if tx.Mint != nil && tx.Mint.ToInt().Sign() != 0 {
			return fmt.Errorf("the deposit transaction in L2 block %d mints %s", number, tx.Mint)
		}
		if tx.Value == nil || tx.Value.ToInt().Cmp(amount) != 0 {
			return fmt.Errorf("the deposit transaction in L2 block %d moves %v, want %s", number, tx.Value, amount)
		}
		return nil
	}
	return fmt.Errorf("L2 block %d has no deposit transaction to %s", number, to)
}

func waitForSafe(ctx context.Context, node *rpc.Client, number uint64) (uint64, error) {
	for {
		var status struct {
			SafeL2 struct {
				Number uint64 `json:"number"`
			} `json:"safe_l2"`
		}
		if err := node.CallContext(ctx, &status, "optimism_syncStatus"); err != nil {
			return 0, fmt.Errorf("read op-node sync status: %w", err)
		}
		if status.SafeL2.Number >= number {
			return status.SafeL2.Number, nil
		}
		select {
		case <-ctx.Done():
			return 0, fmt.Errorf("L2 block %d not safe in time: %w", number, ctx.Err())
		case <-time.After(3 * time.Second):
		}
	}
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
