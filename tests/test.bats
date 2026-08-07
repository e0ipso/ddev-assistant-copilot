#!/usr/bin/env bats

# Bats is a testing framework for Bash
# Documentation https://bats-core.readthedocs.io/en/stable/
# Bats libraries documentation https://github.com/ztombol/bats-docs

# For local tests, install bats-core, bats-assert, bats-file, bats-support
# And run this in the add-on root directory:
#   bats ./tests/test.bats
# To exclude release tests:
#   bats ./tests/test.bats --filter-tags '!release'
# For debugging:
#   bats ./tests/test.bats --show-output-of-passing-tests --verbose-run --print-output-on-failure

setup() {
  set -eu -o pipefail

  # Override this variable for your add-on:
  export GITHUB_REPO=e0ipso/ddev-assistant-copilot

  export DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." >/dev/null 2>&1 && pwd)"
  TEST_BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
  export BATS_LIB_PATH="${BATS_LIB_PATH:-}:${TEST_BREW_PREFIX}/lib:/usr/lib/bats:${DIR}/test_env/bats_libs"
  bats_load_library bats-assert
  bats_load_library bats-file
  bats_load_library bats-support
  export PROJNAME="test-$(basename "${GITHUB_REPO}")"
  mkdir -p "${HOME}/tmp"
  export TESTDIR="$(mktemp -d "${HOME}/tmp/${PROJNAME}.XXXXXX")"
  export TEST_MARKER="$(basename "${TESTDIR}")"
  export TEST_HOST_GH_HOSTS="${HOME}/.config/gh/hosts.yml"
  export TEST_HOST_COPILOT_CONFIG="${HOME}/.copilot/config.json"
  export TEST_BACKUP_GH_HOSTS=""
  export TEST_BACKUP_COPILOT_CONFIG=""
  export DDEV_NONINTERACTIVE=true
  export DDEV_NO_INSTRUMENTATION=true
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  cd "${TESTDIR}"
  run ddev config --project-name="${PROJNAME}" --project-tld=ddev.site
  assert_success
  run ddev start -y
  assert_success
}

backup_host_config() {
  mkdir -p "${HOME}/.config/gh" "${HOME}/.copilot"

  if [ -e "${TEST_HOST_GH_HOSTS}" ]; then
    TEST_BACKUP_GH_HOSTS="$(mktemp)"
    cp "${TEST_HOST_GH_HOSTS}" "${TEST_BACKUP_GH_HOSTS}"
  fi
  if [ -e "${TEST_HOST_COPILOT_CONFIG}" ]; then
    TEST_BACKUP_COPILOT_CONFIG="$(mktemp)"
    cp "${TEST_HOST_COPILOT_CONFIG}" "${TEST_BACKUP_COPILOT_CONFIG}"
  fi

  echo '{"test":true}' >"${TEST_HOST_COPILOT_CONFIG}"
}

# Put a stub `gh` ahead of the real one on the host PATH. DDEV `exec-host` hooks
# inherit the environment of the `ddev` process, so the pre-start hook picks this
# up. Without it, results depend on whether the CI runner happens to have an
# authenticated `gh`.
stub_host_gh() {
  local behavior="$1"
  export TEST_STUB_BIN="${TESTDIR}/stub-bin"
  mkdir -p "${TEST_STUB_BIN}"
  if [ "${behavior}" = "keyring" ]; then
    cat >"${TEST_STUB_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
# Stands in for a host whose token lives in the OS keychain: the token is
# retrievable here on the host, but is absent from hosts.yml on disk.
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "token" ]; then
  echo "gho_keyringstub"
  exit 0
fi
exit 1
EOF
  else
    cat >"${TEST_STUB_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
# Stands in for a host with no usable gh auth, forcing the in-container fallback.
exit 1
EOF
  fi
  chmod +x "${TEST_STUB_BIN}/gh"
  export PATH="${TEST_STUB_BIN}:${PATH}"
}

# Host state on a machine WITHOUT a keychain: gh took the plaintext fallback, so
# the token is present in hosts.yml and the in-container `gh auth token` works.
prepare_host_copilot_config() {
  backup_host_config
  stub_host_gh none

  cat >"${TEST_HOST_GH_HOSTS}" <<'EOF'
# test-hosts
github.com:
    git_protocol: https
    user: test-user
    oauth_token: test-token
EOF
}

