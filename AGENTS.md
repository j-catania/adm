# Agent Instructions

## Project overview

This repository contains a Bash-based interactive menu for administering Linux
servers. Its features include Docker, Apache, Certbot, and self-updates from
GitHub. The main implementation is `adm.sh`; the README is written in French.

## Working guidelines

- Keep changes focused and preserve the existing interactive behavior and
  French user-facing messages.
- Treat all server operations as privileged and potentially destructive.
  Preserve root checks, confirmations before deletion, and Apache configuration
  validation before reloads.
- Quote shell variables and handle paths and user input safely.
- Do not run `adm.sh` as a test: it requires root and can modify a host.
- For script changes, run `bash -n adm.sh`. If ShellCheck is installed, run
  `shellcheck adm.sh` and address relevant findings.
- Update `README.md` when user-visible features, installation, or requirements
  change.
