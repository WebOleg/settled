// Command l2-kona-game drives the devnet's permissionless kona dispute game
// (docs/faultproofs/game.md). The deployment's games are super-root games; the
// permissionless one whose program is kona is SUPER_CANNON_KONA, type 9, played with
// kona-client's interop variant under cannon.
//
//	-register  as the DisputeGameFactory's owner, makes type 9 the deployment's
//	           SuperFaultDisputeGame with its arguments: the interop prestate kona-prestate
//	           built for this L2, the MIPS VM, the AnchorStateRegistry, the permissionless
//	           DelayedWETH and a zero chain id; and sets its bond. Nothing is sent for what
//	           is set already. The respected type stays 5: withdrawals are unchanged.
//	-attack    from an account that holds no role, funded by the devnet's first account,
//	           creates a game of type 9 whose super root claims the verifier's safe L2 block
//	           with a wrong output root, and records it in -game.
//	-watch     follows that game until it resolves: the challenger's counter to the root,
//	           then the resolution, which must be CHALLENGER_WINS.
//	-dispute   the game played to the VM: an account with no role posts the chain's true
//	           super root; another, the attacker, disputes it and keeps answering
//	           op-challenger, who defends it, with wrong claims down to the last level,
//	           across the split into the execution trace. op-challenger can only counter
//	           the attacker's last claim by step(): the MIPS VM on the L1 runs one
//	           instruction of kona-client from the absolute prestate. Then the game must
//	           resolve DEFENDER_WINS.
package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/ethereum/go-ethereum/rpc"

	"github.com/WebOleg/settled/internal/chaincall"
	"github.com/WebOleg/settled/internal/devkeys"
	"github.com/WebOleg/settled/internal/disputegame"
	"github.com/WebOleg/settled/internal/funding"
	"github.com/WebOleg/settled/internal/outputroot"
	"github.com/WebOleg/settled/internal/rolekeys"
	"github.com/WebOleg/settled/internal/txsend"
)

// GameType is SUPER_CANNON_KONA.
const GameType = 9

// RespectedGameType is the type withdrawals are proven against; registering type 9 must
// not change it.
const RespectedGameType = 5

// AttackerIndex is the devnet mnemonic's account that plays the attacker: it holds no
// role in the deployment.
const AttackerIndex = 9

const mnemonicEnv = "SETTLED_DEVNET_MNEMONIC"

// Bond is the bond of a type 9 game's root claim.
var Bond = new(big.Int).Div(funding.Ether(1), big.NewInt(10))

const factoryABI = `[
 {"type":"function","name":"setImplementation","stateMutability":"nonpayable","inputs":[
  {"name":"_gameType","type":"uint32"},{"name":"_impl","type":"address"},{"name":"_args","type":"bytes"}],"outputs":[]},
 {"type":"function","name":"setInitBond","stateMutability":"nonpayable","inputs":[
  {"name":"_gameType","type":"uint32"},{"name":"_initBond","type":"uint256"}],"outputs":[]},
 {"type":"function","name":"gameArgs","stateMutability":"view","inputs":[{"name":"","type":"uint32"}],
  "outputs":[{"name":"","type":"bytes"}]},
 {"type":"function","name":"create","stateMutability":"payable","inputs":[
  {"name":"_gameType","type":"uint32"},{"name":"_rootClaim","type":"bytes32"},{"name":"_extraData","type":"bytes"}],
  "outputs":[{"name":"proxy_","type":"address"}]}]`

// Record is what -attack writes and -watch reads.
type Record struct {
	Index    uint64         `json:"index"`
	Proxy    common.Address `json:"proxy"`
	Attacker common.Address `json:"attacker"`
	Claim    common.Hash    `json:"claim"`
	Truth    common.Hash    `json:"truth"`
	L2Block  uint64         `json:"l2Block"`
}

type env struct {
	l1        *ethclient.Client
	factory   common.Address
	contracts map[string]common.Address
	rollup    disputegame.Rollup
	keys      string
	factoryAB abi.ABI
}

