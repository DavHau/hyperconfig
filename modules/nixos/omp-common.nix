# Shared building blocks for the afk harness wrapper (afk.nix): the jj
# AGENTS.md, the inference-endpoint token export, and the models.yml
# providers (fleet inference + optional llama-swap). Imported as a plain
# function, NOT a NixOS module.
#
# The locally-patched omp package and the generated config.yml used to live
# here too, for the pi.nix / pi-superpowers.nix wrappers. Both wrappers are
# gone: afk is the only omp harness now, it carries its own (already rebased)
# patch set, and it keeps config.yml user-owned with distribution defaults
# layered underneath via $OMP_DISTRO_CONFIG.
{pkgs, lib, config, ...}: let
  llama-swap-enabled = (config.services.llama-swap.enable or false);
  llamaSwapProvider = lib.concatStringsSep "\n" [
    "  llama-swap:"
    "    baseUrl: http://127.0.0.1:${toString config.services.llama-swap.port}/v1"
    "    api: openai-completions"
    "    auth: none"
    "    discovery:"
    "      type: lm-studio"
  ];
  # Inference VM on bam (vLLM behind the guest's nginx, so off-site works).
  # Model ids come from discovery; the token is enforced by nginx on /v1/*.
  # Setup docs: project-zero machines/inference/omp-quickstart.md.
  #
  # modelOverrides now carries exactly one key, because the endpoint publishes
  # the rest itself.
  #
  # `litellm` discovery makes omp read `/model_group/info` off the inference
  # host — a static document the engine generates next to its own
  # --max-model-len (project-zero modules/inference-model-groups.nix). That
  # supplies the context window, the output cap and reasoning support, so the
  # numbers live once, server-side, instead of in every client. Serving that one
  # extra path changes nothing about `/v1/*`; discovery.type only picks how omp
  # LEARNS about models, never how it talks to them (api stays
  # openai-completions). On a 404 omp falls back to `/v1/models` and loses the
  # output reservation — the tell is a 400 partway into a long session.
  #
  # Why the reservation exists at all: vLLM enforces one budget, prompt +
  # max_tokens <= --max-model-len, and rejects violations with a hard 400. omp
  # treats contextWindow and maxTokens as independent, so the undeclared pair
  # (262144 discovered from max_model_len, 64000 sent on the wire) 400s every
  # request above 198144 prompt tokens.
  #
  # thinkingFormat stays a client override because no protocol advertises a
  # thinking dialect: omp infers it from host + model id, and an unrecognised
  # host serving a Qwen id resolves to Alibaba's top-level `enable_thinking`,
  # which vLLM accepts and silently drops. qwen-chat-template is the spelling it
  # honours (chat_template_kwargs).
  #
  # NOT here, deliberately: any thinking-history workaround. The Qwen3.6
  # template used to emit an EMPTY `<think></think>` for every historical
  # assistant turn a client didn't send `reasoning_content` for, which ended
  # agent sessions mid-task. That is fixed once, server-side, in the template
  # the engine serves (project-zero machines/inference/chat-template.md) — no
  # client opts in.
  p0ModelOverride = id: [
    "      ${id}:"
    "        compat:"
    "          thinkingFormat: qwen-chat-template"
  ];
  p0Provider = lib.concatStringsSep "\n" ([
    "  p0:"
    "    baseUrl: https://inference.p0.contact/v1"
    "    api: openai-completions"
    # Resolved by running the command (model-registry.ts resolveCommandConfig);
    # the token never sits in a config file or the store. ./provider-keys.nix.
    "    apiKey: \"!p0-api-key\""
    "    discovery:"
    "      type: litellm"
    "    modelOverrides:"
  ]
  ++ p0ModelOverride "qwen");
  # TeamClaude: pooled Claude subscription gateway on som
  # (./teamclaude-gateway). Overriding the builtin `anthropic` provider's
  # baseUrl sends every Claude model through the gateway instead of to
  # api.anthropic.com; nothing falls back to api.anthropic.com when the
  # gateway is down.
  #
  # `apiKey` is load-bearing twice over:
  # - It registers a config-sourced credential, which beats the stored
  #   Anthropic OAuth logins (pi-ai auth/cascade.ts KeyOverrides.setConfig).
  #   Without it omp would forward a personal subscription token to the
  #   gateway. Resolved by running the command (resolve-config-value.ts), so
  #   the key never sits in a config file or the store; ./provider-keys.nix.
  # - Gateway keys look like subscription tokens (`sk-ant-oat01-`), which is
  #   what makes omp present as Claude Code, the only shape Anthropic accepts
  #   subscription OAuth in. omp then sends the key as `Authorization: Bearer`;
  #   the gateway's nginx hands a bearer over as x-api-key, so no `headers`
  #   override is needed.
  #
  # `compat.supportsEagerToolInputStreaming`: omp only sends Anthropic's
  # per-tool `eager_input_streaming` flag to api.anthropic.com
  # (pi-catalog compat/resolve.ts: `supportsEagerToolInputStreaming:
  # official`). Behind the gateway the flag is dropped, so the API buffers
  # every tool input and releases it in one burst when the call ends: the
  # Edit/Write cards sit on `Edit: 🗒 …` for the whole call instead of
  # streaming path + diff. The gateway forwards the body to Anthropic
  # unchanged, so opt back in. omp still sends `false` for the tools that
  # need buffered input (yield).
  #
  # Only where the key module is imported (dave.nix, the infra-space
  # container): elsewhere the command would not exist and the provider
  # would 401 on the first turn. Detected by its option, which exists with
  # or without clan.
  teamclaude-enabled = config ? hyper && config.hyper ? providerKeys && config.hyper.providerKeys ? teamclaude;
  teamclaudeProvider = lib.concatStringsSep "\n" [
    "  anthropic:"
    "    baseUrl: https://teamclaude.davhau.com"
    "    apiKey: \"!teamclaude-api-key\""
    "    compat:"
    "      supportsEagerToolInputStreaming: true"
  ];
  # OpenRouter: omp's builtin `openrouter` provider (baseUrl
  # https://openrouter.ai/api/v1, its model catalog); only the key is
  # ours. Resolved by running the command, so the key never sits in a
  # config file or the store; ./provider-keys.nix. Only where that
  # module is imported (dave.nix, the containers' ./spaces/afk.nix),
  # detected by its option as for TeamClaude below.
  openrouter-enabled = config ? hyper && config.hyper ? providerKeys && config.hyper.providerKeys ? openrouter;
  openrouterProvider = lib.concatStringsSep "\n" [
    "  openrouter:"
    "    apiKey: \"!openrouter-api-key\""
  ];
  baseProviderBlocks = lib.optional llama-swap-enabled llamaSwapProvider ++ [ p0Provider ]
    ++ lib.optional openrouter-enabled openrouterProvider;
  modelProviderBlocks = baseProviderBlocks ++ lib.optional teamclaude-enabled teamclaudeProvider;
  renderModels = blocks: pkgs.writeText "models.yml" (lib.concatStringsSep "\n" ([ "providers:" ] ++ blocks) + "\n");
