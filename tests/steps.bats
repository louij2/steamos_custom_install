#!/usr/bin/env bats
# Tests for lib/steps.sh - chroot_cmd and the steamos-chroot teardown bug (#12).

load helper

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export LIBDIR="$REPO/lib"
  # shellcheck source=../lib/steps.sh
  source "$LIBDIR/steps.sh"
  # shellcheck disable=SC2034  # read by lib/steps.sh
  DISK=/dev/sdz
  STUB="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB"
  PATH="$STUB:$PATH"
}

# A steamos-chroot stand-in: runs the command after `--` (no real chroot, which
# keeps fd 3 passing through as chroot(1) does), then exits with
# $TEARDOWN_RC to mimic the unguarded rmdir in Valve's EXIT trap.
stub_chroot() {
  cat > "$STUB/steamos-chroot" <<'STUBEOF'
#!/usr/bin/env bash
while [[ $# -gt 0 && $1 != -- ]]; do shift; done
shift
"$@" || exit $?
exit "${TEARDOWN_RC:-0}"
STUBEOF
  chmod +x "$STUB/steamos-chroot"
}

@test "chroot_cmd: a clean run returns 0" {
  stub_chroot
  run chroot_cmd A true
  [ "$status" -eq 0 ]
  [[ "$output" != *"cleanup failed"* ]]
}

@test "chroot_cmd: the command succeeded but teardown failed -> clear leftovers and continue (#12)" {
  stub_chroot
  export TEARDOWN_RC=1
  clear_chroot_leftovers() { echo "CLEARED $1"; }
  run chroot_cmd A true
  [ "$status" -eq 0 ]
  [[ "$output" == *"cleanup failed (exit 1)"* ]]
  [[ "$output" == *"CLEARED /dev/sdz"* ]]
}

@test "chroot_cmd: a failing command still fails, with its own exit code" {
  stub_chroot
  export TEARDOWN_RC=1
  run chroot_cmd A sh -c 'exit 7'
  [ "$status" -eq 7 ]
  [[ "$output" != *"continuing"* ]]
}

@test "chroot_cmd: no status on fd 3 -> the failure stands" {
  # e.g. a steamos-chroot that dies before running the command at all
  printf '#!/bin/sh\nexit 32\n' > "$STUB/steamos-chroot"
  chmod +x "$STUB/steamos-chroot"
  run chroot_cmd A true
  [ "$status" -eq 32 ]
}

@test "chroot_cmd: arguments with spaces survive the sh -c wrapper" {
  stub_chroot
  run chroot_cmd A sh -c 'printf "[%s]" "$@"' _ "a b" c
  [ "$status" -eq 0 ]
  [[ "$output" == *"[a b][c]"* ]]
}

@test "chroot_cmd: the error trap reports the steamos-chroot command" {
  stub_chroot
  run chroot_cmd B false
  [ "$status" -ne 0 ]
  [[ "$output" == *"steamos-chroot"*"--partset"*"B"*"false"* ]]
}

@test "chroot_cmd: dry run executes nothing" {
  printf '#!/bin/sh\necho EXECUTED\n' > "$STUB/steamos-chroot"
  chmod +x "$STUB/steamos-chroot"
  DRY_RUN=1 run chroot_cmd A true
  [ "$status" -eq 0 ]
  [[ "$output" != *"EXECUTED"* ]]
}

@test "clear_chroot_leftovers: only /tmp/tmp.* roots on the target disk are touched" {
  disk_in_use() {
    echo "/dev/sdz4 /tmp/tmp.AbC123"
    echo "/dev/sdz2 /tmp/tmp.AbC123/efi"
    echo "/dev/sdz8 /home"
    echo "/dev/sdz1 /run/media/deck/esp"
  }
  umount() { echo "UMOUNT $*"; }
  rmdir() { echo "RMDIR $*"; }
  run clear_chroot_leftovers /dev/sdz
  [ "$status" -eq 0 ]
  [[ "$output" == *"UMOUNT -R /tmp/tmp.AbC123"* ]]
  [[ "$output" == *"RMDIR /tmp/tmp.AbC123"* ]]
  [ "$(grep -c '^UMOUNT' <<<"$output")" -eq 1 ]
  [[ "$output" != *"/home"* ]]
  [[ "$output" != *"/run/media"* ]]
}

@test "chroot_cmd: the teardown case does not trip the entrypoint's ERR trap" {
  require_modern_bash
  stub_chroot
  run env PATH="$PATH" TEARDOWN_RC=1 "$BASH44" -c '
    set -euEo pipefail
    export LIBDIR="'"$REPO"'/lib"
    source "$LIBDIR/steps.sh"
    DISK=/dev/sdz
    err() { echo "TRAPPED rc=$?"; exit 1; }
    trap err ERR
    disk_in_use() { :; }
    chroot_cmd A true
    chroot_cmd B true
    echo REACHED_END
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"REACHED_END"* ]]
  [[ "$output" != *"TRAPPED"* ]]
}
