#!/usr/bin/env bats

setup() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
  export GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_EMAIL=fixture@example.com
  export GIT_ALLOW_PROTOCOL=file

  remote="$BATS_TEST_TMPDIR/remote"
  cache="$BATS_TEST_TMPDIR/cache"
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

@test "bootstrap switches an existing cache from main to an annotated tag" {
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main installer ran: --dry-run"* ]]

  export SOC_STACK_REPO_REF=v1.0.0
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reviewed installer ran: --dry-run"* ]]
}

@test "bootstrap switches a detached cache from a tag to a full commit SHA" {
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

@test "bootstrap rebuilds an incomplete cache and leaves its siblings intact" {
  mkdir -p "$cache"
  touch "$cache/partial" "$BATS_TEST_TMPDIR/keep"
  run bash -s -- --dry-run < "$wrapper"
  [ "$status" -eq 0 ]
  [[ "$output" == *"main installer ran: --dry-run"* ]]
  [ ! -e "$cache/partial" ]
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
