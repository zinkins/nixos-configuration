# Codex and Pi through Amnezia VPN only

`codex` and `pi` are wrapped so they cannot use the server's normal Internet route.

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
Codex / Pi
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

Do not point Codex or Pi at the media SOCKS proxy as a replacement for the namespace. The namespace is intentionally fail-closed for the complete process tree.

See `MEDIA-SETUP.md` and `BYPARR.md` for the separate media/indexer path.

## Commands

Use the commands normally:

```bash
codex
pi
```

## Codex and Pi updates

Codex and Pi come from the separately pinned `codex-nixpkgs` input (`nixos-unstable`),
while the host continues to use the stable `nixpkgs` input.
The VPN wrappers start the exact Nix-store binaries selected by the lock file. Pi uses the Nixpkgs `pi-coding-agent` package; no global npm installation or self-update is needed.

The daily update workflow and deployment steps are documented in
[`AUTO-UPDATE.md`](AUTO-UPDATE.md#automatic-codex-and-herdr-updates).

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

While no Codex or Pi session is doing important work, stop the VPN:

```bash
sudo systemctl stop amneziawg
```

Then:

```bash
ai-vpn-check
codex --version
pi --version
```

All VPN-dependent commands must refuse to start instead of using the ordinary ISP route.

Restore the tunnel:

```bash
sudo systemctl start amneziawg
ai-vpn-check
```

## Authentication and environment

The real CLIs still run as user `sergey`, with `/home/sergey` as HOME, so their normal login/config files continue to work.

The sudo bridge preserves only a small explicit set of potentially useful credentials (`SSH_AUTH_SOCK` and `OPENAI_API_KEY`). It does not grant the CLIs root privileges; privileges are dropped back to `sergey` before the real CLI starts.

Pi stores provider configuration and session data in `~/.pi/agent` by default. Configure a provider interactively with `/login` or use the agent's `models.json` for supported custom endpoints. Keep credentials outside Git. The VPN namespace isolates network egress, not filesystem access: Pi runs with the invoking user's filesystem permissions. Only install trusted extensions.
