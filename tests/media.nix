{ pkgs, production }:
let
  # The private key belongs only to a synthetic test CA/endpoint. Never
  # install it in production or trust it outside these isolated VMs.
  fixtureCert = pkgs.runCommand "media-test-certificate" {
    nativeBuildInputs = [ pkgs.openssl ];
  } ''
    mkdir -p "$out"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650       -subj '/CN=NixOS media test CA'       -addext 'basicConstraints=critical,CA:TRUE'       -keyout ca.key -out "$out/ca.crt"
    openssl req -new -newkey rsa:2048 -nodes       -subj '/CN=prowlarr.servarr.com'       -keyout "$out/server.key" -out server.csr
    cat > extensions <<'EXT'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:prowlarr.servarr.com,DNS:indexers.prowlarr.com,DNS:releases.servarr.com
EXT
    openssl x509 -req -days 3650 -in server.csr -CA "$out/ca.crt"       -CAkey ca.key -CAcreateserial -out "$out/server.crt" -extfile extensions
    chmod 0644 "$out/server.key"
  '';
in
pkgs.testers.runNixOSTest {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "media-vpn-production-vm";
  globalTimeout = pkgs.lib.mkForce 1200;

  nodes.machine = { lib, pkgs, ... }: {
    imports = [ ../nix/media.nix ../nix/amnezia.nix ];
    # No physical Intel GPU. The same Jellyfin service runs in software mode.
    hardware.graphics.enable = lib.mkForce false;
    hardware.graphics.extraPackages = lib.mkForce [];
    services.jellyfin.hardwareAcceleration.enable = lib.mkForce false;
    services.jellyfin.transcoding.enableHardwareEncoding = lib.mkForce false;

    # Test setup starts Prowlarr after the synthetic VPN peer is configured.
    systemd.services.prowlarr.wantedBy = lib.mkForce [];
    systemd.timers.prowlarr-configure.wantedBy = lib.mkForce [];
    networking.hosts."192.0.2.10" = [
      "prowlarr.servarr.com" "indexers.prowlarr.com" "releases.servarr.com"
    ];
    security.pki.certificateFiles = [ "${fixtureCert}/ca.crt" ];

    environment.systemPackages = [
      pkgs.curl pkgs.jq pkgs.iproute2 pkgs.python3 pkgs.openssl
    ];
    # Test local bypass with a contract fixture; the separate Byparr VM
    # already verifies the actual container and browser.
    systemd.services.byparr-contract = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${./media-fixture.py} --bind 127.0.0.1 --port 8191";
        DynamicUser = true;
      };
    };
  };

  nodes.exitnode = { pkgs, ... }: {
    boot.kernelModules = [ "tun" ];
    networking.firewall.allowedUDPPorts = [ 51820 ];
    networking.firewall.allowedTCPPorts = [ 443 ];
    environment.systemPackages = [
      pkgs.amneziawg-tools pkgs.amneziawg-go pkgs.iproute2 pkgs.python3
    ];
    systemd.services.servarr-fixture = {
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 ${./media-fixture.py} --bind 192.0.2.10 --port 443 --cert ${fixtureCert}/server.crt --key ${fixtureCert}/server.key";
      };
    };
  };

  testScript = ''
    import shlex

    start_all()
    machine.wait_for_unit("multi-user.target")
    exitnode.wait_for_unit("multi-user.target")
    api = "${pkgs.python3}/bin/python3 ${./prowlarr-api.py}"
    fixture = "https://prowlarr.servarr.com/v1/ping"

    with subtest("Build synthetic AmneziaWG tunnel and preserve normal path"):
        exit_ip = machine.succeed("getent ahostsv4 exitnode | head -n1 | cut -d' ' -f1").strip()
        assert exit_ip
        machine.succeed("install -d -m 0700 /etc/amnezia/amneziawg")
        client_pub = machine.succeed("umask 077; awg genkey > /tmp/client.key; awg pubkey < /tmp/client.key").strip()
        exit_pub = exitnode.succeed("umask 077; awg genkey > /tmp/exit.key; awg pubkey < /tmp/exit.key").strip()
        exitnode.succeed("ip addr add 192.0.2.10/32 dev lo")
        exitnode.succeed("umask 077; printf '[Interface]\\nPrivateKey = %s\\nAddress = 10.250.0.1/32\\nListenPort = 51820\\n[Peer]\\nPublicKey = %s\\nAllowedIPs = 10.250.0.2/32\\n' \"$(cat /tmp/exit.key)\" " + shlex.quote(client_pub) + " > /tmp/awg0.conf")
        exitnode.succeed("WG_QUICK_USERSPACE_IMPLEMENTATION=${pkgs.amneziawg-go}/bin/amneziawg-go awg-quick up /tmp/awg0.conf")
        exitnode.succeed("systemctl start servarr-fixture.service")
        machine.succeed("ip route add 192.0.2.10/32 via " + shlex.quote(exit_ip))
        original_route = machine.succeed("ip -4 route get 192.0.2.10")
        machine.succeed("umask 077; printf '[Interface]\\nPrivateKey = %s\\nAddress = 10.250.0.2/32\\n[Peer]\\nPublicKey = %s\\nEndpoint = %s:51820\\nAllowedIPs = 0.0.0.0/0\\nPersistentKeepalive = 5\\n' \"$(cat /tmp/client.key)\" " + shlex.quote(exit_pub) + " " + shlex.quote(exit_ip) + " > /etc/amnezia/amneziawg/awg0.conf")
        machine.succeed("systemctl start amneziawg.service media-vpn-proxy.service")
        machine.wait_for_open_port(1080)
        machine.wait_until_succeeds("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture + " | grep Pong")
        assert "awg0" in machine.succeed("ip -4 route get 192.0.2.10 from 10.250.0.2")
        assert original_route.split(" uid ")[0] == machine.succeed("ip -4 route get 192.0.2.10").split(" uid ")[0]
        exitnode.succeed("journalctl -u servarr-fixture --no-pager -o cat | grep '10.250.0.2.*GET /v1/ping'")

    with subtest("Run real media services and preserve existing host configuration"):
        machine.wait_for_unit("qbittorrent.service")
        machine.wait_for_unit("jellyfin.service")
        machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8080/api/v2/app/version")
        machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8096/System/Info/Public")
        machine.succeed("systemctl start prowlarr.service")
        machine.wait_until_succeeds("test -s /var/lib/prowlarr/config.xml && curl -fsS http://127.0.0.1:9696/ping", timeout=180)
        machine.succeed(api + " seed", timeout=90)
        machine.succeed("systemctl start prowlarr-configure.service")
        machine.succeed(api + " verify")
        # A second execution should be a no-op, not another full PUT.
        machine.succeed("systemctl start prowlarr-configure.service")
        machine.succeed("journalctl -u prowlarr-configure --no-pager -o cat | grep 'already matches'")
        machine.succeed("systemctl restart prowlarr.service")
        machine.wait_until_succeeds("curl -fsS http://127.0.0.1:9696/ping", timeout=180)
        machine.succeed(api + " verify")

    with subtest("Actual Servarr system requests via VPN and external updater"):
        # A real direct route exists. Verify actual HTTPS fixture source IP,
        # not merely whether the Prowlarr task UI reports completion.
        machine.succeed(api + " update", timeout=100)
        machine.succeed(api + " health", timeout=100)
        machine.succeed(api + " definitions", timeout=100)
        for endpoint in ("/v1/update/master", "/v1/time", "/master/12/package.zip"):
            exitnode.succeed("journalctl -u servarr-fixture --no-pager -o cat | grep " + shlex.quote("10.250.0.2.*GET " + endpoint))
        exitnode.fail("journalctl -u servarr-fixture --no-pager -o cat | grep 'GET /must-not-install.tar.gz'")
        machine.succeed(api + " local", timeout=100)

    with subtest("No fallback if the IPv4 tunnel route disappears"):
        machine.succeed("ip -4 route del default dev awg0 table 51820")
        machine.fail("ip -4 route get 192.0.2.10 from 10.250.0.2")
        machine.fail("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)
        machine.succeed("curl -fsS --max-time 5 " + fixture + " | grep Pong")
        machine.succeed("ip -4 route add default dev awg0 table 51820")
        machine.wait_until_succeeds("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)

    with subtest("Stopping VPN fails the external update but local APIs survive"):
        machine.succeed("systemctl stop amneziawg.service")
        machine.wait_until_succeeds("! systemctl is-active --quiet media-vpn-proxy.service")
        machine.fail("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)
        machine.succeed(api + " failure", timeout=100)
        machine.succeed(api + " local", timeout=100)
        machine.succeed("curl -fsS --max-time 5 " + fixture + " | grep Pong")
        machine.succeed("systemctl start amneziawg.service media-vpn-proxy.service")
        machine.wait_for_open_port(1080)
        machine.wait_until_succeeds("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)
        machine.succeed(api + " update", timeout=100)
  '';
}
