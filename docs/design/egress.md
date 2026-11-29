# Egress

The containers that must reach the internet go through one proxy that knows each of
them by its role, lets each role through only to the hosts the repository lists for
it, and logs every connection. Where a bank or an exchange controls egress, a workload
has no route out of its own: it reaches the internet through a proxy that allows named
destinations per service and keeps a record of each connection. This is that, for the
devnet's containers that need it.

## How it is built

- `settled-egress` is a Docker network created with `--internal` on 10.250.0.0/24: a
  container on it has no route out of the machine, and no name outside the network
  resolves.
- The egress proxy is [cmd/egress-proxy](../../cmd/egress-proxy/main.go): Stripe's
  [Smokescreen](https://github.com/stripe/smokescreen) v1.0.1 as a library, run the way
  its README sets out for a client identity of one's own. It is the only container on
  both that network, at 10.250.0.2, and Docker's default one.
- A client is named by its address on the closed network
  ([internal/egressrole](../../internal/egressrole/egressrole.go)): the script that
  starts it gives it the address of its role in
  [infra/egress/roles](../../infra/egress/roles), and it cannot send from another, since
  it runs with every capability dropped. An address with no role is refused.
  Smokescreen's own way, a client certificate, is out of reach: Trivy and the registry
  reach a proxy through `HTTPS_PROXY`, which carries none.
- Each role's hosts are in [infra/egress/acl.yaml](../../infra/egress/acl.yaml), in
  `enforce` mode: a host not on the role's list is refused, and so is every host for
  a client with no role.
- [scripts/lib/egress.sh](../../scripts/lib/egress.sh) builds the program on this
  machine with the Go the repository pins and copies it into a distroless image, so
  the image is made with no step that reaches the network. It starts the proxy, and
  makes it again when its program or its configuration changes. The proxy runs with
  every capability dropped, a read-only root and no new privileges. `make check-vuln`
  scans its image with the images built here, and govulncheck its code with the module.
- Every image the repository builds is built on `settled-builder`, BuildKit in a
  container of its own on the closed network at the builder role's address
  (`egress_build_image`; `make bridge-up` and `make obs-up` name it for their compose
  builds). Each RUN step is given the proxy's address and has no other way out, so a
  step that fetches Go modules or Python packages goes through the proxy as the role
  `builder`. `make check-images` fails on an image built anywhere else.

| Role | Address | Container | Why it goes out |
|---|---|---|---|
| `builder` | 10.250.0.10 | BuildKit, the builder of every image built here | base images, Go modules and Python packages, for every step of a build |
| `trivy` | 10.250.0.11 | Trivy (`make check-vuln`) | its vulnerability database, and each image it scans, from the image's registry |
| `registry-cache` | 10.250.0.12 | `settled-registry`, the cluster's pull-through cache | Docker Hub's images for the cluster ([kubernetes.md](kubernetes.md)) |

## How the lists were made

The proxy first ran in `report` mode, which lets every connection through and logs
the host: Trivy downloaded its database and scanned images from Docker Hub, gcr.io,
ghcr.io and us-docker.pkg.dev through it, a cache fetched an image from Docker Hub, and
the builder built every image the repository builds.
The hosts each one reached are its list, with Docker Hub's second blob CDN
(`production.cloudflare.docker.com`) added, which Docker names for allowlists. Without
the proxy, Trivy on the network could not resolve its database's host.

## The record

Each connection leaves two log lines in the proxy, as JSON: `CANONICAL-PROXY-DECISION`
(the role, the host asked for, allowed or not, and why) and `CANONICAL-PROXY-CN-CLOSE`
(the address reached, bytes each way, duration). `make check-vuln` prints the decisions
of its run by role and fails on any refused connection.

## Shown by

| Claim | Shown by |
|---|---|
| A container on the network gets out only through the proxy | `make check-vuln` (Trivy runs there) and the step that brought the proxy in: Trivy without the proxy could not reach its database |
| Each role reaches only its own hosts | the step that brought the proxy in: the cache was refused Trivy's database host, and Trivy an image on quay.io |
| A client with no role is refused | the step that brought the proxy in, and `internal/egressrole`'s tests |
| The cache pulls through the proxy | `make k8s-up`, then a pull on the node |
| Every image built here is built behind the proxy | `make check-vuln` builds the images it scans there; the step that brought the builder in was refused a host off the builder's list; `make check-images` |

## Known limits

| Limit | Why it is accepted here |
|---|---|
| The cluster's node reaches the internet directly. | It pulls through the cache and nothing else, but its own network is not closed. |
| The Docker engine's own pulls (a container's image, a builder's) are this machine's. | They come from the host, not from a container; the images they fetch are pinned by digest. |
| The builder runs privileged. | That is how buildx runs BuildKit in a container. A privileged container could take another role's address, so the builder is trusted as far as the builds it runs: only the repository's own, from pinned base images and summed modules and packages. |
| A client is known by its address, not by a key. | A container with the capability to change its address could take another role's. Trivy and the cache run with every capability dropped; the builder is the exception above. |
