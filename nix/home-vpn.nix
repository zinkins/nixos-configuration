{ pkgs, ... }:

let
  timewebPublicKey = "RicqeDa+QbDBYXzEaYRIIdIlhzdFH5YbL1a+mecRaxQ=";
  directEndpoint = "45.139.76.234:51822";
in
{
  # Keep the Express public endpoint as operator-supplied configuration.
  systemd.services.wg-quick-wg-home.serviceConfig.EnvironmentFile =
    "-/etc/wireguard/wg-home-endpoint.env";

  networking.wg-quick.interfaces.wg-home = {
    autostart = true;
    address = [ "10.77.77.2/30" ];
    privateKeyFile = "/etc/wireguard/wg-home.key";
    generatePrivateKeyFile = true;
    # Fit the 1400-byte Express WAN link including WireGuard encapsulation.
    mtu = 1320;

    # Set only the selected endpoint after wg-quick installs the private key.
    postUp = ''
      ${pkgs.wireguard-tools}/bin/wg set wg-home peer ${timewebPublicKey} \
        endpoint "''${WG_HOME_ENDPOINT:-${directEndpoint}}"
    '';

    peers = [
      {
        publicKey = timewebPublicKey;
        allowedIPs = [
          "10.77.77.1/32"
          "172.29.172.2/32"
        ];
        persistentKeepalive = 25;
      }
    ];
  };

  systemd.tmpfiles.rules = [ "d /etc/wireguard 0700 root root -" ];
}
