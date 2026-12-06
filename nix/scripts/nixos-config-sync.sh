#!/usr/bin/env bash
# Arguments are supplied by the root-owned NixOS unit, not by remote input.
set -euo pipefail
umask 077
repo=$1
flake_host=$2
branch=$3
state_dir=$4
runtime_dir=$5
nixos_rebuild=$6
current_system=$7
flake="$repo#$flake_host"
blocked="$state_dir/blocked"
git_cmd() { git -c safe.directory="$repo" -C "$repo" "$@"; }
die() { echo "$*" >&2; exit 1; }

exec 9>"$runtime_dir/update.lock"
flock -n 9 || exit 0
if [[ -e "$blocked" ]]; then
    echo "Automatic updates blocked; inspect $blocked and the journal." >&2
    exit 0
fi
git_cmd rev-parse --is-inside-work-tree >/dev/null || die "Not a Git repository"
[[ "$(git_cmd symbolic-ref --quiet --short HEAD)" == "$branch" ]] || die "Unexpected branch"
[[ -z "$(git_cmd status --porcelain=v1 --untracked-files=normal)" ]] || die "Local changes present"
case "$(git_cmd remote get-url origin)" in
    https://github.com/zinkins/nixos-configuration|https://github.com/zinkins/nixos-configuration.git|git@github.com:zinkins/nixos-configuration.git) ;;
    *) die "Unexpected origin URL" ;;
esac
old_rev=$(git_cmd rev-parse HEAD)
old_system=$(readlink -f "$current_system")
running_version=$(cat "$current_system/nixos-version")
[[ "$running_version" =~ ^([0-9]+\.[0-9]+) ]] || die "Cannot determine running release"
running_release=${BASH_REMATCH[1]}
git_cmd fetch --prune origin
new_rev=$(git_cmd rev-parse "refs/remotes/origin/$branch")
git_cmd merge-base --is-ancestor "$old_rev" "$new_rev" || die "Non-fast-forward history"

# Persist intent before changing HEAD; also blocks on interruption/power loss.
# Atomic rename ensures the next invocation never sees a partial marker.
mark() {
    printf 'phase=%s\nold_revision=%s\ncandidate_revision=%s\nold_system=%s\ncandidate_system=%s\ntime=%s\n' \
        "$1" "$old_rev" "$new_rev" "$old_system" "$candidate_system" "$(date -Is)" > "$blocked.tmp"
    mv -f "$blocked.tmp" "$blocked"
    sync -f "$state_dir"
    echo "Update phase: $1 ($old_rev -> $new_rev)"
}
candidate_system=unknown
eval_option() {
    nix eval --raw --no-update-lock-file "$repo#nixosConfigurations.$flake_host.config.$1"
}
record_success() {
    printf '%s\n' "$candidate_system" > "$state_dir/last-successful-system"
    printf '%s\n' "$new_rev" > "$state_dir/last-successful-revision"
    printf '%s\n' "$new_rev" > "$state_dir/last-seen-revision"
    rm -f "$blocked"
    sync -f "$state_dir"
}
critical_units=(
    sshd dnsmasq adguardhome postgresql redis-immich immich-server
    amneziawg ai-vpn-namespace media-vpn-proxy wg-quick-wg-home
    caddy jellyfin qbittorrent samba-smbd
)
healthy() {
    local unit ok=0
    for unit in "${critical_units[@]}"; do
        if ! systemctl is-active --quiet "$unit.service"; then
            echo "Not active: $unit.service" >&2
            ok=1
        fi
    done
    [[ "$ok" == 0 ]] || return 1
    # Check only local endpoints; an external cloud outage is not an OS failure.
    dig @127.0.0.1 family.home A +short +time=2 +tries=1 | grep -Eq '^[0-9]+(\.[0-9]+){3}$' || return 1
    curl --noproxy '*' --fail --silent --show-error --max-time 5 \
        http://127.0.0.1:2283/api/server/ping | grep -Eq '"res"[[:space:]]*:[[:space:]]*"pong"' || return 1
}
verify_health() {
    local attempt
    for attempt in $(seq 1 12); do
        if healthy; then return 0; fi
        sleep 5
    done
    mark health-check-failed
    die "Critical health check failed; candidate retained, manual recovery required"
}
# On a normal no-change poll avoid reevaluating Nix. On first installation or
# manual recovery verify HEAD actually describes the live system.
if [[ "$old_rev" == "$new_rev" ]]; then
    last_success=$(cat "$state_dir/last-successful-revision" 2>/dev/null || true)
    last_system=$(cat "$state_dir/last-successful-system" 2>/dev/null || true)
    if [[ "$last_success" != "$old_rev" || "$last_system" != "$old_system" ]]; then
        candidate_system=$(eval_option system.build.toplevel.outPath)
        if [[ "$old_system" != "$candidate_system" ]]; then
            mark checkout-system-mismatch
            die "HEAD differs from running system; manual reconciliation required"
        fi
        mark verifying
        verify_health
        record_success
    else
        printf '%s\n' "$old_rev" > "$state_dir/last-seen-revision"
    fi
    echo "No configuration update available."
    exit 0
fi

# Before pulling, verify the baseline, including manually selected generations.
expected_old=$(eval_option system.build.toplevel.outPath)
if [[ "$expected_old" != "$old_system" ]]; then
    mark checkout-system-mismatch
    die "Current checkout differs from live system; refusing update"
fi
mark preflight
git_cmd merge --ff-only "$new_rev"
[[ "$(git_cmd rev-parse HEAD)" == "$new_rev" ]] || die "Unexpected HEAD after merge"
restore_preflight() {
    # Never discard unexpected local modifications.
    [[ -z "$(git_cmd status --porcelain=v1 --untracked-files=normal)" ]] || die "Checkout changed; recovery blocked"
    git_cmd reset --keep "$old_rev"
}
candidate_release=$(eval_option system.nixos.release)
if [[ "$candidate_release" != "$running_release" ]]; then
    restore_preflight
    mark release-change
    die "Release change $running_release -> $candidate_release requires manual build, boot and verification"
fi
candidate_system=$(eval_option system.build.toplevel.outPath)
mark building
if ! "$nixos_rebuild" build --flake "$flake"; then
    echo "First build failed; retrying once." >&2
    sleep 10
    if ! "$nixos_rebuild" build --flake "$flake"; then
        restore_preflight
        mark build-failed
        die "Build failed twice; running system unchanged"
    fi
fi
if ! "$nixos_rebuild" dry-activate --flake "$flake"; then
    restore_preflight
    mark dry-activate-failed
    die "Dry activation failed; running system unchanged"
fi
[[ -z "$(git_cmd status --porcelain=v1 --untracked-files=normal)" ]] || die "Unexpected checkout changes"
[[ "$(git_cmd rev-parse HEAD)" == "$new_rev" ]] || die "HEAD changed during preflight"
# No automatic rollback or Git reset beyond this point: applications may
# already have migrated persistent data even when switch returns nonzero.
mark activating
if "$nixos_rebuild" switch --flake "$flake"; then
    :
else
    rc=$?
    mark activation-failed
    die "Switch exited $rc; candidate checkout retained; no automatic rollback"
fi
mark verifying
[[ "$(readlink -f "$current_system")" == "$candidate_system" ]] || die "Unexpected active system path"

verify_health
record_success
echo "NixOS configuration revision $new_rev activated and verified."
