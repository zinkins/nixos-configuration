# Real DNS, reverse proxy and dashboard; all external endpoints are fixtures.
{ pkgs, production, inputs }:
let
  certs = pkgs.runCommand "web-vm-certificates" { nativeBuildInputs = [ pkgs.openssl pkgs.caddy ]; } ''
    mkdir -p "$out"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
      -subj '/CN=Disposable Web VM CA' -keyout ca.key -out "$out/ca.crt"
    openssl req -new -newkey rsa:2048 -nodes -subj '/CN=immich.zinkin.me' \
      -keyout "$out/server.key" -out server.csr
    printf '%s\n' 'subjectAltName=DNS:immich.zinkin.me,DNS:photos.zinkin.me,DNS:api.open-meteo.com,DNS:adguard.example.net,DNS:prowlarr.example.net,DNS:qbittorrent.example.net' \
      'extendedKeyUsage=serverAuth' > ext.cnf
    openssl x509 -req -in server.csr -CA "$out/ca.crt" -CAkey ca.key \
      -CAcreateserial -days 3650 -extfile ext.cnf -out "$out/server.crt"
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -subj '/CN=Disposable Web VM client' -keyout "$out/client.key" -out client.csr
    printf '%s\n' 'extendedKeyUsage=clientAuth' > client-ext.cnf
    openssl x509 -req -in client.csr -CA "$out/ca.crt" -CAkey ca.key \
      -CAcreateserial -days 3650 -extfile client-ext.cnf -out "$out/client.crt"
    printf 'fixture-user %s\n' "$(caddy hash-password --plaintext fixture-web-password)" > "$out/qbittorrent-users"
    chmod 0444 "$out/server.key" "$out/client.key"
  '';
  relayConfig = pkgs.writeText "remote-access.Caddyfile" (builtins.replaceStrings [
    "example.net {"
    "\ttls {"
    "\t\tissuer acme {\n\t\t\tdir https://acme-v02.api.letsencrypt.org/directory\n\t\t\tdisable_http_challenge\n\t\t}\n"
    "/etc/remote-access/client-ca.pem"
  ] [
    "example.net:18443 {"
    "\ttls ${certs}/server.crt ${certs}/server.key {"
    ""
    "${certs}/ca.crt"
  ] (builtins.readFile ../docs/examples/remote-access.Caddyfile));
