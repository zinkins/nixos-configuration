# Invoked by the declarative root systemd service. The Nix wrapper supplies
# fixed paths; overrides are used only by the isolated test harness.
set -euo pipefail
umask 077

flake="$repo#$flake_host"
attr="$repo#nixosConfigurations.$flake_host.config.system"
blocked="$state_dir/blocked"
failed_revision="$state_dir/failed-revision"
optional_hold="$runtime_dir/hold-optional"
optional_units=(media-vpn-proxy.service podman-byparr.service prowlarr-configure.service homepage-redsocks.service immich-family-archive.service)
backup_unit=restic-backups-immich-mailru.service

git_cmd() {
  git -c safe.directory="$repo" -C "$repo" "$@"
}
clean_git() {
  local status
  status="$(git_cmd status --porcelain=v1 --untracked-files=normal)" || return 1
  [ -z "$status" ]
}
write_state() {
  local dest="$1" tmp
  shift
  tmp="$(mktemp "$state_dir/.state.XXXXXX")"
  printf '%s\n' "$@" > "$tmp"
  mv -f "$tmp" "$dest"
  sync -f "$state_dir"
}

exec 9>"$runtime_dir/update.lock"
if ! flock -n 9; then
  echo "Another configuration update is running; skipping."
  exit 0
fi
if [ -e "$blocked" ]; then
  echo "Automatic deployment is blocked; inspect $blocked and reconcile the system manually." >&2
  cat "$blocked" >&2
  exit 1
fi

git_cmd rev-parse --is-inside-work-tree >/dev/null
if [ "$(git_cmd symbolic-ref --quiet --short HEAD || true)" != "$branch" ] || ! clean_git; then
  echo "Refusing update: wrong branch or dirty checkout." >&2
  exit 1
fi
case "$(git_cmd remote get-url origin)" in
  https://github.com/zinkins/nixos-configuration|https://github.com/zinkins/nixos-configuration.git|git@github.com:zinkins/nixos-configuration.git) ;;
  *) echo "Refusing update: unexpected origin." >&2; exit 1 ;;
esac

old_rev="$(git_cmd rev-parse HEAD)"
git_cmd fetch --prune origin
new_rev="$(git_cmd rev-parse "refs/remotes/origin/$branch")"
echo "Current revision: $old_rev; candidate: $new_rev"
if [ "$old_rev" = "$new_rev" ]; then
  write_state "$state_dir/last-seen-revision" "$old_rev"
  echo "No configuration update available."
  exit 0
fi
if [ -f "$failed_revision" ] && [ "$(cat "$failed_revision")" = "$new_rev" ]; then
  echo "Candidate $new_rev already failed preflight or requires release maintenance; skipping."
  exit 0
fi
if ! git_cmd merge-base --is-ancestor "$old_rev" "$new_rev"; then
  echo "Refusing non-fast-forward update." >&2
  exit 1
fi

# Refuse to deploy from a checkout that does not represent the live system.
old_system="$(readlink -f "$current_system")"
expected_old="$(nix eval --raw --no-update-lock-file "$attr.build.toplevel.outPath")"
if [ "$old_system" != "$expected_old" ] || [ "$(readlink -f "$system_profile")" != "$old_system" ]; then
  echo "Running system, profile and checkout disagree; reconcile them before deploying." >&2
  exit 1
fi
version="$("$old_system/sw/bin/nixos-version")"
if [[ ! "$version" =~ ^([0-9]{2}\.[0-9]{2})(\.|[[:space:]]|$) ]]; then
  echo "Cannot determine current NixOS release; refusing update." >&2
  exit 1
fi
old_release="${BASH_REMATCH[1]}"

# A durable latch precedes *any* checkout mutation. An interrupted update
# must never be treated as a fresh deployment by the next timer invocation.
mark() {
  write_state "$blocked" "phase=$1" "previous_revision=$old_rev" \
    "candidate_revision=$new_rev" "previous_system=$old_system" \
    "candidate_system=$candidate_system"
}
candidate_system=unknown
mark preflight
git_cmd merge --ff-only "$new_rev"
test "$(git_cmd rev-parse HEAD)" = "$new_rev"

preflight_failure() {
  local reason="$1"
  echo "$reason; no activation was attempted." >&2
  # Only restore Git before activation, and never discard local edits.
  if ! clean_git || [ "$(git_cmd rev-parse HEAD)" != "$new_rev" ]; then
    echo "Checkout changed unexpectedly; preserving it and the recovery latch." >&2
    exit 1
  fi
  git_cmd reset --keep "$old_rev"
  # Optional alert detail must never interfere with recovery.
  printf '%s\n' "${2:-precheck}" > "$state_dir/failed-stage" || true
  write_state "$failed_revision" "$new_rev"
  rm -f "$blocked"
  sync -f "$state_dir"
  exit 1
}

if ! new_release="$(nix eval --raw --no-update-lock-file "$attr.nixos.release")"; then
  preflight_failure "Release evaluation failed"
fi
if [ "$old_release" != "$new_release" ]; then
  preflight_failure "Release transition $old_release -> $new_release requires manual boot-based maintenance" release
