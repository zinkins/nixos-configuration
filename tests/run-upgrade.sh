#!/usr/bin/env bash
# Run from the repository root, with Nix flakes and jq available.
set -euo pipefail

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

expr='
  let
    flake = builtins.getFlake (toString ./.);
    production = flake.nixosConfigurations.nixos;
    file = builtins.getEnv "UPGRADE_DRV_REGISTRATION";
  in import ./tests/upgrade.nix {
    inherit (flake) inputs;
    pkgs = production.pkgs;
    production = production.config;
    registration = if file == "" then null else builtins.path {
      path = /. + file;
      name = "upgrade-derivation-registration";
    };
  }
'
# Evaluate the actual .drv identities without running the VM.
export UPGRADE_DRV_REGISTRATION=""
nix eval --impure --json --expr "($expr).upgradeDerivations" | jq -er '.[]' > "$tmp/roots"
mapfile -t roots < "$tmp/roots"
test "${#roots[@]}" -ge 2
# Do not use --include-outputs: many build-only outputs need not exist.
nix-store --query --requisites "${roots[@]}" > "$tmp/requisites"
test -s "$tmp/requisites"
xargs -r nix-store --dump-db < "$tmp/requisites" > "$tmp/registration"
test -s "$tmp/registration"

export UPGRADE_DRV_REGISTRATION="$tmp/registration"
nix build --impure --no-link --print-build-logs --expr "$expr"
