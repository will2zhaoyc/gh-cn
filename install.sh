#!/usr/bin/env bash
# gh-cn 安装器：复制实体脚本文件到目标 bin 目录（绝不使用指向源码目录的符号链接）。
# 兼容 macOS bash 3.2 与 Linux bash。不使用 set -e，显式检查每个写入步骤。
set -uo pipefail

PROG="gh-cn"

info() { printf '[gh-cn-install] %s\n' "$*"; }
ok()   { printf '[gh-cn-install] ✔ %s\n' "$*"; }
err()  { printf '[gh-cn-install] ✘ %s\n' "$*" >&2; }

usage() {
  cat <<EOF
用法: sudo ./install.sh [模式] [选项]
       ./install.sh --user [选项]

模式（三选一，缺省按当前身份自动判断：root -> --system，非 root -> --user）:
  --user            安装到 \$HOME/.local/bin/gh-cn
  --system          安装到 /usr/local/bin/gh-cn（非 root 且目录不可写时尝试 sudo）
  --prefix <dir>    安装到自定义 bin 目录下的 gh-cn（目录路径可含空格；也可写 --prefix=<dir>，--bindir 同义）

选项:
  --uninstall       卸载 gh-cn（幂等：已不存在也返回 0；绝不删除用户配置目录）
  --force           允许覆盖/删除目标位置已存在的非 gh-cn 文件（默认拒绝，保护同名程序）
  -h, --help        显示本帮助

退出码: 0 成功；1 权限/文件系统/目标保护拒绝；2 参数错误。
说明: 安装采用实体文件复制 + 原子替换（0755），避免将 root 执行文件指向用户可修改的工作区源码。
      卸载仅移除已安装的可执行文件，不删除 ~/.config/gh-cn 配置与任务记录。
EOF
}

MODE=""
PREFIX_DIR=""
UNINSTALL=0
FORCE=0

set_mode() {
  local m="$1"
  if [ -n "${MODE}" ] && [ "${MODE}" != "${m}" ]; then
    err "--user / --system / --prefix 不能混用"
    exit 2
  fi
  MODE="${m}"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --user)
      set_mode user
      shift ;;
    --system)
      set_mode system
      shift ;;
    --prefix|--bindir)
      [ "$#" -ge 2 ] || { err "--prefix 需要一个目录参数"; exit 2; }
      set_mode prefix
      PREFIX_DIR="$2"
      shift 2 ;;
    --prefix=*)
      set_mode prefix
      PREFIX_DIR="${1#*=}"
      shift ;;
    --bindir=*)
      set_mode prefix
      PREFIX_DIR="${1#*=}"
      shift ;;
    --uninstall)
      UNINSTALL=1
      shift ;;
    --force)
      FORCE=1
      shift ;;
    -h|--help)
      usage
      exit 0 ;;
    *)
      err "未知参数: $1"
      usage >&2
      exit 2 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || {
  err "无法解析 install.sh 所在目录"
  exit 1
}
SRC="${SCRIPT_DIR}/gh-cn.sh"

if [ -z "${MODE}" ]; then
  if [ "$(id -u 2>/dev/null)" = "0" ]; then MODE="system"; else MODE="user"; fi
fi

BINDIR=""
case "${MODE}" in
  user)   BINDIR="${HOME:-/root}/.local/bin" ;;
  system) BINDIR="/usr/local/bin" ;;
  prefix) BINDIR="${PREFIX_DIR}" ;;
esac

case "${BINDIR}" in
  ""|"/"|"."|"..")
    err "非法目标 bin 目录: '${BINDIR}'"
    exit 2
    ;;
esac
case "${BINDIR}" in
  */) BINDIR="${BINDIR%/}" ;;
esac
DEST="${BINDIR}/gh-cn"

