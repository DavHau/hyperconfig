{ pkgs, ... }:
let
  # Patched Firefox: new tabs open as windows, tab bar collapsed
  # (pkgs/firefox-no-tabs, after friedow). Replaces the "No Tabs" extension.
  firefoxNoTabs = pkgs.wrapFirefox (pkgs.callPackage ../../pkgs/firefox-no-tabs { }) { };

  # Chrome + prefs shared by every profile below. Profile *state*
  # (cookies, logins, history, containers) stays separate — that is the
  # whole point of having more than one profile.
  commonProfile = {
    # extensions.packages = with pkgs.nur.repos.rycee.firefox-addons; [
    #   adsum-notabs
    #   bitwarden
    #   # duckduckgo-privacy-essentials
    #   # istilldontcareaboutcookies
    #   # immersive-translate # unfree
    #   # ublock-origin
    #   # vimium
    #   # vue-js-devtools
    # ];

    # Brave as the default engine. `force` overwrites the profile's
    # search.json.mozlz4 on activation — without it home-manager refuses
    # to touch an existing search database and the default stays whatever
    # the profile last saved.
    search = {
      force = true;
      default = "Brave";
      engines = {
        "Brave" = {
          urls = [
            {
              template = "https://search.brave.com/search";
              params = [
                {
                  name = "q";
                  value = "{searchTerms}";
                }
              ];
            }
          ];
          definedAliases = [ "@brave" ];
          icon = "https://search.brave.com/favicon.ico";
        };
      };
    };

    userChrome = ''
      #TabsToolbar { visibility: collapse !important; }
      #titlebar { visibility: collapse !important; }
      #sidebar-header { visibility: collapse !important; }
    '';

    # https://github.com/sherubthakur/dotfiles/tree/master/modules/firefox/config
    settings = {
      "app.update.auto" = false;

      "apz.gtk.kinetic_scroll.enabled" = false;
      "browser.gesture.pinch.in" = "";
      "browser.gesture.pinch.out" = "";
      "browser.gesture.pinch.in.shift" = "";
      "browser.gesture.pinch.out.shift" = "";

      "browser.fullscreen.autohide" = false;

      "browser.newtabpage.introShown" = false;
      "browser.shell.checkDefaultBrowser" = false;
      "browser.bookmarks.showMobileBookmarks" = false;
      "browser.aboutConfig.showWarning" = false;

      "browser.newtabpage.activity-stream.feeds.topsites" = false;
      "browser.newtabpage.activity-stream.improvesearch.topSiteSearchShortcuts" = false;
      # "startup.homepage_welcome_url" = "${./blank.html}";

      "browser.search.isUS" = false;
      "browser.search.region" = "DE";
      "browser.search.suggest.enabled" = false;

      # firefox-no-tabs: no tab bar, so drop the empty titlebar row.
      "browser.tabs.inTitlebar" = 0;
      "browser.sessionstore.resume_from_crash" = false;
      # New windows open the Firefox Home page (focused search box) and new
      # tabs open about:newtab (focused address bar) — never a saved homepage
      # like gmail. 1 = show homepage; about:home overrides whatever homepage
      # the profile has stored.
      "browser.startup.page" = 1;
      "browser.startup.homepage" = "about:home";
      "browser.newtabpage.enabled" = true;
      "browser.toolbars.bookmarks.visibility" = "never";
      "distribution.searchplugins.defaultLocale" = "en-US";
      "extensions.pocket.enabled" = false;
      "general.useragent.locale" = "en-US";

      # do not automatically block extensions on certain domains
      # TODO: is this really working?
      "extensions.quarantinedDomains.enabled" = false;

      # allow port 10080 access for qemu 80 host forward
      "network.security.ports.banned.override" = "10080";
      "privacy.trackingprotection.enabled" = true;
      "privacy.trackingprotection.socialtracking.annotate.enabled" = true;
      "privacy.trackingprotection.socialtracking.enabled" = true;

      "services.sync.declinedEngines" = "addons,passwords,prefs";
      "services.sync.engine.addons" = false;
      "services.sync.engine.passwords" = false;
      "services.sync.engine.prefs" = false;
      "services.sync.engineStatusChanged.addons" = true;

      "signon.rememberSignons" = false;

      "toolkit.legacyUserProfileCustomizations.stylesheets" = true;
    }
    # Local page translation also offered on late-rendering pages (Thai
    # shops); why: ../nixos/firefox-translations/prefs.nix header.
    // import ../nixos/firefox-translations/prefs.nix
    # WebGPU (navigator.gpu), off by default on Linux; why:
    # ../nixos/firefox-translations/webgpu.nix header.
    // import ../nixos/firefox-translations/webgpu.nix;
  };
in
{
  programs.firefox = {
    enable = true;

    # Profiles stay where they are (home-manager 26.11's new default would be
    # ~/.config/mozilla/firefox and needs a manual move of ~/.mozilla).
    configPath = ".mozilla/firefox";

    package = firefoxNoTabs;

    # The hand-installed "No Tabs" extension is obsolete with the patched
    # build: Firefox uninstalls a blocked extension on its next start.
    policies.ExtensionSettings."{c9f848fb-3fb6-4390-9fc1-e4dd4d1c5122}".installation_mode = "blocked";

    profiles.dave = commonProfile // {
      id = 0;
      isDefault = true;
    };

    # Second identity: separate cookie jar / logins, same chrome.
    # Launch with: firefox -P anthropic-2
    profiles.anthropic-2 = commonProfile // {
      id = 1;
      isDefault = false;
    };
  };
}