fi

echo "Building complete candidate closure..."
if ! nix build --no-update-lock-file --out-link "$state_dir/candidate" "$attr.build.toplevel"; then
  echo "First build failed; retrying once after a short delay." >&2
  sleep "$build_retry_delay"
  if ! nix build --no-update-lock-file --out-link "$state_dir/candidate" "$attr.build.toplevel"; then
    preflight_failure "Both build attempts failed" build
  fi
fi
candidate_system="$(readlink -f "$state_dir/candidate")"
if [ ! -x "$candidate_system/bin/switch-to-configuration" ]; then
  preflight_failure "Candidate closure is invalid"
fi
if ! "$nixos_rebuild" dry-activate --flake "$flake"; then
  preflight_failure "Dry activation failed" dry-activate
fi
if ! clean_git || [ "$(git_cmd rev-parse HEAD)" != "$new_rev" ]; then
  echo "Checkout changed during preflight; leaving recovery latch in place." >&2
  exit 1
fi

# NixOS reports *all* failed units at the end of switch, including optional
# ones. Quiesce this explicit allowlist, and use matching declarative unit
# conditions to prevent activation/dependency/timer starts during the switch.
# Never ignore an unexplained nonzero switch result.
touch "$optional_hold"
trap 'rm -f "$optional_hold"' EXIT
resume_optional() {
  rm -f "$optional_hold"
  # Queue optional starts, do not wait for VPN/cloud availability.
  systemctl start --no-block "${optional_units[@]}" || echo "Optional start request failed; inspect unit logs." >&2
}

backup_state="$(systemctl show --property=ActiveState --value "$backup_unit")"
case "$backup_state" in
  inactive|failed) ;;
  *)
    # Never interrupt an in-progress backup. The timer can retry the same
    # candidate after the backup completes; this is not a failed build.
    echo "Backup is $backup_state; postponing deployment without interrupting it."
    if ! clean_git || [ "$(git_cmd rev-parse HEAD)" != "$new_rev" ]; then
      exit 1
    fi
    git_cmd reset --keep "$old_rev"
    rm -f "$blocked" "$optional_hold"
    sync -f "$state_dir"
    exit 0
    ;;
esac
systemctl stop "${optional_units[@]}" "$backup_unit"
for unit in "${optional_units[@]}" "$backup_unit"; do
  unit_state="$(systemctl show --property=ActiveState --value "$unit")"
  if [ "$unit_state" = failed ]; then
    systemctl reset-failed "$unit"
    unit_state="$(systemctl show --property=ActiveState --value "$unit")"
  fi
  if [ "$unit_state" != inactive ]; then
    echo "Cannot quiesce optional unit $unit ($unit_state); refusing activation." >&2
    exit 1
  fi
done

# Preserve binaries for diagnosis; this is NOT a backup of mutable data.
ln -sfn "$old_system" "$previous_root"
# Flush the activation latch before any services/data can be changed.
mark activating
echo "Activating $new_rev; automatic reverse activation is forbidden."
if ! "$nixos_rebuild" switch --flake "$flake"; then
  mark activation-failed
  echo "Activation failed. Keeping candidate checkout and both closures; manual recovery required." >&2
  exit 1
fi

mark health-check
healthy() {
  local unit answer
  for unit in sshd NetworkManager dnsmasq adguardhome caddy postgresql redis-immich \
      immich-server amneziawg ai-vpn-namespace wg-quick-wg-home; do
    if ! systemctl is-active --quiet "$unit.service"; then
      echo "Critical service not active: $unit" >&2
      return 1
    fi
  done
  mountpoint -q /myraid1 || return 1
  answer="$(dig @127.0.0.1 nixos.home A +short +time=2 +tries=1)" || return 1
  [[ "$answer" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  answer="$(curl --fail --silent --max-time 5 http://127.0.0.1:2283/api/server/ping)" || return 1
  [[ "$answer" == *'"pong"'* ]] || return 1
}
ok=false
for ((attempt=1; attempt<=health_attempts; attempt++)); do
  if healthy; then
    ok=true
    break
  fi
  echo "Waiting for local health checks ($attempt/$health_attempts)." >&2
  if [ "$attempt" -lt "$health_attempts" ]; then sleep "$health_delay"; fi
done
if [ "$ok" != true ] || [ "$(readlink -f "$current_system")" != "$candidate_system" ] \
    || [ "$(readlink -f "$system_profile")" != "$candidate_system" ] \
    || [ "$(git_cmd rev-parse HEAD)" != "$new_rev" ] || ! clean_git; then
  mark health-failed
  echo "Post-activation checks failed; automatic updates remain blocked." >&2
  exit 1
fi

write_state "$state_dir/last-successful-revision" "$new_rev"
write_state "$state_dir/last-seen-revision" "$new_rev"
rm -f "$blocked" "$failed_revision" "$state_dir/failed-stage"
sync -f "$state_dir"
echo "Revision $new_rev activated and local health checks passed."
resume_optional
for unit in "${optional_units[@]}" "$backup_unit"; do
  echo "Optional $unit: $(systemctl is-active "$unit" || true)"
done