# Host state on macOS / a Linux desktop / Windows: gh stored the token in the OS
# keychain, so hosts.yml records the account but carries NO oauth_token. This is
# the case that an in-container `gh auth token` can never resolve.
prepare_keyring_host_config() {
  backup_host_config
  stub_host_gh keyring

  cat >"${TEST_HOST_GH_HOSTS}" <<'EOF'
# test-hosts
github.com:
    users:
        test-user:
    git_protocol: https
    user: test-user
EOF
}

# Replace the container's `copilot` with a stand-in that reports the argument
# vector it received. The failure this guards against lives entirely in the
# `ddev exec` argument chain, so the stand-in keeps the check hermetic: it needs
# no GitHub authentication, no npm install, and no network.
install_copilot_argv_stub() {
  cat >"${TESTDIR}/copilot-argv-stub.sh" <<'EOF'
#!/usr/bin/env bash
# Report the argument vector verbatim, one argument per line.
printf 'ARGC=%s\n' "$#"
for arg in "$@"; do
  printf 'ARG[%s]\n' "${arg}"
  [ "${arg}" = "--stub-fail" ] && exit 3
done
exit 0
EOF
  # ~/.local/bin is first on PATH, so this shadows the npm-installed binary.
  # Remove before installing: the npm entry is a symlink and `install` would
  # otherwise write through it into the real package.
  run ddev exec 'set -eu; mkdir -p ~/.local/bin; rm -f ~/.local/bin/copilot; install -m 755 /var/www/html/copilot-argv-stub.sh ~/.local/bin/copilot'
  assert_success
  run ddev exec 'command -v copilot'
  assert_success
  assert_output --partial "/.local/bin/copilot"
}

# Stand-in for drush, placed at the Composer-standard vendor/bin/drush so the
# check does not depend on a real Drupal codebase, a drush install, or the
# network.
install_drush_stub() {
  mkdir -p "${TESTDIR}/vendor/bin"
  cat >"${TESTDIR}/vendor/bin/drush" <<'EOF'
#!/usr/bin/env bash
echo "drush-stub-9.9.9"
EOF
  chmod +x "${TESTDIR}/vendor/bin/drush"
}

check_copilot_cli() {
  run ddev exec "command -v copilot"
  if [ "${status}" -ne 0 ]; then
    echo "# warning: copilot CLI not on PATH (npm install may have failed)" >&3
    skip "copilot CLI not installed (npm install may have failed without network)"
  fi
  assert_output --partial "copilot"

  run ddev exec "copilot --version"
  assert_success
}

health_checks() {
  DDEV_DEBUG=true run ddev launch
  assert_success
  assert_output --partial "FULLURL https://${PROJNAME}.ddev.site"

  # Verify gh is on PATH and accessible via non-interactive `ddev exec`
  run ddev exec "command -v gh"
  assert_success
  assert_output --partial "gh"

  run ddev exec "gh --version"
  assert_success

  # Verify host config dirs are mounted read-only under ~/.cred-seed/
  run ddev exec "test -d ~/.cred-seed/gh"
  assert_success
  run ddev exec "test -d ~/.cred-seed/copilot"
  assert_success
  # Host-resolved token seed mount, the only path that works on keychain hosts.
  run ddev exec "test -d ~/.cred-seed/auth"
  assert_success
  run grep -F "DDEV_ASSISTANT_COPILOT_GH_HOSTNAME=github.com" .ddev/config.assistant-copilot.yaml
  assert_success
  run grep -F "# - DDEV_ASSISTANT_COPILOT_GH_USER=your-github-username" .ddev/config.assistant-copilot.yaml
  assert_success
  run ddev exec "grep -F 'gh auth token' /etc/bash.env ~/.bashrc"
  assert_success
  run ddev exec "grep -F -- '--hostname' /etc/bash.env ~/.bashrc"
  assert_success
  run ddev exec "grep -F -- '--user' /etc/bash.env ~/.bashrc"
  assert_success
  run ddev exec "! grep -F 'test-token' /etc/bash.env ~/.bashrc"
  assert_success

  # Verify writable runtime mirrors exist and are owned by the web user (not root)
  run ddev exec "test -d ~/.config/gh && test -w ~/.config/gh"
  assert_success
  run ddev exec "stat -c '%U' ~/.config/gh"
  assert_success
  refute_output "root"

  run ddev exec "test -d ~/.copilot && test -w ~/.copilot"
  assert_success
  run ddev exec "stat -c '%U' ~/.copilot"
  assert_success
  refute_output "root"

  # Verify add-on-managed home directories are writable by the web user before
  # npm install and tool post-install scripts write into them.
  run ddev exec "test -d ~/.local/bin && test -w ~/.local/bin"
  assert_success
  run ddev exec "test -d ~/.cache && test -w ~/.cache"
  assert_success
  run ddev exec "test -d ~/.npm && test -w ~/.npm"
  assert_success

  # Verify copilot is on PATH when npm install succeeded
  check_copilot_cli

  # Restart idempotency: copilot remains on PATH after consecutive restarts
  run ddev restart -y
  assert_success
  run ddev restart -y
  assert_success
  check_copilot_cli
}

