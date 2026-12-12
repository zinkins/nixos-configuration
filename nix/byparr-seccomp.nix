{ pkgs, podman }:

# Use the policy shipped in the exact Podman source pinned by the NixOS
# configuration, rather than a stale copy or the profile of another engine.
pkgs.runCommand "byparr-podman-seccomp.json" {
  nativeBuildInputs = [ pkgs.jq ];
} ''
  set -euo pipefail
  base=${podman.src}/vendor/go.podman.io/common/pkg/seccomp/seccomp.json

  # Fail the build if upstream changes the expected chroot policy.
  jq -e '
    .defaultAction == "SCMP_ACT_ERRNO" and
    ([.syscalls[] | select(.names | index("chroot"))] as $rules |
      ($rules | length) == 2 and
      any($rules[]; .names == ["chroot"] and
        .action == "SCMP_ACT_ALLOW" and
        .includes.caps == ["CAP_SYS_CHROOT"]) and
      any($rules[]; .names == ["chroot"] and
        .action == "SCMP_ACT_ERRNO" and
        .excludes.caps == ["CAP_SYS_CHROOT"]))
  ' "$base" > /dev/null

  # Firefox needs chroot in its own user namespace. The kernel still
  # checks the capability in that namespace; do not grant any container
  # capabilities or remove the browser's sandbox.
  jq -e '
    .syscalls |= (
      map(.names |= map(select(. != "chroot")))
      | map(select(.names | length > 0))
      | . + [{
          "names": ["chroot"],
          "action": "SCMP_ACT_ALLOW",
          "args": []
        }]
    )
  ' "$base" > "$out"

  # Prove that the remainder of the source policy is unchanged.
  strip_chroot='.syscalls |= (map(.names |= map(select(. != "chroot"))) | map(select(.names | length > 0)))'
  diff -u <(jq -S "$strip_chroot" "$base") <(jq -S "$strip_chroot" "$out")
  jq -e '
    [.syscalls[] | select(.names | index("chroot"))] ==
      [{"names":["chroot"],"action":"SCMP_ACT_ALLOW","args":[]}]
  ' "$out" > /dev/null
''
