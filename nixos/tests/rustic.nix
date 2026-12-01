# services.rustic.backups against a repository that restic created, over
# garage's S3 API: rustic must reuse the repo without re-initialising it, its
# prepare/cleanup hooks and excludes must work, and restic must still read and
# verify everything rustic wrote and pruned.
{ pkgs, ... }:
let
  keyId = "GK0123456789abcdef01234567";
  secret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  s3Env = pkgs.writeText "s3-env" ''
    AWS_ACCESS_KEY_ID=${keyId}
    AWS_SECRET_ACCESS_KEY=${secret}
  '';
  passwordFile = toString (pkgs.writeText "password" "correcthorsebatterystaple");
  resticRepo = "s3:http://localhost:3900/backups/restic";
  restic = "set -a; . ${s3Env}; set +a; ${pkgs.restic}/bin/restic -r ${resticRepo} -o s3.region=garage --password-file ${passwordFile}";
in
{
  name = "rustic";
  nodes.machine = {
    virtualisation.diskSize = 2048;

    services.garage = {
      enable = true;
      package = pkgs.garage_2;
      settings = {
        replication_factor = 1;
        rpc_bind_addr = "[::]:3901";
        rpc_secret = "5c1915fa04d0b6739675c61bf5907eb0fe3d9c69850c83820f51b4d25d13868c";
        s3_api = {
          s3_region = "garage";
          api_bind_addr = "[::]:3900";
        };
      };
    };

    services.rustic.backups.s3 = {
      repository = "opendal:s3";
      inherit passwordFile;
      environmentFile = toString s3Env;
      initialize = true;
      backupPrepareCommand = ''
        rm -rf /snap
        mkdir /snap
        cp -a /data /snap/data
        touch /run/prepared
      '';
      backupCleanupCommand = "rm -rf /snap";
      paths = [ "/snap/data" ];
      exclude = [
        ".cache"
        "/snap/data/skip/*/big"
      ];
      inhibitsSleep = true;
      settings = {
        repository.options = {
          endpoint = "http://localhost:3900";
          bucket = "backups";
          root = "/restic";
          region = "garage";
        };
        backup.exclude-if-present = [ "CACHEDIR.TAG" ];
        snapshot-filter.filter-hosts = [ "machine" ];
        forget = {
          prune = true;
          keep-last = 1;
        };
      };
      checkTimerConfig.OnCalendar = "monthly";
      checkOpts = [
        "--read-data"
        "--read-data-subset=50%"
      ];
    };

    services.rustic.backups.local = {
      repository = "/var/lib/rustic-local";
      inherit passwordFile;
      initialize = true;
      paths = [ "/data" ];
      timerConfig = null;
    };
  };

  testScript = ''
    import json

    machine.wait_for_unit("garage.service")
    machine.wait_for_open_port(3900)
    node_id = machine.succeed("garage node id").split("@")[0]
    machine.succeed(f"garage layout assign -z dc1 -c 1G {node_id}")
    machine.succeed("garage layout apply --version 1")
    machine.succeed("garage key import --yes -n backup ${keyId} ${secret}")
    machine.succeed("garage bucket create backups")
    machine.succeed("garage bucket allow --read --write backups --key backup")

    machine.succeed(
        "mkdir -p /data/sub/.cache /data/skip/a/big /data/target",
        "echo keep >/data/keep.txt",
        "echo cached >/data/sub/.cache/x",
        "echo big >/data/skip/a/big/blob",
        "echo small >/data/skip/a/small",
        "echo 'Signature: 8a477f597d28d172789f06886806bc55' >/data/target/CACHEDIR.TAG",
        "echo build >/data/target/out",
    )

    def snapshots():
        return json.loads(machine.succeed("${restic} snapshots --json"))

    def ids():
        return sorted(s["id"] for s in snapshots())

    with subtest("restic creates the repository rustic will reuse"):
        machine.succeed("${restic} init")
        machine.succeed("${restic} backup /data")
        # another host's snapshots, which snapshot-filter must keep from forget
        machine.succeed("${restic} backup --host other /data")
        machine.succeed("${restic} backup --host other /data")
        other = sorted(s["id"] for s in snapshots() if s["hostname"] == "other")
        restic_config = machine.succeed("${restic} cat config")

    with subtest("the timers are active, and timerConfig = null makes none"):
        machine.succeed("systemctl is-active rustic-backups-s3.timer rustic-check-s3.timer")
        machine.fail("systemctl cat rustic-backups-local.timer")

    with subtest("rustic backs up into the restic repository without re-initialising it"):
        machine.succeed("systemctl start rustic-backups-s3.service")
        assert machine.succeed("${restic} cat config") == restic_config
        machine.succeed("test ! -e /snap")
        paths = sorted(s["paths"] for s in snapshots() if s["hostname"] == "machine")
        assert paths == [["/data"], ["/snap/data"]], paths

    with subtest("excludes match restic's semantics"):
        listing = machine.succeed("${restic} ls latest --host machine --path /snap/data")
        print(listing)
        for present in ["/snap/data/keep.txt", "/snap/data/skip/a/small"]:
            assert present in listing, f"{present} missing"
        for absent in ["/snap/data/sub/.cache", "/snap/data/skip/a/big", "/snap/data/target"]:
            assert absent not in listing, f"{absent} not excluded"

    with subtest("forget keeps one snapshot per group, and prune leaves a repo restic verifies"):
        machine.succeed("echo more >/data/more.txt")
        machine.succeed("systemctl start rustic-backups-s3.service")
        snaps = snapshots()
        assert len(snaps) == 4, snaps
        assert sorted(s["id"] for s in snaps if s["hostname"] == "other") == other
        machine.succeed("${restic} check --read-data")
        out = machine.succeed("${restic} dump latest /snap/data/more.txt --host machine --path /snap/data")
        assert out.strip() == "more", out

    with subtest("a failed prepare stops at the failing line and skips the backup; cleanup still runs"):
        before = ids()
        machine.succeed("rm /run/prepared && mv /data /data.off")
        machine.fail("systemctl start rustic-backups-s3.service")
        machine.succeed("test ! -e /run/prepared")
        machine.succeed("test ! -e /snap")
        assert ids() == before
        machine.succeed("mv /data.off /data")

    with subtest("the check unit gets its options, and the wrapper works"):
        execs = machine.succeed("systemctl show -p ExecStart rustic-check-s3.service")
        assert "--read-data-subset=50%" in execs, execs
        machine.succeed("systemctl start rustic-check-s3.service")
        machine.succeed("rustic-s3 snapshots")

    with subtest("initialize creates a new repository once"):
        machine.succeed("systemctl start rustic-backups-local.service")
        local_config = machine.succeed("cat /var/lib/rustic-local/config")
        machine.succeed("systemctl start rustic-backups-local.service")
        assert machine.succeed("cat /var/lib/rustic-local/config") == local_config
        local = machine.succeed(
            "${pkgs.restic}/bin/restic -r /var/lib/rustic-local --password-file ${passwordFile} snapshots --json"
        )
        assert len(json.loads(local)) == 2, local
  '';
}
