// Command egress-proxy is the devnet's egress proxy: Stripe's Smokescreen, run the way
// its README sets out for a client identity of one's own, with each client named by its
// address on the closed network (internal/egressrole, infra/egress/roles) in place of a
// client certificate, which the clients reaching it through HTTPS_PROXY cannot present.
// A client whose address has no role is refused. Its flags are Smokescreen's; the file
// of roles is SETTLED_EGRESS_ROLES, /config/roles by default.
package main

import (
	"log"
	"net/http"
	"os"

	"github.com/sirupsen/logrus"
	"github.com/stripe/smokescreen/cmd"
	"github.com/stripe/smokescreen/pkg/smokescreen"

	"github.com/WebOleg/settled/internal/egressrole"
)

func main() {
	path := os.Getenv("SETTLED_EGRESS_ROLES")
	if path == "" {
		path = "/config/roles"
	}
	f, err := os.Open(path)
	if err != nil {
		log.Fatal(err)
	}
	roles, err := egressrole.Parse(f)
	f.Close()
	if err != nil {
		log.Fatalf("%s: %v", path, err)
	}

	// JSON, as Smokescreen's own command logs: one object per line, which
	// scripts/lib/egress.sh reads.
	logger := logrus.New()
	logger.SetFormatter(&logrus.JSONFormatter{})
	conf, err := cmd.NewConfiguration(nil, logger)
	if err != nil {
		log.Fatal(err)
	}
	if conf == nil {
		os.Exit(1)
	}
	if conf.AllowMissingRole {
		log.Fatal("allow_missing_role must be false: a client with no role is refused")
	}
	conf.RoleFromRequest = func(req *http.Request) (string, error) {
		role, err := roles.Role(req.RemoteAddr)
		if err != nil {
			return "", smokescreen.MissingRoleError(err.Error())
		}
		return role, nil
	}
	smokescreen.StartWithConfig(conf, nil)
}
