package egressrole

import (
	"strings"
	"testing"
)

func TestRole_eachListedAddressHasItsRole(t *testing.T) {
	r, err := Parse(strings.NewReader("# the devnet's clients\n\n10.250.0.11 trivy\n10.250.0.12   registry-cache\n"))
	if err != nil {
		t.Fatal(err)
	}
	for addr, want := range map[string]string{
		"10.250.0.11:41234":          "trivy",
		"10.250.0.12:5000":           "registry-cache",
		"[::ffff:10.250.0.11]:40000": "trivy",
	} {
		got, err := r.Role(addr)
		if err != nil || got != want {
			t.Errorf("Role(%q) = %q, %v; want %q", addr, got, err, want)
		}
	}
}

func TestRole_anAddressNotListedHasNone(t *testing.T) {
	r, err := Parse(strings.NewReader("10.250.0.11 trivy\n"))
	if err != nil {
		t.Fatal(err)
	}
	for _, addr := range []string{"10.250.0.99:1234", "10.250.0.1:80", "nonsense", "host:1"} {
		if role, err := r.Role(addr); err == nil {
			t.Errorf("Role(%q) = %q, want an error", addr, role)
		}
	}
}

func TestParse_refusesWhatIsNotAList(t *testing.T) {
	for name, in := range map[string]string{
		"empty":            "# nothing\n",
		"one field":        "10.250.0.11\n",
		"three fields":     "10.250.0.11 trivy extra\n",
		"bad address":      "10.250.0.300 trivy\n",
		"bad role":         "10.250.0.11 Trivy\n",
		"address twice":    "10.250.0.11 trivy\n10.250.0.11 registry-cache\n",
		"mapped duplicate": "10.250.0.11 trivy\n::ffff:10.250.0.11 builder\n",
	} {
		if _, err := Parse(strings.NewReader(in)); err == nil {
			t.Errorf("%s: Parse accepted %q", name, in)
		}
	}
}