in
pkgs.testers.runNixOSTest {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "dns-caddy-homepage-production-vm";
  globalTimeout = pkgs.lib.mkForce 1200;

  nodes.server = { lib, pkgs, ... }: {
    _module.args.inputs = inputs;
    imports = [
      ../nix/adguard.nix
      ../nix/reverse-proxy.nix
      ../nix/homepage.nix
      ../nix/school-diary.nix
      ../nix/family-location.nix
      ../nix/family-location-dashboard.nix
      ../nix/immich-remote.nix
      ../nix/remote-access.nix
    ];
    services.openssh = { enable = true; openFirewall = false; };
    networking.firewall.enable = lib.mkForce true;
    # Local DNS is generated from the real default route after boot.
    systemd.services.dnsmasq.wantedBy = lib.mkForce [];
    systemd.services.adguardhome.wantedBy = lib.mkForce [];
    systemd.services.caddy.wantedBy = lib.mkForce [];
    systemd.services.fail2ban.wantedBy = lib.mkForce [];
    systemd.services.homepage-dashboard.wantedBy = lib.mkForce [];
    # Replace external upstream and online filter downloads only; retain
    # actual split-DNS, listener and filtering configuration.
    services.adguardhome.settings = {
      users = lib.mkForce [{ name = "vm-user"; password = "$2y$10$XxSpWdRtSlBIytDl1QLXquZgY3Mu7nVzAmV67nGIE9PZo5QEMzGYW"; }];
      dns.upstream_dns = lib.mkForce [
        "[/home/]127.0.0.1:5353"
        "[/immich.zinkin.me/photos.zinkin.me/]127.0.0.1:5353"
        "192.168.1.1:1053"
      ];
      dns.bootstrap_dns = lib.mkForce [ "192.168.1.1:1053" ];
      filters = lib.mkForce [];
      user_rules = [ "||blocked.fixture.test^" ];
      filtering = {
        safebrowsing_enabled = lib.mkForce false;
        parental_enabled = lib.mkForce false;
        safe_search.enabled = lib.mkForce false;
      };
    };
    # Public certificates are synthetic and never used outside the VM.
    services.caddy.virtualHosts."immich.zinkin.me".extraConfig =
      lib.mkAfter "tls ${certs}/server.crt ${certs}/server.key";
    services.caddy.virtualHosts."photos.zinkin.me".extraConfig =
      lib.mkAfter "tls ${certs}/server.crt ${certs}/server.key";
    security.pki.certificateFiles = [ "${certs}/ca.crt" ];

    # The real redsocks unit/rules are imported unchanged. The SOCKS
    # fixture binds the same source address as production; no live VPN.
    systemd.services.media-vpn-proxy = {
      serviceConfig = {
        ExecStart = "${pkgs.microsocks}/bin/microsocks -i 127.0.0.1 -p 1080 -b 10.8.1.10";
        Type = "simple";
      };
    };
    systemd.services.homepage-redsocks.wantedBy = lib.mkForce [];
    systemd.services.web-fixtures = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${./web-fixture.py}";
    };
    environment.systemPackages = [ pkgs.curl pkgs.jq pkgs.iproute2 pkgs.python3 ];
  };

  nodes.client = { lib, pkgs, ... }: {
    virtualisation.memorySize = lib.mkForce 1024;
    networking.firewall.enable = lib.mkForce true;
    networking.firewall.allowedTCPPorts = [ 443 1053 ];
    networking.firewall.allowedUDPPorts = [ 1053 ];
    services.openssh = {
      enable = true;
      settings.UsePAM = true;
      extraConfig = builtins.readFile ../docs/examples/remote-access-sshd.conf;
    };
    users.users.remote-access-tunnel = { isSystemUser = true; group = "nogroup"; };
    users.users.remote-access-jump = { isSystemUser = true; group = "nogroup"; };
    security.pki.certificateFiles = [ "${certs}/ca.crt" ];
    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        port = 1053;
        no-resolv = true;
        address = [
          "/allowed.fixture.test/192.0.2.123"
          "/blocked.fixture.test/192.0.2.124"
          "/home/192.0.2.125"
          "/immich.zinkin.me/192.0.2.126"
          "/photos.zinkin.me/192.0.2.126"
        ];
      };
    };
    systemd.services.weather-fixture.serviceConfig.ExecStart =
      "${pkgs.python3}/bin/python3 ${./web-fixture.py} --weather --cert ${certs}/server.crt --key ${certs}/server.key";
    systemd.services.relay-web-fixture = {
      environment.CREDENTIALS_DIRECTORY = toString certs;
      serviceConfig.ExecStart = "${pkgs.caddy}/bin/caddy run --config ${relayConfig} --adapter caddyfile";
    };
    environment.systemPackages = [ pkgs.dnsutils pkgs.curl pkgs.jq pkgs.iproute2 pkgs.python3 ];
  };

  testScript = ''
    import json
    import shlex

    start_all()
    server.wait_for_unit("multi-user.target")
    client.wait_for_unit("multi-user.target")
    client.wait_for_unit("dnsmasq.service")
    server.wait_for_unit("web-fixtures.service")
    server.succeed("ip -4 addr show dev eth1 | grep -F 192.168.1.2")
    client.succeed("ip -4 addr show dev eth1 | grep -F 192.168.1.1")
    server.succeed("ip route replace default via 192.168.1.1 dev eth1")
    server.succeed("ip addr add 10.8.1.10/32 dev lo")
    client.succeed("ip addr add 157.90.83.168/32 dev lo")
    client.succeed("ip route add 10.8.1.10/32 via 192.168.1.2 dev eth1")
    client.succeed("systemctl start weather-fixture")
    client.wait_for_open_port(1053)
    server.succeed("systemctl start dnsmasq.service adguardhome.service")
    server.wait_for_open_port(53)

    def dns(name, options=""):
        return client.succeed("dig @192.168.1.2 +time=2 +tries=1 +short " + options + " " + name + " A").strip()

    with subtest("Split DNS through actual dnsmasq and AdGuard Home"):
        for host in ("nixos.home", "family.home", "prowlarr.home", "qbittorrent.home",
                     "jellyfin.home", "photos.home", "adguard.home",
                     "immich.zinkin.me", "photos.zinkin.me"):
            assert dns(host) == "192.168.1.2", host
        assert dns("family.home", "+tcp") == "192.168.1.2"
        assert dns("unknown.home") == "", "unknown .home leaked to upstream"
        assert dns("allowed.fixture.test") == "192.0.2.123"
        assert dns("blocked.fixture.test") != "192.0.2.124"
        client.fail("dig @192.168.1.2 -p 5353 +time=1 +tries=1 family.home")
        server.succeed("ss -ltn | grep -F '127.0.0.1:3000'")
        server.succeed("systemctl restart dnsmasq.service adguardhome.service")
        server.wait_for_open_port(53)
        assert dns("family.home") == "192.168.1.2"
        assert dns("allowed.fixture.test") == "192.0.2.123"

    # Use the real DNS server for HTTP host resolution (not curl --resolve).
    client.succeed("printf 'nameserver 192.168.1.2\\n' > /etc/resolv.conf")
    client.succeed("getent ahostsv4 family.home | grep -F 192.168.1.2")
    server.succeed("systemctl start media-vpn-proxy.service homepage-redsocks.service homepage-dashboard.service caddy.service")
    server.wait_for_open_port(80)
    server.wait_for_open_port(443)
    server.wait_for_open_port(8082)
    server.wait_for_open_port(8083)

    def curl(url, args=""):
        return client.succeed("curl --noproxy '*' -fsS --max-time 10 " + args + " " + shlex.quote(url))

    def code(url, args=""):
        return client.succeed("curl --noproxy '*' -sS --max-time 10 -o /dev/null -w '%{http_code}' " + args + " " + shlex.quote(url)).strip()

    with subtest("Real Caddy routes all local hosts and rewrites qBittorrent headers"):
        for host, backend in (("prowlarr.home", "prowlarr"), ("jellyfin.home", "jellyfin"),
                              ("photos.home", "immich"), ("qbittorrent.home", "qbittorrent")):
            payload = json.loads(curl("http://" + host + "/fixture?q=1"))
            assert payload["backend"] == backend and payload["path"] == "/fixture?q=1", payload
        payload = json.loads(curl("http://qbittorrent.home/api/v2/app/preferences",
                                  "-H 'Origin: http://qbittorrent.home' -H 'Referer: http://qbittorrent.home/'"))
        assert payload["host"] == "127.0.0.1:8080", payload
        assert payload["origin"] == "http://127.0.0.1:8080", payload
        assert payload["referer"] == "http://127.0.0.1:8080/", payload
        assert code("http://adguard.home/") in ("200", "302", "303")
        assert code("http://adguard.home/control/status") in ("401", "403", "302", "303")
        assert code("http://adguard.home/control/status", "-u vm-user:vm-only-adguard-password") == "200"
        # Probe each private port concurrently, keeping every result.
        ports = (3000, 8080, 8082, 8083, 8084, 8085, 8096, 9696, 2283, 3125)
        probe = "curl --noproxy '*' -sS --connect-timeout 1 --max-time 2 -o /dev/null http://192.168.1.2:$1"
        client.succeed("printf '%s\\n' " + " ".join(map(str, ports)) +
                       " | xargs -P 10 -n 1 sh -c " +
                       shlex.quote(probe + '; rc=$?; case $rc in 7|28) exit 0;; *) echo unexpected port $1 result $rc; exit 1;; esac') +
                       " probe")

    with subtest("Homepage and real family applications"):
        client.wait_until_succeeds("curl --noproxy '*' -fsS http://family.home/ | grep -F family.home")
        services = curl("http://family.home/api/services")
        for name in ("Jellyfin", "Immich", "qBittorrent", "Prowlarr", "AdGuard", "family-location"):
            assert name.lower() in services.lower(), name
        direct = server.succeed("curl -sS -o /dev/null -w '%{http_code}' -H 'Host: unknown.fixture.test' http://127.0.0.1:8082").strip()
        assert direct in ("400", "403"), direct
        assert json.loads(curl("http://family.home/school-diary/data"))["items"][0]["name"] == "Нет данных"
        assert "javascript:" in curl("http://family.home/school-diary/import")
        assert code("http://family.home/school-diary/data", "-H 'Origin: http://evil.fixture.test' -H 'Content-Type: application/json' -d '{}'") == "403"
        token = server.succeed("cat /var/lib/school-diary/import-token").strip()
        today = server.succeed("date +%d.%m").strip()
        sample = {"token": token, "days": [{"date": today, "lessons": [{"number": "1", "time": "09:00-09:45", "subject": "VM fixture", "homework": "Synthetic homework"}]}]}
        payload = shlex.quote(json.dumps(sample))
        assert code("http://family.home/school-diary/data", "-H 'Origin: http://family.home' -H 'Content-Type: application/json' -d " + payload) == "200"
        assert "Synthetic homework" in json.dumps(json.loads(curl("http://family.home/school-diary/data")))
        server.succeed("systemctl restart school-diary.service")
        server.wait_for_open_port(8084)
        assert "Synthetic homework" in curl("http://family.home/school-diary/data")
        assert code("http://family.home/family-location/") == "200"
        locations = json.loads(curl("http://family.home/family-location/api/locations"))
        assert isinstance(locations, dict), locations
        status = json.loads(server.succeed("curl -fsS http://127.0.0.1:8083/status"))
        assert status["zfs"] == "Недоступен", status

    with subtest("Reverse SSH relay exposes only loopback web and SSH listeners"):
        relay_unit = "remote-access-tunnel.service"
        server.wait_for_unit("sshd.service")
        client.wait_for_unit("sshd.service")
        server.fail(f"systemctl is-active {relay_unit}")
        def sshd_policy(machine, connection):
            # OpenSSH 10.6 capitalizes the option names in its dump.
            return machine.succeed("${pkgs.openssh}/bin/sshd -T -f /etc/ssh/sshd_config -C " + shlex.quote(connection)).lower().splitlines()

        home_policy = sshd_policy(server, "user=root,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=22")
        assert "authenticationmethods publickey" in home_policy, home_policy
        assert "permitrootlogin no" in home_policy, home_policy
        server.succeed("install -d -m 700 /etc/remote-access; ssh-keygen -q -t ed25519 -N \"\" -f /etc/remote-access/tunnel_key")
        tunnel_key = shlex.quote(server.succeed("cut -d' ' -f1,2 /etc/remote-access/tunnel_key.pub").strip())
        client.succeed("install -d -m 755 /etc/ssh/remote-access-keys; printf '%s\\n' " + tunnel_key + " > /etc/ssh/remote-access-keys/remote-access-tunnel")
        relay_key = shlex.quote(client.succeed("cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub").strip())
        server.succeed("printf 'remote-access-relay %s\\n' " + relay_key + " > /etc/remote-access/relay_known_hosts")
        server.succeed("printf 'Host remote-access-relay\\n  HostName 192.168.1.1\\n' > /etc/remote-access/relay.conf")
        server.succeed(f"systemctl start {relay_unit}")
        client.wait_until_succeeds("curl --max-time 3 -sS -o /dev/null http://127.0.0.1:13000/")
        home_key = shlex.quote(server.succeed("cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub").strip())
        client.succeed("ssh-keyscan -T 3 -t ed25519 -p 12222 127.0.0.1 2>/dev/null | grep -F " + home_key)
        for port, backend in ((19696, "prowlarr"), (18080, "qbittorrent")):
            reply = client.succeed(f"curl -fsS --max-time 3 http://127.0.0.1:{port}/fixture")
            assert json.loads(reply)["backend"] == backend, reply
        for port in (13000, 19696, 18080):
            client.fail(f"curl --max-time 2 -sS http://192.168.1.1:{port}/")
        client.fail("ssh-keyscan -T 2 -t ed25519 -p 12222 192.168.1.1")
        jump_policy = sshd_policy(client, "user=remote-access-jump")
        tunnel_policy = sshd_policy(client, "user=remote-access-tunnel")
        assert "permitopen 127.0.0.1:12222" in jump_policy, jump_policy
        assert "permitlisten 127.0.0.1:12222 127.0.0.1:13000 127.0.0.1:19696 127.0.0.1:18080" in tunnel_policy, tunnel_policy

        client.succeed("systemctl start relay-web-fixture.service")
        client.wait_for_open_port(18443)
        client_cert = "--cert ${certs}/client.crt --key ${certs}/client.key"
        login = "--user fixture-user:fixture-web-password"
        same_origin = "-H 'Sec-Fetch-Site: same-origin'"
        top_level = "-H 'Sec-Fetch-Mode: navigate'"
        for host in ("adguard.example.net", "prowlarr.example.net", "qbittorrent.example.net"):
            client.fail(f"curl --max-time 5 --resolve {host}:18443:127.0.0.1 -sS https://{host}:18443/")
        prowlarr_url = "https://prowlarr.example.net:18443"
        prowlarr_args = f"--resolve prowlarr.example.net:18443:127.0.0.1 {client_cert}"
        payload = json.loads(curl(prowlarr_url + "/fixture", prowlarr_args))
        assert payload["host"] == "127.0.0.1:9696" and payload["forwardedHost"] is None, payload
        redirect = curl(prowlarr_url + "/fixture-login", f"{prowlarr_args} -D - -o /dev/null")
        assert f"location: {prowlarr_url}/login?returnurl=%2f" in redirect.lower(), redirect
        qb_url = "https://qbittorrent.example.net:18443"
        qb_args = f"--resolve qbittorrent.example.net:18443:127.0.0.1 {client_cert}"
        assert code(qb_url + "/", f"{qb_args} {top_level}") == "401"
        assert code(qb_url + "/", f"{qb_args} {top_level} {login}") == "200"
        assert code(qb_url + "/fixture", f"{qb_args} {login}") == "403"
        assert code(qb_url + "/fixture", f"{qb_args} {login} {top_level} -H 'Sec-Fetch-Site: same-site'") == "403"
        assert code(qb_url + "/fixture", f"{qb_args} {login} -X POST -H 'Sec-Fetch-Site: cross-site'") == "403"
        assert code(qb_url + "/fixture", f"{qb_args} {login} {same_origin} -X POST") == "200"
        payload = json.loads(curl(qb_url + "/fixture", f"{qb_args} {login} {same_origin}"))
        assert payload["origin"] == "http://127.0.0.1:8080" and not payload["hasAuthorization"], payload

        server.succeed(f"systemctl stop {relay_unit}")
        for port in (13000, 19696, 18080):
            client.wait_until_succeeds(f"! curl --max-time 1 -sS http://127.0.0.1:{port}/")

    with subtest("Weather through real redsocks, no redirect loop and optional VPN outage"):
        server.wait_for_open_port(12345)
        forecast = json.loads(server.succeed("curl -fsS --max-time 25 http://127.0.0.1:8083/weather"))
        assert len(forecast["hours"]) == 5, forecast
        assert [x["time"] for x in forecast["hours"]] == ["12.12 12:00", "12.12 18:00", "13.12 00:00", "13.12 06:00", "13.12 12:00"], forecast
        client.succeed("journalctl -u weather-fixture --no-pager -o cat | grep -F 'WEATHER_REQUEST source=10.8.1.10'")
        server.succeed("iptables -t nat -S homepage-weather-redirect | grep -F '! -s 10.8.1.10/32'")
        weather_count = client.succeed("journalctl -u weather-fixture --no-pager -o cat | grep -c WEATHER_REQUEST").strip()
        server.succeed("systemctl stop media-vpn-proxy.service")
        server.wait_until_succeeds("! systemctl is-active --quiet homepage-redsocks.service")
        server.succeed("systemctl restart family-status.service")
        server.wait_for_open_port(8083)
        assert server.succeed("curl -sS --max-time 25 -o /dev/null -w '%{http_code}' http://127.0.0.1:8083/weather").strip() == "502"
        assert client.succeed("journalctl -u weather-fixture --no-pager -o cat | grep -c WEATHER_REQUEST").strip() == weather_count
        assert code("http://family.home/") == "200"
        assert dns("family.home") == "192.168.1.2"
        server.succeed("systemctl start media-vpn-proxy.service homepage-redsocks.service")
        server.wait_for_open_port(12345)
        server.wait_until_succeeds("curl -fsS --max-time 25 http://127.0.0.1:8083/weather | jq -e '.hours | length == 5'")

    with subtest("TLS public host separation, remote access gate and login protection"):
        # TLS validates against the fixture CA; no curl -k.
        assert code("https://immich.zinkin.me/api/server/ping") == "503"
        assert code("https://immich.zinkin.me/api/auth/admin-sign-up", "-d '{}'") == "403"
        assert code("https://immich.zinkin.me/api/auth/admin-sign-up/", "-d '{}'") == "403"
        assert code("https://immich.zinkin.me/API/AUTH/ADMIN-SIGN-UP", "-d '{}'") == "403"
        assert json.loads(curl("https://photos.zinkin.me/"))["backend"] == "share-proxy"
        assert code("https://photos.zinkin.me/api/auth/login", "-d '{}'") == "404"
        server.succeed("touch /etc/immich-remote/enabled")
        payload = json.loads(curl("https://immich.zinkin.me/api/server/ping", "-H 'X-Real-IP: 203.0.113.99'"))
        assert payload["backend"] == "immich" and payload["realIp"] == "192.168.1.1", payload
        assert code("https://immich.zinkin.me/api/auth/admin-sign-up", "-d '{}'") == "403"
        client.succeed("curl --noproxy '*' -fsS -D - -o /dev/null https://immich.zinkin.me/api/server/ping | grep -i 'strict-transport-security: max-age=31536000'")
        server.succeed("systemctl start fail2ban.service")
        server.wait_until_succeeds("fail2ban-client status immich-login")
        for _ in range(10):
            assert code("https://immich.zinkin.me/api/auth/login", "-H 'X-Real-IP: 203.0.113.99' -d '{}'") == "401"
        server.wait_until_succeeds("fail2ban-client get immich-login banip | grep -F 192.168.1.1")
        server.fail("fail2ban-client get immich-login banip | grep -F 203.0.113.99")
        server.succeed("fail2ban-client set immich-login unbanip 192.168.1.1")
        server.succeed("rm /etc/immich-remote/enabled")
        assert code("https://immich.zinkin.me/api/server/ping") == "503"
  '';
}
