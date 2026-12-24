# Storage integration: only QEMU-created disposable disks, no production data.
{ pkgs, production }:
pkgs.testers.runNixOSTest {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "storage-zfs-samba-production-vm";
  globalTimeout = pkgs.lib.mkForce 1200;

  nodes.server = { lib, pkgs, ... }: {
    imports = [
      ../nix/zfs.nix
      ../nix/samba.nix
      ../nix/media.nix
      ../nix/homepage.nix
    ];
    # Same kernel and ZFS as production; never import hardware-configuration.
    boot.supportedFilesystems = [ "zfs" ];
    boot.zfs = {
      inherit (production.boot.zfs) package extraPools forceImportRoot;
      # QEMU does not expose the real disks' persistent by-id names.
      devNodes = "/dev";
    };
    networking.hostId = "d15c0ffe";
    # Smaller ARC limit for the 4 GiB test VM, not a production change.
    boot.extraModprobeConfig = "options zfs zfs_arc_max=536870912";
    virtualisation.emptyDiskImages = [ 2048 2048 ];

    users.users.sergey.isNormalUser = true;
    users.users.outsider.isNormalUser = true;

    hardware.graphics.enable = lib.mkForce false;
    hardware.graphics.extraPackages = lib.mkForce [];
    services.jellyfin.hardwareAcceleration.enable = lib.mkForce false;
    services.jellyfin.transcoding.enableHardwareEncoding = lib.mkForce false;
    # Only storage-dependent services and the real dashboard status API.
    services.prowlarr.enable = lib.mkForce false;
    systemd.timers.prowlarr-configure.wantedBy = lib.mkForce [];
    services.homepage-dashboard.enable = lib.mkForce false;
    systemd.services.homepage-redsocks.wantedBy = lib.mkForce [];
    networking.firewall.extraCommands = lib.mkForce "";
    networking.firewall.extraStopCommands = lib.mkForce "";

    # Blank disks are provisioned by the first test step. On subsequent
    # boots the same production pool-import and service startup paths run.
    systemd.services.zfs-import-myraid1.unitConfig.ConditionPathExists =
      "/var/lib/storage-vm-pool-ready";
    systemd.services.qbittorrent.unitConfig.ConditionPathExists =
      "/var/lib/storage-vm-pool-ready";
    systemd.services.jellyfin.unitConfig.ConditionPathExists =
      "/var/lib/storage-vm-pool-ready";
    systemd.services.samba-smbd.unitConfig.ConditionPathExists =
      "/var/lib/storage-vm-pool-ready";
    # Avoid a nondeterministic scheduled snapshot during the assertions.
    # Run the production Sanoid unit explicitly.
    systemd.timers.sanoid.wantedBy = lib.mkForce [];

    environment.systemPackages = [
      pkgs.curl pkgs.jq pkgs.util-linux pkgs.iproute2
    ];
  };

  nodes.client = { lib, pkgs, ... }: {
    # Override the shared VM memory budget for the lightweight SMB client.
    virtualisation.memorySize = lib.mkForce 1024;
    environment.systemPackages = [ pkgs.samba pkgs.iproute2 ];
  };

  testScript = ''
    import json
    import shlex

    start_all()
    server.wait_for_unit("multi-user.target")
    client.wait_for_unit("multi-user.target")
    status = "curl -fsS --max-time 10 http://127.0.0.1:8083/status"
    # Production Samba allows IPv4 LAN clients only. Select the intended
    # address explicitly rather than depending on DNS address preference.
    lan_ip = json.loads(server.succeed("ip -j -4 addr show dev eth1"))[0]["addr_info"][0]["local"]
    assert lan_ip.startswith("192.168."), lan_ip
    smb_base = "smbclient //server/nas -I " + shlex.quote(lan_ip) + " -s /dev/null -m SMB3"
    share = smb_base + " -U sergey%storage-fixture-only"
    def smb(commands):
        return share + " -c " + shlex.quote(commands)

    with subtest("Missing pool reported as unavailable; create mirror on disposable disks"):
        server.wait_for_open_port(8083)
        missing = json.loads(server.succeed(status))
        assert missing["zfs"] == "Недоступен" and missing["zfsSnapshotCount"] == "—"
        server.fail("zpool list myraid1")
        server.succeed("test -b /dev/vdb && test -b /dev/vdc")
        for dev in ("/dev/vdb", "/dev/vdc"):
            assert int(server.succeed("blockdev --getsize64 " + dev).strip()) == 2147483648
            server.fail("blkid " + dev)
        # Production tmpfiles may have created empty mountpoint directories
        # on the initial blank root filesystem. Remove only empty placeholders.
        server.succeed("for p in /myraid1/nas/films /myraid1/nas /myraid1; do if test -d \"$p\"; then rmdir \"$p\" || exit 1; fi; done")
        server.succeed("zpool create -o ashift=12 -O mountpoint=/myraid1 -O compression=lz4 -O atime=off myraid1 mirror /dev/vdb /dev/vdc")
        server.succeed("zfs create myraid1/nas; zfs create myraid1/nas/films; zfs create myraid1/nas/Photos; zfs create myraid1/archive")
        for path in ("/myraid1", "/myraid1/nas", "/myraid1/nas/films", "/myraid1/nas/Photos", "/myraid1/archive"):
            server.succeed("findmnt -rn -o FSTYPE --mountpoint " + path + " | grep -Fx zfs")
        server.succeed("zpool list -H -o health myraid1 | grep -Fx ONLINE")
        server.succeed("zpool status myraid1 | grep mirror")
        server.succeed("zfs get -H -o value,source compression myraid1/nas/films | grep -F 'lz4'")
        assert "inherited from myraid1" in server.succeed("zfs get -H -o source compression myraid1/nas/films")
        server.succeed("touch /var/lib/storage-vm-pool-ready")
        server.succeed("systemd-tmpfiles --create --prefix=/myraid1/nas/films")
        server.succeed("stat -c '%U:%G %a' /myraid1/nas/films | grep -Fx 'qbittorrent:media 2775'")
        server.succeed("install -d -m 0700 -o sergey -g users /myraid1/nas/private")
        server.succeed("printf 'storage-fixture-only\\nstorage-fixture-only\\n' | smbpasswd -s -a sergey")
        server.succeed("printf 'other-fixture-only\\nother-fixture-only\\n' | smbpasswd -s -a outsider")
        server.succeed("systemctl start qbittorrent.service jellyfin.service samba-smbd.service")
        server.wait_for_open_port(445)
        server.wait_until_succeeds("curl -fsS http://127.0.0.1:8080/api/v2/app/preferences | jq -e '.save_path | startswith(\"/myraid1/nas/films\")'")

    with subtest("SMB LAN authentication and shared media permissions"):
        client.succeed(smb("ls"))
        client.fail(smb_base + " -N -c ls")
        client.fail(smb_base + " -U outsider%other-fixture-only -c ls")
        client.fail(smb_base + " -U sergey%wrong-fixture -c ls")
        # IPv6 is intentionally not in the production hosts allow list.
        ipv6 = json.loads(server.succeed("ip -j -6 addr show dev eth1 scope global"))[0]["addr_info"][0]["local"]
        assert ipv6.startswith("2001:db8:"), ipv6
        client.fail("smbclient //server/nas -I " + shlex.quote(ipv6) + " -s /dev/null -m SMB3 -U sergey%storage-fixture-only -c ls")
        server.succeed("journalctl -u samba-smbd --no-pager -o cat | grep -F 'Denied connection from 2001:db8:'")
        # A second routed subnet proves hosts allow, independently of passwords.
        server.succeed("ip addr add 198.51.100.11/24 dev eth1")
        client.succeed("ip addr add 198.51.100.10/24 dev eth1")
        client.succeed("ip -4 route get 198.51.100.11 | grep -F 'src 198.51.100.10'")
        client.fail("smbclient //server/nas -I 198.51.100.11 -s /dev/null -m SMB3 -U sergey%storage-fixture-only -c ls")
        server.succeed("journalctl -u samba-smbd --no-pager -o cat | grep -F 'Denied connection from 198.51.100.10'")
        client.succeed("ip addr del 198.51.100.10/24 dev eth1")
        server.succeed("ip addr del 198.51.100.11/24 dev eth1")
        # Jellyfin can initialize while the SMB access rules are exercised.
        server.wait_until_succeeds("curl -fsS http://127.0.0.1:8096/System/Info/Public")
        server.succeed("id -Gn sergey | grep -w media")
        server.succeed("systemctl show qbittorrent -p UMask --value | grep -Fx 0002")
        server.succeed("runuser -u qbittorrent -- sh -c 'umask 0002; printf torrent-data > /myraid1/nas/films/from-qbit.txt'")
        client.succeed(smb("cd films; get from-qbit.txt /tmp/qbit.txt; rename from-qbit.txt renamed.txt"))
        client.succeed("grep -Fx torrent-data /tmp/qbit.txt")
        server.succeed("runuser -u jellyfin -- cat /myraid1/nas/films/renamed.txt | grep -Fx torrent-data")
        client.succeed("printf smb-data > /tmp/smb.txt")
        client.succeed(smb("cd films; mkdir shared; cd shared; put /tmp/smb.txt from-smb.txt"))
        server.succeed("test $(stat -c '%G' /myraid1/nas/films/shared) = media && test $(stat -c '%G' /myraid1/nas/films/shared/from-smb.txt) = media")
        server.succeed("test -g /myraid1/nas/films/shared")
        server.succeed("runuser -u qbittorrent -- sh -c 'test -w /myraid1/nas/films/shared/from-smb.txt && printf +qbit >> /myraid1/nas/films/shared/from-smb.txt'")
        server.succeed("runuser -u jellyfin -- cat /myraid1/nas/films/shared/from-smb.txt | grep -Fx 'smb-data+qbit'")
        server.fail("runuser -u qbittorrent -- test -r /myraid1/nas/private")
        client.succeed(smb("cd films; del renamed.txt"))
        server.succeed("test ! -e /myraid1/nas/films/renamed.txt")

    with subtest("Real Sanoid snapshots and selective policy"):
        server.succeed("dd if=/dev/urandom of=/myraid1/nas/Photos/recover.bin bs=1M count=8 status=none")
        server.succeed("dd if=/dev/urandom of=/myraid1/nas/Photos/deleted.bin bs=1M count=8 status=none")
        original = server.succeed("sha256sum /myraid1/nas/Photos/recover.bin").split()[0]
        server.succeed("zfs snapshot myraid1/nas/Photos@manual-recovery")
        server.succeed("systemctl start --wait sanoid.service")
        snapshots = server.succeed("zfs list -H -r -t snapshot -o name myraid1").splitlines()
        assert any(s.startswith("myraid1/nas@autosnap_") for s in snapshots), snapshots
        assert any(s.startswith("myraid1/nas/Photos@autosnap_") for s in snapshots), snapshots
        assert not any(s.startswith(("myraid1/nas/films@", "myraid1/archive@", "myraid1@")) for s in snapshots), snapshots
        server.succeed("rm /myraid1/nas/Photos/recover.bin /myraid1/nas/Photos/deleted.bin; zpool sync myraid1")
        server.succeed("test ! -e /myraid1/nas/Photos/recover.bin")
        # Restore a single file rather than rolling back the entire dataset.
        server.succeed("cp --reflink=never /myraid1/nas/Photos/.zfs/snapshot/manual-recovery/recover.bin /myraid1/nas/Photos/recovered.bin")
        assert server.succeed("sha256sum /myraid1/nas/Photos/recovered.bin").split()[0] == original
        # The snapshot remains usable after restoration.
        server.succeed("zfs list -H -t snapshot myraid1/nas/Photos@manual-recovery")

    with subtest("Homepage real ZFS metrics and ARC"):
        server.succeed("systemctl restart family-status.service")
        server.wait_for_open_port(8083)
        server.wait_until_succeeds(status + " | jq -e '.zfs == \"ONLINE\"'")
        payload = json.loads(server.succeed(status))
        names = server.succeed("zfs list -H -r -t snapshot -o name myraid1").splitlines()
        assert payload["zfsSnapshotCount"] == str(len(names)), payload
        used = sum(int(s) for s in server.succeed("zfs list -H -p -r -t filesystem,volume -o usedbysnapshots myraid1").splitlines())
        assert used > 0, used
        scaled = used
        for unit in ("Б", "КиБ", "МиБ", "ГиБ", "ТиБ", "ПиБ"):
            if scaled < 1024 or unit == "ПиБ":
                expected = f"{scaled} Б" if unit == "Б" else f"{scaled:.1f}".replace(".", ",") + " " + unit
                break
            scaled /= 1024
        assert payload["zfsSnapshotSpace"] == expected, payload
        assert payload["zfsUsed"].endswith("%"), payload
        for field in ("zfsArcSize", "zfsArcMax", "zfsArcHitRate", "zfsRamWithoutArc"):
            assert payload[field] != "—", payload

    with subtest("Clean export, automatic import and persistence after reboot"):
        server.succeed("sync; systemctl stop qbittorrent.service jellyfin.service samba-smbd.service")
        server.succeed("zpool export myraid1")
        server.fail("zpool list myraid1")
        server.shutdown()
        server.start()
        server.wait_for_unit("multi-user.target")
        server.wait_for_unit("zfs-import-myraid1.service")
        server.wait_until_succeeds("findmnt -rn -o SOURCE --mountpoint /myraid1/nas/films | grep -Fx myraid1/nas/films")
        server.succeed("zpool list -H -o health myraid1 | grep -Fx ONLINE")
        assert server.succeed("sha256sum /myraid1/nas/Photos/recovered.bin").split()[0] == original
        server.succeed("zfs list -H -t snapshot myraid1/nas/Photos@manual-recovery")
        server.wait_for_unit("qbittorrent.service")
        server.wait_for_unit("jellyfin.service")
        server.wait_for_open_port(445)
        client.succeed(smb("cd films; cd shared; get from-smb.txt /tmp/reboot.txt"))
        client.succeed("grep -Fx 'smb-data+qbit' /tmp/reboot.txt")
        server.succeed("runuser -u jellyfin -- cat /myraid1/nas/films/shared/from-smb.txt | grep -Fx 'smb-data+qbit'")
        server.wait_for_open_port(8083)
        server.wait_until_succeeds(status + " | jq -e '.zfs == \"ONLINE\"'")
  '';
}
