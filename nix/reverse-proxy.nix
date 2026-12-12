{ inputs, lib, pkgs, ... }:

let
  localDomain = "home";
in
{
  # Explicit http:// local .home sites stay unchanged for older devices.
  # Separate public sharing and authenticated mobile HTTPS hosts use ACME.
  services.caddy = {
    enable = true;
    # Stable nixpkgs currently lags behind upstream Caddy security fixes.
    # Use Caddy 2.11.9 from the pinned Immich nixpkgs, but override its Go
    # builder with host go_1_27 (1.27.4), which fixes CVE-2026-97054.
    # Both the Immich default Go 1.27.3 and host default Go 1.26.10
    # are vulnerable, so do NOT use buildGoLatestModule here.
    package =
      let
        securityCaddy =
          (inputs.immich-nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.caddy).override {
            buildGoLatestModule = pkgs.buildGo127Module;
          };
      in
      assert lib.versionAtLeast securityCaddy.version "2.11.9";
      assert lib.versionAtLeast pkgs.go_1_27.version "1.27.4";
      # Caddy 2.11.9 has intermittent connection/timeout failures in its
      # upstream integration suite on the Nix builder. Keep every test
      # enabled, and retry only the observed flaky cases. Revisit this
      # workaround when the upstream package version changes.
      if securityCaddy.version != "2.11.9" then securityCaddy else
        securityCaddy.overrideAttrs (old:
          let
            original = ''buildGoDir test "$pkg"'';
            retry = ''
              if [[ "$pkg" == "./caddytest/integration" ]]; then
                for attempt in 1 2 3; do
                  testLog="$(mktemp)"
                  if (
                    export HOME="$(mktemp -d)"
                    export XDG_CONFIG_HOME="$HOME/.config"
                    export XDG_DATA_HOME="$HOME/.local/share"
                    export XDG_CACHE_HOME="$HOME/.cache"
                    buildGoDir test "$pkg"
                  ) >"$testLog" 2>&1; then
                    cat "$testLog"
                    rm -f "$testLog"
                    break
                  fi
                  cat "$testLog" >&2
                  # Do not retry compiler failures or any unexpected
                  # top-level test failure. A persistent failure is fatal.
                  if [[ "$attempt" == 3 ]] || ! awk '
                    /^--- FAIL: / {
                      seen = 1
                      if ($3 !~ /^(TestReverseProxyRequestBodyTimeout|TestUriReplace|TestH2ListenerWithoutTLS|TestHttpRequestLocalPortPlaceholder)$/)
                        unexpected = 1
                    }
                    END { exit !(seen && !unexpected) }
                  ' "$testLog"; then
                    rm -f "$testLog"
                    exit 1
                  fi
                  rm -f "$testLog"
                  echo "Retrying Caddy upstream integration suite after known intermittent failure ($attempt/3)" >&2
                done
              else
                buildGoDir test "$pkg"
              fi
            '';
          in
          assert lib.hasInfix original old.checkPhase;
          { checkPhase = lib.replaceStrings [ original ] [ retry ] old.checkPhase; });
    httpPort = 80;
    httpsPort = 443;

    virtualHosts = {
      "http://family.${localDomain}".extraConfig = ''
        handle_path /school-diary/* {
          reverse_proxy 127.0.0.1:8084
        }
        handle_path /family-location/* {
          reverse_proxy 127.0.0.1:8085
        }
        handle {
          reverse_proxy 127.0.0.1:8082
        }
      '';

      "http://prowlarr.${localDomain}".extraConfig = ''
        reverse_proxy 127.0.0.1:9696
      '';

      "http://qbittorrent.${localDomain}".extraConfig = ''
        reverse_proxy 127.0.0.1:8080 {
          # qBittorrent validates Host by default. Keep the upstream Host local
          # and make the browser origin headers match it. qBittorrent checks
          # Host, Origin and Referer for requests for Web UI assets and returns
          # 401 when Caddy only rewrites Host.
          header_up Host 127.0.0.1:8080
          header_up Origin http://127.0.0.1:8080
          header_up Referer http://127.0.0.1:8080/
        }
      '';

      "http://jellyfin.${localDomain}".extraConfig = ''
        reverse_proxy 127.0.0.1:8096
      '';

      "http://photos.${localDomain}".extraConfig = ''
        # Local setup and administration; phones use immich.zinkin.me.
        reverse_proxy 127.0.0.1:2283
      '';

      "photos.zinkin.me".extraConfig = ''
        # Public HTTPS only to the read-only share proxy. Never forward this
        # hostname to Immich's full API on port 2283.
        reverse_proxy 127.0.0.1:3125
      '';

      "http://adguard.${localDomain}".extraConfig = ''
        reverse_proxy 127.0.0.1:3000
      '';
    };
  };

  # Caddy is the only browser-facing entry point. On the home router, forward
  # *only TCP 443* from the Internet to this NixOS host. TCP 80 stays LAN-only:
  # forwarding 80 would also expose http://*.home virtual hosts via Host headers.
  # TLS-ALPN-01 on TCP 443 allows public certificate issuance without WAN:80.
  networking.firewall.allowedTCPPorts = [ 80 443 ];
}
