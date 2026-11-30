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
  resolves. Docker chooses an address itself (for a cluster node) only from the upper
  half, 10.250.0.128/25; the proxy and every role have fixed addresses in the lower
  half, so no container can be given a role's address by chance. A container already
  at a role's address stops the start of the one that should have it.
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
- Every image the repository builds is built on `settled-builder`: BuildKit's rootless
  image in a container of its own on the closed network at the builder role's address,
  started by `egress.sh`, which buildx reaches through `docker exec` (its remote
  driver), with no port (`egress_build_image`; `egress_push_image` pushes what
  `make bridge-up` and `make obs-up` build, with BuildKit's SBOM and provenance, to
  the cluster's internal registry, `settled-registry-local` at 10.250.0.3, which has no
  role and never goes out, and which the builder reaches directly on the closed
  network, as its configuration names it, [buildkitd.toml](../../infra/egress/buildkitd.toml)). Each RUN step is given the proxy's address and has no other
  way out, so a step that fetches Go modules or Python packages goes through the proxy
  as the role `builder`. `make check-images` fails on an image built anywhere else.
- The builder is not privileged: it runs as an unprivileged user (uid 1000) with no
  effective capability, in a user namespace of its own, with NET_ADMIN and NET_RAW
  dropped, so it cannot change its address; asked to, it was refused. Of the three
  confinements BuildKit's documentation turns off for a rootless builder, only Docker's
  default seccomp profile is off, since it refuses the user namespace the builder makes;
  the masked system paths stay as Docker sets them.
- Where Docker uses AppArmor (CI's Ubuntu 24.04; not Docker Desktop on a Mac), the
  builder runs under a profile of its own,
  [infra/egress/buildkitd.apparmor](../../infra/egress/buildkitd.apparmor): Docker's
  default profile with the builder's user namespace and the mounts it makes inside it
  allowed, everything else that profile denies still denied. CI loads it before its
  checks. Tried on CI's runner with a RUN step: under Docker's default profile the
  builder does not start (the mount is denied); with AppArmor off it does not start
  either, since the kernel then refuses the user namespace
  (`kernel.apparmor_restrict_unprivileged_userns=1`); under this profile it starts and
  builds, with no effective capability.

| Role | Address | Container | Why it goes out |
|---|---|---|---|
| `builder` | 10.250.0.10 | BuildKit, the builder of every image built here | base images, Go modules and Python packages, for every step of a build |
| `trivy` | 10.250.0.11 | Trivy (`make check-vuln`) | its vulnerability database, and each image it scans, from the image's registry |
| `registry-cache` | 10.250.0.12 | `settled-registry`, the cluster's pull-through cache | Docker Hub's images, promoted from it into the cluster's internal registry ([kubernetes.md](kubernetes.md)) |
| `registry-cache-gar` | 10.250.0.13 | `settled-registry-gar`, the cluster's cache of Google's Artifact Registry | the OP Stack's images, from `us-docker.pkg.dev` only |
| `registry-cache-ghcr` | 10.250.0.14 | `settled-registry-ghcr`, the cluster's cache of GitHub's registry | policy-controller's image, from `ghcr.io` and the host it sends blobs from |

## How the lists were made

The proxy first ran in `report` mode, which lets every connection through and logs
the host: Trivy downloaded its database and scanned images from Docker Hub, gcr.io,
ghcr.io and us-docker.pkg.dev through it, a cache fetched an image from Docker Hub, and
the builder built every image the repository builds.
The hosts each one reached are its list, with Docker Hub's second blob CDN
(`production.cloudflare.docker.com`) added, which Docker names for allowlists. Without
the proxy, Trivy on the network could not resolve its database's host.
In CI, Docker Hub sent the builder for a blob not to a CDN but to its S3 bucket in AWS
us-east-1 (`docker-images-prod.s3.dualstack.us-east-1.amazonaws.com`, a signed URL),
which it does for clients in the cloud; the proxy refused it and the build failed. That
bucket's host, and only it, is on the list of each role that pulls from Docker Hub. A
wildcard such as `*.amazonaws.com` would let a role reach any bucket in AWS; should
Docker Hub send a client to another region's bucket, the proxy refuses it by name and
it is added the same way.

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
| The caches pull through the proxy | `make up`: every third-party image is promoted from its cache |
| Every image built here is built behind the proxy | `make check-vuln` builds the images it scans there; a RUN step that asked for a host off the builder's list was refused; `make check-images` |
| The builder cannot take another address | the step that made it rootless: changing or adding an address was refused |

## Known limits

| Limit | Why it is accepted here |
|---|---|
| The Docker engine pulls the images it runs from the host. | Something must fetch the proxy's own image, so the engine's pulls cannot go through the proxy: they are the host's, the machine the devnet runs on, whose own egress is its administrator's. Every image is pinned by digest, and those whose makers sign them are checked against the makers' identities (`make check-vuln`). |
| The builder runs without Docker's default seccomp profile. | That profile refuses the user namespace rootless BuildKit needs; the builder runs with no capability, as an unprivileged user, on the closed network, and only the repository's builds run on it. |
| Where Docker uses AppArmor, the builder's profile allows mounts. | Rootless BuildKit mounts inside its own user namespace; the profile allows that and the namespace, and keeps every other denial of Docker's default profile. A host whose Docker uses AppArmor loads it once (`sudo apparmor_parser -r -W infra/egress/buildkitd.apparmor`); `egress.sh` says so if it is missing. |
| A client is known by its address, not by a key. | A container with NET_ADMIN could take another role's address; every client runs without it, and the builder was shown refused when it tried. |
