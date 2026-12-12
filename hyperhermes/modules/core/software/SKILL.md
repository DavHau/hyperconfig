---
name: getting-software
description: Get a program or library this host lacks, without root. Use whenever a command is not found, a task needs a tool, compiler, language runtime, Python/Node package or system library, or before telling the user something can't be installed.
---

# Getting software

You have no root and no sudo; nothing gets installed system-wide. You don't
need it: Nix fetches any package from nixpkgs into the shared store and
runs it as you, and language package managers install into your home.
Never ask the user to install a tool you can get this way.

## One-off: run it

- `nix shell nixpkgs#<pkg> -c <cmd> [args]`: run a package's command.
  Several at once: `nix shell nixpkgs#ffmpeg nixpkgs#sox -c bash -c '...'`.
- `nix run nixpkgs#<pkg> -- [args]`: the package's main program.
- `, <cmd> [args]` (comma): when you know the command but not the
  package. It looks the command up and runs it; with several candidates
  it picks one and says which on stderr. `, -p <cmd>` lists them.
- `nix-locate --minimal --whole-name --at-root /bin/<cmd>`: which
  packages ship a command. For a library or header, drop `--at-root`:
  `nix-locate --minimal --whole-name libfoo.so.1`, `nix-locate --minimal
  include/foo.h`.
- `nix search nixpkgs <word>`: search names and descriptions (slow the
  first time).

`nixpkgs` is this host's own nixpkgs, so these are usually cached already
and start in seconds. A package with an unfree license needs
`NIXPKGS_ALLOW_UNFREE=1 nix shell --impure nixpkgs#<pkg> -c ...`.

## Keep it around

- `nix profile add nixpkgs#<pkg>`: on your PATH from the next shell on
  (`~/.nix-profile/bin`); `nix profile list`, `nix profile remove <name>`.
- For a project: a `flake.nix` with a devShell (`nix develop -c <cmd>`),
  or a `shell.nix` (`nix-shell --run <cmd>`), so the toolchain is written
  down next to the code.

## Language packages (in your home)

- Python: `pip install <pkg>` goes into your own venv (first `python` on
  PATH); `pip install --user` does not work here. The venv is rebuilt
  when the host's Python changes, so keep a requirements file and
  reinstall from it. For a project,
  `uv venv && uv pip install ...` or `uv run --with <pkg> python ...`.
  `uvx <tool>` runs a Python CLI once.
- Node: `npx <tool>`, or `npm install` inside a project directory.
- Rust/Go/others: `nix shell nixpkgs#cargo nixpkgs#rustc -c cargo ...`,
  `nix shell nixpkgs#go -c go ...`.
- A C library a build wants: `nix shell nixpkgs#pkg-config nixpkgs#<lib>
  -c make`, or a devShell listing them.
- Prebuilt Linux binaries (wheels, downloaded tools) often run as they
  are. One that fails on a missing `.so`: use the nixpkgs package
  instead, or run it under `nix shell nixpkgs#<lib> -c ...`.

## What you can't do

No system services, no changes outside your home and the Nix store, no
kernel modules, no other users' files, no ports below 1024, no root
containers. Need one of those, or software that must be part of the host?
Tell the user exactly what and why; the host's operator adds it to the
host's configuration.

## Pitfalls

- `apt`, `dnf`, `brew` and `sudo` aren't available to you; don't try them.
- `, <cmd>` picks a package for you; when the result looks wrong, list the
  candidates with `, -p <cmd>` and run the one you want with
  `nix shell nixpkgs#<attr> -c <cmd>`. For interpreters it may pick a
  newer version than the default: prefer `nix shell nixpkgs#python3` or
  `nixpkgs#nodejs` there.
- A big package (a compiler, a desktop app) downloads hundreds of MB the
  first time: give such a command a longer timeout.
