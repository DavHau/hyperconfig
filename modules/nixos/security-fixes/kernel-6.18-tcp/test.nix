# checks.x86_64-linux.kernel-6-18-tcp: a machine's own kernel has both fixes
# of ./default.nix; `stock`, the same kernel without them, must still show
# both faults, or this test proves nothing.
{
  pkgs,
  # a machine whose kernel is the plain patched one
  machine,
}:
let
  # The 6.18.72 queue has the first fix, so nixpkgs' kernel has it from then on.
  stock = machine.pkgs.linuxKernel.packages.linux_6_18;
  stockSays =
    if pkgs.lib.versionOlder stock.kernel.version "6.18.72" then "accepted" else "dropped";

  node = kernelPackages: {
    boot = {
      inherit kernelPackages;
      kernelParams = [
        "panic=0"
        "oops=panic"
      ];
    };
    environment.systemPackages = [ pkgs.python3 ];
  };
in
pkgs.testers.runNixOSTest {
  name = "kernel-6-18-tcp";

  nodes = {
    fixed = node machine.config.boot.kernelPackages;
    stock = node stock;
  };

  testScript = ''
    start_all()
    for m in (fixed, stock):
        m.wait_for_unit("multi-user.target")

    with subtest("CVE-2026-157839: segments from a v4-mapped source"):
        for m, want in ((fixed, "dropped"), (stock, "${stockSays}")):
            got = m.succeed("unshare -n python3 -P ${./v4mapped.py}").strip()
            assert got == want, f"{m.name}: {got}"

    with subtest("CVE-2026-157707: a zero initial window"):
        out = fixed.succeed("timeout 90 python3 -P ${./zero-window.py}")
        assert "survived" in out, out
        stock.execute("python3 -P ${./zero-window.py} >/dev/null 2>&1 &", check_return=False)
        stock.wait_for_console_text("divide error")
        # it panicked: the driver cannot shut it down
        stock.crash()
  '';
}
