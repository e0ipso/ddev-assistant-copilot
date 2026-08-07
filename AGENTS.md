# AGENTS.md

## Project Overview

**ddev-assistant-copilot** is a DDEV add-on that installs GitHub Copilot CLI into the DDEV web container and seeds the host user's GitHub CLI and Copilot configuration into the container without any additional setup. The host `~/.config/gh/` and `~/.copilot/` directories are mounted read-only under `~/.cred-seed/gh/` and `~/.cred-seed/copilot/` and mirrored into the writable in-container runtime directories on every start.

- **DDEV version requirement**: >= v1.24.0
- **Repository**: `e0ipso/ddev-assistant-copilot`

## Authentication forwarding (important invariant)

`gh` stores tokens in the OS keychain by default and only writes a plaintext
`oauth_token:` into `hosts.yml` as a silent fallback when no keychain is
reachable. **A container can never read the host keychain.** Therefore any
approach that mirrors `~/.config/gh` into the container and calls
`gh auth token` there works only on hosts that took the plaintext fallback —
headless Linux and WSL — and fails on macOS and Linux desktops. Copilot CLI has
the same keychain behaviour for its own `~/.copilot` credentials.

The token must be resolved **on the host**. `assistant-copilot/host-gh-token.sh`
does that and stages the result on a read-only bind mount; the in-container
`gh auth token` call is kept only as a fallback for genuine plaintext hosts.

When changing anything in this area, preserve these invariants:

- The pre-start hook must never fail the start — an unauthenticated host must still be able to run `ddev start`
- The token must not enter `web_environment`, `.ddev/.env*`, or any file inside the project directory
- Literal token values must not be written into `/etc/bash.env`, `.bashrc`, or `.profile`
- `host-gh-token.sh` must stay bash 3.2 compatible; it runs on stock macOS `/bin/bash`
- `exec-host` hooks do **not** receive `web_environment`, which is why the host script parses the DDEV config files itself

## Architecture

- `install.yaml` — DDEV add-on manifest; declares project files and version constraints
- `config.assistant-copilot.yaml` — DDEV config and hooks: defaults `DDEV_ASSISTANT_COPILOT_GH_HOSTNAME=github.com`, includes commented `DDEV_ASSISTANT_COPILOT_GH_USER` and `DDEV_ASSISTANT_COPILOT_EPHEMERAL_TOKEN` selectors, resolves the host token in `pre-start`, mirrors host config seeds into writable runtime paths, installs `@github/copilot`, and wires shell startup files for PATH and dynamic `COPILOT_GITHUB_TOKEN`/`GH_TOKEN` loading
- `assistant-copilot/host-gh-token.sh` — Host-side token resolution; reads `DDEV_ASSISTANT_COPILOT_*` from the project's DDEV config files (host environment variables win), runs `gh auth token` on the host, and stages it at `~/.ddev-assistant-copilot/<project>/token` mode `600`
- `commands/host/copilot` — `ddev copilot` host command; refreshes the token per invocation and, in ephemeral mode, clears it on exit
- `docker-compose.assistant-copilot.yaml` — Bind-mounts the host user's `~/.config/gh/`, `~/.copilot/`, and `~/.ddev-assistant-copilot/` directories read-only under `~/.cred-seed/gh/`, `~/.cred-seed/copilot/`, and `~/.cred-seed/auth/`; the container never live-mounts individual config files into the runtime directories
- `web-build/Dockerfile.assistant-copilot` — Installs GitHub CLI (`gh`) from the official apt repository so it is on `$PATH` for every shell type; sets `BASH_ENV=/etc/bash.env` so non-interactive `ddev exec` shells receive PATH and token exports from the post-start hook
- `.devcontainer/` — Local development container (Node.js 24, bats, shellcheck, GitHub CLI, Copilot CLI)
- `tests/test.bats` — BATS integration tests
- `.github/workflows/tests.yml` — CI using `ddev/github-action-add-on-test@v2`, matrix: DDEV `stable` + `HEAD`

## Testing

Tests use [BATS](https://bats-core.readthedocs.io/) (Bash Automated Testing System) with bats-assert, bats-file, and bats-support libraries.

```bash
# Run all tests
bats ./tests/test.bats

# Exclude release tests (for local development)
bats ./tests/test.bats --filter-tags '!release'

# Debug mode
bats ./tests/test.bats --show-output-of-passing-tests --verbose-run --print-output-on-failure
```

Tests spin up a temporary DDEV project (`test-ddev-assistant-copilot`), install the add-on, and verify:
1. `ddev launch` works
2. `gh` resolves on `$PATH` and `gh --version` works via non-interactive `ddev exec`
3. `copilot` resolves on `$PATH` and `copilot --version` works when npm install succeeds (skipped if network/npm install fails)
4. Host config mounts under `~/.cred-seed/gh/` and `~/.cred-seed/copilot/` and mirrors into writable `~/.config/gh/` and `~/.copilot/`
5. Runtime config directories are owned by the web user (not `root`)
6. Container-only config files are deleted on restart because the host seed is authoritative
7. Copilot CLI remains on `$PATH` after consecutive restarts
8. **Keychain-host regression**: a host `hosts.yml` with no `oauth_token` (what macOS and Linux desktops actually have on disk) still yields a working `COPILOT_GITHUB_TOKEN` and `GH_TOKEN` in the container, without the literal token reaching shell startup files
9. **Argument-passing regression**: `ddev copilot` is actually invoked and the argument vector copilot receives is asserted — no arguments, a flag, an argument containing spaces, and a prompt containing `$`, `*`, and backticks
10. `ddev drush` (an example of a non-interactive `ddev exec` command typically callable from the host) still works once this add-on has wired its own exports into shell startup files

Tests stub `gh` on the host `PATH` so results do not depend on whether the runner has an authenticated `gh`. `exec-host` hooks inherit the `ddev` process environment, which is what makes the stub effective.

**Every user-facing command must be executed by a test, not merely asserted to exist.** `ddev copilot` shipped broken while the suite passed, because the suite only checked that `.ddev/commands/host/copilot` was installed. Argument fidelity is asserted against a stand-in `copilot` installed into `~/.local/bin` (first on `PATH`), which keeps the check independent of GitHub authentication, npm, and the network.

`ddev exec` re-parses its arguments with a second in-container shell unless `--raw --` is used. Any command wrapper that forwards user arguments must use `ddev exec --raw --`, and must be covered by the argument-fidelity test.

The `install from release` test (tagged `@release`) installs from GitHub releases; skip it locally with `--filter-tags '!release'`.

## Development Notes

- **BATS tests must be run on the host machine**, not inside the devcontainer — they require DDEV, which manages Docker containers and cannot run inside a container itself
- This is primarily a shell/Docker project — no application-level package manager for the main code
- The `test_env/` directory contains npm-managed bats dependencies (gitignored)
- Commits use conventional commit format (e.g., `feat:`, `fix:`)
- CI runs on PRs, pushes to main, and daily at 08:25 UTC
- `.gitattributes` excludes tests, `.github/`, and docs from release archives
