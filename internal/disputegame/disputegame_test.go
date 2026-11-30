package disputegame

import (
	"errors"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"

	"github.com/WebOleg/settled/internal/outputroot"
)

func rollup() Rollup {
	var r Rollup
	r.BlockTime = 2
	r.L2ChainID = 420420
	r.Genesis.L2Time = 1795700188
	return r
}

func TestBlockAt(t *testing.T) {
	r := rollup()
	cases := map[uint64]uint64{1795700188: 0, 1795700190: 1, 1795700188 + 2*141: 141}
	for ts, want := range cases {
		got, err := r.BlockAt(ts)
		if err != nil || got != want {
			t.Errorf("BlockAt(%d) = %d, %v; want %d", ts, got, err, want)
		}
	}
}

func TestBlockAtRejectsOtherTimes(t *testing.T) {
	r := rollup()
	for _, ts := range []uint64{1795700187, 1795700189} {
		if _, err := r.BlockAt(ts); !errors.Is(err, ErrNotABlockTime) {
			t.Errorf("BlockAt(%d): got %v, want ErrNotABlockTime", ts, err)
		}
	}
	if _, err := (Rollup{}).BlockAt(0); err == nil {
		t.Error("a rollup config without a block time was accepted")
	}
}

func TestStatusName(t *testing.T) {
	if StatusName(DefenderWins) != "DEFENDER_WINS" || StatusName(9) != "status 9" {
		t.Fatal("unexpected status names")
	}
}

// The extra data of a super game hashes to the super root the game claims, as the
// game's initialize checks.
func TestSuperExtraDataHashesToTheSuperRoot(t *testing.T) {
	out := common.HexToHash("0x0102030405060708091011121314151617181920212223242526272829303132")
	data := SuperExtraData(1_700_000_000, 901, out)
	if len(data) != 1+8+64 {
		t.Fatalf("extra data is %d bytes, want 73", len(data))
	}
	want := outputroot.SuperV1(1_700_000_000, []outputroot.ChainOutput{{ChainID: 901, Output: out}})
	if got := crypto.Keccak256Hash(data); got != want {
		t.Fatalf("keccak256(extra data) = %s, want the super root %s", got, want)
	}
}
