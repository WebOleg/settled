#!/usr/bin/env bash
# Starts the egress proxy and the builder behind it (scripts/lib/egress.sh) for the
# compose builds of make bridge-up and make obs-up, which name the builder and pass the
# proxy to each RUN step (infra/bridge/compose.yaml, infra/observability/compose.yaml).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
# shellcheck source=scripts/lib/egress.sh
. scripts/lib/egress.sh
egress_builder_up