func main() {
	register := flag.Bool("register", false, "register type 9 with the interop prestate")
	attack := flag.Bool("attack", false, "create a type 9 game with a wrong root")
	watch := flag.Bool("watch", false, "follow the game -attack created until it resolves")
	dispute := flag.Bool("dispute", false, "dispute a true root down to the VM's step")
	l1URL := flag.String("l1", "http://127.0.0.1:8545", "L1 execution JSON-RPC")
	l2URL := flag.String("l2", "http://127.0.0.1:28545", "verifier execution JSON-RPC on the L2")
	dir := flag.String("deployer-dir", ".devnet/l2/deployer", "files of the L2 deployment, written by make l2-up")
	keys := flag.String("keys", ".devnet/l2/keys", "role keys written by make l2-keys")
	prestate := flag.String("prestate", ".devnet/kona/prestate-interop.hash", "the interop prestate's hash, written by make kona-prestate")
	gameFile := flag.String("game", ".devnet/kona/game.json", "the game -attack creates and -watch follows")
	timeout := flag.Duration("timeout", 20*time.Minute, "time allowed")
	flag.Parse()

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	e, err := open(ctx, *l1URL, *dir, *keys)
	if err != nil {
		fail(err)
	}
	defer e.l1.Close()
	switch {
	case *register:
		err = e.register(ctx, *prestate)
	case *attack:
		err = e.attack(ctx, *l2URL, *gameFile)
	case *watch:
		err = e.watch(ctx, *gameFile)
	case *dispute:
		err = e.dispute(ctx, *l2URL)
	default:
		err = errors.New("one of -register, -attack, -watch, -dispute")
	}
	if err != nil {
		fail(err)
	}
}

func fail(err error) {
	fmt.Fprintf(os.Stderr, "l2-kona-game: FAIL: %v\n", err)
	os.Exit(1)
}

func open(ctx context.Context, l1URL, dir, keys string) (*env, error) {
	e := &env{keys: keys, contracts: map[string]common.Address{}}
	if err := readJSON(filepath.Join(dir, "l1-addresses.json"), &e.contracts); err != nil {
		return nil, err
	}
	var ok bool
	if e.factory, ok = e.contracts["DisputeGameFactoryProxy"]; !ok {
		return nil, errors.New("no DisputeGameFactoryProxy in l1-addresses.json")
	}
	if err := readJSON(filepath.Join(dir, "rollup.json"), &e.rollup); err != nil {
		return nil, err
	}
	parsed, err := abi.JSON(strings.NewReader(factoryABI))
	if err != nil {
		return nil, err
	}
	e.factoryAB = parsed
	if e.l1, err = ethclient.DialContext(ctx, l1URL); err != nil {
		return nil, fmt.Errorf("connect to the L1: %w", err)
	}
	return e, nil
}

func (e *env) address(name string) (common.Address, error) {
	a, ok := e.contracts[name]
	if !ok || a == (common.Address{}) {
		return common.Address{}, fmt.Errorf("no %s in l1-addresses.json", name)
	}
	return a, nil
}

// args are the type's game arguments: prestate, VM, registry, WETH, and a chain id
// that super-root games require to be zero (124 bytes).
func (e *env) args(prestate common.Hash) ([]byte, error) {
	vm, err := e.address("MipsImpl")
	if err != nil {
		return nil, err
	}
	asr, err := e.address("AnchorStateRegistryProxy")
	if err != nil {
		return nil, err
	}
	weth, err := e.address("DelayedWethPermissionlessGameProxy")
	if err != nil {
		return nil, err
	}
	b := make([]byte, 0, 124)
	b = append(b, prestate[:]...)
	b = append(b, vm[:]...)
	b = append(b, asr[:]...)
	b = append(b, weth[:]...)
	b = append(b, make([]byte, 32)...)
	return b, nil
}

func (e *env) gameArgs(ctx context.Context) ([]byte, error) {
	data, err := e.factoryAB.Pack("gameArgs", uint32(GameType))
	if err != nil {
		return nil, err
	}
	out, err := e.l1.CallContract(ctx, ethereum.CallMsg{To: &e.factory, Data: data}, nil)
	if err != nil {
		return nil, fmt.Errorf("gameArgs(%d): %w", GameType, err)
	}
	vals, err := e.factoryAB.Unpack("gameArgs", out)
	if err != nil {
		return nil, err
	}
	b, ok := vals[0].([]byte)
	if !ok {
		return nil, errors.New("gameArgs: not bytes")
	}
	return b, nil
}

