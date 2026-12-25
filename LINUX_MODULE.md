# Lite Agent — Optional Linux Module

Settings > Linux Environment: optional Ubuntu 24.04.5 LTS base (arm64)
rootfs running under PRoot. No root needed. The Gemini chat, projects
and Playground work fully without installing it.

## How it works
- Install stage machine (persisted marker, resumable):
  preflight (arm64 + 1.2 GB free gate) -> download (`.part`, HTTP Range
  resume) -> SHA-256 verify -> extract (path-traversal guarded) ->
  configure (DNS/hosts, apt sandbox conf, fake /proc stubs) ->
  smoke test (`bash -c 'echo ok'`, `uname -m`).
- Kill the app mid-install: next launch shows Resume / Repair.
- Foreground service (specialUse) + optional battery exemption keep
  long installs alive. Storage UI shows free/used, Delete / Reset
  removes the whole `linux/` tree.
- Guest workspace: `/root/workspace` (app-private `linux/workspace`).

## Phase 2 (v1.5)
- Agent tool `run_linux_command`: real bash in Ubuntu via PRoot,
  output capped (60k chars), exit code + timeout returned.
  Project syncs to `/root/workspace/project`, Playground to
  `/root/workspace/playground` (text files <=2 MB, max 500, synced
  back after the run; deletions are not propagated either way).
- Permission: risky/write commands ask first in ask mode; safe
  read-only commands (ls/cat/grep/… without chaining/redirection)
  run directly only when Settings > Linux "Safe Linux commands
  auto" is on. Full-auto mode skips prompts, as with push/build.
- Terminal screen (Settings > Linux Environment > Open terminal):
  one command at a time (no PTY), persistent history, `cd`
  tracking, copy output, exit codes.
- Package packs one-tap apt: Python, Node.js, Git, Build tools.
  Progress + result land in the install log; apt under PRoot is
  slow (minutes on mid phones) and grows storage.

## Honest limits
- First install: ~30 MB download, ~1.2 GB+ storage after apt growth.
- PRoot = ptrace translation: apt/npm/git feel slow on mid phones.
- No Docker, no systemd, no real /proc, fake root only.

## Third-party components (unmodified, with notices)
- PRoot 5.1.107.105 — GPL-2.0. Termux build:
  https://packages.termux.dev/apt/termux-main/pool/main/p/proot/
  Source: https://github.com/termux/proot (upstream https://proot-me.github.io)
  Shipped as `libproot.so` + `libproot-loader.so` + `libproot-loader32.so`
  in jniLibs (only the DT_NEEDED name `libtalloc.so.2` -> `libtalloc.so`
  was patched so Android packaging accepts the file name).
- libtalloc 2.6.0 — LGPL-3.0-or-later. Termux build, same repo.
  Source: https://talloc.samba.org
- libandroid-shmem 0.7 — BSD-style (Copyright Sergii Pylypenko,
  Fredrik Fornwall). Termux build, same repo.
  Source: https://github.com/termux/libandroid-shmem
- Ubuntu base 24.04.5 arm64 — official image from
  https://cdimages.ubuntu.com/ubuntu-base/releases/24.04/release/
  pinned SHA-256
  `a91d5a93010193712d346d761372b7c9db6dfcf093893161c64ca107f05914f2`
  (official SHA256SUMS). Downloaded at runtime, never bundled.
