# Changelog

Notable changes to SeaShell are listed here. Earlier releases are on the [GitHub Releases](https://github.com/M-Pineapple/seashell/releases) page.

## [Unreleased]

## [2.3.0] - 2026-12-30

### Added

- `seashell setup` (idempotent, backup-first setup helper with `--dry-run`, safe JSON merges, and zero dotfile clobbering) and `seashell doctor` (read-only diagnostics for config, Wave CLI/config/helper, MCP registrations, hooks, daemon, and session providers) (#20, #25).
- Pluggable `SessionProvider` protocol in `read_session_transcript` with built-in discovery for Claude Code, Codex CLI, Cursor, and Gemini / Antigravity sessions (#20, #25).
- Current-session continue phrases and `solarized-light` light theme in `examples/wave-config` (#24).
- "Who is this for?" persona guide and guided setup documentation in `README.md` (#20, #25).

### Security

- Prevent OpenSSH option injection by rejecting leading-hyphen, whitespace, and control-character SSH targets and passing `-l <username> -- <host> <command>` to `/usr/bin/ssh` (#22, #25).

### Fixed

- Prevent subprocess pipe-buffer deadlocks on large outputs (>64 KB) with a shared concurrent-draining `ProcessRunner`, and enforce overall execution timeouts on SSH commands (#21, #25).
- Accept JSON numbers (`.int`, `.double`) in addition to strings across numeric MCP tool parameters (`port`, `timeout`, `debounce_seconds`, `update_interval`, `max_duration`, `inactive_minutes`, `limit`, `minimum_duration`), and route `EADDRINUSE` port-conflict diagnostics to `stderr` instead of `stdout` (#23, #25).

## [2.2.6] - 2026-12-16

### Added

- Linux build support, `Dockerfile`, and container usage documentation (#11, #13).
- GitHub Actions build and test workflow (#14).
- `SECURITY.md` with private vulnerability reporting instructions and secret-tool boundaries.
- Prebuilt universal macOS release binary and Homebrew formula support.

### Fixed

- Exit cleanly with status 0 on `stdin` EOF and `SIGTERM` (#12).

## [2.2.5] - 2026-10-15

### Security

- Command scripts and captured output now go to a private per-user scratch folder (owner-only `0700`) instead of the shared `/tmp`. Scripts are written owner-only and run with `umask 077`.
- `execute_pipeline`, `execute_with_streaming` and the working-directory form of `execute_command` now apply the blocked-commands policy, and the check is less sensitive to spacing and flag order. The list is a guard against mistakes, not a security boundary; the README now says so.

Details are in a private advisory and will be published after release.

## [2.2.4] - 2026-10-14

### Documentation

- README now states up front that SeaShell is macOS-only.

## [2.2.3] - 2026-10-13

Wave secret tools now require a reason before they run, and `wave_secret_get` withholds the plaintext value by default.

If you relied on reading secret values through the MCP server, set `SEASHELL_ALLOW_SECRET_READ=1` in the SeaShell server environment. Please update to this release.

### Changed

- Secret tools require `approved=true` and a non-empty `reason`.
- `wave_secret_get` returns the plaintext value only when `SEASHELL_ALLOW_SECRET_READ=1` is set in the server environment.

[2.3.0]: https://github.com/M-Pineapple/seashell/compare/v2.2.6...v2.3.0
[2.2.6]: https://github.com/M-Pineapple/seashell/compare/v2.2.5...v2.2.6
[2.2.5]: https://github.com/M-Pineapple/seashell/compare/v2.2.4...v2.2.5
[2.2.4]: https://github.com/M-Pineapple/seashell/compare/v2.2.3...v2.2.4
[2.2.3]: https://github.com/M-Pineapple/seashell/compare/v2.2.2...v2.2.3
