# Security

SeaShell runs locally over stdio and bridges Wave Terminal with local MCP clients.

## Command execution and secrets

- Command scripts and captured output are written inside a private per-user scratch folder (`0700`, `umask 077`), never shared `/tmp`.
- The blocked-commands list is a guardrail against mistakes, not a sandbox. Treat any MCP host given access to SeaShell as having your local shell user's privileges.
- Wave secret tools (Tier C) require an explicit `reason` and withhold plaintext secret values by default. Never commit secrets, tokens, or personal Wave configs.
- Diagnostics go to `stderr` only so the `stdout` MCP wire stays clean.

## Reporting a vulnerability

Use GitHub's private advisory form:

https://github.com/M-Pineapple/seashell/security/advisories/new

Do not open a public issue for a vulnerability.
