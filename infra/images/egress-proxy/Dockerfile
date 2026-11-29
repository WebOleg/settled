# The egress proxy (cmd/egress-proxy). scripts/lib/egress.sh builds the program on this
# machine with the Go the repository pins and copies it in: the image is made with no
# step that reaches the network, since it is the only way out for the steps that do. It
# runs with no shell and no package manager, as an unprivileged user.
FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab
COPY egress-proxy /egress-proxy
ENTRYPOINT ["/egress-proxy"]
