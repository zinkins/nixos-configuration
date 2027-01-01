# VPN-free phone access through the relay

This path is separate from the [home VPN](HOME-VPN.md), which remains a fallback.
The phone reaches the relay over HTTPS or SSH. The home host initiates one
outbound SSH connection to the relay over its normal route; the router needs
no new port forwards, and the Timeweb VPS is not on the data path. The current
web allowlist is the AdGuard Home **web UI** only. The DNS listener, the private
`.home` names, other dashboards and the rest of the LAN are not published.

## Relay setup

1. Create two locked, unprivileged accounts named `remote-access-tunnel` and
   `remote-access-jump`. Install [the sshd policy](examples/remote-access-sshd.conf)
   as a drop-in. Store their separate public-key lists at
   `/etc/ssh/remote-access-keys/<account>` (root-owned, mode 0644). Apply the
   drop-in only after running `sshd -t` and checking the effective settings
   with `sshd -T -C user=<account>`. Confirm existing SSH access still works
   after reloading sshd.
2. The tunnel account can register only `127.0.0.1:12222` (home SSH) and
   `127.0.0.1:13000` (AdGuard UI). The jump account may connect only to
   `127.0.0.1:12222`. Neither can open a shell, forward a Unix socket or
   forward an agent. The home SSH listener accepts only public-key auth and
   no root login for connections arriving through loopback.
3. Point just the chosen AdGuard subdomain's DNS `A` record at the relay;
   leave the rest of the zone unchanged. Install a supported Caddy binary at
   `/usr/local/lib/remote-access/caddy`, configure it with
   [the example Caddyfile](examples/remote-access.Caddyfile), and install
   [the systemd unit](examples/remote-access-caddy.service). Only TCP 443 is
   needed for HTTPS and ACME. Install only the public client CA in
   `/etc/remote-access/client-ca.pem`. Sign a dedicated client certificate
   per device, distribute its private key through a local password-protected
   PKCS#12 bundle, and keep the CA signing key off the relay. The application
   login stays enabled; Caddy is an additional gate, not a replacement login.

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
  certificate) must fail before an HTTP response. With the phone certificate,
  the AdGuard login must load and the backend must still reject unauthenticated
  API calls. Do not expose TCP/UDP 53 through the relay.
- Check the relay forward ports are bound only to `127.0.0.1`, not the public
  address; a client logged into the jump account must not reach port 13000.
  Verify the home host key and login via JuiceSSH on mobile data.
- To disable access, take down the Caddy vhost and remove the relay-side keys
  and DNS record. Stop any already authenticated relay tunnel/jump sessions
  when revoking their keys. Revert the module via a PR. The VPN is independent.
