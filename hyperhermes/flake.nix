{
  description = "hyperhermes: NixOS modules that run hermes-agent for several agents on one host";

  inputs = {
    # A consumer that makes this follow its own nixpkgs builds against
    # that one instead.
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

    hermes-agent.url = "github:NousResearch/hermes-agent/v1.1.2";
    hermes-agent.inputs.nixpkgs.follows = "nixpkgs";
    # hermes-agent uses home-manager only for its own checks (its flake.nix
    # says so); pointing the input at this flake keeps home-manager out of
    # the lock file.
    hermes-agent.inputs.home-manager.follows = "";

    # The phone apps' builds (pkgs/android-apps) only: their gradle lock
    # files hold exactly the plugins this nixpkgs' gradle fetches, so it
    # moves only together with them (pkgs/android-apps/README.md), never
    # with a consumer's nixpkgs bump.
    nixpkgs-android-apps.url = "github:NixOS/nixpkgs/e21fec321d73511849707a7585e4ea155ee4bf40";
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-android-apps,
      hermes-agent,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      system = "x86_64-linux";
      # (with `<check>.only.<section>`, a VM test's chosen sections)
      pkgs = nixpkgs.legacyPackages.${system}.extend (import ./lib/vm-test);
      # core's default package (upstream with the wheel patches), which the
      # checks run: the dashboards' group check is one of the patches.
      hermesPackage = import ./modules/core/package.nix {
        inherit lib system hermes-agent;
      };
    in
    {
      # One module per feature; `default` imports all of them, each off
      # until enabled.
      nixosModules = {
        core = import ./modules/core { inherit hermes-agent; };
        exposure = ./modules/exposure.nix;
        sso = ./modules/sso.nix;
        browser = ./modules/browser;
        wallet = ./modules/wallet;
        rea = ./modules/rea;
        teamclaude = ./modules/teamclaude.nix;
        claude-auth = ./modules/claude-auth;
        # Not lib.modules.importApply: its wrapper module moves these
        # modules' definitions within list-typed options (PATH order,
        # ssh_config blocks) on every importer; each module names its own
        # file (`_file`) for error messages instead.
        desktop = import ./modules/desktop { inherit hermes-agent; };
        dashboards = ./modules/dashboards;
        publish = ./modules/publish;
        mail = ./modules/mail;
        # One shared speech-to-text server for every agent's voice notes.
        stt = ./modules/stt;
        vault-request = ./modules/vault-request;
        # Zulip as an agent's chat front-end and tools (agents.<name>.zulip).
        zulip = ./modules/zulip;
        # Our signed builds of the Hermes phone apps, served for Obtainium.
        android-apps = ./modules/android-apps.nix;
        # Agent slots (a NixOS container per agent) on container-slots,
        # which is generic (not hermes-specific) and also usable alone;
        # slots imports it.
        container-slots = ./modules/container-slots.nix;
        slots = ./modules/slots;
        # For the system inside a container slot (not the host): what
        # every slot guest needs (nspawn, sshd with the host's keys), the
        # storage convention's tool defaults and scratch ~/.cache.
        slot = ./modules/slot;
        # ssh client keepalive default (a last `Host *` in ssh_config);
        # slot and local-container guests import it.
        ssh-keepalive = ./modules/ssh-keepalive.nix;
        default = {
          imports = [
            self.nixosModules.core
            self.nixosModules.exposure
            self.nixosModules.sso
            self.nixosModules.browser
            self.nixosModules.wallet
            self.nixosModules.rea
            self.nixosModules.teamclaude
            self.nixosModules.claude-auth
            self.nixosModules.desktop
            self.nixosModules.dashboards
            self.nixosModules.publish
            self.nixosModules.mail
            self.nixosModules.stt
            self.nixosModules.vault-request
            self.nixosModules.zulip
            self.nixosModules.android-apps
            self.nixosModules.slots
          ];
        };
        # Not a feature, so not in `default`: fills core's and the
        # features' secret paths from clan vars when the importing system
        # is a clan machine.
        clan = ./modules/clan.nix;
        # The local deployment on a workstation: hyperhermes (default) in a
        # NixOS container, forwarded to the host's loopback.
        local-container = lib.modules.importApply ./modules/local-container {
          hyperhermes = self.nixosModules.default;
        };
      };

      # A workstation with the local deployment (./example).
      nixosConfigurations.example = lib.nixosSystem {
        inherit system;
        modules = [
          self.nixosModules.local-container
          ./example/configuration.nix
        ];
      };

      packages.${system} = {
        tcp-owner-bridge = import ./pkgs/tcp-owner-bridge { inherit pkgs; };
        # The browser feature's own builds (the module calls them with the
        # host's pkgs): Camoucat, camofox-browser with its captcha plugin
        # and the older Camoufox it drives, and the two Python libraries a consumer's own browser tooling
        # needs, built for pkgs.python3.
        camoucat = pkgs.callPackage ./pkgs/camoufox/browser.nix { };
        camoufox = pkgs.callPackage ./pkgs/camofox-browser/camoufox.nix { };
        camofox-browser = pkgs.callPackage ./pkgs/camofox-browser { };
        camoucat-python = pkgs.python3Packages.callPackage ./pkgs/camoufox/python.nix { };
        captchakraken-python = pkgs.python3Packages.callPackage ./pkgs/captchakraken/python.nix { };
        hermes-desktop = import ./pkgs/hermes-desktop { inherit pkgs hermes-agent; };
        # REA, the CLI and MCP server of nixosModules.rea (which calls it
        # with the host's pkgs).
        rea-agents = pkgs.callPackage ./pkgs/rea-agents { };
      }
      # The Hermes phone apps with our patches, unsigned (pkgs/android-apps;
      # nixosModules.android-apps signs and serves them). The Android SDK
      # is unfree and wants its license accepted.
      // (import nixpkgs-android-apps {
        inherit system;
        config = {
          android_sdk.accept_license = true;
          # This instance builds only these two apps: the unfree parts are
          # the SDK's (meta.position is not set yet when the predicate runs).
          allowUnfree = true;
        };
      }).callPackages ./pkgs/android-apps { };

      # For consumers that must name an agent's paths, ports or units
      # without evaluating the host that runs it (lib/core.nix: stateDir,
      # workspace, agentUnits, chain, dashboardPortFor, ...), plus:
      #   mkAgentSkill pkgs { name; src; packages; }  one skill package,
      #   pythonVenv pkgs   the agents' writable venv unit factory, and
      #   pythonPackages    its default library set, for a host the agents
      #                     ssh into (e.g. built against CUDA there).
      lib = import ./lib/core.nix { inherit lib; } // {
        mkAgentSkill = import ./lib/agent-skill.nix;
        # mkSelfSkill pkgs { agent; host; url; issuer; accounts; frontDoor; }:
        # an agent's hermes-self skill, for agents published outside
        # nixosModules.dashboards (which adds it to each of its own).
        mkSelfSkill = import ./lib/self-skill.nix;
        sso = import ./lib/sso.nix { inherit lib; };
        # Generator names of nixosModules.clan (teamclaudeGenerator, ...).
        clan = import ./lib/clan.nix;
        pythonVenv =
          pkgs:
          import ./lib/python-venv.nix {
            inherit (pkgs) lib;
            inherit pkgs;
          };
        pythonPackages = import ./lib/python-packages.nix;
      };

      checks.${system} = {
        core = import ./checks/core { inherit pkgs self; };
        # Chosen sections of a VM test, and waits that end early (lib/vm-test).
        vm-test = import ./checks/vm-test { inherit pkgs nixpkgs; };
        # A systemd-nspawn container, no VM: the venv's wheel libraries
        # reach its interpreter only, not the gateway, its terminal
        # commands or a login shell.
        wheel-libs = import ./checks/wheel-libs { inherit pkgs self; };
        # A dashboard restart drains, keeps the interrupted chat turn and
        # continues it without a client; a user Stop is not continued.
        resume = import ./checks/resume { inherit pkgs self; };
        # Container: the gateway unit restarted (and SIGKILLed) mid-work;
        # subagent, chat turn and background job continue.
        restart-durability = import ./checks/restart-durability { inherit pkgs self; };
        # Root's hermes-notify: a message from another agent into a chat
        # session, steered or as a new turn, never as the owner's.
        agent-notify = import ./checks/agent-notify { inherit pkgs self; };
        # Every agent and later profile gets a real compaction summary:
        # Opus 5.6 with an Anthropic credential, else the main model.
        compaction = import ./checks/compaction { inherit pkgs self; };
        # services.hyperhermes.hardening, with io_uring off host-wide.
        hardening = import ./checks/hardening { inherit pkgs self; };
        # getting-software: the skill in every agent's roots, and nix
        # shell/run, nix-locate and comma working from an agent, offline.
        software = import ./checks/software { inherit pkgs self; };
        # An agent's crash-looping unit and unprotected program reach it as
        # one message each; what a profile holds stays quiet (VM).
        upkeep = import ./checks/upkeep { inherit pkgs self; };
        # agent-run: an agent's long jobs across a reboot and a power cut (VM).
        long-jobs = import ./checks/long-jobs { inherit pkgs self; };
        # agents.<name>.paused: switches exit 0, the others' user units
        # still reload, a paused agent's units and manager stay down.
        paused = import ./checks/paused { inherit pkgs self; };
        # A switch to another hermes package restarts gateway and
        # dashboard onto it even when a client starts them mid-switch;
        # hermes-runtime-check names a process left on the old one.
        package-switch = import ./checks/package-switch { inherit pkgs self; };

        local-sso = import ./checks/local-sso {
          inherit pkgs self hermesPackage;
        };

        locked-config = import ./checks/locked-config {
          inherit pkgs self hermesPackage;
        };

        public = import ./checks/public {
          inherit pkgs self hermesPackage;
        };

        # Local mode: published ports behind the local dex, end to end.
        publish = import ./checks/publish { inherit pkgs self; };

        browser = import ./checks/browser { inherit pkgs self; };
        # The headless browser retry of web_extract for real: library,
        # Playwright and browser build together, and no other host dialled.
        camoucat = import ./checks/camoucat { inherit pkgs; };
        wallet = import ./checks/wallet { inherit pkgs self; };
        # nixosModules.android-apps: signs at runtime, serves /apps/
        # without the host's sign-in.
        android-apps = import ./checks/android-apps { inherit pkgs self; };
        mail = import ./checks/mail { inherit pkgs self; };
        # The shared STT server: en/de/th voice notes through an agent's own
        # hermes, access for agents only, no network for the server.
        stt = import ./checks/stt { inherit pkgs self; };
        # A request link, the signed-in owner saving a test card into the
        # agent's vault, and the refusals (reuse, cross-site, another
        # agent's owner).
        vault-request = import ./checks/vault-request { inherit pkgs self hermesPackage; };
        # Generic secrets: masked field and link in, http/exec use, refusals, no trace.
        secret-request = import ./checks/secret-request { inherit pkgs self hermesPackage; };
        # Offline: the same tools' own code against the real store (create-only
        # under a race, a lost reply, capture, the value in no raw result).
        secret-tools = import ./checks/secret-tools { inherit pkgs hermesPackage; };
        # A Zulip bot agent against a fake Zulip: one reply per allowed
        # mention or DM, strangers ignored, the allowlist across a restart.
        zulip = import ./checks/zulip { inherit pkgs self; };
        # The vault out of the agent's reach: migration, refusals, fills.
        vault-broker = import ./checks/vault-broker { inherit pkgs self; };
        slots = import ./checks/slots { inherit pkgs self; };
        slots-local = import ./checks/slots/local.nix { inherit pkgs self; };
        container-slots-storage = import ./checks/container-slots-storage { inherit pkgs self; };
        # Memory limits never stall the host: a slot's hog at a soft cap
        # (stall), at a guard (no swap), at a hard cap with and without
        # swap, and oomd's pressure kill; prints the measured latencies.
        container-slots-memory = import ./checks/container-slots-memory { inherit pkgs self; };
        # Offline: every main model gets a working image path on the
        # patched package (native for vision-capable ones, p0's Qwen as
        # the describer for text-only ones).
        vision = import ./checks/vision { inherit pkgs hermesPackage; };
        # Offline: model_catalog.openrouter_all_models lists every
        # tool-capable OpenRouter model after the curated ones, on every
        # picker surface.
        openrouter-catalog = import ./checks/openrouter-catalog { inherit pkgs hermesPackage; };
        openrouter-native = import ./checks/openrouter-native { inherit pkgs hermesPackage; };
        openrouter-no-batch = import ./checks/openrouter-no-batch { inherit pkgs hermesPackage; };
        subagent-shell = import ./checks/subagent-shell { inherit pkgs hermesPackage; };
        # Offline: web_extract retries a page blocked from this host through
        # the residential proxy by itself (ccTLD country, caps, 402 latch,
        # opt-out), never a search-engine page; web_extract's `country`.
        web-extract = import ./checks/web-extract { inherit pkgs hermesPackage; };
        # Offline: with HERMES_GATEWAY_MANAGED_UNIT, no client or
        # `gateway run` starts a gateway beside the agent's unit.
        managed-unit = import ./checks/managed-unit { inherit pkgs hermesPackage; };
        # Offline: the Zulip plugin's tests (upstream's, adapted) and
        # hyperhermes' (gating, allowlist, context, tools) on a fake Zulip.
        zulip-plugin = import ./checks/zulip-plugin {
          inherit pkgs hermesPackage;
          plugin = pkgs.callPackage ./pkgs/hermes-zulip-plugin { };
        };
        # Offline: memory.background_consolidation "auto" applies the
        # background review's patch/remove with a snapshot; "stage" stages.
        memory-consolidation = import ./checks/memory-consolidation { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a gateway's credential never reaches api.anthropic.com.
        anthropic-env-base-url = import ./checks/anthropic-env-base-url { inherit pkgs hermesPackage hermes-agent; };
        # Offline: the history page revalidates (ETag, 304 when unchanged).
        messages-etag = import ./checks/messages-etag { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a restore cuts only the chosen row, a deep cut asks with
        # its numbers, one cut undoes as history (hermes-rewind-guard.patch).
        rewind-guard = import ./checks/rewind-guard { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a long wait on a silent process blocks until exit/output
        # where no completion notice reaches the caller (subagents).
        process-wait-silent = import ./checks/process-wait-silent { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a filename search for a bare word finds names containing
        # it; a regex-looking pattern gets a glob hint.
        search-files-fallback = import ./checks/search-files-fallback { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a change notice reads the changed session rows only, and
        # says what a read of every row would say.
        change-watcher-reads = import ./checks/change-watcher-reads { inherit pkgs hermesPackage hermes-agent; };
        prompt-cache-generation = import ./checks/prompt-cache-generation { inherit pkgs hermesPackage hermes-agent; };
        roster-count = import ./checks/roster-count { inherit pkgs hermesPackage hermes-agent; };
        trigram-sessions = import ./checks/trigram-sessions { inherit pkgs hermesPackage hermes-agent; };
        recent-sessions = import ./checks/recent-sessions { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a subagent continued after its 5 minute cache expired asks
        # for 1 hour; every other session keeps its tier.
        continued-subagent-cache = import ./checks/continued-subagent-cache { inherit pkgs hermesPackage hermes-agent; };
        # Offline: tool_describe and tool_call take the tool names an
        # Anthropic OAuth prompt shows, skill_view the skill names.
        bridge-oauth-names = import ./checks/bridge-oauth-names { inherit pkgs hermesPackage hermes-agent; };
        # A full storage limit names ~/scratch.
        quota-hint = import ./checks/quota-hint { inherit pkgs hermesPackage hermes-agent; };
        # Offline: agents with approvals off are not lent to other machines'
        # group chats, and no gateway listens for them.
        room-link-off = import ./checks/room-link-off { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a gateway stop during a system shutdown fits the unit's
        # budget; a deploy restart keeps the full drain.
        system-shutdown-stop = import ./checks/system-shutdown-stop { inherit pkgs hermesPackage hermes-agent; };
        # The masked secret prompt's answer to a bound caller, not the .env.
        secret-capture-sink = import ./checks/secret-capture-sink { inherit pkgs hermesPackage hermes-agent; };
        # Offline: Claude Opus 5.6 has mandatory thinking, a price, catalog rows.
        claude-opus-5-6 = import ./checks/claude-opus-5-6 { inherit pkgs hermesPackage hermes-agent; };
        # Offline: a config still on a superseded seed model moves to the
        # new initialModel once; the user's own pick stays.
        model-supersede = import ./checks/model-supersede { inherit pkgs self; };
        # Offline: an on-demand dashboard exits once idle, never mid-work.
        dashboard-idle-exit = import ./checks/dashboard-idle-exit { inherit pkgs hermesPackage hermes-agent; };
        # Offline: restart durability (restart-safe background jobs, subagent
        # auto-resume refund + note, chat-turn auto-continue, one-shot exit 75).
        restart-durability-tests = import ./checks/restart-durability-tests { inherit pkgs hermesPackage hermes-agent; };
        # Offline: `lazy: true` MCP servers register from the schema cache
        # (an absent ttlMs is no expiry hint).
        mcp-lazy = import ./checks/mcp-lazy { inherit pkgs hermesPackage hermes-agent; };
        # Offline: the packaged WhatsApp bridge is the one that runs (not a
        # stale HERMES_HOME mirror) and passes the adapter's token proof.
        whatsapp-bridge = import ./checks/whatsapp-bridge { inherit pkgs hermesPackage hermes-agent; };
        # Offline: chat uploads up to 1 GiB (streamed), the 16 MiB data-URL
        # read-back, staged receipts on the TUI gateway's file.attach.
        chat-upload-1g = import ./checks/chat-upload-1g { inherit pkgs hermesPackage hermes-agent; };
        # Offline: browser_vault fills a card only into a known processor's
        # card frame embedded directly in the bound checkout (CDP and the
        # Camofox page backend), after consent.
        vault-payment-frames = import ./checks/vault-payment-frames { inherit pkgs hermesPackage hermes-agent; };
        # Evaluation only: teamclaude, claude-auth, desktop and rea on a
        # system without clan, secrets as runtime paths.
        client-features = import ./checks/client-features { inherit pkgs self; };
        # Evaluation only: nixosModules.clan's generator names and the
        # secret paths they fill, against a stub clan.core.vars.
        clan-eval = import ./checks/clan-eval { inherit pkgs self; };
        # nixosModules.local-container with the example's config, from the
        # host: dashboard sign-in, a published port, the agent's slot.
        local-deployment = import ./checks/local-deployment { inherit pkgs self; };
      };
    };
}
