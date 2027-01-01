{ pkgs, production, imageFile, expectedImageId }:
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
  nssMountSuffix = ":/etc/byparr-nss-profile:ro";
  productionMounts = production.virtualisation.oci-containers.containers.byparr.volumes;
  nssMount = pkgs.lib.findFirst (pkgs.lib.hasSuffix nssMountSuffix)
    (throw "Production Byparr NSS profile mount missing") productionMounts;
  testNss = pkgs.runCommand "media-test-nss-profile" {
    nativeBuildInputs = [ pkgs.nssTools ];
  } ''
    mkdir -p "$out"
    cp -R ${pkgs.lib.removeSuffix nssMountSuffix nssMount}/. "$out/"
    chmod -R u+w "$out"
    certutil -A -d "sql:$out" -n "Isolated media VM test CA" -t "C,," -i ${fixtureCert}/ca.crt
    certutil -L -d "sql:$out" | grep -F 'emSign ECC Root CA - G3' | grep -F 'p,p,p'
  '';
in
pkgs.testers.runNixOSTest {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "media-vpn-production-vm";
  globalTimeout = pkgs.lib.mkForce 1200;

  nodes.machine = { config, lib, pkgs, ... }: {
    imports = [ ../nix/adguard-cloud.nix ../nix/media.nix ../nix/amnezia.nix ../nix/byparr.nix ../nix/home-vpn.nix ];
    # Start wg-home only with the isolated fixture endpoint, never the default.
    networking.wg-quick.interfaces.wg-home.autostart = lib.mkForce false;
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
    # Use the actual Byparr image and module. Only the test CA is added
    # to the isolated guest's system and Firefox trust stores.
    virtualisation.podman = {
      inherit (production.virtualisation.podman) package extraPackages extraRuntimes;
    };
    systemd.services.byparr-image = {
      description = "Load the offline Byparr image once";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${config.virtualisation.podman.package}/bin/podman load -i ${imageFile}";
      };
    };
    systemd.services.podman-byparr = {
      requires = [ "byparr-image.service" ];
      after = [ "byparr-image.service" ];
    };
    virtualisation.oci-containers.containers.byparr = {
      # The archive is loaded once per VM, including across VPN restarts.
      pull = "never";
      autoStart = lib.mkForce false;
      environment = {
        BROWSER_TIMEZONE = "UTC";
        BROWSER_LOCALE = "en-US";
      };
      volumes = lib.mkForce (map (mount:
        if lib.hasSuffix nssMountSuffix mount then "${testNss}${nssMountSuffix}"
        else if lib.hasSuffix ":/etc/ssl/certs/ca-certificates.crt:ro" mount
        then "${config.security.pki.caBundle}:/etc/ssl/certs/ca-certificates.crt:ro"
        else mount
      ) productionMounts);
    };
  };

  nodes.exitnode = { lib, pkgs, ... }: {
    virtualisation.memorySize = lib.mkForce 1024;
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
    machine.succeed("systemctl start --no-block byparr-image.service")
    exitnode.wait_for_unit("multi-user.target")
    api = "${pkgs.python3}/bin/python3 ${./prowlarr-api.py}"
    fixture = "https://prowlarr.servarr.com/v1/ping"

    cloud_route = "ip -4 route get 94.140.14.15 ipproto tcp dport 443"
    machine.wait_for_unit("adguard-cloud-routing.service")
    machine.fail(cloud_route)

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
        assert "awg0" in machine.succeed(cloud_route)
        assert "awg0" not in machine.succeed("ip -4 route get 94.140.14.15 ipproto tcp dport 80")
        assert "awg0" in machine.succeed("ip -4 route get 192.0.2.10 from 10.250.0.2")
        assert original_route.split(" uid ")[0] == machine.succeed("ip -4 route get 192.0.2.10").split(" uid ")[0]
        exitnode.succeed("journalctl -u servarr-fixture --no-pager -o cat | grep '10.250.0.2.*GET /v1/ping'")

    with subtest("Home VPN outer traffic uses only its selected Amnezia route"):
        machine.succeed("umask 077; printf 'WG_HOME_TRANSPORT=amnezia\\nWG_HOME_ENDPOINT=192.0.2.10:51822\\n' > /etc/wireguard/wg-home-endpoint.env")
        machine.succeed("systemctl start wg-quick-wg-home.service")
        wg = "${pkgs.wireguard-tools}/bin/wg"
        mark = machine.succeed(f"{wg} show wg-home fwmark").strip()
        assert mark != "off"
        assert "192.0.2.10:51822" in machine.succeed(f"{wg} show wg-home endpoints")
        assert "mtu 1240" in machine.succeed("ip link show wg-home")
        selected = f"ip -4 route get 192.0.2.10 mark {mark}"
        assert "dev awg0" in machine.succeed(selected)
        assert "dev awg0" not in machine.succeed("ip -4 route get 192.0.2.10")
        machine.fail(f"ip -4 route get 192.0.2.11 from 10.250.0.2 mark {mark}")
        assert "prohibit" in machine.succeed("ip -6 rule show | grep -F " + shlex.quote(mark))
        machine.succeed("ip -4 route del default dev awg0 table 51820")
        machine.fail(selected)
        machine.succeed("ip -4 route add default dev awg0 table 51820")
        assert "dev awg0" in machine.succeed(selected)
        machine.succeed("systemctl stop wg-quick-wg-home.service")
        assert "dev awg0" not in machine.succeed(selected)
        machine.fail("ip -6 rule show | grep -F " + shlex.quote(mark))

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
        machine.succeed("systemctl start podman-byparr.service", timeout=180)
        machine.wait_until_succeeds("curl -fsS --max-time 5 http://127.0.0.1:8191/openapi.json >/dev/null", timeout=300)
        actual = machine.succeed("podman inspect byparr --format '{{.Image}}'").strip()
        assert actual.removeprefix("sha256:") == "${expectedImageId}".removeprefix("sha256:"), actual

    with subtest("Actual Servarr system requests via VPN"):
        # A real direct route exists. Verify actual HTTPS fixture source IP,
        # not merely whether the Prowlarr task UI reports completion.
        machine.succeed(api + " health", timeout=100)
        machine.succeed(api + " definitions", timeout=100)
        for endpoint in ("/v1/ping", "/v1/time", "/master/12/package.zip"):
            exitnode.succeed("journalctl -u servarr-fixture --no-pager -o cat | grep " + shlex.quote("10.250.0.2.*GET " + endpoint))
        machine.succeed(api + " local", timeout=120)
        machine.succeed("journalctl -u podman-byparr --no-pager -o cat | grep 'POST /v1 HTTP/1.1.*200 OK'")

    with subtest("No fallback if the IPv4 tunnel route disappears"):
        machine.succeed("ip -4 route del default dev awg0 table 51820")
        machine.fail(cloud_route)
        machine.fail("ip -4 route get 192.0.2.10 from 10.250.0.2")
        machine.fail("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)
        machine.succeed("curl -fsS --max-time 5 " + fixture + " | grep Pong")
        machine.succeed("ip -4 route add default dev awg0 table 51820")
        machine.wait_until_succeeds("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)

    with subtest("Stopping VPN prevents definition downloads but local APIs survive"):
        machine.succeed("systemctl stop amneziawg.service")
        machine.fail(cloud_route)
        machine.wait_until_succeeds("! systemctl is-active --quiet media-vpn-proxy.service")
        machine.fail("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)
        # The definitions command catches network errors internally. Check
        # that no download reaches the fixture, even over the direct route.
        count = "journalctl -u servarr-fixture --no-pager -o cat | grep -c 'GET /master/12/package.zip' || true"
        before = exitnode.succeed(count).strip()
        machine.succeed(api + " definitions", timeout=100)
        assert exitnode.succeed(count).strip() == before, "definition download bypassed VPN"
        machine.succeed(api + " qbittorrent", timeout=100)
        machine.wait_until_succeeds("! systemctl is-active --quiet podman-byparr.service")
        machine.succeed("curl -fsS --max-time 5 " + fixture + " | grep Pong")
        machine.succeed("systemctl start amneziawg.service media-vpn-proxy.service")
        machine.wait_for_open_port(1080)
        machine.wait_until_succeeds("curl -fsS --max-time 5 --socks5-hostname 127.0.0.1:1080 " + fixture)
        before = exitnode.succeed(count).strip()
        machine.succeed(api + " definitions", timeout=100)
        assert int(exitnode.succeed(count).strip()) > int(before), "definition download did not recover"
        machine.succeed("systemctl start podman-byparr.service", timeout=180)
        machine.wait_until_succeeds("curl -fsS --max-time 5 http://127.0.0.1:8191/openapi.json >/dev/null", timeout=300)
        machine.succeed(api + " local", timeout=120)
  '';
}
