# Run with the same locked nixpkgs and production module, using a local
# Docker archive so the sandboxed VM does not need registry access.
{ pkgs, production, imageFile, expectedImageId }:

pkgs.testers.runNixOSTest {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "byparr-production-vm";

  nodes.machine = { lib, pkgs, ... }: {
    imports = [ ../nix/byparr.nix ];

    virtualisation.podman = {
      inherit (production.virtualisation.podman) package extraPackages extraRuntimes;
    };
    security.pki = {
      inherit (production.security.pki)
        caCertificateBlacklist certificateFiles certificates useCompatibleBundle;
    };

    # Only offline image loading and deterministic locale/timezone are
    # overridden. Proxy address, API, mounts, security flags and systemd
    # dependencies come from the production module.
    virtualisation.oci-containers.containers.byparr = {
      inherit imageFile;
      pull = "never";
      autoStart = lib.mkForce false;
      environment = {
        BROWSER_TIMEZONE = "UTC";
        BROWSER_LOCALE = "en-US";
      };
    };

    environment.systemPackages = [
      pkgs.curl pkgs.jq pkgs.iptables pkgs.nssTools pkgs.iproute2
    ];

    # Test-only SOCKS5 origin: no live VPN keys or remote exit.
    systemd.services.media-vpn-proxy = {
      description = "Test-only local SOCKS5 proxy";
      serviceConfig = {
        ExecStart = "${pkgs.microsocks}/bin/microsocks -i 127.0.0.1 -p 1080";
        DynamicUser = true;
        NoNewPrivileges = true;
      };
    };

    systemd.services.byparr-fixture = {
      description = "Test-only Byparr HTTP origin";
      serviceConfig = {
        ExecStart = "${pkgs.python3}/bin/python3 -m http.server 18080 --bind 192.0.2.10 --directory ${pkgs.writeTextDir "index.html" "<html><body>byparr-vm-fixture-ok</body></html>"}";
        DynamicUser = true;
        NoNewPrivileges = true;
      };
    };
  };

  testScript = ''
    import json
    import shlex

    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("Prepare isolated HTTP origin and SOCKS path"):
        machine.succeed("ip addr add 192.0.2.10/32 dev lo")
        machine.succeed("systemctl start byparr-fixture.service media-vpn-proxy.service")
        machine.wait_until_succeeds("curl -fsS --max-time 5 http://192.0.2.10:18080/ | grep byparr-vm-fixture-ok")
        machine.wait_for_open_port(1080)
        machine.succeed("curl -fsS --socks5-hostname 127.0.0.1:1080 http://192.0.2.10:18080/ | grep byparr-vm-fixture-ok")
        # The rootful Byparr OCI image runs as UID 1000; reject direct origin
        # connections from that UID so success below requires the proxy.
        machine.succeed("iptables -I OUTPUT -m owner --uid-owner 1000 -d 192.0.2.10 -p tcp --dport 18080 -j REJECT")

    with subtest("Start production Byparr unit and validate runtime"):
        machine.succeed("systemctl start podman-byparr.service", timeout=180)
        machine.wait_for_unit("podman-byparr.service")
        machine.wait_until_succeeds("curl -fsS --max-time 5 http://127.0.0.1:8191/openapi.json >/dev/null", timeout=300)
        machine.succeed("uname -r; podman version; podman info --format '{{.Host.OCIRuntime.Name}}'")
        actual = machine.succeed("podman inspect byparr --format '{{.Image}}'").strip()
        assert actual.removeprefix("sha256:") == "${expectedImageId}".removeprefix("sha256:"), actual
        assert machine.succeed("podman exec byparr id -u").strip() == "1000"
        status = machine.succeed("podman exec byparr cat /proc/self/status")
        fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
        assert int(fields["CapEff"].strip(), 16) == 0
        assert int(fields["CapBnd"].strip(), 16) == 0
        assert fields["NoNewPrivs"].strip() == "1"
        assert fields["Seccomp"].strip() == "2"
        policy = json.loads(machine.succeed("jq '.linux.seccomp' \"$(podman inspect byparr --format '{{.OCIConfigPath}}')\""))
        assert policy["defaultAction"] == "SCMP_ACT_ERRNO"
        rules = [rule for rule in policy["syscalls"] if "chroot" in rule["names"]]
        assert len(rules) == 1 and rules[0]["action"] == "SCMP_ACT_ALLOW", rules

    with subtest("Keep fixed proxy and NSS protections"):
        machine.succeed("podman exec byparr printenv PROXY_SERVER | grep -Fx socks5://127.0.0.1:1080")
        machine.succeed("podman exec byparr printenv BYPARR_REQUIRE_PROXY | grep -Fx 1")
        machine.fail("podman exec byparr curl --noproxy '*' -fsS --max-time 5 http://192.0.2.10:18080/")
        machine.succeed("podman exec byparr curl --socks5-hostname 127.0.0.1:1080 -fsS --max-time 5 http://192.0.2.10:18080/ | grep byparr-vm-fixture-ok")
        info = json.loads(machine.succeed("podman inspect byparr"))[0]
        mount = next(m for m in info["Mounts"] if m["Destination"] == "/etc/byparr-nss-profile")
        assert not mount["RW"]
        machine.succeed("certutil -L -d " + shlex.quote("sql:" + mount["Source"]) + " | grep -F 'emSign ECC Root CA - G3' | grep -F 'p,p,p'")
        payload = shlex.quote(json.dumps({"cmd": "request.get", "url": "http://192.0.2.10:18080/", "maxTimeout": 60000}))
        request = "curl -sS --max-time 120 -H 'Content-Type: application/json' -d " + payload
        code = machine.succeed(request + " -H 'X-Proxy-Server: socks5://127.0.0.1:19999' -o /tmp/rejected.json -w '%{http_code}' http://127.0.0.1:8191/v1")
        assert code.strip() == "403", code
        machine.succeed("jq -e '.detail == \"Per-request proxy overrides are disabled\"' /tmp/rejected.json")

    with subtest("Real Firefox through the production API"):
        # /health contacts Google; use the same browser dependency through
        # /v1 against our offline fixture instead.
        machine.succeed(request + " --fail-with-body -o /tmp/response.json http://127.0.0.1:8191/v1", timeout=150)
        machine.succeed("jq -e '.status == \"ok\" and .solution.status == 200 and (.solution.response | contains(\"byparr-vm-fixture-ok\"))' /tmp/response.json")
        machine.fail("journalctl -k -b --no-pager | grep -E 'segfault.*(libmozsandbox|libxul)'")
        machine.succeed("systemctl is-active podman-byparr.service media-vpn-proxy.service")
  '';
}
