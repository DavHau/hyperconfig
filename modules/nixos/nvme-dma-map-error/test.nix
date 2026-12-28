# checks.x86_64-linux.nvme-dma-map-error: writes to an NVMe disk behind an
# IOMMU while the DMA mapping fails (./fail-link.c). `fixed` runs som's own
# kernel and must write everything; `stock`, the same kernel without the patch,
# must still show the fault, or this test proves nothing.
{
  pkgs,
  # som's configuration
  som,
}:
let
  # Loaded by path: nixpkgs' module tree wants a certificate beside every
  # external module.
  failLink =
    kernelPackages:
    kernelPackages.callPackage (
      {
        stdenv,
        kernel,
        kernelModuleMakeFlags,
      }:
      stdenv.mkDerivation {
        name = "fail-link-${kernel.version}.ko";
        dontUnpack = true;
        nativeBuildInputs = kernel.moduleBuildDependencies;
        makeFlags = kernelModuleMakeFlags;
        preBuild = ''
          cp ${./fail-link.c} fail_link.c
          echo "obj-m := fail_link.o" > Makefile
          makeFlagsArray+=(-C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build "M=$PWD" modules)
        '';
        installPhase = "cp fail_link.ko $out";
      }
    ) { };

  node =
    kernelPackages:
    { config, ... }:
    {
      boot = {
        inherit kernelPackages;
        kernelParams = [ "intel_iommu=on" ];
      };
      environment.etc."fail_link.ko".source = failLink config.boot.kernelPackages;
      virtualisation.qemu.options = [
        "-machine q35,kernel-irqchip=split"
        "-device intel-iommu,intremap=on"
        "-drive if=none,id=nv,format=raw,file=nvme.img"
        "-device nvme,serial=NVME1,drive=nv"
      ];
    };
in
pkgs.testers.runNixOSTest {
  name = "nvme-dma-map-error";

  nodes = {
    fixed = node som.config.boot.kernelPackages;
    stock = node som.pkgs.linuxKernel.packages.linux_6_18;
  };

  testScript = ''
    import os

    # The IOMMU: the disk used an address that is not mapped.
    FAULT = "fault addr"
    FAILED = "/sys/module/fail_link/parameters/failed"

    for m in (fixed, stock):
        with open(os.path.join(m.state_dir, "nvme.img"), "wb") as f:
            f.truncate(256 << 20)
    start_all()

    def write(m):
        """rc of 64 KiB direct writes (many segments each) and their read-back."""
        return m.execute(
            "dd if=/dev/urandom of=/tmp/data bs=1M count=16 status=none"
            " && dd if=/tmp/data of=/dev/nvme0n1 bs=64k oflag=direct status=none"
            " && dd if=/dev/nvme0n1 bs=64k count=256 iflag=direct status=none | cmp - /tmp/data"
        )[0]

    for m in (fixed, stock):
        m.wait_for_unit("multi-user.target")
        kind = m.succeed("cat /sys/class/nvme/nvme0/device/iommu_group/type").strip()
        assert kind.startswith("DMA"), kind
        assert write(m) == 0, "writes fail without any fault"
        m.succeed("insmod /etc/fail_link.ko", "echo 20 > /sys/module/fail_link/parameters/count")

    with subtest("without the patch the request goes out unmapped"):
        assert write(stock) != 0, "no error: this test does not reach the fault"
        assert int(stock.succeed(f"cat {FAILED}")) > 0
        assert FAULT in stock.succeed("dmesg")

    with subtest("with it the request is tried again"):
        assert write(fixed) == 0, fixed.succeed("dmesg | tail -40")
        assert int(fixed.succeed(f"cat {FAILED}")) == 20
        kernel_log = fixed.succeed("dmesg")
        assert FAULT not in kernel_log and "I/O error" not in kernel_log, kernel_log
  '';
}
