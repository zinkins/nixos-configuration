# Production Immich modules on an isolated guest with a disposable ZFS disk.
{ pkgs, production, inputs }:
pkgs.testers.runNixOSTest {
  imports = [ (import ./common.nix { inherit production; }) ];
  name = "immich-postgresql-redis-production-vm";
  globalTimeout = pkgs.lib.mkForce 1800;

  nodes.server = { config, lib, pkgs, ... }: {
    _module.args.inputs = inputs;
    imports = [
      ../nix/immich.nix
      ../nix/immich-setup.nix
      ../nix/immich-archive.nix
      ../nix/immich-mailru-backup.nix
    ];
    boot.supportedFilesystems = [ "zfs" ];
    boot.zfs = {
      inherit (production.boot.zfs) package extraPools forceImportRoot;
      devNodes = "/dev";
    };
    networking.hostId = "1cc1cafe";
    boot.extraModprobeConfig = "options zfs zfs_arc_max=536870912";
    # Sparse synthetic disk; the actual archive cache requires 10 GiB free.
    virtualisation.emptyDiskImages = [ 16384 ];
    networking.hosts."192.168.1.1" = [ "webdav.cloud.mail.ru" ];
    boot.kernelModules = [ "fuse" ];

    # Test-only provisioning: no real cloud credentials, no model downloads,
    # no periodic job races. Keep real service commands and backup policy.
    services.immich.machine-learning.enable = lib.mkForce false;
    services.immich.environment.IMMICH_MACHINE_LEARNING_ENABLED = "false";
    systemd.services.zfs-import-myraid1.unitConfig.ConditionPathExists =
      "/var/lib/immich-vm-pool-ready";
    systemd.services.immich-server.wantedBy = lib.mkForce [];
    systemd.timers.immich-family-archive.wantedBy = lib.mkForce [];
    systemd.timers.immich-archive-worker.wantedBy = lib.mkForce [];
    systemd.timers.immich-doctor.wantedBy = lib.mkForce [];
    systemd.timers.restic-backups-immich-mailru.wantedBy = lib.mkForce [];
    systemd.services.restic-backups-immich-mailru.serviceConfig.TimeoutStartSec = "180s";

    users.users.fixture-outsider.isNormalUser = true;
    environment.systemPackages = [
      config.services.postgresql.package
      pkgs.curl pkgs.jq pkgs.python3 pkgs.imagemagick pkgs.util-linux
    ];
  };

  nodes.cloud = { lib, pkgs, ... }: {
    virtualisation.memorySize = lib.mkForce 1024;
    networking.firewall.allowedTCPPorts = [ 8686 ];
    environment.systemPackages = [ pkgs.imagemagick ];
    systemd.tmpfiles.rules = [ "d /var/lib/webdav-fixture 0755 root root -" ];
    systemd.services.webdav-fixture = {
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" "systemd-tmpfiles-setup.service" ];
      serviceConfig = {
        ExecStart = "${pkgs.rclone}/bin/rclone serve webdav /var/lib/webdav-fixture --addr :8686";
        Restart = "on-failure";
      };
    };
  };

  testScript = ''
    import json
    import shlex

    start_all()
    server.wait_for_unit("multi-user.target")
    cloud.wait_for_unit("multi-user.target")
    cloud.wait_for_open_port(8686)
    api = "${pkgs.python3}/bin/python3 ${./immich-api.py}"
    psql = "runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -At"
    backup = "restic-backups-immich-mailru.service"
    archive = "immich-family-archive.service"
    media = "/myraid1/nas/Photos"
    restore = "/var/lib/immich-vm-restore"
    ping = "curl -fsS --max-time 10 http://127.0.0.1:2283/api/server/ping | jq -e '.res == \"pong\"'"

    def query(sql, db="immich"):
        return server.succeed(psql + " -d " + shlex.quote(db) + " -c " + shlex.quote(sql)).strip()

    with subtest("Missing ZFS fails closed; prepare private storage on real ZFS"):
        server.fail("systemctl start immich-storage.service")
        server.succeed("test ! -e " + media)
        server.succeed("journalctl -u immich-storage -o cat --no-pager | grep -F 'is not mounted'")
        server.succeed("test -b /dev/vdb && test $(blockdev --getsize64 /dev/vdb) = 17179869184")
        server.fail("blkid /dev/vdb")
        server.succeed("zpool create -o ashift=12 -O mountpoint=/myraid1 -O compression=lz4 myraid1 /dev/vdb")
        server.succeed("zfs create myraid1/nas; zfs create myraid1/nas/Photos")
        server.succeed("findmnt -rn -o SOURCE --mountpoint " + media + " | grep -Fx myraid1/nas/Photos")
        server.succeed("touch /var/lib/immich-vm-pool-ready")
        server.succeed("touch " + media + "/existing-file")
        server.fail("systemctl start immich-storage.service")
        server.succeed("test -f " + media + "/existing-file && test $(stat -c '%U' " + media + ") = root")
        server.succeed("rm " + media + "/existing-file")
        server.succeed("systemctl reset-failed immich-storage.service; systemctl start immich-storage.service")
        server.succeed("stat -c '%U:%G %a' " + media + " | grep -Fx 'immich:immich 700'")
        server.fail("runuser -u fixture-outsider -- ls " + media)

    with subtest("Actual PostgreSQL, Redis socket and Immich schema initialization"):
        server.succeed("systemctl start postgresql.target redis-immich.service")
        server.wait_for_unit("postgresql.service")
        server.wait_for_unit("redis-immich.service")
        server.wait_until_succeeds(psql + " -d immich -c 'SELECT 1' | grep -Fx 1")
        server.succeed("systemctl start immich-server.service")
        server.wait_until_succeeds(ping, timeout=300)
        extensions = query("SELECT extname FROM pg_extension ORDER BY extname").splitlines()
        for name in ("unaccent", "uuid-ossp", "cube", "earthdistance", "pg_trgm", "vector", "vchord"):
            assert name in extensions, extensions
        mismatched = query("SELECT name || ':' || installed_version || '!=' || default_version FROM pg_available_extensions WHERE name IN ('vector','vchord') AND installed_version IS DISTINCT FROM default_version")
        assert not mismatched, mismatched
        assert query("SELECT count(*) FROM pg_database WHERE datcollversion IS NOT NULL AND datcollversion IS DISTINCT FROM pg_database_collation_actual_version(oid)", "postgres") == "0"
        assert query("SELECT to_regclass('public.asset') IS NOT NULL") == "t"
        server.succeed("test -S /run/redis-immich/redis.sock")
        server.succeed("python3 -c 'import socket; s=socket.socket(socket.AF_UNIX); s.connect(\"/run/redis-immich/redis.sock\"); s.sendall(b\"PING\\r\\n\"); assert s.recv(64)==b\"+PONG\\r\\n\"'")
        server.succeed("ss -ltn | grep -F '127.0.0.1:2283'")

    with subtest("Real read-only external WebDAV mount; photo uploads and shared album"):
        cloud.succeed("mkdir -p /var/lib/webdav-fixture/Family")
        cloud.succeed("magick -size 320x240 gradient:green-yellow /var/lib/webdav-fixture/Family/archive.jpg")
        external_sha = cloud.succeed("sha256sum /var/lib/webdav-fixture/Family/archive.jpg").split()[0]
        server.succeed("getent ahostsv4 webdav.cloud.mail.ru | grep -F 192.168.1.1")
        server.succeed("getent ahostsv4 cloud | grep -F 192.168.1.1")
        server.succeed("install -d -m 0700 /etc/immich-mailru /var/lib/immich-operator /var/lib/immich-vm")
        server.succeed("umask 077; printf '[mailru]\\ntype = webdav\\nurl = http://webdav.cloud.mail.ru:8686\\nvendor = other\\n' > /etc/immich-mailru/rclone.conf; printf 'vm-restic-password-only\\n' > /etc/immich-mailru/restic-password; printf 'unused-vm-only\\n' > /etc/immich-mailru/rclone-config-password; printf 'mailru:Family\\n' > /var/lib/immich-operator/archive-remote")
        server.succeed("systemctl start " + archive, timeout=120)
        server.wait_until_succeeds("mountpoint -q /mnt/immich-family-archive")
        assert server.succeed("runuser -u immich -- sha256sum /mnt/immich-family-archive/archive.jpg").split()[0] == external_sha
        server.fail("runuser -u immich -- touch /mnt/immich-family-archive/cannot-write")
        # Start with the archive already mounted, as on a normal boot.
        server.succeed("systemctl restart immich-server.service")
        server.wait_until_succeeds(ping, timeout=300)
        server.succeed("magick -size 320x240 gradient:red-blue /var/lib/immich-vm/managed.jpg; magick -size 320x240 gradient:blue-white /var/lib/immich-vm/offline.jpg")
        server.succeed(api + " setup", timeout=480)
        server.succeed(api + " verify")
        state = json.loads(server.succeed("cat /var/lib/immich-vm-state.json"))
        paths = query("SELECT \"originalPath\" FROM asset WHERE \"libraryId\" = '" + state["library"] + "'").splitlines()
        assert paths == ["/mnt/immich-family-archive/archive.jpg"], paths
        server.fail("find " + media + " -type f -exec sha256sum {} + | grep -F " + shlex.quote(external_sha))

    with subtest("Users, album, originals and database survive service restart"):
        server.succeed("systemctl stop immich-server.service")
        server.succeed("systemctl restart postgresql.service redis-immich.service")
        server.succeed("systemctl start immich-server.service")
        server.wait_until_succeeds(ping, timeout=300)
        server.succeed(api + " verify")

    with subtest("Production Restic backup over fixture WebDAV"):
        server.succeed("test -f " + media + "/thumbs/.immich && test -f " + media + "/encoded-video/.immich")
        server.succeed("runuser -u immich -- sh -c 'printf excluded > " + media + "/encoded-video/excluded-fixture.bin'")
        server.succeed("systemctl start " + backup, timeout=240)
        server.succeed("test -f /var/lib/immich-mailru-backup/last-success && test ! -e /var/lib/immich-mailru-backup/immich.pgcustom")
        stamp = server.succeed("stat -c %y /var/lib/immich-mailru-backup/last-success").strip()
        snapshots = json.loads(server.succeed("restic-immich-mailru snapshots --json"))
        assert len(snapshots) == 1, snapshots
        entries = [json.loads(line) for line in server.succeed("restic-immich-mailru ls latest --json").splitlines()]
        paths = [entry["path"] for entry in entries if entry.get("struct_type") == "node"]
        assert "/var/lib/immich-mailru-backup/immich.pgcustom" in paths, paths
        for generated in ("thumbs", "encoded-video"):
            prefix = media + "/" + generated + "/"
            assert prefix + ".immich" in paths, paths
            assert not any(p.startswith(prefix) and p != prefix + ".immich" for p in paths), paths
        assert not any(p.startswith("/mnt/immich-family-archive/") for p in paths), paths

    with subtest("Cloud outage is optional; local upload works and failed backup is not marked successful"):
        server.succeed("systemctl stop " + archive)
        cloud.succeed("systemctl stop webdav-fixture.service")
        server.fail("mountpoint -q /mnt/immich-family-archive")
        server.succeed(ping)
        server.succeed(api + " verify-offline", timeout=240)
        server.fail("systemctl start " + backup, timeout=240)
        assert server.succeed("stat -c %y /var/lib/immich-mailru-backup/last-success").strip() == stamp
        server.succeed("test ! -e /var/lib/immich-mailru-backup/immich.pgcustom")
        server.succeed(ping)
        cloud.succeed("systemctl start webdav-fixture.service")
        cloud.wait_for_open_port(8686)
        server.succeed("systemctl start " + archive, timeout=120)
        server.wait_until_succeeds("mountpoint -q /mnt/immich-family-archive")
        server.succeed("systemctl reset-failed " + backup)
        server.succeed("systemctl start " + backup, timeout=240)
        assert server.succeed("stat -c %y /var/lib/immich-mailru-backup/last-success").strip() != stamp

    with subtest("Restore actual encrypted backup and start Immich with restored DB and originals"):
        server.succeed("restic-immich-mailru restore latest --target " + restore, timeout=240)
        dump = restore + "/var/lib/immich-mailru-backup/immich.pgcustom"
        server.succeed("test -s " + dump + " && test -d " + restore + media)
        # All database and media mutations below are confined to this VM.
        # Keep the original synthetic database for comparison, never overwrite
        # an existing production database. PostgreSQL roles already exist.
        server.succeed("systemctl stop immich-server.service")
        query("CREATE DATABASE immich_vm_restore OWNER immich", "postgres")
        server.succeed("chmod 0755 " + restore + " " + restore + "/var " + restore + "/var/lib " + restore + "/var/lib/immich-mailru-backup; chmod 0644 " + dump)
        server.succeed("runuser -u postgres -- pg_restore --jobs=2 --exit-on-error --dbname=immich_vm_restore " + dump, timeout=240)
        assert query("SELECT count(*) FROM asset", "immich_vm_restore") == query("SELECT count(*) FROM asset")
        assert query("SELECT count(*) FROM album", "immich_vm_restore") == query("SELECT count(*) FROM album")
        query("ALTER DATABASE immich RENAME TO immich_vm_before_restore", "postgres")
        query("ALTER DATABASE immich_vm_restore RENAME TO immich", "postgres")
        server.succeed("mkdir -p /myraid1/vm-original-media; find " + media + " -mindepth 1 -maxdepth 1 -exec mv -t /myraid1/vm-original-media -- {} +")
        server.succeed("cp -a " + restore + media + "/. " + media + "/")
        server.succeed("stat -c '%U:%G %a' " + media + " | grep -Fx 'immich:immich 700'")
        server.succeed("systemctl start immich-server.service")
        server.wait_until_succeeds(ping, timeout=300)
        server.succeed(api + " verify-restored", timeout=180)
  '';
}
