/*
  A big red "Restart Needed" in the desktop's taskbar while a reboot is
  owed (the booted kernel, initrd, kernel modules or kernel-params differ
  from the current system's: a switch to a new kernel or driver), nothing
  otherwise. Dave's
  laptops are never rebooted by a job (their disk asks for a passphrase
  at boot; ../infra-space/auto-deploy.nix only switches them), so this is
  how he learns that a restart is due.

  One check, `restart-needed` (./restart-needed.sh, test ./test.nix), shown
  by each desktop's own bar, polling every 60 s so it appears/disappears
  after a switch without a re-login:
    - niri (noctalia bar, ../noctalia): the `hyperconfig/restart-needed`
      plugin (./noctalia-plugin), a red capsule, hidden when not owed;
    - KDE Plasma (joy): nixpkgs' "Command Output" plasmoid
      (plasma-applet-commandoutput) printing `restart-needed`'s output
      in big bold red (its QML text has no background colour), placed
      once into the first panel by a Plasma update script (runs at the
      next plasmashell start, i.e. joy's next login after the deploy;
      removing the widget by hand sticks).
  Bars pick up a new plugin/widget only when they start (amy: the next
  login or `systemctl --user restart noctalia-shell`); from then on the
  badge follows switches within 60 s.
  Both call the stable /run/current-system/sw/bin path, so a deploy that
  changes the script never leaves a bar pointing at an old store path.

  The same check is the fleet's one "reboot needed" rule (kernel, initrd,
  kernel modules incl. out-of-tree ones like NVIDIA, kernel-params):
  ../infra-space/auto-deploy and the skill's deploy-parallel.sh run
  ./restart-needed.sh on a target against the toplevel they deploy and
  reboot servers (`boot` + clean reboot, only if ./can-auto-unlock.sh says
  the root unlocks on its own) instead of switching live. Every machine
  imports this module (../common.nix); on machines that may reboot
  unattended (servers: hyper.selfHeal.unattendedReboot) a textfile metric
  `restart_needed` (../textfile-metrics.nix) backs the
  fleet-reboot-pending alert (../monitoring-alerts.nix): a server left on
  an old kernel/module set for 2 h. Two more gauges from the same check
  back fleet-boot-entry-stranded: boot_entry_pending (the boot default
  has other boot parts than the booted system: a reboot deploy wrote its
  entry) and reboot_scheduled (auto-deploy's reboot waiter is active); an
  entry pending with no waiter means the reboot will never come by itself
  (2026-12-16: som's waiter was stopped, nothing noticed for an hour).
  Laptops only get the badge.
*/
{
  config,
  lib,
  pkgs,
  options,
  ...
}:
let
  tool = pkgs.writeShellApplication {
    name = "restart-needed";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = builtins.readFile ./restart-needed.sh;
  };
  bin = "/run/current-system/sw/bin/restart-needed";
  plasma = config.services.desktopManager.plasma6.enable or false;

  # Plasma runs every update script in plasma/shells/<shell>/contents/updates
  # once (recorded by path in plasmashellrc's [Updates] performed).
  plasmaUpdate = pkgs.writeTextDir "share/plasma/shells/org.kde.plasma.desktop/contents/updates/hyperconfig-restart-needed.js" ''
    var plugin = "com.github.zren.commandoutput";
    var all = panels();
    var present = false;
    for (var i = 0; i < all.length; i++) {
      if (all[i].widgets(plugin).length > 0) { present = true; }
    }
    if (!present && all.length > 0) {
      var w = all[0].addWidget(plugin);
      w.currentConfigGroup = ["General"];
      w.writeConfig("command", "${bin}");
      w.writeConfig("interval", 60000);
      w.writeConfig("waitForCompletion", true);
      w.writeConfig("bold", true);
      w.writeConfig("fontSize", 16);
      w.writeConfig("textColor", "#ff2a2a");
    }
  '';
in
{
  imports = [ ../textfile-metrics.nix ];
  config = lib.mkMerge [
    { environment.systemPackages = [ tool ]; }
    (lib.mkIf (config.hyper.selfHeal.unattendedReboot or true) {
      hyper.textfileMetrics.restart-needed = {
        unit = "restart-needed-metrics";
        interval = "5min";
        keep = "restart_needed|boot_entry_pending|reboot_scheduled";
        service.description = "Write restart_needed, boot_entry_pending, reboot_scheduled for Alloy";
        files = [
          {
            file = "restart-needed.prom";
            command = "${lib.getExe tool} --prom";
          }
        ];
      };
    })
    (lib.mkIf plasma {
      environment.systemPackages = [
        pkgs.plasma-applet-commandoutput
        plasmaUpdate
      ];
    })
    (lib.optionalAttrs (options ? services.noctalia) {
      services.noctalia = lib.mkIf config.services.noctalia.enable {
        plugins.restart-needed = ./noctalia-plugin;
        settings = {
          # first in the right-hand group, before ../noctalia/layout.nix's mkBefore
          bar.default.end = lib.mkOrder 400 [ "restart-needed" ];
          widget.restart-needed = {
            type = "hyperconfig/restart-needed:badge";
            command = "${bin} --check";
          };
        };
      };
    })
  ];
}
