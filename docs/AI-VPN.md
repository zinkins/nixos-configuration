# Codex and Claude Code through Amnezia VPN only

`codex`, `claude`, and `claude-cli` are wrapped so they cannot use the server's normal Internet route.

## How it works

The wrappers enter a dedicated Linux network namespace named `ai-vpn` before starting the real CLI binary.

Inside that namespace:

- address: `10.203.0.2/30`;
- gateway to the host: `10.203.0.1`;
- DNS: Quad9 (`9.9.9.9`, `149.112.112.112`);
- IPv6 is disabled;
- all IPv4 forwarding is policy-routed through routing table `51820`, whose default route is `awg0`;
- NAT is allowed only when the outgoing interface is `awg0`;
- a kill-switch rule is inserted at the beginning of the host `FORWARD` chain and rejects any packet from the AI namespace whose outgoing interface is not `awg0`.

This is deliberately stronger than setting `HTTP_PROXY` or `HTTPS_PROXY`: child processes started by the agents (`git`, `curl`, package managers, MCP processes, and so on) inherit the same network namespace. A process that ignores proxy environment variables still cannot bypass the VPN.

If `amneziawg.service`, interface `awg0`, or the VPN default route is unavailable, the wrappers refuse to start. If the tunnel disappears after a CLI has started, the firewall rule is evaluated before generic `ESTABLISHED,RELATED` forwarding, so an already-open connection cannot fall back to the normal ISP interface.

## Relationship to the media VPN path

The AI isolation and the media/indexer VPN path share the same AmneziaWG tunnel but use different enforcement mechanisms:

```text
Codex / Claude
  -> ai-vpn network namespace
  -> policy routing + NAT + FORWARD kill switch
  -> awg0

Prowlarr / Byparr selected traffic
  -> SOCKS5 127.0.0.1:1080
  -> media-vpn-proxy bound to the AmneziaWG address
  -> awg0

qBittorrent peers
  -> normal host route
```

Do not point Codex or Claude at the media SOCKS proxy as a replacement for the namespace. The namespace is intentionally fail-closed for the complete process tree.

See `MEDIA-SETUP.md` and `BYPARR.md` for the separate media/indexer path.

## Commands

Use the commands normally:

```bash
codex
claude
```

`claude-cli` is also available as an alias for `claude`.

## Codex updates

Codex comes from the separately pinned `codex-nixpkgs` input (`nixos-unstable`),
while the host and Claude Code continue to use the stable `nixpkgs` input.
The VPN wrapper still starts the exact Nix-store binary selected by the lock file.

The daily update workflow and deployment steps are documented in
[`AUTO-UPDATE.md`](AUTO-UPDATE.md#codex-package-updates).

## Migrating to AmneziaWG 3.1

The tunnel uses the userspace `amneziawg-go` daemon and matching
`amneziawg-tools` from the already locked unstable input
(`codex-nixpkgs`), not the older stable host packages. Updates of that
input may also update these VPN components.

Before merging the migration PR, export a fresh device-specific AWG 3.1
configuration from the entry server. Keep it outside Git. Back up
`/etc/amnezia/amneziawg/awg0.conf` with its restrictive permissions and
replace it with the exported configuration (owner root, mode 0600).
Do not restart the old VPN service using the new profile. Coordinate the
profile replacement with deployment of the new userspace packages; the
VPN may be unavailable during migration. The host default route and
AI namespace kill switch remain unchanged.

After deployment, check `awg --version`, `amneziawg-go --version`,
`sudo awg show awg0 endpoints`, `sudo awg show awg0 latest-handshakes`,
and `ai-vpn-check`. Test the media proxy separately with
`curl -4 --max-time 15 --socks5-hostname 127.0.0.1:1080 https://api.ipify.org`.
A successful service start alone does not establish a working tunnel.
To roll back, restore the previous package generation and matching
client configuration; an old profile will only work if its server
still supports it.

## Verify the route

The helper prints the public IPv4 address seen through the isolated namespace:

```bash
ai-vpn-check
```

Compare it with the server's normal public address:

```bash
curl -4 https://api.ipify.org
```

The two addresses should differ when Amnezia VPN is active.

Check the namespace and policy routing:

```bash
systemctl status ai-vpn-namespace amneziawg --no-pager
ip netns list
ip rule show
ip route show table 51820
```

The expected important entries are:

```text
ai-vpn
10010: from 10.203.0.2 lookup 51820
default dev awg0
```

## Fail-closed test

While no Codex/Claude session is doing important work, stop the VPN:

```bash
sudo systemctl stop amneziawg
```

Then:

```bash
ai-vpn-check
codex --version
claude --version
```

All VPN-dependent commands must refuse to start instead of using the ordinary ISP route.

Restore the tunnel:

```bash
sudo systemctl start amneziawg
ai-vpn-check
```

## Authentication and environment

The real CLIs still run as user `sergey`, with `/home/sergey` as HOME, so their normal login/config files continue to work.

The sudo bridge preserves only a small explicit set of potentially useful credentials (`SSH_AUTH_SOCK`, `OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, and `CLAUDE_CODE_OAUTH_TOKEN`). It does not grant the CLIs root privileges; privileges are dropped back to `sergey` before the real CLI starts.
