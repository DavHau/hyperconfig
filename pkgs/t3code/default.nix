# T3 Code (https://t3.codes, github:pingdotgg/t3code, MIT): a GUI control
# plane for coding agents (Claude Code, Codex, OpenCode, Cursor, Grok, Pi,
# ACP agents ...): a Node server that drives the harness CLIs installed on
# the host, plus its web UI and an Electron desktop shell. Used by
# ../../modules/nixos/t3code.nix (Dave's desktops).
#
# ./unwrapped.nix and ./package.nix are llm-agents' packaging
# (numtide/llm-agents.nix packages/t3code at e9bd8390, t3code 0.1.13;
# llm-agents main at be6e7ab2 (0.1.14) differs only in version/hashes),
# moved to 0.1.15 here, vendored because the llm-agents we take from afk
# still pins 0.1.9, which predates T3's support for omp over ACP. Drop
# this directory for `inputs.llm-agents.packages.<system>.t3code` once
# afk's llm-agents has >= 0.1.15 and the patches below are upstream or
# applied there.
# Update recipe: copy both files from llm-agents again, keep the `patches`
# hook below, rebuild (pnpmDeps hash in unwrapped.nix).
#
# Our patches (`patches`, applied to the source):
#   ./pnpm-lock-undici-catalog.patch (0.1.15): upstream's pnpm 12.26 bump
#     wrote apps/server's undici importer specifier as `8.12.4` while its
#     package.json says `catalog:`; pnpm 11 and nixpkgs' pnpm 12.9 then
#     refuse the frozen lockfile (ERR_PNPM_OUTDATED_LOCKFILE). Restores
#     `catalog:` (same resolved 8.12.4). Also applied to pnpmDeps. Drop
#     once upstream's lockfile agrees with its manifest again.
#   ./omp-acp-afk.patch: the omp ACP flavour (OMP's ask-dialog questions as
#     T3 question cards) also applies when the local ACP command is `afk`,
#     Dave's omp distribution, not only a binary named `omp`.
#   ./omp-packaged-instance.patch: with T3CODE_OMP_COMMAND set (the module
#     sets it), the server adds an "oh-my-pi" provider instance (`omp`,
#     local ACP command `<command> --mode acp`) once, if absent, so omp
#     shows up without clicking through Settings; never rewritten after,
#     so edits in Settings stay. Unit tests in the same patch, run by
#     checkPhase.
#
# omp itself needs no patch: `omp --mode acp` (and `afk --mode acp`) is a
# complete ACP agent (sessions, models, modes, tool calls, permission
# requests), and T3 Code 0.1.15 drives local ACP commands natively.
#
# Built against the consumer's nixpkgs (electron_44, pnpm_11, playwright);
# llm-agents' own helpers (formatelf hook, versionCheckHomeHook, the
# fetchPnpmDeps wrapper) come from the llm-agents input.
{
  pkgs,
  lib,
  llmAgents,
  providerPackages ? [ ],
}:
let
  flake = {
    lib.maintainers.dancodes = {
      github = "dan-online";
      githubId = 41877062;
      name = "DanCodes";
    };
  };
  unwrapped =
    (pkgs.callPackage ./unwrapped.nix {
      inherit flake;
      inherit (llmAgents) formatelf versionCheckHomeHook fetchPnpmDeps;
    }).overrideAttrs
      (old: {
        patches = (old.patches or [ ]) ++ [
          ./pnpm-lock-undici-catalog.patch
          ./omp-acp-afk.patch
          ./omp-packaged-instance.patch
        ];
        # The lockfile fix must reach the dependency fetch too (pnpmDeps'
        # hash in unwrapped.nix is of the patched lockfile).
        pnpmDeps = old.pnpmDeps.overrideAttrs (deps: {
          patches = (deps.patches or [ ]) ++ [ ./pnpm-lock-undici-catalog.patch ];
        });
        # The seeding's unit tests (in the patch) run against the built tree.
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          (cd apps/server && HOME=$TMPDIR pnpm exec vp test run \
            src/provider/ProviderInstanceRegistryHydration.test.ts)
          runHook postCheck
        '';
      });
in
pkgs.callPackage ./package.nix {
  t3code-unwrapped = unwrapped;
  inherit providerPackages;
  # unused with providerPackages given, but package.nix declares them
  codex = null;
  claude-code = null;
  cursor-agent = null;
  grok = null;
  opencode = null;
}
