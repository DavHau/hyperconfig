# checks.dropbear-pq: ./default.nix as the site routers run it
# (../../home-networks/apply.py's init script: `-s -j -k -p 2222 -r <key>
# -D <dir>`, root's authorized_keys in that dir), against OpenSSH:
#   - root logs in with an authorized key over mlkem768x25519-sha256 and
#     over sntrup761x25519-sha512@openssh.com;
#   - every classical kex is refused at negotiation (the binary has none:
#     the server's KEXINIT lists the two PQ hybrids only, nothing else);
#   - no password login, no key outside the file, no port forwarding;
#   - the aarch64 router build is a static aarch64 binary offering the
#     same PQ kex and no classical one (strings: it does not run here).
{
  lib,
  testers,
  runCommand,
  file,
  binutils,
  dropbear-pq,
  dropbear-pq-aarch64,
  openssh,
}:
let
  # The client's key, made at build time (no key literal in the repo).
  clientKey = runCommand "dropbear-pq-test-key" { nativeBuildInputs = [ openssh ]; } ''
    mkdir $out
    ssh-keygen -q -t ed25519 -N "" -C test -f $out/k
  '';
  router = runCommand "dropbear-pq-aarch64-check" { nativeBuildInputs = [ file binutils ]; } ''
    b=${lib.getExe dropbear-pq-aarch64}
    file -L $b | tee /dev/stderr | grep -q 'ARM aarch64.*statically linked'
    strings $b > s
    grep -qx mlkem768x25519-sha256 s
    grep -qx sntrup761x25519-sha512@openssh.com s
    ! grep -E 'curve25519-sha256|ecdh-sha2-|diffie-hellman-group' s
    touch $out
  '';
in
testers.runNixOSTest {
  name = "dropbear-pq";
  globalTimeout = 300;
  nodes.router =
    { pkgs, ... }:
    {
      # The aarch64 build passed its checks (a dependency of this test).
      environment.etc."dropbear-pq-aarch64-check".source = router;
      users.users.root.password = "pw";
      networking.firewall.enable = false;
      systemd.services.dropbear-pq = {
        wantedBy = [ "multi-user.target" ];
        preStart = ''
          install -d -m 700 /etc/dropbear-pq
          install -m 600 ${clientKey}/k.pub /etc/dropbear-pq/authorized_keys
          [ -s /etc/dropbear-pq/hk ] || ${lib.getExe dropbear-pq} dropbearkey -t ed25519 -f /etc/dropbear-pq/hk
        '';
        script = "exec ${lib.getExe dropbear-pq} dropbear -F -E -s -j -k -p 2222 -r /etc/dropbear-pq/hk -D /etc/dropbear-pq";
      };
    };
  nodes.client =
    { pkgs, ... }:
    {
      environment.systemPackages = [ pkgs.openssh pkgs.sshpass ];
    };
  testScript = ''
    start_all()
    router.wait_for_open_port(2222)
    # The client's own network comes up independently of the router's port.
    client.wait_until_succeeds("ping -c1 -W1 router", timeout=60)
    client.succeed("install -m 600 ${clientKey}/k /root/k")
    client.succeed("ssh-keygen -q -t ed25519 -N ''' -f /root/other")
    ssh = ("ssh -F none -p 2222 -o BatchMode=yes -o StrictHostKeyChecking=no "
           "-o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes ")
    for kex in ["mlkem768x25519-sha256", "sntrup761x25519-sha512@openssh.com"]:
        out = client.succeed(f"{ssh} -i /root/k -o KexAlgorithms={kex} root@router id -u")
        assert out.strip() == "0", out
    for kex in ["curve25519-sha256", "ecdh-sha2-nistp256", "diffie-hellman-group14-sha256",
                "diffie-hellman-group16-sha512", "mlkem768nistp256-sha256"]:
        err = client.fail(f"{ssh} -i /root/k -o KexAlgorithms={kex} root@router true 2>&1")
        assert "no matching key exchange method" in err, err
    # The server's whole kex offer: the two PQ hybrids (plus extension markers).
    err = client.fail(f"{ssh} -i /root/k -o KexAlgorithms=curve25519-sha256 root@router true 2>&1")
    offer = err.split("Their offer: ")[1].split()[0].split(",")
    real = [k for k in offer if not k.startswith(("ext-info", "kex-strict", "kexguess"))]
    assert set(real) <= {"mlkem768x25519-sha256", "sntrup761x25519-sha512",
                         "sntrup761x25519-sha512@openssh.com"}, offer
    client.fail(f"{ssh} -i /root/other root@router true")
    client.fail("SSHPASS=pw sshpass -e ssh -F none -p 2222 -o StrictHostKeyChecking=no "
                "-o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no root@router true")
    # A forwarded connection to the router's own listener would print its banner.
    client.fail(f"timeout 10 {ssh} -i /root/k -W 127.0.0.1:2222 root@router < /dev/null | grep -q SSH-2.0")
  '';
}
