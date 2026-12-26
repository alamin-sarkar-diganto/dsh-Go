# Lite Agent

Lite Agent is a lite Gemini coding agent for Android: describe an app in chat,
Gemini writes the code, pushes it to your GitHub repo, GitHub Actions builds
the APK, and Lite Agent downloads it for install. No Linux runtime, no
Antigravity/DeepSeek/Codex, no tavern/pets/remote/voice.

- Package: `com.diganto.liteagent` (installs alongside DSH Go)
- Keys: your own Gemini API key + GitHub token, entered in Settings,
  stored in encrypted storage on the phone. Nothing is hardcoded.
- Approval switch: full-auto, or ask before push/build.

## Based on DSH Go

The UI/UX is taken from [DSH Go](https://github.com/ccch1mneyyy/dsh-Go)
by ccch1mneyyy, kept as-is (theme, chat, tool rows, settings) with only the
backend rewired. Name/logo/mascot are our own, per upstream `ASSETS.md`.

Code is AGPL-3.0 (see `LICENSE`); third-party notices in
`THIRD_PARTY_NOTICES.md`. This is a modified version; source is this branch.

<!-- v1.8.6 delivery build -->

<!-- v1.8.6 delivery build 2 -->