seed_mirror_checks() {
  # Verify host config is mounted in the seed area and copied into writable runtime paths
  run ddev exec "grep -F 'test-hosts' ~/.cred-seed/gh/hosts.yml"
  assert_success
  run ddev exec "grep -F 'test-hosts' ~/.config/gh/hosts.yml"
  assert_success

  run ddev exec "grep -F '\"test\":true' ~/.cred-seed/copilot/config.json"
  assert_success
  run ddev exec "grep -F '\"test\":true' ~/.copilot/config.json"
  assert_success

  # Verify restart-time mirroring deletes container-only files
  run ddev exec "touch ~/.config/gh/container-only-${TEST_MARKER}.yml"
  assert_success
  run ddev exec "touch ~/.copilot/container-only-${TEST_MARKER}.json"
  assert_success

  run ddev restart -y
  assert_success

  run ddev exec "test ! -e ~/.config/gh/container-only-${TEST_MARKER}.yml"
  assert_success
  run ddev exec "test ! -e ~/.copilot/container-only-${TEST_MARKER}.json"
  assert_success
}

teardown() {
  set -eu -o pipefail
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1
  rm -rf "${HOME}/.ddev-assistant-copilot/${PROJNAME}"
  if [ -n "${TEST_BACKUP_GH_HOSTS}" ]; then
    cp "${TEST_BACKUP_GH_HOSTS}" "${TEST_HOST_GH_HOSTS}"
    rm -f "${TEST_BACKUP_GH_HOSTS}"
  elif [ -f "${TEST_HOST_GH_HOSTS}" ] && grep -qF '# test-hosts' "${TEST_HOST_GH_HOSTS}" 2>/dev/null; then
    rm -f "${TEST_HOST_GH_HOSTS}"
  fi
  if [ -n "${TEST_BACKUP_COPILOT_CONFIG}" ]; then
    cp "${TEST_BACKUP_COPILOT_CONFIG}" "${TEST_HOST_COPILOT_CONFIG}"
    rm -f "${TEST_BACKUP_COPILOT_CONFIG}"
  elif [ -f "${TEST_HOST_COPILOT_CONFIG}" ] && grep -q '"test":true' "${TEST_HOST_COPILOT_CONFIG}" 2>/dev/null; then
    rm -f "${TEST_HOST_COPILOT_CONFIG}"
  fi
  # Persist TESTDIR if running inside GitHub Actions. Useful for uploading test result artifacts
  # See example at https://github.com/ddev/github-action-add-on-test#preserving-artifacts
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -e "${GITHUB_ENV:-}" ] && echo "TESTDIR=${HOME}/tmp/${PROJNAME}" >> "${GITHUB_ENV}"
  else
    [ "${TESTDIR}" != "" ] && rm -rf "${TESTDIR}"
  fi
}

@test "install from directory" {
  set -eu -o pipefail
  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in $(pwd)" >&3
  prepare_host_copilot_config
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
  seed_mirror_checks
}

# Regression test for the OS-dependent auth failure: on hosts with a working
# keychain, gh keeps no token in hosts.yml, so mirroring the host config into the
# container forwards nothing and an in-container `gh auth token` fails. The token
# must instead be resolved on the host and handed over on the seed mount.
@test "forwards authentication when the host stores its token in the OS keychain" {
  set -eu -o pipefail
  prepare_keyring_host_config
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  # Precondition: the mirrored config genuinely carries no token, mirroring the
  # real state of a macOS or Linux-desktop host.
  run ddev exec "grep -c oauth_token ~/.config/gh/hosts.yml || true"
  assert_output "0"

  # The host resolved the token and staged it on the read-only seed mount.
  run ddev exec "test -r ~/.cred-seed/auth/${PROJNAME}/token"
  assert_success

  # Both the Copilot CLI and the in-container gh end up authenticated.
  run ddev exec 'printf %s "${COPILOT_GITHUB_TOKEN:-}"'
  assert_success
  assert_output "gho_keyringstub"

  run ddev exec 'printf %s "${GH_TOKEN:-}"'
  assert_success
  assert_output "gho_keyringstub"

  # The literal token must never be baked into shell startup files.
  run ddev exec "! grep -q 'gho_keyringstub' /etc/bash.env ~/.bashrc"
  assert_success

  # The token must not leak into the container environment definition.
  run grep -rF "gho_keyringstub" .ddev/config.assistant-copilot.yaml
  assert_failure
}