func (e *env) word(ctx context.Context, to common.Address, sig string, args ...common.Hash) (common.Hash, error) {
	ws, err := chaincall.Words(ctx, e.l1, to, sig, args...)
	if err != nil {
		return common.Hash{}, err
	}
	return ws[0], nil
}

// ownerKey is the key of the role that owns the factory.
func (e *env) ownerKey(ctx context.Context) (*ecdsa.PrivateKey, rolekeys.Role, error) {
	w, err := chaincall.Word(ctx, e.l1, e.factory, "owner()")
	if err != nil {
		return nil, "", err
	}
	owner, err := chaincall.AddressOf(w)
	if err != nil {
		return nil, "", err
	}
	var entries []rolekeys.Entry
	if err := readJSON(filepath.Join(e.keys, rolekeys.AddressesFile), &entries); err != nil {
		return nil, "", err
	}
	for _, en := range entries {
		if en.Address == owner {
			key, err := rolekeys.Load(e.keys, en.Role)
			return key, en.Role, err
		}
	}
	return nil, "", fmt.Errorf("the factory's owner %s is none of the roles in %s", owner, e.keys)
}

func (e *env) register(ctx context.Context, prestateFile string) error {
	raw, err := os.ReadFile(prestateFile)
	if err != nil {
		return fmt.Errorf("read the interop prestate (make kona-prestate): %w", err)
	}
	s := strings.TrimSpace(string(raw))
	if len(s) != 66 || !strings.HasPrefix(s, "0x") {
		return fmt.Errorf("%s holds no 32-byte hash: %q", prestateFile, s)
	}
	prestate := common.HexToHash(s)
	impl, err := e.address("SuperFaultDisputeGameImpl")
	if err != nil {
		return err
	}
	want, err := e.args(prestate)
	if err != nil {
		return err
	}
	key, role, err := e.ownerKey(ctx)
	if err != nil {
		return err
	}
	fmt.Printf("factory          %s, owned by the %s\n", e.factory, role)

	w, err := e.word(ctx, e.factory, "gameImpls(uint32)", chaincall.UintWord(GameType))
	if err != nil {
		return err
	}
	have, err := chaincall.AddressOf(w)
	if err != nil {
		return err
	}
	haveArgs, err := e.gameArgs(ctx)
	if err != nil {
		return err
	}
	if have == impl && bytes.Equal(haveArgs, want) {
		fmt.Printf("type %d          already %s with these arguments\n", GameType, impl)
	} else {
		data, err := e.factoryAB.Pack("setImplementation", uint32(GameType), impl, want)
		if err != nil {
			return err
		}
		r, err := txsend.Send(ctx, e.l1, key, e.factory, new(big.Int), data)
		if err != nil {
			return fmt.Errorf("setImplementation: %w", err)
		}
		fmt.Printf("type %d          set to %s, L1 block %s\n", GameType, impl, r.BlockNumber)
	}
	bw, err := e.word(ctx, e.factory, "initBonds(uint32)", chaincall.UintWord(GameType))
	if err != nil {
		return err
	}
	if chaincall.UintOf(bw).Cmp(Bond) != 0 {
		data, err := e.factoryAB.Pack("setInitBond", uint32(GameType), Bond)
		if err != nil {
			return err
		}
		if _, err := txsend.Send(ctx, e.l1, key, e.factory, new(big.Int), data); err != nil {
			return fmt.Errorf("setInitBond: %w", err)
		}
	}

	// What the factory now holds, read back.
	w, err = e.word(ctx, e.factory, "gameImpls(uint32)", chaincall.UintWord(GameType))
	if err != nil {
		return err
	}
	if have, err = chaincall.AddressOf(w); err != nil || have != impl {
		return fmt.Errorf("the factory holds %s for type %d, not %s (%v)", have, GameType, impl, err)
	}
	if haveArgs, err = e.gameArgs(ctx); err != nil || !bytes.Equal(haveArgs, want) {
		return fmt.Errorf("the factory holds other arguments for type %d (%v)", GameType, err)
	}
	if bw, err = e.word(ctx, e.factory, "initBonds(uint32)", chaincall.UintWord(GameType)); err != nil || chaincall.UintOf(bw).Cmp(Bond) != 0 {
		return fmt.Errorf("the factory holds another bond for type %d (%v)", GameType, err)
	}
	asr, _ := e.address("AnchorStateRegistryProxy")
	rw, err := chaincall.Word(ctx, e.l1, asr, "respectedGameType()")
	if err != nil {
		return err
	}
	if chaincall.UintOf(rw).Uint64() != RespectedGameType {
		return fmt.Errorf("the respected game type is %s, not %d", chaincall.UintOf(rw), RespectedGameType)
	}
	fmt.Printf("prestate         %s (kona-client, interop variant)\n", prestate)
	fmt.Printf("arguments        MIPS %s, registry %s, WETH %s\n", e.contracts["MipsImpl"], asr, e.contracts["DelayedWethPermissionlessGameProxy"])
	fmt.Printf("bond             %s ETH; the respected type is still %d\n", funding.FormatEther(Bond), RespectedGameType)
	fmt.Println("l2-kona-game: ok, type 9 registered")
	return nil
}

