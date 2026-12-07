/*
  A big red "Restart Needed" in the desktop's taskbar while a reboot is
  owed (the booted kernel, initrd or kernel modules differ from the
  current system's: a switch to a new kernel), nothing otherwise. Dave's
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
    runtimeInputs = [ pkgs.coreutils ];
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
lib.mkMerge [
  { environment.systemPackages = [ tool ]; }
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
]