@test "ddev copilot host command is installed and resolves a token per invocation" {
  set -eu -o pipefail
  prepare_keyring_host_config
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success

  assert_file_exist .ddev/commands/host/copilot
  assert_file_exist .ddev/assistant-copilot/host-gh-token.sh

  run bash .ddev/assistant-copilot/host-gh-token.sh --print
  assert_success
  assert_output "gho_keyringstub"

  # A normal start leaves a token staged, readable only by the owner.
  run bash .ddev/assistant-copilot/host-gh-token.sh --seed
  assert_success
  assert_file_exist "${HOME}/.ddev-assistant-copilot/${PROJNAME}/token"
  run stat -c '%a' "${HOME}/.ddev-assistant-copilot/${PROJNAME}/token"
  assert_output "600"

  # Ephemeral mode must leave nothing at rest, including a token staged earlier.
  DDEV_ASSISTANT_COPILOT_EPHEMERAL_TOKEN=true run bash .ddev/assistant-copilot/host-gh-token.sh --seed
  assert_success
  assert_file_not_exist "${HOME}/.ddev-assistant-copilot/${PROJNAME}/token"

  # An unauthenticated host must never break `ddev start`.
  PATH="/usr/bin:/bin" run bash .ddev/assistant-copilot/host-gh-token.sh --seed
  assert_success
}

# Regression test for `ddev copilot` invoking `copilot ""`. Without `--raw`,
# `ddev exec` joins its arguments into a single string and re-parses it with a
# second in-container shell, so the `"$@"` meant for the innermost shell is
# expanded by the outer one, which has no positional parameters: every user
# argument is dropped and copilot receives one empty argument.
# Asserting file existence is not enough; the command has to actually run.
@test "ddev copilot passes arguments to the container copilot verbatim" {
  set -eu -o pipefail
  prepare_keyring_host_config
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  install_copilot_argv_stub

  # Output is matched with --partial throughout: an allocated tty would append
  # carriage returns, and the host script may add advisory lines on stderr.

  # The shipped regression: no arguments must stay no arguments.
  run ddev copilot
  assert_success
  assert_output --partial "ARGC=0"

  run ddev copilot --help
  assert_success
  assert_output --partial "ARGC=1"
  assert_output --partial "ARG[--help]"

  # An argument containing spaces must stay one argument.
  run ddev copilot -p 'two words' --allow-all-tools
  assert_success
  assert_output --partial "ARGC=3"
  assert_output --partial "ARG[-p]"
  assert_output --partial "ARG[two words]"
  assert_output --partial "ARG[--allow-all-tools]"

  # No shell in the chain may expand, glob, or substitute inside a prompt.
  run ddev copilot -p 'literal $HOME and * and `date`'
  assert_success
  assert_output --partial "ARGC=2"
  assert_output --partial 'ARG[literal $HOME and * and `date`]'

  # `-p` is also ddev's own `--project` shorthand; it must reach copilot, and a
  # non-zero copilot exit must surface as a non-zero `ddev copilot` exit.
  run ddev copilot --stub-fail
  assert_failure
  assert_output --partial "ARG[--stub-fail]"
}

# Complements the stub-based test above by running the argument chain against
# the real binary, which is what the user actually invokes.
@test "ddev copilot reaches the real Copilot CLI" {
  set -eu -o pipefail
  prepare_keyring_host_config
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  check_copilot_cli

  run ddev copilot --help
  assert_success
  assert_output --partial "Usage: copilot"
  assert_output --partial "--prompt"
}

# Regression test: `ddev drush` must still work from the host after this add-on
# has wired its PATH/token exports into shell startup files.
@test "ddev drush works from the host" {
  set -eu -o pipefail
  prepare_host_copilot_config
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  install_drush_stub

  run ddev drush --version
  assert_success
  assert_output --partial "drush-stub-9.9.9"
}

# bats test_tags=release
@test "install from release" {
  set -eu -o pipefail
  echo "# ddev add-on get ${GITHUB_REPO} with project ${PROJNAME} in $(pwd)" >&3
  prepare_host_copilot_config
  run ddev add-on get "${GITHUB_REPO}"
  assert_success
  run ddev restart -y
  assert_success
  # Keep release installs to a smoke test because the published release can lag this branch.
  DDEV_DEBUG=true run ddev launch
  assert_success
  assert_output --partial "FULLURL https://${PROJNAME}.ddev.site"
}
