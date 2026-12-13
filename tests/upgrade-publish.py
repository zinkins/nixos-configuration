"""Publish immutable test generations through real Git on the isolated VM.

The fixture flake references actual prebuilt NixOS derivations. Nix evaluates
and realizes them normally; no fake nix, nixos-rebuild, or systemctl commands.
"""
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path("/var/lib/upgrade-fixture")
PUBLISHER = ROOT / "publisher"
BARE = Path("/var/lib/upgrade-git/zinkins/nixos-configuration.git")
MANIFEST = ROOT / "closures.json"
ORIGIN = "git@github.com:zinkins/nixos-configuration.git"

def git(*args):
    return subprocess.check_output(
        ["git", "-c", f"safe.directory={BARE}", "-C", str(PUBLISHER), *args],
        text=True,
    ).strip()

def reference(item):
    return "ref " + json.dumps(item["out"]) + " " + json.dumps(item["drv"])

def publish(variant, label, release=None):
    manifest = json.loads(MANIFEST.read_text())
    target = manifest[variant]
    release = release or target["release"]
    flake = """{
  outputs = { self }:
    let
      # Preserve the real derivation identity and its Nix string contexts.
      # These paths are registered in the VM's own Nix store database.
      ref = out: drv: {
        type = "derivation";
        name = "prebuilt-test-closure";
        system = "x86_64-linux";
        outPath = builtins.appendContext out { ${out} = { path = true; }; };
        drvPath = builtins.appendContext drv { ${drv} = { allOutputs = true; }; };
        outputName = "out";
        outputs = [ "out" ];
      };
    in {
      nixosConfigurations.nixos.config.system = {
        nixos.release = RELEASE;
        build.toplevel = TARGET;
        build.nixos-rebuild = REBUILD;
      };
    };
}
""".replace("RELEASE", json.dumps(release)).replace("TARGET", reference(target)).replace(
        "REBUILD", reference(manifest["rebuild"]))
    (PUBLISHER / "flake.nix").write_text(flake)
    (PUBLISHER / "flake.lock").write_text('{"nodes":{"root":{}},"root":"root","version":7}\n')
    (PUBLISHER / "fixture-revision").write_text(label + "\n")
    git("add", "flake.nix", "flake.lock", "fixture-revision")
    git("commit", "-m", label)
    git("push", "origin", "master")
    print(git("rev-parse", "HEAD"))

if __name__ == "__main__":
    if sys.argv[1] == "init":
        PUBLISHER.mkdir(parents=True, exist_ok=True)
        git("init", "--initial-branch=master")
        git("config", "user.name", "VM publisher")
        git("config", "user.email", "publisher@example.invalid")
        git("remote", "add", "origin", ORIGIN)
        publish("old", "initial-generation")
    else:
        publish(sys.argv[1], sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
