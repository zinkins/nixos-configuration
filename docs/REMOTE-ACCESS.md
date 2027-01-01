# VPN-free phone access through the relay

This path is separate from the [home VPN](HOME-VPN.md), which remains a fallback.
The phone reaches the relay over HTTPS or SSH. The home host initiates one
outbound SSH connection to the relay over its normal route; the router needs
no new port forwards, and the Timeweb VPS is not on the data path. The web
allowlist contains the AdGuard Home, Prowlarr and qBittorrent **web UIs** only.
The AdGuard DNS listener, BitTorrent peer ports, `.home` names and other LAN
services are not published by this relay.

## Relay setup

1. Create two locked, unprivileged accounts named `remote-access-tunnel` and
   `remote-access-jump`. Install [the sshd policy](examples/remote-access-sshd.conf)
   as a drop-in. Store their separate public-key lists at
   `/etc/ssh/remote-access-keys/<account>` (root-owned, mode 0644). Apply the
   drop-in only after running `sshd -t` and checking the effective settings
   with `sshd -T -C user=<account>`. Confirm existing SSH access still works
   after reloading sshd.
2. The tunnel account can register only these loopback ports: `12222` (home
   SSH), `13000` (AdGuard UI), `19696` (Prowlarr UI) and `18080` (qBittorrent
   UI). The jump account may connect only to `127.0.0.1:12222`. Neither can
   open a shell, forward a Unix socket or forward an agent. The home SSH
   listener accepts only public-key auth and no root login via loopback.
3. Point just the selected UI subdomains' DNS `A` records at the relay;
   leave the rest of the zone unchanged. Install a supported Caddy binary at
   `/usr/local/lib/remote-access/caddy`, configure it with
   [the example Caddyfile](examples/remote-access.Caddyfile), and install
   [the systemd unit](examples/remote-access-caddy.service). Only TCP 443 is
   needed for HTTPS and ACME. Install only the public client CA in
   `/etc/remote-access/client-ca.pem`. Sign a dedicated client certificate
   per device, distribute its private key through a local password-protected
   PKCS#12 bundle, and keep the CA signing key off the relay. AdGuard and
   Prowlarr keep their own application logins. The Prowlarr proxy keeps the
   upstream Host local and converts its loopback login redirect back to
   the public HTTPS host, without widening the application's host allowlist.
   qBittorrent currently exempts
   local requests for Prowlarr; do not rely on its login for the relay.
   Before starting the Caddy unit, provision a root-owned mode-0600 file
   `/etc/remote-access/qbittorrent-users` containing one line with a chosen
   login and the bcrypt hash from interactive `caddy hash-password`. The
   unit passes the hash to Caddy as a systemd credential. Restart that unit
   to rotate the password. qBittorrent needs a modern browser: the relay
   rejects API calls that do not carry same-origin Fetch Metadata before
   rewriting Host/Origin/Referer. Only navigation to `/` is exempt from the
   same-origin requirement; it still needs both the certificate and password.

When upgrading an existing deployment, validate and reload the relay sshd
policy **before** merging the PR that adds reverse forwards. OpenSSH exits
if any requested listener is denied. Start testing the new HTTPS vhosts
once those listeners come up; don't turn off mTLS to troubleshoot a 502.

The relay is trusted with plaintext web traffic because Caddy terminates TLS.
SSH stays encrypted/authenticated end to end to the home SSH listener. Verify
both host keys (relay and home) against fingerprints obtained out of band.
Use a separate device key instead of copying an existing private admin key.

## Home host setup

Deploy the [NixOS module](../nix/remote-access.nix) via the normal PR process.
Stage the following files with root ownership, in `/etc/remote-access/`
(mode 0700, files mode 0600), before the activation:

```sshconfig
# relay.conf
Host remote-access-relay
    HostName <RELAY_PUBLIC_ADDRESS>
    Port <RELAY_SSH_PORT>
```

Generate the tunnel identity on the home host with `ssh-keygen -t ed25519`;
store the private file as `tunnel_key` and authorize **only** its public key
for the relay's tunnel account. Create `relay_known_hosts` with a pinned host
key under the `remote-access-relay` alias. Verify the key over an existing
trusted SSH session, not an unauthenticated keyscan. The service reads the
files as systemd credentials and is skipped if any are missing. It reconnects
on errors without changing default routes or exposing any new LAN listener.

Authorize the phone's **public** key for the home login and the separate jump
account. In JuiceSSH, create a relay connection with the jump login, then a
home connection to `127.0.0.1:12222` with **Connect via** set to that relay
connection. Enter the normal non-root home login in the second connection.

## Verification and rollback

- From an external network, HTTPS with no client certificate (or an unrelated
  certificate) must fail before an HTTP response. With a trusted certificate,
  AdGuard and Prowlarr should require their application logins. qBittorrent
  should challenge for the relay password on `/`, reject cross-origin API
  calls and allow same-origin requests after login. Do not expose TCP/UDP 53.
- Check the relay forward ports are bound only to `127.0.0.1`, not the public
  address; the jump account must not reach any web forward. Verify the home
  host key and login via JuiceSSH on mobile data.
- To disable a web UI, take down its Caddy vhost and remove its DNS record.
  When reverting added forwards, deploy the previous NixOS config via PR
  **before** narrowing `PermitListen` on the relay again. To revoke SSH keys,
  remove the relay-side keys and stop their already authenticated sessions.
  The VPN is independent.
