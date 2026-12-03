#!/usr/bin/env bats

setup() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
  export GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_EMAIL=fixture@example.com
  export GIT_ALLOW_PROTOCOL=file

  remote="$BATS_TEST_TMPDIR/remote"
  state="$BATS_TEST_TMPDIR/state"
  mkdir -m 0755 "$state"
  cache="$state/cache"
  unset BOOTSTRAP_TEST_LEGACY_CACHE
  wrapper="$BATS_TEST_TMPDIR/install.sh"
  export SOC_STACK_REPO_URL="file://$remote"
  unset SOC_STACK_REPO_REF SOC_STACK_REPO_COMMIT
  sed "s|^LOCAL_CACHE=.*|LOCAL_CACHE=\"$cache\"|" "$BATS_TEST_DIRNAME/../../install.sh" > "$wrapper"

  git init --quiet --initial-branch=main "$remote"
  mkdir "$remote/scripts"
  cat > "$remote/scripts/install.sh" <<'STUB'
#!/usr/bin/env bash
printf 'reviewed installer ran: %s\n' "$*"
STUB
  git -C "$remote" add scripts/install.sh
  git -C "$remote" commit --quiet -m reviewed
  git -C "$remote" tag -a v1.0.0 -m reviewed
  reviewed_commit="$(git -C "$remote" rev-parse HEAD)"
  sed -i 's/reviewed installer/main installer/' "$remote/scripts/install.sh"
  git -C "$remote" commit --quiet -am main

  # Keep real Git ref resolution and checkout, but constrain the wrapper's
  # Git subprocesses to the local fixture transport and log when Git runs.
  export BOOTSTRAP_TEST_GIT
  BOOTSTRAP_TEST_GIT="$(command -v git)"
  export BOOTSTRAP_TEST_GIT_LOG="$BATS_TEST_TMPDIR/git.log"
  mkdir "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/git" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$BOOTSTRAP_TEST_GIT_LOG"
env | grep -E '^GIT_' | cut -d= -f1 >> "$BOOTSTRAP_TEST_GIT_LOG.env" || true
if [[ -n "${BOOTSTRAP_TEST_LEGACY_CACHE:-}" &&
      ( "$PWD" == "$BOOTSTRAP_TEST_LEGACY_CACHE" ||
        ( "${1:-}" == -C && "${2:-}" == "$BOOTSTRAP_TEST_LEGACY_CACHE" ) ) ]]; then
  printf 'fixture refused access to the legacy repository\n' >&2
  exit 97
fi
GIT_ALLOW_PROTOCOL=file exec "$BOOTSTRAP_TEST_GIT" "$@"
MOCK
  chmod +x "$BATS_TEST_TMPDIR/bin/git"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "bootstrap runs a reviewed commit when the expected SHA matches" {
  export SOC_STACK_REPO_REF="$reviewed_commit" SOC_STACK_REPO_COMMIT="${reviewed_commit^^}"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reviewed installer ran: --dry-run"* ]]
}

@test "bootstrap stops before running the installer when HEAD differs from the pin" {
  export SOC_STACK_REPO_REF=main SOC_STACK_REPO_COMMIT="$reviewed_commit"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match SOC_STACK_REPO_COMMIT"* ]]
  [[ "$output" != *"installer ran:"* ]]
}

@test "bootstrap checks out an annotated tag in a fresh cache" {
  export SOC_STACK_REPO_REF=v1.0.0
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reviewed installer ran: --dry-run"* ]]
}

@test "successive bootstrap runs select main and an annotated tag" {
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main installer ran: --dry-run"* ]]

  export SOC_STACK_REPO_REF=v1.0.0
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reviewed installer ran: --dry-run"* ]]
}

@test "successive bootstrap runs select an annotated tag and a full commit SHA" {
  export SOC_STACK_REPO_REF=v1.0.0
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]

  # The tag and SHA refer to distinct commits in this test.
  SOC_STACK_REPO_REF="$("$BOOTSTRAP_TEST_GIT" -C "$remote" rev-parse main)"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main installer ran: --dry-run"* ]]
}

