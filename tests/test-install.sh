#!/usr/bin/env bash
# Installer behavior tests (never touches real /usr/local/bin).
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "$ROOT_DIR/tests/helpers.sh"

INSTALLER="$ROOT_DIR/install.sh"

run_installer() {
  rc=0
  "$BASH_BIN" "$INSTALLER" "$@" > "$SB/stdout" 2> "$SB/stderr" || rc=$?
  OUT="$(cat "$SB/stdout" 2>/dev/null || true)"
  ERR="$(cat "$SB/stderr" 2>/dev/null || true)"
}

t_user_install_copy_not_symlink_and_independent() {
  [ -f "$INSTALLER" ] || fail "install.sh not found"
  run_installer --user
  assert_eq "0" "$rc" "install.sh --user failed: $ERR"
  local bin="$HOME/.local/bin/gh-cn"
  [ -f "$bin" ] || fail "installed binary missing at $bin"
  [ -x "$bin" ] || fail "installed binary not executable"
  [ ! -L "$bin" ] || fail "system/user install must copy script, not symlink into a mutable source tree"

  # Move installer source copy away to prove installed copy is self-contained.
  local src_copy="$SB/src-copy"
  mkdir -p "$src_copy"
  cp "$ROOT_DIR/gh-cn.sh" "$src_copy/gh-cn.sh"
  cp "$INSTALLER" "$src_copy/install.sh"
  run_installer --prefix "$SB/indep-bin"
  assert_eq "0" "$rc"
  rm -rf "$src_copy"
  run_cli_ver="$("$BASH_BIN" "$bin" -v)" || fail "installed gh-cn -v failed"
  assert_contains "gh-cn v" "$run_cli_ver"
}

t_custom_prefix_with_spaces_and_idempotent_uninstall() {
  local pdir="$SB/custom bin"
  run_installer --prefix "$pdir"
  assert_eq "0" "$rc"
  [ -x "$pdir/gh-cn" ] || fail "custom prefix install failed"
  run_installer --prefix "$pdir"
  assert_eq "0" "$rc" "re-running install must be idempotent"
  run_installer --uninstall --prefix "$pdir"
  assert_eq "0" "$rc" "uninstall failed: $ERR"
  [ ! -e "$pdir/gh-cn" ] || fail "uninstall did not remove binary"
  run_installer --uninstall --prefix "$pdir"
  assert_eq "0" "$rc" "second uninstall should be idempotent success"
}

t_protects_unrelated_binary() {
  local pdir="$SB/protect"
  mkdir -p "$pdir"
  printf '#!/usr/bin/env bash\necho unrelated-tool\n' > "$pdir/gh-cn"
  chmod +x "$pdir/gh-cn"

  run_installer --prefix "$pdir"
  assert_ne "0" "$rc" "installer must refuse to overwrite non-gh-cn binary without --force"
  assert_contains "unrelated-tool" "$("$pdir/gh-cn")"

  run_installer --uninstall --prefix "$pdir"
  assert_ne "0" "$rc" "uninstaller must refuse to delete non-gh-cn file"
  [ -f "$pdir/gh-cn" ] || fail "unrelated file was deleted by uninstaller"

  run_installer --force --prefix "$pdir"
  assert_eq "0" "$rc" "install --force should allow explicit overwrite"
  assert_contains "gh-cn" "$(cat "$pdir/gh-cn")"
}

t_installer_help_and_bad_args() {
  run_installer -h
  assert_eq "0" "$rc"
  run_installer --definitely-bad
  assert_eq "2" "$rc" "unknown installer flag should exit 2"
}

run_suite "install" \
  t_user_install_copy_not_symlink_and_independent \
  t_custom_prefix_with_spaces_and_idempotent_uninstall \
  t_protects_unrelated_binary \
  t_installer_help_and_bad_args
