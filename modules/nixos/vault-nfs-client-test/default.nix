# checks.x86_64-linux.vault-nfs-client: the vault's NFS server goes away.
#
# `bam` exports /vault with datasets below it (../vault-nfs-server.nix's
# options, on the test VLAN instead of wg-vault); `som` runs
# ../vault-nfs-client.nix, Webtor's soft share (../webtor/vault-remote.nix)
# and a real container slot with /vault/parquet as a bindfs share. bam's NFS
# port then drops every packet (no RST, as with a host that is off).
#   - units with a sandbox start promptly all the while, past every attribute
#     cache, also with an access to an unmounted dataset pending;
#   - the slot restarts meanwhile;
#   - a write begun during the outage is on bam afterwards, complete;
#   - som booted without bam: the slot runs, and gets its share once bam
#     exports it, though the mount failed many times before;
#   - who may read what: ids on the wire, the vault-ro group, and the uids
#     denied on /vault (../vault-ids.nix).
{ pkgs, hyperhermes }:
let
  inherit (pkgs) lib;
  common = import "${hyperhermes}/checks/slots/common.nix" { inherit pkgs; };
  bamIPv4 = "192.168.1.100";
in
pkgs.testers.runNixOSTest {
  name = "vault-nfs-client";
  globalTimeout = 1800;

  nodes.bam = {
    imports = [ ../vault-ids.nix ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = bamIPv4;
        prefixLength = 24;
      }
    ];
    virtualisation.emptyDiskImages = [
      256
      256
      256
    ];
    virtualisation.fileSystems =
      lib.mapAttrs
        (_: device: {
          inherit device;
          fsType = "ext4";
          autoFormat = true;
        })
        {
          "/vault/parquet" = "/dev/vdb";
          "/vault/media" = "/dev/vdc";
          "/vault/webtor" = "/dev/vdd";
        };
    services.nfs.server = {
      enable = true;
      exports = "/vault 192.168.1.0/24(rw,crossmnt,no_subtree_check,no_root_squash)";
    };
    services.nfs.settings.nfsd = {
      vers3 = false;
      vers4 = true;
      "vers4.0" = false;
      "vers4.1" = false;
      "vers4.2" = true;
      udp = false;
    };
    networking.firewall.allowedTCPPorts = [ 2049 ];
    networking.nftables.enable = true;
    environment.systemPackages = [ pkgs.acl ];
  };

  nodes.som =
    { config, ... }:
    {
      imports = [
        common.slotHost
        hyperhermes.nixosModules.container-slots
        ../vault-nfs-client.nix
        ../webtor/vault-remote.nix
      ];
      virtualisation = {
        memorySize = 2048;
        cores = 2;
        vlans = [ 1 ];
        # replaces fileSystems in a test VM
        fileSystems.${config.hyper.webtor.vaultRemote.mountPoint} =
          config.hyper.webtor.vaultRemote.fileSystem;
      };
      networking = {
        interfaces.eth1.ipv4.addresses = lib.mkForce [ ];
        interfaces.eth1.ipv6.addresses = lib.mkForce [ ];
        hosts.${bamIPv4} = [ "bam.wg-vault" ];
      };
      systemd.network.networks."40-br0".address = [ "192.168.1.200/24" ];

      hyper.webtor.vaultRemote.enable = true;
      services.container-slots = {
        enable = true;
        uplink = "eth1";
        uplinkMac = common.uplinkMacOf config;
        lanIPv4 = "192.168.1.0/24";
        ipv6Prefix = "2001:db8:1:2";
        deployKeys = [ common.adminKey ];
        slots.asof = {
          id = 1;
          mode = "lan";
          shares."/vault/parquet" = {
            source = "/vault/parquet";
            user = "slot-asof";
          };
        };
      };
      # as machines/som/container-slots.nix
      users.users.slot-asof = {
        isSystemUser = true;
        uid = 1201;
        group = "vault-parquet-rw";
      };
      users.users.dave.isNormalUser = true;
      # denied on /vault
      users.users.joe = {
        isNormalUser = true;
        uid = 1113;
      };
    };

  testScript = ''
    import time

    SHARE = "container-slot-asof-vault-parquet.service"
    coreutils = "${pkgs.coreutils}/bin"

    def cut():
        bam.succeed("nft add table inet cut; nft add chain inet cut in '{ type filter hook input priority -10; }'; nft add rule inet cut in tcp dport 2049 drop")

    def restore():
        bam.succeed("nft delete table inet cut")

    def in_slot(cmd):
        leader = som.succeed("machinectl show asof -p Leader --value").strip()
        return f"${pkgs.util-linux}/bin/nsenter -t {leader} -a {coreutils}/{cmd}"

    def sandboxed_starts(seconds):
        """A sandboxed unit starts within 5 s, again and again."""
        begin = time.monotonic()
        worst = 0.0
        while (since := time.monotonic() - begin) < seconds:
            t = time.monotonic()
            rc, out = som.execute("timeout 20 systemd-run --collect --wait -q -p ProtectSystem=strict -p PrivateTmp=yes -p ProtectHome=yes true 2>&1")
            took = time.monotonic() - t
            worst = max(worst, took)
            assert rc == 0 and took < 5, f"sandboxed unit {since:.0f} s into the outage: rc={rc} after {took:.1f} s {out}"
            som.execute("sleep 1")
        print(f"sandboxed starts over {seconds} s: worst {worst:.2f} s")

    start_all()
    bam.wait_for_unit("nfs-server.service")
    bam.succeed(
        "chown root:vault /vault/parquet && chmod 2775 /vault/parquet",
        "setfacl -m g:vault-ro:rx,g:vault-parquet-rw:rwx -m d:g:vault-ro:rx,d:g:vault-parquet-rw:rwx /vault/parquet",
        # by hand on the real bam too (../vault-ids.nix)
        "setfacl -m u:1113:--- /vault",
        "echo before > /vault/parquet/before; echo film > /vault/media/film",
    )

    with subtest("the share and the mounts while bam is up"):
        som.wait_for_unit("container@asof.service")
        som.wait_until_succeeds(in_slot("cat /vault/parquet/before"), timeout=120)
        som.succeed(in_slot("touch /vault/parquet/by-slot"))
        assert bam.succeed("stat -c %u /vault/parquet/by-slot").strip() == "1201"
        som.succeed("systemctl start var-lib-webtor-vault.mount")
        opts = som.succeed("findmnt -rn -t nfs4 -o OPTIONS --mountpoint /vault/parquet").strip()
        assert "hard" in opts.split(","), opts

    with subtest("who may read"):
        som.succeed("runuser -u momentum -- cat /vault/parquet/before")
        som.fail("runuser -u momentum -- touch /vault/parquet/x")
        som.fail("runuser -u joe -- cat /vault/parquet/before")
        som.fail("runuser -u joe -- ls /vault")

    with subtest("bam gone: sandboxed units start, a write waits"):
        cut()
        som.succeed("systemd-run --unit=writer " + in_slot("dd if=/dev/zero of=/vault/parquet/during bs=1M count=8 conv=fsync"))
        sandboxed_starts(100)
        # the first access to a dataset that is not mounted
        som.succeed("systemd-run --unit=pending ls /vault/media/")
        sandboxed_starts(10)
        assert som.succeed("systemctl show -p ActiveState --value writer.service").strip() == "active"

    with subtest("bam back: the write is complete, the share goes on"):
        restore()
        som.wait_until_succeeds("test $(systemctl show -p ActiveState --value writer.service) = inactive", timeout=180)
        assert bam.succeed("stat -c '%s %u' /vault/parquet/during").strip() == "8388608 1201"
        som.succeed("timeout 60 " + in_slot("cat /vault/parquet/before"))
        som.succeed("timeout 60 " + in_slot("touch /vault/parquet/after"))
        bam.succeed("test -e /vault/parquet/after")
        som.wait_until_succeeds("timeout 30 cat /vault/media/film", timeout=180)

    with subtest("the slot restarts while bam is gone"):
        cut()
        som.succeed("timeout 300 systemctl restart container@asof.service")
        som.wait_until_succeeds(in_slot("true"), timeout=60)
        sandboxed_starts(10)
        restore()
        som.wait_until_succeeds("timeout 10 " + in_slot("cat /vault/parquet/before"), timeout=300)

    with subtest("som boots while bam is gone"):
        cut()
        som.crash()
        som.start()
        som.wait_for_unit("container@asof.service")
        som.wait_for_unit("multi-user.target")
        sandboxed_starts(10)
        # the mount fails, and the share with it
        som.wait_until_succeeds("journalctl -b -u vault-parquet.mount | grep -q 'Failed to mount'", timeout=240)
        som.succeed(in_slot("true"))
        # bam answers, but does not export yet: every attempt fails at once
        bam.succeed("exportfs -ua")
        restore()
        failures = "journalctl -b -o cat -u vault-parquet.mount | grep -c 'Failed to mount'"
        som.wait_until_succeeds(f"test $({failures}) -ge 20", timeout=300)
        bam.succeed("exportfs -ra")
        som.wait_until_succeeds("timeout 10 " + in_slot("cat /vault/parquet/before"), timeout=300)
        som.succeed(in_slot("touch /vault/parquet/after-boot"))
        assert bam.succeed("stat -c %u /vault/parquet/after-boot").strip() == "1201"
        som.succeed(f"systemctl is-active {SHARE}")
  '';
}