in rec {
  inherit teamclaude-enabled openrouter-enabled;
  models-needed = modelProviderBlocks != [ ];
  modelsFile = renderModels modelProviderBlocks;
  # The same without the TeamClaude override: omp's builtin anthropic
  # provider (api.anthropic.com, the user's own logins). afk links it for
  # `OMP_TEAMCLAUDE=0 afk` (afk.nix).
  modelsFileDirect = renderModels baseProviderBlocks;
  # herdr <-> omp agent-state extension, shared by afk (afk.nix) and bare omp
  # (omp-p0.nix). Verbatim copy of what `herdr integration install omp`
  # (herdr 0.9.1, HERDR_INTEGRATION_VERSION=10) writes; refresh it from
  # there when herdr bumps the version. Inert outside a herdr pane.
  herdrOmpExtension = ./herdr-omp-agent-state/herdr-omp-agent-state.ts;
  # Instructions for the TOP-LEVEL agent only. Everything relevant to
  # subagents lives in the always-apply rules symlinked into
  # $config_dir/rules/ by afk.nix: omp strips AGENTS.md from
  # subagent context (task/index.ts filters basename "agents.md"), but
  # forwards rules unfiltered and injects alwaysApply rules into every
  # agent's system prompt — main loop and subagents alike.
  agentsFile = pkgs.writeText "AGENTS.md" ''
    # Global Agent Instructions

    ## Version Control

    You are the top-level agent; the jj workflow below is yours alone
    (subagents run no version control, per the always-apply rules).
    If the current project does not have a `.jj` directory, initialize it with
    `jj git init --colocate` before proceeding.

    ### Mandatory per-task workflow

    You **MUST** follow these steps for every **top-level** task that modifies files. No
    exceptions. The task is **NOT** complete until step 4 is done.

    1. **Before any file write**, run `jj st` and `jj log -r @ --no-graph`.
       - If the current working-copy commit (`@`) has no description AND
         contains changes that are not yours, stop and ask the user.
       - If the current `@` is your previous finished task (has a description
         and committed changes), run `jj new` to start a fresh commit.
       - If `@` has a description (yours or the user's) and you are about to
         make changes **unrelated to that description** (a different logical
         task), run `jj new` first — do not commingle unrelated work into an
         already-described commit.
       - If the current `@` is empty or already your in-progress work on the
         same logical task, reuse it.
    2. Make the edits.
    3. Verify the change (build/test as appropriate).
    4. **Before yielding back to the user**, you **MUST** run
       `jj describe -m "<concise summary of what changed>"` on the current
       working-copy commit. This is not optional and not "later" — it is the
       last tool call of the task, after verification, before your final
       message. A task with an undescribed `@` commit is an incomplete task.
       Git-style message: subject line ≤ 72 characters, then a blank line,
       then the details as body paragraphs — never everything on one line.

    Yielding without running `jj describe` is a contract violation equivalent
    to leaving a TODO in shipped code.

    ### Amending older commits

    When formatting or amending older commits:
    1. `jj new <commit>` to create a new working copy on top of the target commit.
    2. Make the formatting/fix changes.
    3. `jj squash` to fold changes into the parent (the target commit).

    ## Your own skills

    Save a skill you create as `~/.agents/skills/<name>/SKILL.md` (not
    `~/.claude/skills` or the profile's `skills/`, whatever another skill
    says): that directory is yours, kept across deploys and sessions, and
    loaded by every later session.

    ## Bugs in dependencies

    When a bug is in third-party software, first check its newer releases, issues and PRs for a report or fix of it, and prefer adopting that (version bump, upstream patch) over writing a patch yourself.

    ## NixOS configurations

    Never make one machine's NixOS configuration read another machine's
    evaluated configuration (e.g. `self.nixosConfigurations.<other>.config`,
    `inputs.self.nixosConfigurations.*`): it forces a second full machine
    evaluation and adds a large eval-performance penalty. Share the data
    instead: a plain Nix data file both machines import, a shared module
    option, or clan vars / inventory.

    ## Deploys

    - Each deploy logs to its own file (`clan machines update <m> > /tmp/deploy-<m>.log 2>&1`) in its own named kernel; report each machine's result as it finishes.
    - Deploy independent machines in parallel (`clan machines update a b c`), not one after another.

    ## Parallel work with subagents

    The main session is an orchestrator: delegate all significant implementation to subagents and only make few-line fixes, merge edits, or very small changes yourself.

    For independent sub-tasks touching disjoint files, or when the user asks
    to parallelize: `task` tool, `isolated: true` per file-editing task.
    Subagents run no version control.

    Isolated changes are NOT merged automatically
    (`task.isolation.apply: false`): each finished agent parks its
    commits on a git ref `refs/omp/task/<id>` — hidden from jj, and nothing
    will remind you of it later. You merge:

    1. Clean worktree first: `jj describe`, then `jj new` if `@` is non-empty.
    2. `git for-each-ref refs/omp/task` — the authoritative list of pending
       work. Also run this at session start and before the final
       `jj describe`; non-empty output = unmerged work, adopt or discard
       deliberately.
    3. `git cherry-pick $(git merge-base HEAD <ref>)..<ref>`, review, test.
    4. `git update-ref -d <ref>`.

    On conflict: resolve and `git cherry-pick --continue`, or `--abort` and
    extract files via `git show <ref>:<path>`. If the index ends up broken:
    `rm -f .git/index && git read-tree HEAD` (index is derived state; jj and
    worktree untouched).
  '';
}