is_ghcn_file() {
  # 文件存在（非断链）且包含 gh-cn 标识行
  local f="$1"
  [ -f "${f}" ] || return 1
  grep -Eq "PROG=[\"']${PROG}[\"']" "${f}" 2>/dev/null
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

SUDO_CMD=""
setup_privilege() {
  # 若目标目录不存在先看最近已存在父目录是否可写
  local p="${BINDIR}"
  while [ ! -e "${p}" ] && [ "${p}" != "/" ]; do
    p="$(dirname "${p}")"
  done
  if [ -w "${p}" ] && { [ ! -d "${BINDIR}" ] || [ -w "${BINDIR}" ]; }; then
    SUDO_CMD=""
    return 0
  fi
  if [ "$(id -u 2>/dev/null)" = "0" ]; then
    SUDO_CMD=""
    return 0
  fi
  if have_cmd sudo; then
    # 非交互环境不会卡在密码提示；交互终端下由 sudo 正常询问
    if sudo -n true >/dev/null 2>&1; then
      SUDO_CMD="sudo -n"
    elif [ -t 0 ] && [ -t 1 ]; then
      SUDO_CMD="sudo"
    else
      err "目标目录不可写且当前无免密 sudo: ${BINDIR}（请先 sudo 运行，或改用 --user / 可写的 --prefix 目录）"
      return 1
    fi
    return 0
  fi
  err "目标目录不可写且没有 sudo 可用: ${BINDIR}"
  return 1
}

run_priv() {
  if [ -n "${SUDO_CMD}" ]; then
    ${SUDO_CMD} "$@"
  else
    "$@"
  fi
}

if [ "${UNINSTALL}" = "1" ]; then
  if [ ! -e "${DEST}" ] && [ ! -L "${DEST}" ]; then
    ok "gh-cn 未安装在 ${DEST}，无需卸载（幂等完成）"
    exit 0
  fi
  if ! is_ghcn_file "${DEST}" && [ "${FORCE}" != "1" ]; then
    err "拒绝删除看起来不是 gh-cn 的文件: ${DEST}（如确认要删除请加 --force）"
    exit 1
  fi
  setup_privilege || exit 1
  if ! run_priv rm -f -- "${DEST}"; then
    err "卸载删除失败: ${DEST}"
    exit 1
  fi
  if [ -e "${DEST}" ] || [ -L "${DEST}" ]; then
    err "卸载后目标文件仍存在: ${DEST}"
    exit 1
  fi
  ok "已卸载 ${DEST}（用户配置 ~/.config/gh-cn 未删除）"
  exit 0
fi

# ---------------- 安装 ----------------
if [ ! -f "${SRC}" ] || ! is_ghcn_file "${SRC}"; then
  err "找不到有效的 gh-cn.sh 源文件（应与 install.sh 放在同一目录）: ${SRC}"
  exit 1
fi

if [ -e "${DEST}" ] || [ -L "${DEST}" ]; then
  if ! is_ghcn_file "${DEST}" && [ "${FORCE}" != "1" ]; then
    err "目标文件已存在且内容不是 gh-cn，拒绝覆盖: ${DEST}（确认覆盖请加 --force）"
    exit 1
  fi
fi

setup_privilege || exit 1
if ! run_priv mkdir -p -- "${BINDIR}"; then
  err "创建目标目录失败: ${BINDIR}"
  exit 1
fi

# 在目标同目录生成临时实体文件再 mv 原子替换（同时把旧符号链接替换为实体文件）
tmp=""
if [ -w "${BINDIR}" ]; then
  tmp="$(mktemp "${BINDIR}/.gh-cn-install.XXXXXX" 2>/dev/null)" || tmp=""
  if [ -n "${tmp}" ]; then
    if ! cp "${SRC}" "${tmp}" 2>/dev/null || ! chmod 0755 "${tmp}" 2>/dev/null || ! mv -f -- "${tmp}" "${DEST}" 2>/dev/null; then
      rm -f -- "${tmp}" 2>/dev/null || true
      err "写入或替换目标文件失败: ${DEST}"
      exit 1
    fi
  fi
fi

if [ -z "${tmp}" ]; then
  # 目录本身不可直接写（需 sudo）的兜底路径
  itmp="$(mktemp "${TMPDIR:-/tmp}/gh-cn-inst.XXXXXX" 2>/dev/null)" || {
    err "无法创建临时安装文件"
    exit 1
  }
  if ! cp "${SRC}" "${itmp}" || ! chmod 0755 "${itmp}"; then
    rm -f -- "${itmp}" 2>/dev/null || true
    err "准备临时安装文件失败"
    exit 1
  fi
  if ! run_priv cp -f "${itmp}" "${DEST}.tmp-install" || ! run_priv chmod 0755 "${DEST}.tmp-install" || ! run_priv mv -f -- "${DEST}.tmp-install" "${DEST}"; then
    run_priv rm -f -- "${DEST}.tmp-install" >/dev/null 2>&1 || true
    rm -f -- "${itmp}" 2>/dev/null || true
    err "以提权方式安装到 ${DEST} 失败"
    exit 1
  fi
  rm -f -- "${itmp}" 2>/dev/null || true
fi

# 若为 root 安装，保证属主为 root:root，普通用户不可篡改系统级二进制
if [ "${MODE}" = "system" ] && [ "$(id -u 2>/dev/null)" = "0" ]; then
  chown 0:0 "${DEST}" 2>/dev/null || true
fi

if [ -L "${DEST}" ] || [ ! -f "${DEST}" ] || [ ! -x "${DEST}" ]; then
  err "安装校验失败（必须是可执行实体文件而非符号链接）: ${DEST}"
  exit 1
fi
if ! bash "${DEST}" -v >/dev/null 2>&1; then
  err "已复制文件但无法独立运行 gh-cn -v，请检查 bash 环境"
  exit 1
fi

ver_line="$(bash "${DEST}" -v 2>/dev/null | head -n 1)"
ok "已安装 ${ver_line:-gh-cn} 到 ${DEST}（实体文件 0755，非符号链接）"

case ":${PATH:-}:" in
  *":${BINDIR}:"*) : ;;
  *)
    info "提示: ${BINDIR} 不在当前 PATH 中，可将以下目录加入 PATH："
    info "  export PATH=\"${BINDIR}:\$PATH\""
    ;;
esac
exit 0
