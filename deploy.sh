#!/bin/sh

# e.g. `PulumiWebServer/Nix`, the directory holding the Nix flake that you want on the remote machine.
# Appropriate `networking.nix`, `hardware-configuration.nix`, and `ssh-keys.json` files, as output
# by the `pulumi up` command, will end up written to this folder.
NIX_FLAKE="$1"

if [ ! -d "$NIX_FLAKE" ]; then
    echo "Flake directory $NIX_FLAKE does not exist; aborting" 1>&2
    echo "usage: deploy.sh PATH_TO_FLAKE_DIR REMOTE_HOST" 1>&2
    exit 1
fi

REMOTE_MACHINE="$2"

if [ -z "$REMOTE_MACHINE" ]; then
    echo "usage: deploy.sh PATH_TO_FLAKE_DIR REMOTE_HOST" 1>&2
    exit 2
fi

echo "Domain: $REMOTE_MACHINE"

cd "$NIX_FLAKE" || exit 4

# nixos-rebuild puts its SSH ControlPath socket under $TMPDIR. It falls back to /tmp only when the
# socket path would exceed Linux's 108-byte limit, not macOS's 104-byte one, so a nix-shell TMPDIR
# like /tmp/nix-shell.XXXXXX can produce "path ... too long for Unix domain socket".
#
# We don't build on the target: its disk is too small to hold build-time dependencies as well as two
# system generations. Instead we build on BUILD_HOST, which must build x86_64-linux and
# aarch64-linux (the website is built on aarch64-linux; see flake.nix). The default is the
# container builder from ~/.nixpkgs/darwin-modules/rosetta-builder.nix.
#
# We build *on* the builder rather than using it as a remote builder for the local Nix daemon: some
# of the website's inputs are content-addressed derivations with content-addressed inputs, which
# Nix must "resolve" before building, and it builds resolved derivations locally rather than
# dispatching them to remote builders.
#
# --use-substitutes lets the hosts fetch what they can from binary caches rather than having us
# upload it.
BUILD_HOST="${BUILD_HOST:-root@rosetta-builder}"
TMPDIR=/tmp nixos-rebuild switch \
    --keep-going \
    --show-trace \
    --no-reexec \
    --accept-flake-config \
    --use-substitutes \
    --flake .#default \
    --build-host "$BUILD_HOST" \
    --target-host "root@$REMOTE_MACHINE" || exit
