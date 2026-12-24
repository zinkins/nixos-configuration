#!/usr/bin/env bash
# Run from the repository root on a Linux host with Nix, Docker and KVM.
# Docker is only an image transport; all service execution is inside NixOS.
set -euo pipefail

case "${1:-byparr}" in
  byparr|media) scenarios=("${1:-byparr}") ;;
  both) scenarios=(byparr media) ;;
  *) echo "Unknown scenario" >&2; exit 2 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

image=$(nix eval --raw .#nixosConfigurations.nixos.config.virtualisation.oci-containers.containers.byparr.image)
docker pull --platform linux/amd64 "$image"
export BYPARR_IMAGE_ID
BYPARR_IMAGE_ID=$(docker image inspect "$image" --format '{{.Id}}')
echo "Testing image $image ($BYPARR_IMAGE_ID)"
docker save -o "$tmp/byparr-image.tar" "$image"

# Content-address the archive before passing it to the sandboxed Nix build.
export BYPARR_IMAGE_FILE
BYPARR_IMAGE_FILE=$(nix-store --add-fixed sha256 "$tmp/byparr-image.tar")
rm -f "$tmp/byparr-image.tar"

nix build --keep-going --impure --no-link --print-build-logs --expr '
  let
    flake = builtins.getFlake (toString ./.);
    production = flake.nixosConfigurations.nixos;
    scenario = path: import path {
      pkgs = production.pkgs;
      production = production.config;
      imageFile = builtins.storePath (builtins.getEnv "BYPARR_IMAGE_FILE");
      expectedImageId = builtins.getEnv "BYPARR_IMAGE_ID";
    };
  in {
    byparr = scenario ./tests/byparr.nix;
    media = scenario ./tests/media.nix;
  }
' "${scenarios[@]}"