func (e *env) attack(ctx context.Context, l2URL, gameFile string) error {
	mnemonic := os.Getenv(mnemonicEnv)
	if mnemonic == "" {
		return fmt.Errorf("%s is not set", mnemonicEnv)
	}
	funder, err := devkeys.FromMnemonic(mnemonic, 0)
	if err != nil {
		return err
	}
	key, err := devkeys.FromMnemonic(mnemonic, AttackerIndex)
	if err != nil {
		return err
	}
	attacker := crypto.PubkeyToAddress(key.PublicKey)
	if _, err := funding.TopUp(ctx, e.l1, funder, []funding.Target{{Name: "attacker", Address: attacker, Balance: funding.Ether(2)}}); err != nil {
		return fmt.Errorf("fund the attacker: %w", err)
	}

	l2, err := rpc.DialContext(ctx, l2URL)
	if err != nil {
		return fmt.Errorf("connect to the L2: %w", err)
	}
	defer l2.Close()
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
	truth := e.rollup.SuperRoot(ts, out)
	bad := out.Root
	bad[31] ^= 0xff
	extra := disputegame.SuperExtraData(ts, e.rollup.L2ChainID, bad)
	claim := outputroot.SuperV1(ts, []outputroot.ChainOutput{{ChainID: e.rollup.L2ChainID, Output: bad}})
	if crypto.Keccak256Hash(extra) != claim {
		return errors.New("the extra data does not hash to the claim")
	}
	bw, err := e.word(ctx, e.factory, "initBonds(uint32)", chaincall.UintWord(GameType))
	if err != nil {
		return err
	}
	bond := chaincall.UintOf(bw)
	if bond.Sign() == 0 {
		return fmt.Errorf("type %d has no bond: run -register first", GameType)
	}
	data, err := e.factoryAB.Pack("create", uint32(GameType), [32]byte(claim), extra)
	if err != nil {
		return err
	}
	before, err := disputegame.Count(ctx, e.l1, e.factory)
	if err != nil {
		return err
	}
	receipt, err := txsend.Send(ctx, e.l1, key, e.factory, bond, data)
	if err != nil {
		return fmt.Errorf("create the game: %w", err)
	}
	g, err := disputegame.Read(ctx, e.l1, e.factory, before)
	if err != nil {
		return err
	}
	if g.Type != GameType || g.RootClaim != claim || g.Creator != attacker {
		return fmt.Errorf("game %d is type %d claiming %s by %s, not the attacker's", before, g.Type, g.RootClaim, g.Creator)
	}
	rec := Record{Index: before, Proxy: g.Proxy, Attacker: attacker, Claim: claim, Truth: truth, L2Block: uint64(safe.Number)}
	b, err := json.MarshalIndent(rec, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(gameFile), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(gameFile, append(b, '\n'), 0o644); err != nil {
		return err
	}
	fmt.Printf("attacker         %s, no role in the deployment, bond %s ETH\n", attacker, funding.FormatEther(bond))
	fmt.Printf("game             %d at %s, type %d, L1 block %s\n", before, g.Proxy, GameType, receipt.BlockNumber)
	fmt.Printf("claims           L2 block %d (time %d): root %s\n", uint64(safe.Number), ts, claim)
	fmt.Printf("the chain's      root %s\n", truth)
	fmt.Println("l2-kona-game: ok, a wrong game of type 9 is on the L1")
	return nil
}

// claim is one entry of the game's claimData.
type claim struct {
	parent      uint64
	counteredBy common.Address
	claimant    common.Address
	value       common.Hash
	position    *big.Int
}

// depth is the claim's depth in the game tree: its generalized index's bit length less one.
func (c claim) depth() int { return c.position.BitLen() - 1 }

func (e *env) claims(ctx context.Context, game common.Address) ([]claim, error) {
	w, err := chaincall.Word(ctx, e.l1, game, "claimDataLen()")
	if err != nil {
		return nil, err
	}
	n := chaincall.UintOf(w).Uint64()
	out := make([]claim, 0, n)
	for i := uint64(0); i < n; i++ {
		ws, err := chaincall.Words(ctx, e.l1, game, "claimData(uint256)", chaincall.UintWord(i))
		if err != nil {
			return nil, err
		}
		if len(ws) < 7 {
			return nil, fmt.Errorf("claimData(%d) returned %d words", i, len(ws))
		}
		c := claim{parent: chaincall.UintOf(ws[0]).Uint64(), value: ws[4], position: chaincall.UintOf(ws[5])}
		if c.counteredBy, err = chaincall.AddressOf(ws[1]); err != nil {
			return nil, err
		}
		if c.claimant, err = chaincall.AddressOf(ws[2]); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, nil
}

func (e *env) watch(ctx context.Context, gameFile string) error {
	var rec Record
	if err := readJSON(gameFile, &rec); err != nil {
		return err
	}
	challengerKey, err := rolekeys.Load(e.keys, rolekeys.Challenger)
	if err != nil {
		return err
	}
	challenger := crypto.PubkeyToAddress(challengerKey.PublicKey)
	start := time.Now()
	seen := 0
	for {
		cs, err := e.claims(ctx, rec.Proxy)
		if err != nil {
			return err
		}
		for ; seen < len(cs); seen++ {
			c := cs[seen]
			who := "someone else"
			switch c.claimant {
			case rec.Attacker:
				who = "the attacker"
			case challenger:
				who = "the challenger"
			}
			if seen == 0 {
				fmt.Printf("claim 0          the root %s, by %s\n", c.value, who)
				continue
			}
			fmt.Printf("claim %-10d by %s, against claim %d, %d s after the watch began\n", seen, who, c.parent, int(time.Since(start).Seconds()))
		}
		sw, err := chaincall.Word(ctx, e.l1, rec.Proxy, "status()")
		if err != nil {
			return err
		}
		if st := chaincall.UintOf(sw).Uint64(); st != disputegame.InProgress {
			if st != disputegame.ChallengerWins {
				return fmt.Errorf("game %d resolved %s", rec.Index, disputegame.StatusName(st))
			}
			if len(cs) < 2 || cs[1].claimant != challenger || cs[1].parent != 0 {
				return errors.New("the game resolved without the challenger's counter to its root")
			}
			if cs[0].counteredBy != challenger {
				return fmt.Errorf("the root counts as countered by %s, not the challenger", cs[0].counteredBy)
			}
			fmt.Printf("resolved         %s, %d s after the watch began: the wrong root lost to the challenger %s\n",
				disputegame.StatusName(st), int(time.Since(start).Seconds()), challenger)
			fmt.Println("l2-kona-game: ok, the challenger won")
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("game %d still in progress after %s, %d claims", rec.Index, time.Since(start).Round(time.Second), len(cs))
		case <-time.After(6 * time.Second):
		}
	}
}

// DefenderIndex is the devnet mnemonic's account that posts the true root in -dispute: it
// holds no role either.
const DefenderIndex = 8

const gameABI = `[
 {"type":"function","name":"attack","stateMutability":"payable","inputs":[
  {"name":"_disputed","type":"bytes32"},{"name":"_parentIndex","type":"uint256"},{"name":"_claim","type":"bytes32"}],"outputs":[]}]`

// dispute plays -dispute.
func (e *env) dispute(ctx context.Context, l2URL string) error {
	mnemonic := os.Getenv(mnemonicEnv)
	if mnemonic == "" {
		return fmt.Errorf("%s is not set", mnemonicEnv)
	}
	funder, err := devkeys.FromMnemonic(mnemonic, 0)
	if err != nil {
		return err
	}
	defenderKey, err := devkeys.FromMnemonic(mnemonic, DefenderIndex)
	if err != nil {
		return err
	}
	attackerKey, err := devkeys.FromMnemonic(mnemonic, AttackerIndex)
	if err != nil {
		return err
	}
	challengerKey, err := rolekeys.Load(e.keys, rolekeys.Challenger)
	if err != nil {
		return err
	}
	defender := crypto.PubkeyToAddress(defenderKey.PublicKey)
	attacker := crypto.PubkeyToAddress(attackerKey.PublicKey)
	challenger := crypto.PubkeyToAddress(challengerKey.PublicKey)
	// Bonds grow with depth, to 60 ETH at the deepest level: each side posts half the levels.
	if _, err := funding.TopUp(ctx, e.l1, funder, []funding.Target{
		{Name: "defender", Address: defender, Balance: funding.Ether(2)},
		{Name: "attacker", Address: attacker, Balance: funding.Ether(1000)},
		{Name: "challenger", Address: challenger, Balance: funding.Ether(1000)},
	}); err != nil {
		return fmt.Errorf("fund the players: %w", err)
	}

	// The true root, at the verifier's safe block.
	l2, err := rpc.DialContext(ctx, l2URL)
	if err != nil {
		return fmt.Errorf("connect to the L2: %w", err)
	}
	defer l2.Close()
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
	truth := e.rollup.SuperRoot(ts, out)
	extra := disputegame.SuperExtraData(ts, e.rollup.L2ChainID, out.Root)
	if crypto.Keccak256Hash(extra) != truth {
		return errors.New("the extra data does not hash to the root")
	}
	bw, err := e.word(ctx, e.factory, "initBonds(uint32)", chaincall.UintWord(GameType))
	if err != nil {
		return err
	}
	data, err := e.factoryAB.Pack("create", uint32(GameType), [32]byte(truth), extra)
	if err != nil {
		return err
	}
	index, err := disputegame.Count(ctx, e.l1, e.factory)
	if err != nil {
		return err
	}
	if _, err := txsend.Send(ctx, e.l1, defenderKey, e.factory, chaincall.UintOf(bw), data); err != nil {
		return fmt.Errorf("create the game: %w", err)
	}
	g, err := disputegame.Read(ctx, e.l1, e.factory, index)
	if err != nil {
		return err
	}
	if g.Type != GameType || g.RootClaim != truth || g.Creator != defender {
		return fmt.Errorf("game %d is not the defender's true root", index)
	}
	game := g.Proxy
	maxW, err := chaincall.Word(ctx, e.l1, game, "maxGameDepth()")
	if err != nil {
		return err
	}
	splitW, err := chaincall.Word(ctx, e.l1, game, "splitDepth()")
	if err != nil {
		return err
	}
	maxDepth, split := int(chaincall.UintOf(maxW).Int64()), int(chaincall.UintOf(splitW).Int64())
	fmt.Printf("game             %d at %s: the true root %s of L2 block %d, by %s (no role)\n", index, game, truth, uint64(safe.Number), defender)
	fmt.Printf("depths           super roots down to %d, the execution trace from %d to %d\n", split, split+1, maxDepth)

	parsed, err := abi.JSON(strings.NewReader(gameABI))
	if err != nil {
		return err
	}
	start := time.Now()
	since := func() int { return int(time.Since(start).Seconds()) }
	var leaf uint64
	for {
		cs, err := e.claims(ctx, game)
		if err != nil {
			return err
		}
		last := uint64(len(cs) - 1)
		c := cs[last]
		switch {
		case c.claimant == attacker && c.depth() == maxDepth:
			leaf = last
		case c.claimant == attacker:
			// Waiting for the challenger.
		case c.depth() < maxDepth && (last == 0 || c.claimant == challenger):
			// The attacker's answer: a wrong claim one level down, against the last one. Its
			// first claim of the execution trace says the VM found the transition invalid.
			pos := new(big.Int).Lsh(c.position, 1)
			bogus := crypto.Keccak256Hash(attacker[:], pos.Bytes())
			if pos.BitLen()-1 == split+1 {
				bogus[0] = 1
			}
			bondW, err := chaincall.Words(ctx, e.l1, game, "getRequiredBond(uint128)", common.BigToHash(pos))
			if err != nil {
				return err
			}
			mv, err := parsed.Pack("attack", [32]byte(c.value), new(big.Int).SetUint64(last), [32]byte(bogus))
			if err != nil {
				return err
			}
			if _, err := txsend.Send(ctx, e.l1, attackerKey, game, chaincall.UintOf(bondW[0]), mv); err != nil {
				return fmt.Errorf("the attacker's move at depth %d: %w", pos.BitLen()-1, err)
			}
			who := "the challenger"
			if last == 0 {
				who = "the root"
			}
			if d := pos.BitLen() - 1; d == 1 || d == split || d == split+1 || d == maxDepth || d%10 == 0 {
				fmt.Printf("depth %-10d the attacker against %s, bond %s ETH, %d s in\n", d, who, funding.FormatEther(chaincall.UintOf(bondW[0])), since())
			}
		default:
			return fmt.Errorf("claim %d at depth %d by %s is no move of this game's two players", last, c.depth(), c.claimant)
		}
		if leaf != 0 {
			break
		}
		sw, err := chaincall.Word(ctx, e.l1, game, "status()")
		if err != nil {
			return err
		}
		if st := chaincall.UintOf(sw).Uint64(); st != disputegame.InProgress {
			return fmt.Errorf("the game resolved %s before the last level, %d s in", disputegame.StatusName(st), since())
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("the game is at depth %d after %d s", c.depth(), since())
		case <-time.After(3 * time.Second):
		}
	}
	fmt.Printf("last level       the attacker's claim %d at depth %d, %d s in; only step() counters it\n", leaf, maxDepth, since())

	// The challenger's step: the leaf countered with no claim under it.
	for {
		cs, err := e.claims(ctx, game)
		if err != nil {
			return err
		}
		if cs[leaf].counteredBy != (common.Address{}) {
			for _, c := range cs {
				if c.parent == leaf && c.position.Cmp(cs[leaf].position) != 0 {
					return fmt.Errorf("the last level has a claim under it")
				}
			}
			if cs[leaf].counteredBy != challenger {
				return fmt.Errorf("the last level was countered by %s, not the challenger", cs[leaf].counteredBy)
			}
			fmt.Printf("step             the challenger countered it by step(), %d s in: the MIPS VM ran kona-client's instruction on the L1\n", since())
			break
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("no step against the last level after %d s", since())
		case <-time.After(5 * time.Second):
		}
	}
	for {
		sw, err := chaincall.Word(ctx, e.l1, game, "status()")
		if err != nil {
			return err
		}
		if st := chaincall.UintOf(sw).Uint64(); st != disputegame.InProgress {
			if st != disputegame.DefenderWins {
				return fmt.Errorf("the game resolved %s", disputegame.StatusName(st))
			}
			fmt.Printf("resolved         DEFENDER_WINS, %d s in: the true root stands\n", since())
			fmt.Println("l2-kona-game: ok, the dispute went down to the VM's step and the truth won")
			return nil
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("the game is still in progress %d s in", since())
		case <-time.After(6 * time.Second):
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