@test "bootstrap rejects an option-like ref before calling Git" {
  export SOC_STACK_REPO_REF=--example
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid SOC_STACK_REPO_REF"* ]]
  [ ! -e "$BOOTSTRAP_TEST_GIT_LOG" ]
}

@test "bootstrap rejects an invalid expected SHA before calling Git" {
  export SOC_STACK_REPO_COMMIT=abc123
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Invalid SOC_STACK_REPO_COMMIT"* ]]
  [ ! -e "$BOOTSTRAP_TEST_GIT_LOG" ]
}

@test "local checkout bypasses bootstrap ref validation and Git" {
  cp -r "$remote/scripts" "$BATS_TEST_TMPDIR/"
  export SOC_STACK_REPO_REF=--example SOC_STACK_REPO_COMMIT=abc123
  run bash "$wrapper" --dry-run
  [ "$status" -eq 0 ]
  [ "$output" = "main installer ran: --dry-run" ]
  [ ! -e "$BOOTSTRAP_TEST_GIT_LOG" ]
}

@test "bootstrap leaves an incomplete legacy cache and its siblings intact" {
  mkdir -p "$cache"
  touch "$cache/partial" "$BATS_TEST_TMPDIR/keep"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main installer ran: --dry-run"* ]]
  [ -f "$cache/partial" ]
  [ -f "$BATS_TEST_TMPDIR/keep" ]
}

@test "bootstrap refuses a cache symlink and leaves its target intact" {
  ln -s "$remote" "$cache"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -ne 0 ]
  [[ "$output" == *"symbolic link"* ]]
  [ -L "$cache" ]
  [ -d "$remote/.git" ]
  [[ "$output" != *"installer ran:"* ]]
}

@test "bootstrap uses a fresh checkout when a legacy repository is present" {
  "$BOOTSTRAP_TEST_GIT" clone --quiet -- "$SOC_STACK_REPO_URL" "$cache"
  legacy_config="$cache/.git/config"
  "$BOOTSTRAP_TEST_GIT" config --file "$legacy_config" core.worktree "$cache"
  "$BOOTSTRAP_TEST_GIT" config --file "$legacy_config" core.hooksPath "$cache/hooks"
  "$BOOTSTRAP_TEST_GIT" config --file "$legacy_config" core.fsmonitor false
  mkdir "$cache/hooks"
  touch "$cache/untracked"
  chmod +x "$cache/untracked"
  export BOOTSTRAP_TEST_LEGACY_CACHE="$cache"
  export SOC_STACK_REPO_REF=v1.0.0 SOC_STACK_REPO_COMMIT="$reviewed_commit"

  run bash -s -- --dry-run < "$wrapper"

  [ "$status" -eq 0 ]
  [[ "$output" == *"reviewed installer ran: --dry-run"* ]]
  [ -x "$cache/untracked" ]
}

@test "bootstrap removes its private checkout when the installer returns" {
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main installer ran: --dry-run"* ]]
  [ ! -e "$cache" ]
  [ -d "$state/bootstrap" ]
  [ -z "$(find "$state/bootstrap" -mindepth 1 -maxdepth 1 -print -quit)" ]
}

@test "bootstrap ignores inherited Git environment overrides" {
  mkdir "$BATS_TEST_TMPDIR/exec-path"
  export GIT_EXEC_PATH="$BATS_TEST_TMPDIR/exec-path"
  export GIT_SSH_COMMAND=false GIT_ASKPASS=false GIT_TEMPLATE_DIR="$BATS_TEST_TMPDIR/exec-path"
  export SOC_STACK_REPO_REF="$reviewed_commit" SOC_STACK_REPO_COMMIT="$reviewed_commit"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reviewed installer ran: --dry-run"* ]]
  [ -s "$BOOTSTRAP_TEST_GIT_LOG.env" ]
  ! grep -Ev '^GIT_(CONFIG_NOSYSTEM|CONFIG_GLOBAL)$' "$BOOTSTRAP_TEST_GIT_LOG.env"
}
