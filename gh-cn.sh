#!/usr/bin/env bash
# gh-cn — GitHub 中国网络加速 CLI
# 单文件 Bash 实现；兼容 macOS 自带 bash 3.2 与 Debian/Ubuntu 现代 bash。
# 注意：不使用 set -e（main 在 if 条件中执行时 set -e 会失效），所有写入/替换显式判错。
set -uo pipefail

VERSION="1.1.0"
PROG="gh-cn"

# 在 sudo 下尽可能沿用调用者的 HOME：配置、探测缓存、任务目录作用在调用用户环境。
if [ "$(id -u 2>/dev/null)" = "0" ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
  _ghcn_sudo_home=""
  if command -v getent >/dev/null 2>&1; then
    _ghcn_rec="$(getent passwd "${SUDO_USER}" 2>/dev/null)" || _ghcn_rec=""
    if [ -n "${_ghcn_rec}" ]; then
      _ghcn_sudo_home="$(printf '%s' "${_ghcn_rec}" | cut -d: -f6)"
    fi
  fi
  if [ -z "${_ghcn_sudo_home}" ] && command -v dscl >/dev/null 2>&1; then
    _ghcn_rec="$(dscl . -read "/Users/${SUDO_USER}" NFSHomeDirectory 2>/dev/null)" || _ghcn_rec=""
    case "${_ghcn_rec}" in
      *"NFSHomeDirectory:"*)
        _ghcn_sudo_home="${_ghcn_rec##*NFSHomeDirectory:}"
        _ghcn_sudo_home="${_ghcn_sudo_home# }"
        ;;
    esac
  fi
  case "${_ghcn_sudo_home}" in
    /*) if [ -d "${_ghcn_sudo_home}" ]; then HOME="${_ghcn_sudo_home}"; export HOME; fi ;;
  esac
  unset _ghcn_sudo_home _ghcn_rec 2>/dev/null || true
fi

CONFIG_DIR="${GH_CN_CONFIG_DIR:-${HOME:-/tmp}/.config/gh-cn}"
CONFIG_FILE="${CONFIG_DIR}/config"
IPCACHE="${CONFIG_DIR}/ipcache"
JOBS_DIR="${CONFIG_DIR}/jobs"
HOSTS_BACKUP="${GH_CN_HOSTS_BACKUP:-${CONFIG_DIR}/hosts.backup}"
HOSTS_FILE="${GH_CN_HOSTS_FILE:-/etc/hosts}"
HOSTS520_URL="https://raw.hellogithub.com/hosts"

DEFAULT_ROUTE="auto"
DEFAULT_MIRROR_BASE="https://gh-proxy.org/https://github.com/"
DEFAULT_PUSH_POLICY="allow"

TTL=300
PROBE_TIMEOUT=6
MIRROR_CHECK_TIMEOUT=8

PKT_SERVICE='service=git-upload-pack'
PKT_PREFIX="001e# ${PKT_SERVICE}"

# ---------------------------------------------------------------------------
# 全局运行状态
# ---------------------------------------------------------------------------
SCRIPT_PATH=""
BASH_BIN=""
NEED_HELP=0
OPT_ROUTE=""
OPT_IP=""
OPT_NOCACHE=0
OPT_DRY=0
GIT_ARGS=()
MIRROR_ARGS=()

OP=""
TARGET_URL=""
REPO_PATH=""
URL_ARG_IDX=-1
CLONE_DIR=""
CLONE_DIR_PREEXISTED=0
CLONE_DIR_INITIALLY_EMPTY=0
MIRROR_BASE="${DEFAULT_MIRROR_BASE}"

DIRECT_RESOLVE_SUPPORTED=1
GIT_VERSION=""
CURL_VERSION=""
LAST_NET_FAIL=0

JSON_MODE=0
MSG_TO_STDERR=0
RUN_TMP_DIR=""
CLEAN_GCFG_FILE=""

JOB_ID=""
JOB_OP=""
JOB_START=""
JOB_ARGSDESC=""

# ---------------------------------------------------------------------------
# 颜色与输出（JSON_MODE=1 或 MSG_TO_STDERR=1 时，人类消息一律走 stderr）
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_CYAN=$'\033[36m'
else
  C_RESET=""
  C_BOLD=""
  C_RED=""
  C_GREEN=""
  C_YELLOW=""
  C_CYAN=""
fi

_msg_out() {
  if [ "${JSON_MODE:-0}" = "1" ] || [ "${MSG_TO_STDERR:-0}" = "1" ]; then
    printf '%s\n' "$*" >&2
  else
    printf '%s\n' "$*"
  fi
}

ok()      { _msg_out "${C_GREEN}✔${C_RESET} $*"; }
err()     { printf '%s✘%s %s\n' "${C_RED}" "${C_RESET}" "$*" >&2; }
info()    { _msg_out "${C_CYAN}ℹ${C_RESET} $*"; }
warn()    { _msg_out "${C_YELLOW}⚠${C_RESET} $*"; }
section() {
  if [ "${JSON_MODE:-0}" = "1" ] || [ "${MSG_TO_STDERR:-0}" = "1" ]; then
    printf '\n%s%s%s\n' "${C_BOLD}" "$*" "${C_RESET}" >&2
  else
    printf '\n%s%s%s\n' "${C_BOLD}" "$*" "${C_RESET}"
  fi
}

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

now_epoch() { date +%s; }

is_digits() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

is_ipv4() {
  local ip="${1:-}" o1 o2 o3 o4 r x
  case "${ip}" in
    ''|*[!0-9.]*|.*|*.|*..*) return 1 ;;
  esac
  o1="${ip%%.*}"; r="${ip#*.}"
  o2="${r%%.*}"; r="${r#*.}"
  o3="${r%%.*}"; o4="${r#*.}"
  for x in "${o1}" "${o2}" "${o3}" "${o4}"; do
    case "${x}" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#x}" -le 3 ] || return 1
    if [ "$((10#${x}))" -gt 255 ]; then return 1; fi
  done
  return 0
}

json_escape() {
  # 转义引号、反斜杠与全部 ASCII 控制字符（0x01-0x1F），UTF-8 字节原样保留。
  local LC_ALL=C
  local s="${1:-}" i c ord hex out=""
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    case "${c}" in
      '"') out="${out}\\\"" ;;
      '\') out="${out}\\\\" ;;
      $'\n') out="${out}\\n" ;;
      $'\r') out="${out}\\r" ;;
      $'\t') out="${out}\\t" ;;
      *)
        ord="$(printf '%d' "'$c" 2>/dev/null)" || ord=0
        case "$ord" in ''|*[!0-9-]*) ord=0 ;; esac
        if [ "$ord" -ge 0 ] 2>/dev/null && [ "$ord" -lt 32 ]; then
          printf -v hex '%04x' "$ord"
          out="${out}\\u${hex}"
        else
          out="${out}${c}"
        fi
        ;;
    esac
  done
  printf '%s' "$out"
}

redact_userinfo() {
  # 仅处理 scheme://authority 中 authority 段最后一个 @ 之前的 userinfo。
  # 密码含 @（user:p@ss@host）不会泄露后缀；URL path 中的 @ 原样保留。
  local s="${1:-}" scheme rest authority tail
  case "$s" in
    *://*)
      scheme="${s%%://*}"
      rest="${s#*://}"
      case "$rest" in
        */*) authority="${rest%%/*}"; tail="/${rest#*/}" ;;
        *) authority="$rest"; tail="" ;;
      esac
      case "$authority" in
        *@*)
          printf '%s://***@%s%s' "$scheme" "${authority##*@}" "$tail"
          return 0
          ;;
      esac
      ;;
  esac
  printf '%s' "$s"
}

version_ge() {
  local i=0 x y sa="$1" sb="$2" oldifs="$IFS"
  local -a av=()
  local -a bv=()
  IFS='.'
  set -f
  # shellcheck disable=SC2086
  set -- $sa
  av=("$@")
  # shellcheck disable=SC2086
  set -- $sb
  bv=("$@")
  set +f
  IFS="$oldifs"
  while [ "$i" -lt "${#av[@]}" ] || [ "$i" -lt "${#bv[@]}" ]; do
    x=0; y=0
    if [ "$i" -lt "${#av[@]}" ]; then x="${av[$i]}"; fi
    if [ "$i" -lt "${#bv[@]}" ]; then y="${bv[$i]}"; fi
    x="${x%%[!0-9]*}"
    y="${y%%[!0-9]*}"
    if [ -z "$x" ]; then x=0; fi
    if [ -z "$y" ]; then y=0; fi
    if [ "$((10#$x))" -gt "$((10#$y))" ]; then return 0; fi
    if [ "$((10#$x))" -lt "$((10#$y))" ]; then return 1; fi
    i=$((i + 1))
  done
  return 0
}

safe_rm_tmpdir() {
  local d="${1:-}"
  case "${d}" in
    ""|"/"|"."|"..") return 0 ;;
    /*) ;;
    *) return 0 ;;
  esac
  [ -d "${d}" ] || return 0
  rm -rf -- "${d}"
}

safe_rm_tmpfile() {
  local f="${1:-}"
  case "$f" in ""|"/"|".") return 0 ;; esac
  [ -e "$f" ] || [ -L "$f" ] || return 0
  rm -f -- "$f"
}

fix_owner() {
  # sudo 调用时确保用户目录/文件归 SUDO_USER 所有，避免 root 拥有导致后续用户写入失败。
  local f
  if [ "$(id -u 2>/dev/null)" = "0" ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ] && have chown; then
    for f in "$@"; do
      [ -e "$f" ] && chown "$SUDO_USER" "$f" 2>/dev/null || true
    done
  fi
}

resolve_script_path() {
  local src=""
  src="${BASH_SOURCE[0]:-$0}"
  case "$src" in
    /*) SCRIPT_PATH="$src" ;;
    */*)
      if [ -f "$src" ]; then
        SCRIPT_PATH="$(cd "$(dirname "$src")" 2>/dev/null && pwd)/$(basename "$src")"
      fi
      ;;
    *)
      if have "$src"; then
        SCRIPT_PATH="$(command -v "$src")"
      fi
      ;;
  esac
  BASH_BIN="$(command -v bash 2>/dev/null || printf '/bin/bash')"
  case "$BASH_BIN" in /*) ;; *) BASH_BIN="/bin/bash" ;; esac
}

new_run_tmp() {
  # 在惰性创建的本次运行临时目录中新建 0600 文件，路径输出到 stdout，结束时统一清理。
  if [ -z "${RUN_TMP_DIR:-}" ] || [ ! -d "$RUN_TMP_DIR" ]; then
    RUN_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-run.XXXXXX" 2>/dev/null)" || RUN_TMP_DIR=""
    if [ -n "$RUN_TMP_DIR" ]; then
      chmod 700 "$RUN_TMP_DIR" 2>/dev/null || true
    fi
  fi
  if [ -z "$RUN_TMP_DIR" ]; then
    return 1
  fi
  mktemp "$RUN_TMP_DIR/tmp.XXXXXX" 2>/dev/null
}

cleanup_run_tmp() {
  if [ -n "${RUN_TMP_DIR:-}" ]; then
    case "$RUN_TMP_DIR" in
      */gh-cn-run.*) safe_rm_tmpdir "$RUN_TMP_DIR" ;;
    esac
    RUN_TMP_DIR=""
  fi
  CLEAN_GCFG_FILE=""
  }

ensure_dirs() {
  if ! mkdir -p "$CONFIG_DIR" "$JOBS_DIR" 2>/dev/null; then
    return 1
  fi
  chmod 700 "$CONFIG_DIR" "$JOBS_DIR" 2>/dev/null || true
  fix_owner "$CONFIG_DIR" "$JOBS_DIR"
  return 0
}

sudo_ready() {
  if [ "$(id -u 2>/dev/null)" = "0" ]; then
    return 0
  fi
  have sudo || return 1
  sudo -n true >/dev/null 2>&1
}

write_root_file() {
  # $1 源文件 $2 目标文件。直接写入目标 fd（兼容 Docker bind mount 的 /etc/hosts）。
  local src="$1" dst="$2"
  if [ "$(id -u 2>/dev/null)" = "0" ]; then
    cat "$src" > "$dst"
    return $?
  fi
  sudo -n tee "$dst" >/dev/null < "$src"
}

apply_noninteractive_defaults() {
  # 后台或非 tty 场景默认禁止 git 弹终端问账号密码导致无限挂起；调用者显式设置过则尊重。
  if [ "${GH_CN_NONINTERACTIVE:-0}" = "1" ] || [ "${GH_CN_BACKGROUND:-0}" = "1" ] || [ ! -t 0 ]; then
    if [ -z "${GIT_TERMINAL_PROMPT+x}" ]; then
      GIT_TERMINAL_PROMPT=0
      export GIT_TERMINAL_PROMPT
    fi
  fi
  if [ "${GH_CN_BACKGROUND:-0}" = "1" ] && [ -z "${GIT_SSH_COMMAND+x}" ]; then
    GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15"
    export GIT_SSH_COMMAND
  fi
}

# ---------------------------------------------------------------------------
# 运行时环境预检（只降级、只在硬性条件不满足时中止）
# ---------------------------------------------------------------------------
runtime_precheck() {
  local os
  os="$(uname -s 2>/dev/null || echo unknown)"
  case "$os" in
    Darwin|Linux) ;;
    MINGW*|MSYS*|CYGWIN*)
      err "不支持原生 Windows 环境；请使用 WSL（Windows Subsystem for Linux）"
      exit 1
      ;;
    *)
      err "不支持的操作系统: ${os}（仅支持 macOS / Linux / WSL）"
      exit 1
      ;;
  esac

  if ! have bash; then
    err "缺少 bash"
    exit 1
  fi
  if [ "${BASH_VERSINFO[0]:-0}" -lt 3 ] || { [ "${BASH_VERSINFO[0]:-0}" -eq 3 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
    err "需要 bash ≥ 3.2，当前: ${BASH_VERSION:-unknown}"
    exit 1
  fi

  if ! have git; then
    err "缺少 git，请先安装 git ≥ 2.37"
    exit 1
  fi
  if ! have curl; then
    err "缺少 curl，请先安装 curl ≥ 7.21.3"
    exit 1
  fi

  local v=""
  v="$(git --version 2>/dev/null)" || v=""
  v="${v#git version }"
  v="${v%% *}"
  # 支持 2.54.0-rc1 这类预发布后缀：取数字点前缀再做比较
  GIT_VERSION="${v%%-*}"
  case "$GIT_VERSION" in
    ''|*[!0-9.]*) GIT_VERSION="0.0.0" ;;
  esac
  DIRECT_RESOLVE_SUPPORTED=1
  if ! version_ge "$GIT_VERSION" "2.37"; then
    DIRECT_RESOLVE_SUPPORTED=0
    warn "git 版本 $v < 2.37，http.curloptResolve 不可用：直连降级为系统 DNS/hosts 单次尝试"
  fi

  v="$(curl --version 2>/dev/null)" || v=""
  v="${v%%$'\n'*}"
  v="${v#curl }"
  CURL_VERSION="${v%% *}"
  CURL_VERSION="${CURL_VERSION%%-*}"
  case "$CURL_VERSION" in
    ''|*[!0-9.]*) CURL_VERSION="0.0.0" ;;
  esac
  if ! version_ge "$CURL_VERSION" "7.21.3"; then
    err "curl 版本 $CURL_VERSION < 7.21.3（缺少 --resolve 支持），无法进行协议级探活"
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# 配置（校验、原子写入、损坏值安全回退）
# ---------------------------------------------------------------------------
config_key_ok() {
  case "${1:-}" in
    route|mirror_base|push_policy) return 0 ;;
  esac
  return 1
}

valid_mirror_base() {
  local v="${1:-}" rest authority
  case "${v}" in
    http://*|https://*) ;;
    *) return 1 ;;
  esac
  local LC_ALL=C
  case "${v}" in
    *[![:graph:]]*) return 1 ;;  # 空格、换行、CR、Tab、控制字符、非 ASCII 一律拒绝
  esac
  rest="${v#*://}"
  authority="${rest%%/*}"
  case "${authority}" in
    ""|*@*) return 1 ;;    # 不允许 userinfo（防明文凭据写入镜像前缀）
  esac
  case "${authority}" in
    :*) return 1 ;;
  esac
  return 0
}

valid_config_value() {
  local key="$1" v="$2"
  case "${key}" in
    route) case "${v}" in auto|direct|mirror) return 0 ;; *) return 1 ;; esac ;;
    push_policy) case "${v}" in allow|deny) return 0 ;; *) return 1 ;; esac ;;
    mirror_base) valid_mirror_base "${v}" ;;
    *) return 1 ;;
  esac
}

config_get() {
  local key="${1:-}" line v="" found=0
  if ! config_key_ok "${key}"; then
    return 2
  fi
  if [ -f "${CONFIG_FILE}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      case "${line}" in
        "${key}"=*) v="${line#*=}"; found=1 ;;
      esac
    done < "${CONFIG_FILE}"
  fi
  if [ "${found}" = "0" ]; then
    case "${key}" in
      route) v="${DEFAULT_ROUTE}" ;;
      mirror_base) v="${DEFAULT_MIRROR_BASE}" ;;
      push_policy) v="${DEFAULT_PUSH_POLICY}" ;;
    esac
  else
    if ! valid_config_value "${key}" "${v}"; then
      case "${key}" in
        route) printf 'gh-cn: 配置 route 值非法，回退为 auto\n' >&2; v="${DEFAULT_ROUTE}" ;;
        push_policy) printf 'gh-cn: 配置 push_policy 值非法，为安全起见按 deny 处理\n' >&2; v="deny" ;;
        mirror_base) printf 'gh-cn: 配置 mirror_base 值非法，回退为默认镜像\n' >&2; v="${DEFAULT_MIRROR_BASE}" ;;
      esac
    fi
  fi
  case "${key}" in
    mirror_base) case "${v}" in */) ;; *) v="${v}/" ;; esac ;;
  esac
  printf '%s' "${v}"
  return 0
}

config_set() {
  local cfg_key="${1:-}" value="${2:-}" tmp line
  if ! config_key_ok "${cfg_key}"; then
    err "未知配置键: ${cfg_key}"
    info "可用键: route, mirror_base, push_policy"
    return 2
  fi
  if ! valid_config_value "${cfg_key}" "${value}"; then
    err "配置值不合法: ${cfg_key}=${value}（拒绝空白/换行/控制字符/userinfo，枚举值须在允许范围内）"
    case "${cfg_key}" in
      route) info "route 只能是 auto / direct / mirror" ;;
      push_policy) info "push_policy 只能是 allow / deny" ;;
      mirror_base) info "mirror_base 必须是无 userinfo、无空白字符的 http(s):// 前缀 URL" ;;
    esac
    return 2
  fi
  if [ "${cfg_key}" = "mirror_base" ]; then
    case "${value}" in */) ;; *) value="${value}/" ;; esac
  fi
  if ! ensure_dirs; then
    err "无法创建配置目录: ${CONFIG_DIR}（请检查该路径权限）"
    return 1
  fi
  tmp="$(mktemp "${CONFIG_DIR}/.config-write.XXXXXX" 2>/dev/null)" || {
    err "无法创建临时配置文件: ${CONFIG_DIR}"
    return 1
  }
  chmod 600 "${tmp}" 2>/dev/null || true
  {
    if [ -f "${CONFIG_FILE}" ]; then
      while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
          "${cfg_key}"=*) continue ;;
        esac
        printf '%s\n' "${line}"
      done < "${CONFIG_FILE}"
    fi
    printf '%s=%s\n' "${cfg_key}" "${value}"
  } > "${tmp}"
  local rc_write=$?
  if [ "${rc_write}" -ne 0 ]; then
    rm -f -- "${tmp}" 2>/dev/null || true
    err "写入临时配置文件失败"
    return 1
  fi
  if ! chmod 600 "${tmp}" 2>/dev/null; then
    rm -f -- "${tmp}" 2>/dev/null || true
    err "设置配置文件权限失败"
    return 1
  fi
  if ! mv "${tmp}" "${CONFIG_FILE}" 2>/dev/null; then
    rm -f -- "${tmp}" 2>/dev/null || true
    err "替换配置文件失败（旧配置保持不变）: ${CONFIG_FILE}"
    return 1
  fi
  fix_owner "${CONFIG_FILE}"
  ok "已设置 ${cfg_key}=${value}"
  return 0
}

ensure_default_config() {
  if ! ensure_dirs; then
    return 1
  fi
  local line has_route=0 has_mirror=0 has_policy=0 tmp
  if [ -f "${CONFIG_FILE}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      case "${line}" in
        route=*) has_route=1 ;;
        mirror_base=*) has_mirror=1 ;;
        push_policy=*) has_policy=1 ;;
      esac
    done < "${CONFIG_FILE}"
    chmod 600 "${CONFIG_FILE}" 2>/dev/null || true
    if [ "${has_route}" = "1" ] && [ "${has_mirror}" = "1" ] && [ "${has_policy}" = "1" ]; then
      return 0
    fi
  fi
  tmp="$(mktemp "${CONFIG_DIR}/.config-init.XXXXXX" 2>/dev/null)" || return 1
  {
    if [ -f "${CONFIG_FILE}" ]; then
      while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
          route=*|mirror_base=*|push_policy=*) printf '%s\n' "${line}" ;;
        esac
      done < "${CONFIG_FILE}"
    fi
    [ "${has_route}" = "0" ] && printf 'route=%s\n' "${DEFAULT_ROUTE}"
    [ "${has_mirror}" = "0" ] && printf 'mirror_base=%s\n' "${DEFAULT_MIRROR_BASE}"
    [ "${has_policy}" = "0" ] && printf 'push_policy=%s\n' "${DEFAULT_PUSH_POLICY}"
    true
  } > "${tmp}" || { rm -f -- "${tmp}" 2>/dev/null || true; return 1; }
  chmod 600 "${tmp}" 2>/dev/null || true
  if ! mv "${tmp}" "${CONFIG_FILE}"; then
    rm -f -- "${tmp}" 2>/dev/null || true
    return 1
  fi
  fix_owner "${CONFIG_FILE}"
  return 0
}

# ---------------------------------------------------------------------------
# URL 与远端解析（区分 raw 配置 URL 与经过 insteadOf 的 effective URL）
# ---------------------------------------------------------------------------
_url_parts() {
  local u="${1:-}" rest authority path="" host pre
  _URL_HOST=""
  _URL_PATH=""
  [ -n "${u}" ] || return 1
  rest="${u}"
  case "${rest}" in
    *://*)
      rest="${rest#*://}"
      case "${rest}" in
        */*) authority="${rest%%/*}"; path="${rest#*/}" ;;
        *) authority="${rest}"; path="" ;;
      esac
      ;;
    *)
      # scp-like: user@host:path 或 host:path（冒号在第一个斜杠之前才算 host:path）
      pre="${rest%%:*}"
      if [ "${pre}" != "${rest}" ]; then
        case "${pre}" in
          */*) authority="${rest}"; path="" ;;
          *) authority="${pre}"; path="${rest#*:}" ;;
        esac
      else
        authority="${rest}"; path=""
      fi
      ;;
  esac
  case "${authority}" in
    *@*) authority="${authority##*@}" ;;
  esac
  host="${authority%%:*}"
  _URL_HOST="${host}"
  _URL_PATH="${path}"
  return 0
}

is_github_url() {
  _url_parts "${1:-}" || return 1
  [ "${_URL_HOST}" = "github.com" ] && [ -n "${_URL_PATH}" ]
}

is_https_github_url() {
  case "${1:-}" in
    https://*) is_github_url "$1" ;;
    *) return 1 ;;
  esac
}

looks_like_url() {
  case "${1:-}" in
    *://*) return 0 ;;
    *@*:*) return 0 ;;
    *github.com*) return 0 ;;
    *.git) return 0 ;;
  esac
  return 1
}

github_repo_path() {
  local path owner rest repo
  _url_parts "${1:-}" || return 1
  [ "${_URL_HOST}" = "github.com" ] || return 1
  path="${_URL_PATH}"
  path="${path%%\?*}"
  path="${path%%#*}"
  path="${path#/}"
  path="${path%/}"
  case "${path}" in
    */*) ;;
    *) return 1 ;;
  esac
  owner="${path%%/*}"
  rest="${path#*/}"
  repo="${rest%%/*}"
  [ -n "${owner}" ] || return 1
  [ -n "${repo}" ] || return 1
  case "${repo}" in
    *.git) ;;
    *) repo="${repo}.git" ;;
  esac
  printf '%s/%s' "${owner}" "${repo}"
  return 0
}

repo_dir_name() {
  local p="${1:-}" b
  p="${p%/}"
  b="${p##*/}"
  case "${b}" in
    *.git) b="${b%.git}" ;;
  esac
  printf '%s' "${b}"
}

github_https_url() {
  printf 'https://github.com/%s' "$1"
}

in_git_repo() {
  git rev-parse --git-dir >/dev/null 2>&1
}

git_remote_exists() {
  local name="${1:-}" urls
  [ -n "${name}" ] || return 1
  urls="$(git config --get-all "remote.${name}.url" 2>/dev/null)" || urls=""
  [ -n "${urls}" ]
}

git_remote_first_url() {
  local name="${1:-}" urls
  [ -n "${name}" ] || return 0
  urls="$(git config --get-all "remote.${name}.url" 2>/dev/null)" || urls=""
  printf '%s' "${urls%%$'\n'*}"
}

current_branch_name() {
  local b
  b="$(git symbolic-ref --short -q HEAD 2>/dev/null)" || b=""
  if [ -z "${b}" ]; then
    b="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" || b=""
  fi
  [ "${b}" = "HEAD" ] && b=""
  printf '%s' "${b}"
}

default_fetch_remote() {
  local br rm
  br="$(current_branch_name)"
  rm=""
  if [ -n "${br}" ]; then
    rm="$(git config --get "branch.${br}.remote" 2>/dev/null)" || rm=""
  fi
  if [ -n "${rm}" ] && [ "${rm}" != "." ]; then
    printf '%s' "${rm}"
  else
    printf 'origin'
  fi
}

default_push_remote() {
  local br rm
  br="$(current_branch_name)"
  if [ -n "${br}" ]; then
    rm="$(git config --get "branch.${br}.pushRemote" 2>/dev/null)" || rm=""
    if [ -n "${rm}" ]; then printf '%s' "${rm}"; return 0; fi
  fi
  rm="$(git config --get "remote.pushDefault" 2>/dev/null)" || rm=""
  if [ -n "${rm}" ]; then printf '%s' "${rm}"; return 0; fi
  if [ -n "${br}" ]; then
    rm="$(git config --get "branch.${br}.remote" 2>/dev/null)" || rm=""
    if [ -n "${rm}" ] && [ "${rm}" != "." ]; then printf '%s' "${rm}"; return 0; fi
  fi
  printf 'origin'
}

is_github_push_url() {
  # 判断某个 push 目标 URL（原始或 SSH 别名）是否指向 GitHub。
  local raw="${1:-}" eff="" host out k v hn
  [ -n "${raw}" ] || return 1
  if is_github_url "${raw}"; then return 0; fi
  case "${raw}" in
    git@*:*|ssh://*)
      _url_parts "${raw}" || return 1
      host="${_URL_HOST}"
      if [ -n "${host}" ] && have ssh; then
        out="$(ssh -G "${host}" 2>/dev/null)" || out=""
        hn=""
        while IFS=' ' read -r k v; do
          if [ "${k}" = "hostname" ]; then hn="${v}"; break; fi
        done <<EOF
${out}
EOF
        if [ "${hn}" = "github.com" ]; then return 0; fi
      fi
      ;;
  esac
  # 检查原始 git 配置下 insteadOf 改写后的有效 URL 是否指向 GitHub（本地计算，无网络）
  eff="$(git ls-remote --get-url "${raw}" 2>/dev/null)" || eff=""
  if [ -n "${eff}" ] && [ "${eff}" != "${raw}" ] && is_github_url "${eff}"; then
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# 全局 git 配置隔离（剔除会把 github 流量改写/劫持到第三方的规则与镜像敏感头）
# ---------------------------------------------------------------------------
insteadof_value_touches_github() {
  local v="${1:-}"
  [ -n "${v}" ] || return 1
  case "${v}" in
    *github.com*) return 0 ;;
  esac
  # catch-all 短前缀（如 https:// 或 git@）也会重写 github.com
  local canon
  for canon in https://github.com/ http://github.com/ ssh://git@github.com/ git@github.com:; do
    case "${canon}" in
      "${v}"*) return 0 ;;
    esac
  done
  return 1
}

prepare_clean_git_config() {
  local mode="${1:-normal}" rec key val hasval filtered=0 entry
  local -a records=()
  CLEAN_GCFG_FILE=""
  while IFS= read -r -d '' rec; do
    records+=("${rec}")
  done < <(git config --global --includes -z --list 2>/dev/null)

  for entry in "${records[@]+"${records[@]}"}"; do
    case "${entry}" in
      *$'\n'*)
        key="${entry%%$'\n'*}"
        val="${entry#*$'\n'}"
        hasval=1
        ;;
      *)
        key="${entry}"
        val=""
        hasval=0
        ;;
    esac
    case "${key}" in
      url.*.insteadof)
        if insteadof_value_touches_github "${val}"; then
          filtered=$((filtered + 1))
        fi
        ;;
      *extraheader)
        if [ "${mode}" = "mirror" ]; then filtered=$((filtered + 1)); fi
        ;;
      credential.helper|credential.*.helper)
        if [ "${mode}" = "mirror" ]; then filtered=$((filtered + 1)); fi
        ;;
    esac
  done

  if [ "${filtered}" = "0" ]; then
    CLEAN_GCFG_FILE=""
    return 0
  fi

  local tf
  tf="$(new_run_tmp)" || return 1
  for entry in "${records[@]+"${records[@]}"}"; do
    case "${entry}" in
      *$'\n'*) key="${entry%%$'\n'*}"; val="${entry#*$'\n'}"; hasval=1 ;;
      *) key="${entry}"; val=""; hasval=0 ;;
    esac
    case "${key}" in
      # --includes 已展开 include；不重复写 include 指令
      include.path|includeif.*.path) continue ;;
      url.*.insteadof)
        if insteadof_value_touches_github "${val}"; then continue; fi
        ;;
      *extraheader)
        if [ "${mode}" = "mirror" ]; then continue; fi
        ;;
      credential.helper|credential.*.helper)
        if [ "${mode}" = "mirror" ]; then continue; fi
        ;;
    esac
    if [ "${hasval}" = "1" ]; then
      if ! git config --file "${tf}" --add "${key}" "${val}" 2>/dev/null; then
        return 1
      fi
    else
      if ! git config --file "${tf}" --add "${key}" 2>/dev/null; then
        return 1
      fi
    fi
  done
  chmod 600 "${tf}" 2>/dev/null || true
  CLEAN_GCFG_FILE="${tf}"
  return 0
}

run_git_clean() {
  if [ -n "${CLEAN_GCFG_FILE:-}" ] && [ -f "${CLEAN_GCFG_FILE}" ]; then
    GIT_CONFIG_GLOBAL="${CLEAN_GCFG_FILE}" GIT_CONFIG_COUNT=0 git "$@"
  else
    git "$@"
  fi
}

# ---------------------------------------------------------------------------
# IP 缓存与协议级探活
# ---------------------------------------------------------------------------
candidate_ips() {
  local line ip dom seen=" "
  if [ -r "${HOSTS_FILE}" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%%#*}"
      set -f
      # shellcheck disable=SC2086
      set -- ${line}
      set +f
      [ "$#" -ge 2 ] || continue
      ip="$1"
      shift
      is_ipv4 "${ip}" || continue
      for dom in "$@"; do
        if [ "${dom}" = "github.com" ]; then
          case "${seen}" in
            *" ${ip} "*) ;;
            *) seen="${seen}${ip} "; printf '%s\n' "${ip}" ;;
          esac
          break
        fi
      done
    done < "${HOSTS_FILE}"
  fi
  # 可选环境变量提供额外候选 IPv4（空格分隔）
  if [ -n "${GH_CN_EXTRA_IPS:-}" ]; then
    for ip in ${GH_CN_EXTRA_IPS}; do
      is_ipv4 "${ip}" || continue
      case "${seen}" in
        *" ${ip} "*) ;;
        *) seen="${seen}${ip} "; printf '%s\n' "${ip}" ;;
      esac
    done
  fi
  for ip in 140.82.112.21 140.82.113.21 140.82.114.21 20.205.243.165 20.205.243.166; do
    case "${seen}" in
      *" ${ip} "*) ;;
      *) seen="${seen}${ip} "; printf '%s\n' "${ip}" ;;
    esac
  done
  return 0
}

pkt_prefix_ok_file() {
  local f="$1" head29=""
  [ -f "${f}" ] || return 1
  head29="$(head -c 29 "${f}" 2>/dev/null)" || head29=""
  [ "${head29}" = "${PKT_PREFIX}" ]
}

probe_ip() {
  local ip="${1:-}" bf="" code="" crc=0
  is_ipv4 "${ip}" || return 1
  bf="$(mktemp "${TMPDIR:-/tmp}/gh-cn-pip.XXXXXX" 2>/dev/null)" || return 1
  code="$(LC_ALL=C curl -fsS -m "${PROBE_TIMEOUT}" --resolve "github.com:443:${ip}" \
    -o "${bf}" -w '%{http_code}' \
    "https://github.com/octocat/Hello-World.git/info/refs?service=git-upload-pack" 2>/dev/null)" || crc=$?
  if [ "${crc}" -eq 0 ] && [ "${code}" = "200" ] && pkt_prefix_ok_file "${bf}"; then
    rm -f -- "${bf}" 2>/dev/null || true
    return 0
  fi
  rm -f -- "${bf}" 2>/dev/null || true
  return 1
}

probe_all_live() {
  # 并行探测候选池，按候选顺序输出可用 IP；无可用返回 1
  local tmpd cands i ip out rc=1
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-probe.XXXXXX" 2>/dev/null)" || return 1
  chmod 700 "${tmpd}" 2>/dev/null || true
  cands="$(candidate_ips)"
  i=0
  while IFS= read -r ip; do
    [ -n "${ip}" ] || continue
    i=$((i + 1))
    (
      if probe_ip "${ip}"; then
        : > "${tmpd}/${i}.ok"
      fi
    ) &
  done <<EOF
${cands}
EOF
  wait || true
  i=0
  out=""
  while IFS= read -r ip; do
    [ -n "${ip}" ] || continue
    i=$((i + 1))
    if [ -f "${tmpd}/${i}.ok" ]; then
      out="${out}${ip}
"
      rc=0
    fi
  done <<EOF
${cands}
EOF
  safe_rm_tmpdir "${tmpd}"
  printf '%s' "${out}"
  return ${rc}
}

cache_write() {
  local ips="${1:-}" tmp
  if ! ensure_dirs; then
    return 0
  fi
  tmp="$(mktemp "${CONFIG_DIR}/.ipcache.XXXXXX" 2>/dev/null)" || return 0
  if ! {
    now_epoch
    if [ -n "${ips}" ]; then
      printf '%s\n' "${ips}"
    fi
  } > "${tmp}" 2>/dev/null; then
    rm -f -- "${tmp}" 2>/dev/null || true
    return 0
  fi
  chmod 600 "${tmp}" 2>/dev/null || true
  if ! mv "${tmp}" "${IPCACHE}" 2>/dev/null; then
    rm -f -- "${tmp}" 2>/dev/null || true
  else
    fix_owner "${IPCACHE}"
  fi
  return 0
}

read_cache() {
  local ts="" line first=1 now
  [ -f "${IPCACHE}" ] || return 1
  IFS= read -r ts < "${IPCACHE}" || true
  case "${ts}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  now="$(now_epoch)"
  if [ "$((now - ts))" -lt 0 ] || [ "$((now - ts))" -ge "${TTL}" ]; then
    return 1
  fi
  while IFS= read -r line || [ -n "${line}" ]; do
    if [ "${first}" = "1" ]; then
      first=0
      continue
    fi
    if is_ipv4 "${line}"; then
      printf '%s\n' "${line}"
    fi
  done < "${IPCACHE}"
  return 0
}

# ---------------------------------------------------------------------------
# hosts 状态与无损块过滤
# ---------------------------------------------------------------------------
strip_cr() {
  printf '%s' "${1%$'\r'}"
}

hosts_has_ghcn() {
  local line
  [ -r "${HOSTS_FILE}" ] || return 1
  while IFS= read -r line || [ -n "${line}" ]; do
    line="$(strip_cr "${line}")"
    case "${line}" in
      "# === gh-cn BEGIN ===") return 0 ;;
    esac
  done < "${HOSTS_FILE}"
  return 1
}

hosts_has_520() {
  local line
  [ -r "${HOSTS_FILE}" ] || return 1
  while IFS= read -r line || [ -n "${line}" ]; do
    line="$(strip_cr "${line}")"
    case "${line}" in
      "# GitHub520 Host Start"*) return 0 ;;
    esac
  done < "${HOSTS_FILE}"
  return 1
}

hosts_status_text() {
  if hosts_has_ghcn; then
    printf 'gh-cn 管理块已配置'
  elif hosts_has_520; then
    printf '存在 GitHub520 块（未纳入 gh-cn 管理）'
  else
    printf '未配置（路由不依赖 hosts，属正常）'
  fi
}

filter_existing_hosts() {
  # 只移除「成对完整闭合」的 gh-cn / GitHub520 块。
  # 兼容 CRLF；若块未闭合则把缓冲内容原样回吐，绝不吞掉后续 hosts 行。
  local line tline mode="" buf
  [ -r "${HOSTS_FILE}" ] || return 0
  buf="$(mktemp "${TMPDIR:-/tmp}/gh-cn-hbuf.XXXXXX" 2>/dev/null)" || return 1
  while IFS= read -r line || [ -n "${line}" ]; do
    tline="$(strip_cr "${line}")"
    if [ -z "${mode}" ]; then
      case "${tline}" in
        "# === gh-cn BEGIN ===")
          mode="ghcn"; printf '%s\n' "${line}" >> "${buf}"; continue ;;
        "# GitHub520 Host Start"*)
          mode="gh520"; printf '%s\n' "${line}" >> "${buf}"; continue ;;
      esac
      printf '%s\n' "${line}"
    else
      printf '%s\n' "${line}" >> "${buf}"
      case "${mode}" in
        ghcn)
          if [ "${tline}" = "# === gh-cn END ===" ]; then
            : > "${buf}"
            mode=""
          fi
          ;;
        gh520)
          case "${tline}" in
            "# GitHub520 Host End"*)
              : > "${buf}"
              mode=""
              ;;
          esac
          ;;
      esac
    fi
  done < "${HOSTS_FILE}"
  if [ -n "${mode}" ]; then
    cat "${buf}"
  fi
  rm -f -- "${buf}" 2>/dev/null || true
  return 0
}

github_insteadof_pairs() {
  # 输出 "key<TAB>value"（值会改写 github.com 的全局 insteadOf 项）
  local out="" line k v
  out="$(git config --global --get-regexp '^url\..*\.insteadof$' 2>/dev/null)" || out=""
  [ -n "${out}" ] || return 0
  while IFS= read -r line || [ -n "${line}" ]; do
    [ -n "${line}" ] || continue
    k="${line%% *}"
    v="${line#* }"
    if insteadof_value_touches_github "${v}"; then
      printf '%s\t%s\n' "${k}" "${v}"
    fi
  done <<EOF
${out}
EOF
  return 0
}

# ---------------------------------------------------------------------------
# 失败分类：只有网络/传输层错误才换 IP 或回退镜像；业务/git/权限/参数错误立即返回原退出码
# ---------------------------------------------------------------------------
is_retryable_network_error() {
  local ef="${1:-}" txt=""
  [ -f "${ef}" ] || return 1
  txt="$(cat "${ef}" 2>/dev/null)" || txt=""

  # 1) 明确非网络错误黑名单（优先判定，绝不做换路重试）
  case "${txt}" in
    *CONFLICT*|*"Your local changes"*|*"would be overwritten"*|\
    *"not found in upstream"*|*"Remote branch "*"not found"*|*"couldn't find remote ref"*|*"could not find remote branch"*|\
    *"Authentication failed"*|*"Invalid username or password"*|*"could not read Username"*|*"could not read Password"*|\
    *"terminal prompts disabled"*|*"Authentication required"*|\
    *"Repository not found"*|*"Permission denied"*|*publickey*|\
    *"non-fast-forward"*|*"protected branch"*|*"pre-push hook"*|*"hook declined"*|*"failed to push some refs"*|\
    *"unknown option"*|*"unknown switch"*|*"unknown argument"*|*"usage: git "*|*"is not a git command"*|\
    *"No space left on device"*|*"Out of memory"*|*"dubious ownership"*|\
    *"already exists and is not an empty directory"*|*"refusing to merge"*|*"refusing to fetch"*|\
    *"divergent branches"*|*"reconcile"*|"fatal: bad revision"*|*"Did you mean"*|*"Too many arguments"*)
      return 1
      ;;
  esac

  # 2) 网络/传输层特征
  case "${txt}" in
    *"Could not resolve host"*|*"could not resolve host"*|*"Temporary failure in name resolution"*|\
    *"Name or service not known"*|*"Could not resolve proxy"*|\
    *"Failed to connect"*|*"Failed connect"*|*"Connection timed out"*|*"connection timed out"*|\
    *"Operation timed out"*|*"Connection refused"*|*"Connection reset"*|\
    *"SSL connect error"*|*"SSL_ERROR"*|*"TLS connect error"*|*"GnuTLS"*|*"gnutls"*|\
    *"RPC failed"*|*"early EOF"*|*"unexpected disconnect"*|*"transfer closed with"*|\
    *"Empty reply from server"*|*"Operation too slow"*|*"Low speed time exceeded"*|\
    *"The requested URL returned error: 5"*|*"HTTP/2 stream"*|*"HTTP/2 framing"*|*"remote end hung up"*|\
    *"Network is unreachable"*|*"No route to host"*|*"Failed sending HTTP request"*|*"index-pack failed"*)
      return 0
      ;;
  esac

  # 3) 其他（含 ls-remote --exit-code 无输出退出码 2）默认不重试，保留 git 原退出码
  return 1
}

git_args_have_extraheader() {
  local a
  for a in ${GIT_ARGS[@]+"${GIT_ARGS[@]}"}; do
    case "${a}" in
      *extraHeader*|*extraheader*|*EXTRAHEADER*) return 0 ;;
    esac
  done
  return 1
}

# 全局由 prepare_mirror_args 设置
MIRROR_MBASE=""
MIRROR_BVAL=""

prepare_mirror_args() {
  # 精确到目标仓库的 insteadOf，并剥离递归子模块参数（子模块可能指向私有仓库，绝不送镜像）。
  local a m_out=() bval
  if [ "${URL_ARG_IDX}" -ge 0 ]; then
    bval="$(github_https_url "${REPO_PATH}")"
  else
    bval="${TARGET_URL}"
  fi
  MIRROR_MBASE="${MIRROR_BASE}${REPO_PATH}"
  MIRROR_BVAL="${bval}"

  local i=0 n=${#GIT_ARGS[@]}
  while [ "${i}" -lt "${n}" ]; do
    if [ "${i}" -eq "${URL_ARG_IDX}" ]; then
      m_out+=("$(github_https_url "${REPO_PATH}")")
    else
      a="${GIT_ARGS[$i]}"
      case "${a}" in
        --recurse-submodules|--recursive|--recurse-submodules=*) : ;;
        *) m_out+=("${a}") ;;
      esac
    fi
    i=$((i + 1))
  done
  MIRROR_ARGS=("${m_out[@]+"${m_out[@]}"}")
}

mirror_repo_available() {
  local rp="${1:-}" url bf code="" crc=0
  [ -n "${rp}" ] || return 1
  url="${MIRROR_BASE}${rp}/info/refs?service=git-upload-pack"
  bf="$(mktemp "${TMPDIR:-/tmp}/gh-cn-mchk.XXXXXX" 2>/dev/null)" || return 1
  # 不跟随 -L 重定向、不把凭据发给镜像；要求 curl 退出码 0 + HTTP 200 + 精确 git smart-HTTP pkt 头
  code="$(LC_ALL=C curl -fsS -m "${MIRROR_CHECK_TIMEOUT}" -o "${bf}" -w '%{http_code}' "${url}" 2>/dev/null)" || crc=$?
  if [ "${crc}" -eq 0 ] && [ "${code}" = "200" ] && pkt_prefix_ok_file "${bf}"; then
    rm -f -- "${bf}" 2>/dev/null || true
    return 0
  fi
  rm -f -- "${bf}" 2>/dev/null || true
  return 1
}

LAST_ATTEMPT_RC=0
LAST_NET_FAIL=0

direct_attempt() {
  local d_ip="${1:-}" a_args=() errf rc=0
  if [ -n "${d_ip}" ] && [ "${DIRECT_RESOLVE_SUPPORTED}" = "1" ]; then
    a_args+=(-c "http.curloptResolve=github.com:443:${d_ip}")
  fi
  a_args+=(-c http.lowSpeedLimit=1000 -c http.lowSpeedTime=45)
  a_args+=("${OP}")
  if [ "${#GIT_ARGS[@]}" -gt 0 ]; then
    a_args+=("${GIT_ARGS[@]}")
  fi
  errf="$(new_run_tmp)" || return 1
  run_git_clean "${a_args[@]}" 2>"${errf}"
  rc=$?
  cat "${errf}" >&2 2>/dev/null || true
  LAST_ATTEMPT_RC="${rc}"
  LAST_NET_FAIL=0
  if [ "${rc}" -ne 0 ] && is_retryable_network_error "${errf}"; then
    LAST_NET_FAIL=1
  fi
  return "${rc}"
}

mirror_attempt() {
  local m_args=() errf rc=0
  m_args+=(-c "url.${MIRROR_MBASE}.insteadOf=${MIRROR_BVAL}")
  m_args+=(-c credential.helper= -c submodule.recurse=false -c fetch.recurseSubmodules=false)
  m_args+=(-c http.lowSpeedLimit=1000 -c http.lowSpeedTime=45)
  m_args+=("${OP}")
  if [ "${#MIRROR_ARGS[@]}" -gt 0 ]; then
    m_args+=("${MIRROR_ARGS[@]}")
  fi
  errf="$(new_run_tmp)" || return 1
  run_git_clean "${m_args[@]}" 2>"${errf}"
  rc=$?
  cat "${errf}" >&2 2>/dev/null || true
  LAST_ATTEMPT_RC="${rc}"
  LAST_NET_FAIL=0
  if [ "${rc}" -ne 0 ] && is_retryable_network_error "${errf}"; then
    LAST_NET_FAIL=1
  fi
  return "${rc}"
}

cleanup_partial_clone() {
  # 仅清理本次 clone 产生的半成品；绝不删符号链接或路径穿越目录。
  local d="${CLONE_DIR:-}" item
  [ -n "${d}" ] || return 0
  case "${d}" in
    "/"|"."|".."|*/../*|*/..) warn "拒绝清理可疑路径: ${d}"; return 0 ;;
  esac
  if [ -L "${d}" ]; then
    warn "目标目录是符号链接，跳过清理: ${d}"
    return 0
  fi
  [ -d "${d}" ] || return 0

  if [ "${CLONE_DIR_PREEXISTED:-0}" = "0" ]; then
    # 本次新建的目录：仅在看到 git 痕迹时删除整个目录；空目录用 rmdir
    if [ -e "${d}/.git" ] || { [ -f "${d}/HEAD" ] && [ -d "${d}/objects" ]; }; then
      if ! rm -rf -- "${d:?}" 2>/dev/null; then
        warn "部分目录未能删除，请手动检查: ${d}"
      fi
    else
      rmdir "${d}" 2>/dev/null || warn "目录非空且无 git 特征，保留现场: ${d}"
    fi
  else
    # 原本已存在的空目录：只清除本次生成的 git 项，保留目录本身供下一次重试复用。
    if [ -L "${d}/.git" ]; then
      rm -f -- "${d}/.git" 2>/dev/null || true
    elif [ -e "${d}/.git" ]; then
      rm -rf -- "${d:?}/.git" 2>/dev/null || true
    fi
    if [ -f "${d}/HEAD" ] && [ -d "${d}/objects" ]; then
      for item in HEAD objects refs config packed-refs description hooks info branches logs shallow FETCH_HEAD ORIG_HEAD shallow.lock; do
        if [ -e "${d}/${item}" ] && [ "${item}" != "HEAD" ]; then
          rm -rf -- "${d:?}/${item}" 2>/dev/null || true
        fi
      done
      rm -f -- "${d}/HEAD" 2>/dev/null || true
    fi
  fi
  return 0
}

print_route_plan() {
  local op_name="$1" allow_d="$2" allow_m="$3" use_cache="$4"
  local mode="${OPT_ROUTE}" ip_csv="" ip cnt=0 cached_ips=""
  [ -n "${mode}" ] || mode="auto"
  printf '路由计划（gh-cn --dry-run，不执行任何 git 网络传输）:\n'
  printf '  子命令       : %s\n' "${op_name}"
  printf '  原始目标     : %s\n' "$(redact_userinfo "${TARGET_URL:-<默认远端>}")"
  if [ -n "${REPO_PATH}" ]; then
    printf '  目标仓库路径 : %s\n' "${REPO_PATH}"
  fi
  if [ "${op_name}" = "clone" ] && [ -n "${CLONE_DIR}" ]; then
    printf '  本地目录     : %s\n' "${CLONE_DIR}"
  fi
  printf '  配置路由     : %s (route=%s)\n' "${mode}" "$(config_get route)"
  if [ -n "${OPT_IP}" ]; then
    printf '  指定直连 IP  : %s\n' "${OPT_IP}"
  fi
  if [ "${mode}" = "mirror" ] && [ "${allow_m}" = "1" ]; then
    printf '  生效策略     : 镜像加速（仅本仓库精确 insteadOf；子模块不随镜像拉取，凭据与 extraHeader 不下发镜像）\n'
  elif [ "${allow_d}" = "1" ]; then
    if [ "${use_cache}" = "1" ] && cached_ips="$(read_cache 2>/dev/null)" && [ -n "${cached_ips}" ]; then
      while IFS= read -r ip; do
        [ -n "${ip}" ] || continue
        cnt=$((cnt + 1))
        [ "${cnt}" -le 5 ] && ip_csv="${ip_csv}${ip} "
      done <<EOF
${cached_ips}
EOF
      printf '  生效策略     : 直连优先（缓存 IP 前 5 个: %s，失败回退镜像=%s）\n' "${ip_csv% }" "${allow_m}"
    else
      while IFS= read -r ip; do
        [ -n "${ip}" ] || continue
        cnt=$((cnt + 1))
        [ "${cnt}" -le 5 ] && ip_csv="${ip_csv}${ip} "
      done < <(candidate_ips 2>/dev/null || true)
      printf '  生效策略     : 直连优先（候选池预览: %s；执行时做协议级探活，失败回退镜像=%s）\n' "${ip_csv% }" "${allow_m}"
    fi
  else
    printf '  生效策略     : 镜像回退\n'
  fi
  if [ "${allow_m}" = "1" ] && [ "${mode}" != "direct" ] && [ -z "${OPT_IP}" ]; then
    printf '  镜像候选     : 仅当仓库公开、未认证 info/refs 返回 200 且 pkt 头正确才启用（%s）\n' "${MIRROR_BASE}"
  fi
  if [ "${allow_m}" != "1" ] || [ "${mode}" = "direct" ]; then
    printf '  回退策略     : 不使用第三方镜像（直连失败即返回错误）\n'
  fi
  return 0
}

routed_dispatch() {
  # 仅用于 HTTPS GitHub 目标的路由编排。
  # 返回：成功 0；网络路由耗尽或非网络 git 失败均返回底层非零退出码（无底层码时 1）。
  local mode="${OPT_ROUTE}" use_cache=1 allow_d="${1:-1}" allow_m="${2:-1}"
  local ips="" ip="" tried=" " fresh="" last_rc=1 i=0 tried_any=0 cached_used=0
  [ "${OPT_NOCACHE}" = "1" ] && use_cache=0
  case "${mode}" in
    auto)
      if [ "${allow_d}" != "1" ]; then allow_d=1; fi
      ;;
    direct) allow_m=0 ;;
    mirror) allow_d=0 ;;
  esac

  prepare_mirror_args
  if ! prepare_clean_git_config direct; then
    err "无法准备干净的全局 git 配置（过滤镜像重写规则失败）"
    return 1
  fi

  # ---- 直连阶段 ----
  if [ "${allow_d}" = "1" ]; then
    if [ -n "${OPT_IP}" ]; then
      ips="${OPT_IP}"
    elif [ "${DIRECT_RESOLVE_SUPPORTED}" = "1" ]; then
      if [ "${use_cache}" = "1" ] && ips="$(read_cache 2>/dev/null)" && [ -n "${ips}" ]; then
        cached_used=1
      else
        cached_used=0
        ips="$(probe_all_live 2>/dev/null)" || ips=""
        cache_write "${ips}"
      fi
    else
      ips="__sysdns__"
    fi

    if [ -n "${ips}" ]; then
      while IFS= read -r ip; do
        [ -n "${ip}" ] || continue
        case "${tried}" in *" ${ip} "*) continue ;; esac
        tried="${tried}${ip} "
        tried_any=1
        [ "${ip}" = "__sysdns__" ] && info "尝试直连（系统 DNS / hosts）" || info "直连尝试: ${ip}"
        if [ "${ip}" = "__sysdns__" ]; then
          direct_attempt ""
        else
          direct_attempt "${ip}"
        fi
        local rc_d=$?
        if [ "${rc_d}" -eq 0 ]; then
          ok "完成（直连）"
          prepare_clean_git_config normal >/dev/null 2>&1 || true
          return 0
        fi
        if [ "${CLONE_CLEANUP:-0}" = "1" ]; then cleanup_partial_clone; fi
        if [ "${LAST_NET_FAIL:-0}" != "1" ]; then
          err "git ${OP} 失败（非网络错误，退出码 ${rc_d}，不换路重试）"
          prepare_clean_git_config normal >/dev/null 2>&1 || true
          return "${rc_d}"
        fi
        [ "${ip}" = "__sysdns__" ] && break
        if [ "${DIRECT_RESOLVE_SUPPORTED}" != "1" ]; then break; fi
      done <<EOF
${ips}
EOF
      last_rc="${LAST_ATTEMPT_RC:-1}"
      [ "${last_rc}" -eq 0 ] && last_rc=1

      # 本次用的是旧缓存 IP 且全部网络失败：强制做一次新探活，试未尝试过的新 IP。
      if [ "${cached_used}" = "1" ] && [ -z "${OPT_IP}" ] && [ "${DIRECT_RESOLVE_SUPPORTED}" = "1" ]; then
        info "缓存 IP 均连接失败，正在重新探测可用直连 IP..."
        fresh="$(probe_all_live 2>/dev/null)" || fresh=""
        cache_write "${fresh}"
        if [ -n "${fresh}" ]; then
          while IFS= read -r ip; do
            [ -n "${ip}" ] || continue
            case "${tried}" in *" ${ip} "*) continue ;; esac
            tried="${tried}${ip} "
            info "直连尝试（新探测）: ${ip}"
            direct_attempt "${ip}"
            local rc_f=$?
            if [ "${rc_f}" -eq 0 ]; then
              ok "完成（直连）"
              prepare_clean_git_config normal >/dev/null 2>&1 || true
              return 0
            fi
            if [ "${CLONE_CLEANUP:-0}" = "1" ]; then cleanup_partial_clone; fi
            if [ "${LAST_NET_FAIL:-0}" != "1" ]; then
              err "git ${OP} 失败（非网络错误，退出码 ${rc_f}，不换路重试）"
              prepare_clean_git_config normal >/dev/null 2>&1 || true
              return "${rc_f}"
            fi
            last_rc="${LAST_ATTEMPT_RC:-1}"
            [ "${last_rc}" -eq 0 ] && last_rc=1
          done <<EOF
${fresh}
EOF
        fi
      fi
    fi
  fi

  # ---- 镜像阶段（仅目标仓库公开可访问、且参数无额外认证头时启用） ----
  if [ "${allow_m}" = "1" ] && [ -n "${REPO_PATH}" ]; then
    if git_args_have_extraheader; then
      warn "参数包含 http.extraHeader，为防凭据泄露给第三方镜像，已跳过镜像路径"
      [ "${tried_any}" = "1" ] && return "${last_rc:-1}" || return 1
    fi
    info "检查镜像是否可公开访问目标仓库（不会发送私有凭据）..."
    if mirror_repo_available "${REPO_PATH}"; then
      prepare_clean_git_config mirror >/dev/null 2>&1 || { err "准备镜像安全 git 配置失败"; return 1; }
      info "回退公共镜像（仅当前这一次拉取，不写持久配置；子模块不随镜像拉取）"
      mirror_attempt
      local rc_m=$?
      if [ "${rc_m}" -eq 0 ]; then
        ok "完成（镜像）"
        prepare_clean_git_config normal >/dev/null 2>&1 || true
        return 0
      fi
      prepare_clean_git_config normal >/dev/null 2>&1 || true
      if [ "${rc_m}" -ne 0 ]; then return "${rc_m}"; fi
      return 1
    fi
    err "公共镜像也无法正常提供该仓库（仓库可能为私有、不存在，或镜像当前不可用）"
    return 1
  fi

  if [ "${tried_any}" = "1" ]; then
    err "直连路由均已尝试并失败，且未启用镜像回退"
  else
    err "没有可用的直连路径，且未启用镜像回退"
  fi
  [ "${tried_any}" = "1" ] && return "${last_rc:-1}"
  return 1
}

# ---------------------------------------------------------------------------
# 异步任务（严格 ID 校验、原子状态、setsid 进程组、存活对账、PID 复用防护）
# ---------------------------------------------------------------------------
valid_job_id() {
  local id="${1:-}" rest a b
  case "${id}" in
    j*) ;;
    *) return 1 ;;
  esac
  rest="${id#j}"
  case "${rest}" in
    *-*)
      case "${rest#*-}" in *-*) return 1 ;; esac
      a="${rest%%-*}"
      b="${rest#*-}"
      is_digits "${a}" && is_digits "${b}" && [ "${#a}" -ge 4 ] && [ "${#a}" -le 20 ] && [ "${#b}" -le 8 ]
      ;;
    *)
      is_digits "${rest}" && [ "${#rest}" -ge 4 ] && [ "${#rest}" -le 20 ]
      ;;
  esac
}

job_state_field() {
  local f="$1" key="$2" line v=""
  [ -f "${f}" ] || return 0
  while IFS= read -r line || [ -n "${line}" ]; do
    line="$(strip_cr "${line}")"
    case "${line}" in "${key}="*) v="${line#*=}" ;; esac
  done < "${f}"
  printf '%s' "${v}"
}

job_elapsed_calc() {
  local start="${1:-0}" end="${2:-}" now
  case "${start}" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  if [ -z "${end}" ]; then
    now="$(now_epoch)"
  else
    now="${end}"
  fi
  case "${now}" in ''|*[!0-9]*) now="${start}" ;; esac
  local d=$((now - start))
  if [ "${d}" -lt 0 ]; then d=0; fi
  printf '%s' "${d}"
}

job_write_state() {
  # job_write_state state_file state op args start end rc
  local sf="$1" st="$2" sop="$3" sargs="$4" sstart="$5" send="$6" src="$7"
  local elapsed tmp
  elapsed="$(job_elapsed_calc "${sstart}" "${send}")"
  tmp="$(mktemp "${JOBS_DIR}/.state-write.XXXXXX" 2>/dev/null)" || return 1
  chmod 600 "${tmp}" 2>/dev/null || true
  {
    printf 'state=%s\n' "${st}"
    printf 'op=%s\n' "${sop}"
    printf 'args=%s\n' "${sargs}"
    printf 'start=%s\n' "${sstart}"
    printf 'end=%s\n' "${send}"
    printf 'elapsed=%s\n' "${elapsed}"
    printf 'rc=%s\n' "${src}"
  } > "${tmp}" 2>/dev/null || { rm -f -- "${tmp}" 2>/dev/null || true; return 1; }
  if ! mv "${tmp}" "${sf}" 2>/dev/null; then
    rm -f -- "${tmp}" 2>/dev/null || true
    return 1
  fi
  fix_owner "${sf}"
  return 0
}

job_child_exit() {
  local rc="${1:-1}" now st
  trap - EXIT
  [ -n "${JOB_ID:-}" ] || return 0
  case "${rc}" in ''|*[!0-9-]*) rc=1 ;; esac
  if [ -f "${JOBS_DIR}/${JOB_ID}.cancel" ]; then
    st="cancelled"
    [ "${rc}" = "0" ] && rc=143
  elif [ "${rc}" = "0" ]; then
    st="done"
  else
    st="failed"
  fi
  now="$(now_epoch)"
  job_write_state "${JOBS_DIR}/${JOB_ID}.state" "${st}" "${JOB_OP}" "${JOB_ARGSDESC}" "${JOB_START}" "${now}" "${rc}" || true
  rm -f -- "${JOBS_DIR}/${JOB_ID}.pid" 2>/dev/null || true
  if [ "${GH_CN_NO_NOTIFY:-0}" != "1" ]; then
    notify_desktop "gh-cn ${st}" "任务 ${JOB_ID} (${JOB_OP}) ${st}"
  fi
}

notify_desktop() {
  local title="$1" body="$2"
  [ "${GH_CN_NO_NOTIFY:-0}" = "1" ] && return 0
  case "$(uname -s 2>/dev/null)" in
    Darwin)
      have osascript || return 0
      local t b
      t="$(printf '%s' "${title}" | tr '"' "'" | tr '\n\r' '  ')"
      b="$(printf '%s' "${body}" | tr '"' "'" | tr '\n\r' '  ')"
      osascript -e "display notification \"${b}\" with title \"${t}\"" >/dev/null 2>&1 || true
      ;;
    Linux)
      have notify-send || return 0
      if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ] && [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
        return 0
      fi
      if have timeout; then
        timeout 3 notify-send "${title}" "${body}" >/dev/null 2>&1 || true
      else
        notify-send "${title}" "${body}" >/dev/null 2>&1 || true
      fi
      ;;
  esac
  return 0
}

pid_matches_job() {
  # 只有 PID 存活且命令行是本脚本的 __run <job_id> 子进程才匹配（防止 PID 复用误杀）。
  local pid="${1:-}" id="${2:-}" cmdline
  case "${pid}" in ''|*[!0-9]*) return 1 ;; esac
  [ "${pid}" -gt 1 ] || return 1
  valid_job_id "${id}" || return 1
  kill -0 "${pid}" 2>/dev/null || return 1
  cmdline="$(ps -p "${pid}" -o args= 2>/dev/null)" || cmdline=""
  [ -n "${cmdline}" ] || return 1
  case " ${cmdline} " in
    *" __run "*) ;;
    *) return 1 ;;
  esac
  case " ${cmdline} " in
    *" ${id} "*) return 0 ;;
  esac
  return 1
}

reconcile_job_state() {
  local sf="${1:-}" id="" st="" pid="" start="" now age pidf logf
  [ -f "${sf}" ] || return 0
  st="$(job_state_field "${sf}" state)"
  [ "${st}" = "running" ] || return 0
  id="$(basename "${sf}" .state)"
  valid_job_id "${id}" || return 0
  pidf="${sf%.state}.pid"
  logf="${sf%.state}.log"
  pid=""
  if [ -f "${pidf}" ]; then
    IFS= read -r pid < "${pidf}" || pid=""
  fi
  now="$(now_epoch)"
  start="$(job_state_field "${sf}" start)"
  case "${start}" in ''|*[!0-9]*) start="${now}" ;; esac

  local dead=0
  if [ -n "${pid}" ]; then
    if ! pid_matches_job "${pid}" "${id}"; then
      dead=1
    fi
  else
    age=$((now - start))
    if [ "${age}" -gt 5 ]; then
      dead=1
    fi
  fi

  if [ "${dead}" = "1" ]; then
    printf '[gh-cn] 任务状态对账：子进程已不存在或未正常写入结束状态，标记为 failed。\n' >> "${logf}" 2>/dev/null || true
    local sop sargs
    sop="$(job_state_field "${sf}" op)"
    sargs="$(job_state_field "${sf}" args)"
    job_write_state "${sf}" "failed" "${sop}" "${sargs}" "${start}" "${now}" "-1" || true
    rm -f -- "${pidf}" 2>/dev/null || true
  fi
  return 0
}

job_run_child() {
  local j_id="${1:-}" j_cmd="${2:-}" a="" args_str=""
  shift 2 2>/dev/null || { shift; shift 2>/dev/null || true; }
  if [ "${1:-}" = "--" ]; then shift; fi
  if [ "${GH_CN_INTERNAL_RUN:-}" != "1" ] || ! valid_job_id "${j_id}"; then
    err "__run 仅允许 gh-cn 内部异步子进程使用合法任务 ID"
    return 2
  fi
  if ! ensure_dirs; then
    return 1
  fi
  JOB_ID="${j_id}"
  JOB_OP="${j_cmd}"
  JOB_START="$(job_state_field "${JOBS_DIR}/${JOB_ID}.state" start)"
  case "${JOB_START}" in ''|*[!0-9]*) JOB_START="$(now_epoch)" ;; esac
  for a in "$@"; do
    a="$(redact_userinfo "${a}")"
    a="$(printf '%s' "${a}" | tr '\n\r\t' '   ')"
    case "${args_str}" in "") args_str="${a}" ;; *) args_str="${args_str} ${a}" ;; esac
  done
  JOB_ARGSDESC="${args_str}"

  local ptmp
  ptmp="$(mktemp "${JOBS_DIR}/.pid-write.XXXXXX" 2>/dev/null)" || return 1
  printf '%s\n' "$$" > "${ptmp}" 2>/dev/null || { rm -f -- "${ptmp}"; return 1; }
  chmod 600 "${ptmp}" 2>/dev/null || true
  if ! mv "${ptmp}" "${JOBS_DIR}/${JOB_ID}.pid" 2>/dev/null; then
    rm -f -- "${ptmp}" 2>/dev/null || true
    return 1
  fi
  fix_owner "${JOBS_DIR}/${JOB_ID}.pid"

  MSG_TO_STDERR=1
  GH_CN_NONINTERACTIVE=1
  GH_CN_BACKGROUND=1
  export GH_CN_NONINTERACTIVE GH_CN_BACKGROUND
  apply_noninteractive_defaults

  trap 'job_child_exit $?' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT

  dispatch_cmd "${JOB_OP}" "$@"
  local j_rc=$?
  trap - TERM INT
  job_child_exit "${j_rc}"
  cleanup_run_tmp
  return "${j_rc}"
}

spawn_detached() {
  # 在后台启动 $2...；输出重定向到 $1（0600 文件须已由调用者创建）；子进程环境带内部标记。
  local lg="$1"
  shift
  if have setsid; then
    (
      export GH_CN_INTERNAL_RUN=1 GH_CN_BACKGROUND=1
      exec setsid "$@"
    ) >> "${lg}" 2>&1 &
    return 0
  fi
  if have python3; then
    (
      export GH_CN_INTERNAL_RUN=1 GH_CN_BACKGROUND=1
      exec python3 -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' "$@"
    ) >> "${lg}" 2>&1 &
    return 0
  fi
  (
    export GH_CN_INTERNAL_RUN=1 GH_CN_BACKGROUND=1
    exec nohup "$@"
  ) >> "${lg}" 2>&1 &
  return 0
}

start_async() {
  local aop="$1"
  shift
  if ! ensure_dirs; then
    err "无法创建任务目录: ${JOBS_DIR}"
    return 1
  fi
  # 去掉 gh-cn 的 --async（仅 -- 之前的部分），避免子进程参数里再次带 --async 并写入 args 描述
  local cargs=() a endopts=0 argstr="" b
  for a in "$@"; do
    if [ "${endopts}" = "0" ] && [ "${a}" = "--" ]; then endopts=1; fi
    if [ "${endopts}" = "0" ] && [ "${a}" = "--async" ]; then continue; fi
    cargs+=("${a}")
  done
  endopts=0
  for b in ${cargs[@]+"${cargs[@]}"}; do
    b="$(redact_userinfo "${b}")"
    b="$(printf '%s' "${b}" | tr '\n\r\t' '   ')"
    case "${argstr}" in "") argstr="${b}" ;; *) argstr="${argstr} ${b}" ;; esac
  done

  local base_id jid attempt=0 sf lg start_ts
  base_id="j$(now_epoch)"
  start_ts="$(now_epoch)"
  jid="${base_id}"
  while :; do
    sf="${JOBS_DIR}/${jid}.state"
    if ( umask 077; set -o noclobber; { printf 'state=running\nop=%s\nargs=%s\nstart=%s\n' "${aop}" "${argstr}" "${start_ts}"; } > "${sf}" ) 2>/dev/null; then
      break
    fi
    attempt=$((attempt + 1))
    jid="${base_id}-${attempt}"
    if [ "${attempt}" -gt 200 ]; then
      err "无法分配唯一任务 ID，请稍后重试"
      return 1
    fi
  done
  chmod 600 "${sf}" 2>/dev/null || true
  lg="${JOBS_DIR}/${jid}.log"
  ( umask 077; set -o noclobber; : > "${lg}" ) 2>/dev/null || : >> "${lg}"
  chmod 600 "${lg}" 2>/dev/null || true
  fix_owner "${sf}" "${lg}"

  if ! spawn_detached "${lg}" "${BASH_BIN}" "${SCRIPT_PATH}" __run "${jid}" "${aop}" -- "${cargs[@]+"${cargs[@]}"}"; then
    job_write_state "${sf}" "failed" "${aop}" "${argstr}" "${start_ts}" "$(now_epoch)" "1" || true
    err "后台进程启动失败"
    return 1
  fi
  ok "已启动后台任务 ${jid}（op=${aop}）"
  info "查看详情/跟踪日志: gh-cn job ${jid} --follow；取消: gh-cn job cancel ${jid}"
  return 0
}

# ---------------------------------------------------------------------------
# 参数解析（按 git 子命令区分选项是否取值；-- 之后一律视为 git 原生参数）
# ---------------------------------------------------------------------------
opt_takes_value() {
  local op="$1" a="$2"
  case "${a}" in
    --*=*) return 1 ;;  # 带等号的附着值选项只占一个 token
  esac
  case "${op}" in
    clone)
      case "${a}" in
        -o|--origin|-b|--branch|-c|--config|-j|--jobs|-u|--upload-pack|\
        --depth|--reference|--reference-if-able|--separate-git-dir|--filter|\
        --template|--shallow-since|--shallow-exclude|--server-option)
          return 0 ;;
      esac
      ;;
    pull)
      case "${a}" in
        -s|--strategy|-X|--strategy-option|--depth|--deepen|--shallow-since|\
        --shallow-exclude|-u|--upload-pack|-o|--server-option|-c|--config|-j|--jobs)
          return 0 ;;
      esac
      ;;
    fetch)
      case "${a}" in
        -j|--jobs|-o|--server-option|--depth|--deepen|--shallow-since|\
        --shallow-exclude|-u|--upload-pack|--filter|-c|--config|--negotiation-tip)
          return 0 ;;
      esac
      ;;
    ls-remote)
      case "${a}" in
        -u|--upload-pack|-o|--server-option) return 0 ;;
      esac
      # 注意：ls-remote 的 -b/--branches 和 -t/--tags 是布尔开关，绝不吞掉下一个参数
      ;;
    push)
      case "${a}" in
        --repo|--receive-pack|--exec|-o|--push-option) return 0 ;;
      esac
      ;;
  esac
  return 1
}

validate_route_opt() {
  case "${1:-}" in
    ""|auto|direct|mirror) return 0 ;;
  esac
  err "非法 --route 取值: ${1:-}（可选 auto / direct / mirror）"
  return 2
}

parse_common_flags() {
  local op="$1"
  shift
  NEED_HELP=0 OPT_ROUTE="" OPT_IP="" OPT_NOCACHE=0 OPT_DRY=0
  GIT_ARGS=()
  local endopts=0 v
  while [ "$#" -gt 0 ]; do
    if [ "${endopts}" = "1" ]; then
      GIT_ARGS+=("$1")
      shift
      continue
    fi
    case "$1" in
      --) endopts=1; GIT_ARGS+=("--"); shift ;;
      --async) shift ;;
      --route)
        [ "$#" -ge 2 ] || { err "--route 需要一个参数（auto/direct/mirror）"; return 2; }
        v="$2"
        validate_route_opt "${v}" || return 2
        OPT_ROUTE="${v}"; shift 2 ;;
      --route=*) v="${1#*=}"; validate_route_opt "${v}" || return 2; OPT_ROUTE="${v}"; shift ;;
      --ip)
        [ "$#" -ge 2 ] || { err "--ip 需要一个 IPv4 地址"; return 2; }
        is_ipv4 "$2" || { err "非法 IPv4 地址: $2"; return 2; }
        OPT_IP="$2"; shift 2 ;;
      --ip=*) v="${1#*=}"; is_ipv4 "${v}" || { err "非法 IPv4 地址: ${v}"; return 2; }; OPT_IP="${v}"; shift ;;
      --no-cache) OPT_NOCACHE=1; shift ;;
      --dry-run) OPT_DRY=1; shift ;;
      --progress)
        if [ "${op}" != "ls-remote" ]; then GIT_ARGS+=("--progress"); fi
        shift ;;
      --no-progress)
        if [ "${op}" != "ls-remote" ]; then GIT_ARGS+=("--no-progress"); fi
        shift ;;
      -h|--help) NEED_HELP=1; shift ;;
      *) GIT_ARGS+=("$1"); shift ;;
    esac
  done
  return 0
}

# 扫描 GIT_ARGS 的位置参数下标（跳过选项值、尊重 --），结果写入全局数组 POS_INDICES
POS_INDICES=()
collect_pos_indices() {
  local op="$1" i=0 n=${#GIT_ARGS[@]} endopts=0 a
  POS_INDICES=()
  while [ "${i}" -lt "${n}" ]; do
    a="${GIT_ARGS[$i]}"
    if [ "${endopts}" = "0" ] && [ "${a}" = "--" ]; then
      endopts=1; i=$((i + 1)); continue
    fi
    if [ "${endopts}" = "0" ]; then
      case "${a}" in
        -*) 
          if opt_takes_value "${op}" "${a}" && [ "$((i + 1))" -lt "${n}" ]; then
            i=$((i + 2))
          else
            i=$((i + 1))
          fi
          continue ;;
      esac
    fi
    POS_INDICES+=("${i}")
    i=$((i + 1))
  done
  return 0
}

TARGET_REMOTE=""
TARGET_KIND=""

is_symlink_or_nonempty_dir() {
  local d="${1:-}"
  [ -n "${d}" ] || return 1
  if [ -L "${d}" ]; then return 2; fi
  if [ -e "${d}" ] && [ -d "${d}" ]; then
    if [ -n "$(ls -A -- "${d}" 2>/dev/null)" ]; then
      return 0
    fi
  fi
  return 1
}

resolve_operation_target() {
  local op="$1"
  TARGET_URL="" REPO_PATH="" URL_ARG_IDX=-1 TARGET_REMOTE="" TARGET_KIND="non-github"
  CLONE_DIR="" CLONE_DIR_PREEXISTED=0 CLONE_DIR_INITIALLY_EMPTY=0
  collect_pos_indices "${op}"

  local tok="" i a bare=0
  if [ "${op}" = "clone" ]; then
    if [ "${#POS_INDICES[@]}" -gt 0 ]; then
      tok="${GIT_ARGS[${POS_INDICES[0]}]}"
      URL_ARG_IDX="${POS_INDICES[0]}"
      TARGET_URL="${tok}"
    fi
    if [ "${#POS_INDICES[@]}" -gt 1 ]; then
      CLONE_DIR="${GIT_ARGS[${POS_INDICES[1]}]}"
    fi
    for a in "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"; do
      case "${a}" in --bare|--mirror) bare=1 ;; esac
    done
    if is_https_github_url "${TARGET_URL}"; then
      REPO_PATH="$(github_repo_path "${TARGET_URL}")" || REPO_PATH=""
    fi
    if [ -z "${CLONE_DIR}" ] && [ -n "${REPO_PATH}" ]; then
      CLONE_DIR="$(repo_dir_name "${REPO_PATH}")"
      if [ "${bare}" = "1" ]; then
        case "${CLONE_DIR}" in *.git) ;; *) CLONE_DIR="${CLONE_DIR}.git" ;; esac
      fi
    fi
    if [ -n "${CLONE_DIR}" ] && [ -e "${CLONE_DIR}" ] && [ ! -L "${CLONE_DIR}" ] && [ -d "${CLONE_DIR}" ]; then
      CLONE_DIR_PREEXISTED=1
      if [ -z "$(ls -A -- "${CLONE_DIR}" 2>/dev/null)" ]; then
        CLONE_DIR_INITIALLY_EMPTY=1
      fi
    fi

    if [ -n "${REPO_PATH}" ]; then
      TARGET_KIND="https-github"
    elif is_github_url "${TARGET_URL}"; then
      TARGET_KIND="ssh-or-other"
    else
      TARGET_KIND="non-github"
    fi
  else
    if [ "${#POS_INDICES[@]}" -gt 0 ]; then
      i="${POS_INDICES[0]}"
      tok="${GIT_ARGS[$i]}"
      if git_remote_exists "${tok}"; then
        TARGET_REMOTE="${tok}"
        TARGET_URL="$(git_remote_first_url "${tok}")"
      else
        URL_ARG_IDX="${i}"
        TARGET_URL="${tok}"
      fi
    else
      TARGET_REMOTE="$(default_fetch_remote)"
      TARGET_URL="$(git_remote_first_url "${TARGET_REMOTE}")"
    fi
    if [ -z "${TARGET_URL}" ]; then
      TARGET_KIND="passthrough"
    elif is_https_github_url "${TARGET_URL}"; then
      REPO_PATH="$(github_repo_path "${TARGET_URL}")" || REPO_PATH=""
      if [ -n "${REPO_PATH}" ]; then TARGET_KIND="https-github"; else TARGET_KIND="non-github"; fi
    elif is_github_url "${TARGET_URL}"; then
      TARGET_KIND="ssh-or-other"
    else
      TARGET_KIND="non-github"
    fi
  fi
  return 0
}

run_passthrough_git() {
  local op_name="$1"
  info "目标非 HTTPS GitHub（SSH 或非 GitHub 仓库），原生 git 透传执行（不探测、不走镜像）"
  MSG_TO_STDERR=1
  if [ "${#GIT_ARGS[@]}" -gt 0 ]; then
    git "${op_name}" "${GIT_ARGS[@]}"
  else
    git "${op_name}"
  fi
  return $?
}

# ---------------------------------------------------------------------------
# clone / pull / fetch / ls-remote
# ---------------------------------------------------------------------------
cmd_clone() {
  parse_common_flags clone "$@" || return $?
  if [ "${NEED_HELP}" = "1" ]; then usage_clone; return 0; fi
  MSG_TO_STDERR=1

  # 预解析定位（同时检查 clone 参数）
  OP="clone"
  resolve_operation_target clone
  if [ "${URL_ARG_IDX}" -lt 0 ] || [ -z "${TARGET_URL}" ]; then
    err "clone 缺少仓库 URL 参数"
    return 2
  fi
  MIRROR_BASE="$(config_get mirror_base)"

  if [ "${OPT_DRY}" = "1" ]; then
    if [ "${TARGET_KIND}" = "https-github" ]; then
      local ad=1 am=1
      [ "${OPT_ROUTE}" = "direct" ] && am=0
      [ "${OPT_ROUTE}" = "mirror" ] && ad=0
      MSG_TO_STDERR=0
      print_route_plan "clone" "${ad}" "${am}" "$([ "${OPT_NOCACHE}" = "1" ] && echo 0 || echo 1)"
    else
      printf '路由计划（gh-cn --dry-run，不执行任何 git 网络传输）:\n  子命令: clone\n  目标: %s\n  生效策略: 非 HTTPS GitHub（SSH 或其他托管平台/本地路径），原生透传不走镜像\n' "$(redact_userinfo "${TARGET_URL}")"
    fi
    return 0
  fi

  if [ "${TARGET_KIND}" != "https-github" ]; then
    run_passthrough_git clone
    return $?
  fi

  # 非空目录（即便已是 git 仓库）一律在发起任何网络/git 传输前拒绝，避免反复失败后残留错乱。
  if [ -n "${CLONE_DIR}" ] && [ -e "${CLONE_DIR}" ]; then
    if [ -L "${CLONE_DIR}" ]; then
      err "clone 目标路径是符号链接，拒绝操作: ${CLONE_DIR}"
      return 1
    fi
    if [ ! -d "${CLONE_DIR}" ]; then
      err "clone 目标路径已存在且不是目录: ${CLONE_DIR}"
      return 1
    fi
    if [ "${CLONE_DIR_INITIALLY_EMPTY}" != "1" ]; then
      err "clone 目标目录已存在且非空: ${CLONE_DIR}（为避免破坏已有仓库/文件，已中止）"
      return 1
    fi
  fi

  CLONE_CLEANUP=1
  local am=1 ad=1
  [ "${OPT_ROUTE}" = "direct" ] && am=0
  [ "${OPT_ROUTE}" = "mirror" ] && ad=0
  # fetch/pull 不允许部分克隆标志在 mirror 下反复触发子模块等细节，这里仅透传 GIT_ARGS。
  routed_dispatch "${ad}" "${am}"
  return $?
}

cmd_relay() {
  local r_op="$1"
  shift
  parse_common_flags "${r_op}" "$@" || return $?
  if [ "${NEED_HELP}" = "1" ]; then
    case "${r_op}" in
      pull) usage_pull ;;
      fetch) usage_fetch ;;
      ls-remote) usage_lsremote ;;
    esac
    return 0
  fi
  MSG_TO_STDERR=1
  OP="${r_op}"
  resolve_operation_target "${r_op}"

  if [ -z "${TARGET_URL}" ] && ! in_git_repo; then
    err "当前目录不是 git 仓库（且未指定远端/URL 参数）"
    return 1
  fi
  if [ -z "${TARGET_URL}" ]; then
    # 有 git 仓库但没有配置对应远端：交给原生 git 报标准错误，不探测
    run_passthrough_git "${r_op}"
    return $?
  fi

  MIRROR_BASE="$(config_get mirror_base)"

  if [ "${OPT_DRY}" = "1" ]; then
    if [ "${TARGET_KIND}" = "https-github" ]; then
      local ad=1 am=1
      [ "${OPT_ROUTE}" = "direct" ] && am=0
      [ "${OPT_ROUTE}" = "mirror" ] && ad=0
      MSG_TO_STDERR=0
      print_route_plan "${r_op}" "${ad}" "${am}" "$([ "${OPT_NOCACHE}" = "1" ] && echo 0 || echo 1)"
    else
      printf '路由计划（gh-cn --dry-run，不执行任何 git 网络传输）:\n  子命令: %s\n  目标: %s\n  生效策略: 非 HTTPS GitHub（SSH 或其他托管平台），原生透传不走镜像\n' "${r_op}" "$(redact_userinfo "${TARGET_URL}")"
    fi
    return 0
  fi

  if [ "${TARGET_KIND}" != "https-github" ]; then
    run_passthrough_git "${r_op}"
    return $?
  fi

  CLONE_CLEANUP=0
  local ad=1 am=1
  [ "${OPT_ROUTE}" = "direct" ] && am=0
  [ "${OPT_ROUTE}" = "mirror" ] && ad=0
  routed_dispatch "${ad}" "${am}"
  return $?
}

# ---------------------------------------------------------------------------
# push（绝不使用镜像；push_policy 非严格 allow 即 deny；SSH GitHub 也识别）
# ---------------------------------------------------------------------------
parse_push_flags() {
  NEED_HELP=0 OPT_ROUTE="" OPT_IP="" OPT_NOCACHE=0 OPT_DRY=0
  GIT_ARGS=()
  local endopts=0 v
  while [ "$#" -gt 0 ]; do
    if [ "${endopts}" = "1" ]; then
      GIT_ARGS+=("$1"); shift; continue
    fi
    case "$1" in
      --) endopts=1; GIT_ARGS+=("--"); shift ;;
      --async) shift ;;
      --route)
        [ "$#" -ge 2 ] || { err "--route 需要一个参数"; return 2; }
        validate_route_opt "$2" || return 2
        OPT_ROUTE="$2"; shift 2 ;;
      --route=*) v="${1#*=}"; validate_route_opt "${v}" || return 2; OPT_ROUTE="${v}"; shift ;;
      --ip)
        [ "$#" -ge 2 ] || { err "--ip 需要一个 IPv4 地址"; return 2; }
        is_ipv4 "$2" || { err "非法 IPv4 地址: $2"; return 2; }
        OPT_IP="$2"; shift 2 ;;
      --ip=*) v="${1#*=}"; is_ipv4 "${v}" || { err "非法 IPv4 地址: ${v}"; return 2; }; OPT_IP="${v}"; shift ;;
      --no-cache) OPT_NOCACHE=1; shift ;;
      -h|--help) NEED_HELP=1; shift ;;
      # 注意 --dry-run 等其余参数全部交给原生 git push（git push 原生支持 --dry-run）
      *) GIT_ARGS+=("$1"); shift ;;
    esac
  done
  return 0
}

cmd_push() {
  parse_push_flags "$@" || return $?
  if [ "${NEED_HELP}" = "1" ]; then usage_push; return 0; fi
  MSG_TO_STDERR=1

  # 解析候选目标仓库参数（--repo 优先，其次第一个位置参数，跳过选项值与 --）
  local i=0 n=${#GIT_ARGS[@]} endopts=0 a repo_tok="" repo_opt=""
  while [ "${i}" -lt "${n}" ]; do
    a="${GIT_ARGS[$i]}"
    if [ "${endopts}" = "0" ] && [ "${a}" = "--" ]; then endopts=1; i=$((i + 1)); continue; fi
    if [ "${endopts}" = "0" ]; then
      case "${a}" in
        --repo=*) repo_opt="${a#*=}"; i=$((i + 1)); continue ;;
        --repo)
          if [ "$((i + 1))" -lt "${n}" ]; then repo_opt="${GIT_ARGS[$((i + 1))]}"; i=$((i + 2)); else i=$((i + 1)); fi
          continue ;;
        -*)
          if opt_takes_value push "${a}" && [ "$((i + 1))" -lt "${n}" ]; then
            i=$((i + 2))
          else
            i=$((i + 1))
          fi
          continue ;;
      esac
    fi
    if [ -z "${repo_tok}" ]; then repo_tok="${a}"; fi
    i=$((i + 1))
  done
  if [ -n "${repo_opt}" ]; then repo_tok="${repo_opt}"; fi

  if [ -z "${repo_tok}" ] && ! in_git_repo; then
    # 未指定目标且不在 git 仓库：直接透传让原生 git 报错退出（零探测）
    if [ "${#GIT_ARGS[@]}" -gt 0 ]; then git push "${GIT_ARGS[@]}"; else git push; fi
    return $?
  fi

  # 收集所有候选 push URL（pushurl 优先于 url；多个远端/分支按候选集都检查）
  local urls="" raw_list="" raw dremote line
  if [ -n "${repo_tok}" ] && git_remote_exists "${repo_tok}"; then
    urls="$(git config --get-all "remote.${repo_tok}.pushurl" 2>/dev/null)" || urls=""
    if [ -z "${urls}" ]; then
      urls="$(git config --get-all "remote.${repo_tok}.url" 2>/dev/null)" || urls=""
    fi
    raw_list="${urls}"
  elif [ -n "${repo_tok}" ]; then
    raw_list="${repo_tok}"
  else
    dremote="$(default_push_remote)"
    urls="$(git config --get-all "remote.${dremote}.pushurl" 2>/dev/null)" || urls=""
    if [ -z "${urls}" ]; then
      urls="$(git config --get-all "remote.${dremote}.url" 2>/dev/null)" || urls=""
    fi
    raw_list="${urls}"
  fi

  local has_github=0 has_non_github=0 first_gh_desc="" target_count=0
  while IFS= read -r raw || [ -n "${raw}" ]; do
    [ -n "${raw}" ] || continue
    target_count=$((target_count + 1))
    if is_github_push_url "${raw}"; then
      has_github=1
      [ -z "${first_gh_desc}" ] && first_gh_desc="$(redact_userinfo "${raw}")"
    else
      has_non_github=1
    fi
  done <<EOF
${raw_list}
EOF

  local policy
  policy="$(config_get push_policy)"
  if [ "${policy}" != "allow" ]; then policy="deny"; fi

  if [ "${policy}" = "deny" ] && [ "${has_github}" = "1" ]; then
    err "push_policy=deny：已拦截到 GitHub 的推送，未执行任何 git 网络操作（目标: ${first_gh_desc}）"
    info "如确需推送，请先确认目标为本人可信仓库后执行: gh-cn config set push_policy allow（或在推送时临时 config set）"
    return 1
  fi

  # allow 模式（或纯非 GitHub 目标）
  if [ "${target_count}" -eq 0 ] || { [ "${has_github}" = "0" ] && [ "${has_non_github}" = "0" ]; }; then
    if [ "${#GIT_ARGS[@]}" -gt 0 ]; then git push "${GIT_ARGS[@]}"; else git push; fi
    return $?
  fi
  if [ "${has_github}" = "0" ]; then
    # 非 GitHub 远端推送原环境透传（保留用户自己的 credential helper / insteadOf 语义）
    if [ "${#GIT_ARGS[@]}" -gt 0 ]; then git push "${GIT_ARGS[@]}"; else git push; fi
    return $?
  fi

  # GitHub 目标 push：只允许直连（clean 全局 config + curloptResolve），绝不走镜像。
  if ! prepare_clean_git_config direct; then
    err "准备干净 git 配置失败（拒绝带镜像改写环境推送）"
    return 1
  fi

  # 若目标是 SSH 协议 GitHub 仓库（git@github.com:... / ssh://git@github.com/... / 别名指向 github.com）
  local first_raw=""
  IFS= read -r first_raw <<EOF
${raw_list}
EOF
  if [ -n "${first_raw}" ] && ! is_https_github_url "${first_raw}"; then
    if [ -n "${OPT_IP}" ]; then warn "--ip 仅对 HTTPS GitHub 推送生效，SSH 推送忽略 --ip"; fi
    info "SSH GitHub 推送：原生 SSH 直推（过滤全局 github insteadOf 改写，不走镜像）"
    if [ "${#GIT_ARGS[@]}" -gt 0 ]; then
      run_git_clean push "${GIT_ARGS[@]}"
    else
      run_git_clean push
    fi
    return $?
  fi

  local ips="" use_cache=1 ip="" tried=" " last_rc=1
  if [ -n "${OPT_IP}" ]; then
    ips="${OPT_IP}"
  else
    [ "${OPT_NOCACHE}" = "1" ] && use_cache=0
    if [ "${use_cache}" = "1" ] && ips="$(read_cache 2>/dev/null)" && [ -n "${ips}" ]; then
      :
    else
      ips="$(probe_all_live 2>/dev/null)" || ips=""
      cache_write "${ips}"
    fi
    if [ "${DIRECT_RESOLVE_SUPPORTED}" != "1" ]; then ips="__sysdns__"; fi
  fi
  if [ -z "${ips}" ]; then
    err "未探测到可用的 GitHub 直连 IP（push 永不使用第三方镜像）"
    return 1
  fi

  while IFS= read -r ip || [ -n "${ip}" ]; do
    [ -n "${ip}" ] || continue
    case "${tried}" in *" ${ip} "*) continue ;; esac
    tried="${tried}${ip} "
    local pargs=()
    if [ "${ip}" != "__sysdns__" ] && [ "${DIRECT_RESOLVE_SUPPORTED}" = "1" ]; then
      pargs+=(-c "http.curloptResolve=github.com:443:${ip}")
    fi
    pargs+=(-c http.lowSpeedLimit=1000 -c http.lowSpeedTime=45 push)
    if [ "${#GIT_ARGS[@]}" -gt 0 ]; then pargs+=("${GIT_ARGS[@]}"); fi
    info "push 直连尝试: ${ip}（不使用镜像）"
    local errf rc_p
    errf="$(new_run_tmp)" || return 1
    run_git_clean "${pargs[@]}" 2>"${errf}"
    rc_p=$?
    cat "${errf}" >&2 2>/dev/null || true
    if [ "${rc_p}" -eq 0 ]; then
      ok "push 完成（直连）"
      return 0
    fi
    last_rc="${rc_p}"
    if ! is_retryable_network_error "${errf}"; then
      err "push 失败（非网络错误，退出码 ${rc_p}，不换 IP 重试）"
      return "${rc_p}"
    fi
    [ "${DIRECT_RESOLVE_SUPPORTED}" != "1" ] && break
  done <<EOF
${ips}
EOF
  [ "${last_rc}" -eq 0 ] && last_rc=1
  err "所有直连 IP 均网络失败，push 已中止（未使用镜像）"
  return "${last_rc}"
}

# ---------------------------------------------------------------------------
# probe / doctor
# ---------------------------------------------------------------------------
json_array_from_lines() {
  local lines="${1:-}" ip sep="" out="["
  while IFS= read -r ip || [ -n "${ip}" ]; do
    [ -n "${ip}" ] || continue
    out="${out}${sep}\"$(json_escape "${ip}")\""
    sep=","
  done <<EOF
${lines}
EOF
  out="${out}]"
  printf '%s' "${out}"
}

cmd_probe() {
  local json=0 nocache=0 a
  for a in "$@"; do
    case "${a}" in
      --json) json=1 ;;
      --no-cache) nocache=1 ;;
      -h|--help) usage_probe; return 0 ;;
      *) err "未知参数: ${a}"; usage_probe >&2; return 2 ;;
    esac
  done
  if [ "${json}" = "1" ]; then JSON_MODE=1; fi

  local ips="" cached=0
  if [ "${nocache}" = "0" ]; then
    if ips="$(read_cache 2>/dev/null)"; then
      cached=1
    fi
  fi
  if [ "${cached}" = "0" ]; then
    ips="$(probe_all_live 2>/dev/null)" || ips=""
    cache_write "${ips}"
  fi

  local list
  list="$(json_array_from_lines "${ips}")"
  if [ "${json}" = "1" ]; then
    printf '{"live":%s,"ttl":%s}\n' "${list}" "${TTL}"
    if [ -z "${ips}" ]; then return 1; fi
    return 0
  fi

  if [ -n "${ips}" ]; then
    section "真实可用直连 IP（git smart-HTTP pkt 协议级探活）"
    local ip
    while IFS= read -r ip; do
      [ -n "${ip}" ] || continue
      ok "${ip}"
    done <<EOF
${ips}
EOF
    info "缓存文件: ${IPCACHE}（TTL ${TTL}s；--no-cache 强制刷新）"
    return 0
  fi

  err "未发现可用的协议级直连 IP"
  info "公开仓库可临时走镜像: gh-cn clone --route=mirror <url>"
  info "私有仓库不会自动走镜像（避免凭据泄露），请稍后重试或检查网络/DNS"
  return 1
}

cmd_doctor() {
  local json=0 use_cache_only=0 a
  for a in "$@"; do
    case "${a}" in
      --json) json=1 ;;
      --use-cache) use_cache_only=1 ;;
      -h|--help) usage_doctor; return 0 ;;
      *) err "未知参数: ${a}"; usage_doctor >&2; return 2 ;;
    esac
  done
  if [ "${json}" = "1" ]; then JSON_MODE=1; fi
  MIRROR_BASE="$(config_get mirror_base)" || MIRROR_BASE="${DEFAULT_MIRROR_BASE}"

  local ips="" ip https_b="false" mirror_b="false" m_ok=0 verdict rc out_list
  if [ "${use_cache_only}" = "1" ]; then
    ips="$(read_cache 2>/dev/null)" || ips=""
  fi
  if [ -z "${ips}" ]; then
    ips="$(probe_all_live 2>/dev/null)" || ips=""
    cache_write "${ips}"
  fi

  local hcode="" hrc=0
  hcode="$(LC_ALL=C curl -sS -m 10 -o /dev/null -w '%{http_code}' https://github.com 2>/dev/null)" || hrc=$?
  case "${hcode}" in ''|*[!0-9]*) hcode="000" ;; esac
  if [ "${hrc}" -eq 0 ]; then
    case "${hcode}" in 2??|3??) https_b="true" ;; esac
  fi

  if mirror_repo_available "octocat/Hello-World.git"; then
    mirror_b="true"
    m_ok=1
  fi

  if [ -n "${ips}" ]; then
    verdict="direct"; rc=0
  elif [ "${m_ok}" = "1" ]; then
    verdict="mirror"; rc=0
  else
    verdict="unavailable"; rc=1
  fi

  if [ "${json}" = "1" ]; then
    out_list="$(json_array_from_lines "${ips}")"
    local iosf="" inst_count=0 ibool="true"
    iosf="$(github_insteadof_pairs)" || iosf=""
    if [ -n "${iosf}" ]; then
      inst_count="$(printf '%s\n' "${iosf}" | wc -l | tr -d ' ')"
    fi
    case "${DIRECT_RESOLVE_SUPPORTED}" in 1) ibool="true" ;; *) ibool="false" ;; esac
    printf '{"https_ok":%s,"https_code":"%s","direct_ips":%s,"direct_resolve_supported":%s,"mirror_ok":%s,"mirror_base":"%s","insteadof_count":%s,"hosts_status":"%s","git_version":"%s","curl_version":"%s","verdict":"%s"}\n' \
      "${https_b}" "$(json_escape "${hcode}")" "${out_list}" "${ibool}" "${mirror_b}" \
      "$(json_escape "${MIRROR_BASE}")" "${inst_count}" "$(json_escape "$(hosts_status_text)")" \
      "$(json_escape "${GIT_VERSION:-unknown}")" "$(json_escape "${CURL_VERSION:-unknown}")" "${verdict}"
    return "${rc}"
  fi

  # 人类可读报告输出到 stdout（保证重定向可存档）
  printf 'gh-cn doctor — v%s\n' "${VERSION}"
  printf '  bash / git / curl     : %s / %s / %s\n' "${BASH_VERSION:-?}" "${GIT_VERSION:-?}" "${CURL_VERSION:-?}"
  printf '  HTTPS 首页可达        : %s (HTTP %s；首页失败不代表 git 协议不可用)\n' "${https_b}" "${hcode}"
  printf '  直连解析 curloptResolve: %s\n' "$([ "${DIRECT_RESOLVE_SUPPORTED}" = "1" ] && echo yes || echo no)"
  if [ -n "${ips}" ]; then
    printf '  协议级直连活 IP       : %s\n' "$(printf '%s' "${ips}" | tr '\n' ' ')"
  else
    printf '  协议级直连活 IP       : 无\n'
  fi
  printf '  配置镜像             : %s（pkt 校验: %s）\n' "${MIRROR_BASE}" "${mirror_b}"
  printf '  hosts 状态           : %s\n' "$(hosts_status_text)"
  case "${verdict}" in
    direct) printf '  结论                 : 直连可用（clone/pull/fetch 优先直连，私有仓库安全）\n' ;;
    mirror) printf '  结论                 : 直连不可用，公开仓库可回退镜像；私有仓库不会走镜像\n' ;;
    unavailable)
      printf '  结论                 : 直连与镜像均不可用，请检查网络/DNS 或稍后重试\n'
      ;;
  esac
  return "${rc}"
}

# ---------------------------------------------------------------------------
# hosts / setup
# ---------------------------------------------------------------------------
validate_host_entry() {
  local ip="${1:-}" dom="${2:-}" code="" crc=0
  is_ipv4 "${ip}" || return 1
  case "${dom}" in
    ""|*[!A-Za-z0-9.-]*) return 1 ;;
  esac
  if [ "${dom}" = "github.com" ]; then
    probe_ip "${ip}"
    return $?
  fi
  code="$(LC_ALL=C curl -sS -m 5 --resolve "${dom}:443:${ip}" -o /dev/null -w '%{http_code}' "https://${dom}/" 2>/dev/null)" || crc=$?
  [ "${crc}" -eq 0 ] || return 1
  case "${code}" in ''|000|*[!0-9]*) return 1 ;; esac
  return 0
}

parse_hosts520_lines() {
  local raw="${1:-}" line ip dom rest seen=" "
  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line%$'\r'}"
    line="${line%%#*}"
    set -f
    # shellcheck disable=SC2086
    set -- ${line}
    set +f
    [ "$#" -ge 2 ] || continue
    ip="$1"
    dom="$2"
    is_ipv4 "${ip}" || continue
    case "${dom}" in
      ""|*[!A-Za-z0-9.-]*) continue ;;
    esac
    case "${seen}" in *" ${dom} "*) continue ;; esac
    seen="${seen}${dom} "
    printf '%s %s\n' "${ip}" "${dom}"
  done <<EOF
${raw}
EOF
  return 0
}

cmd_hosts_update() {
  local dry=0 a
  for a in "$@"; do
    case "${a}" in
      --dry-run) dry=1 ;;
      -h|--help) usage_hosts; return 0 ;;
      *) err "未知参数: ${a}"; usage_hosts >&2; return 2 ;;
    esac
  done

  # 非 dry-run 第一件事先确认提权可用，绝不先跑网络请求再因权限失败。
  if [ "${dry}" = "0" ]; then
    if ! sudo_ready; then
      err "需要 root 或免密 sudo 权限才能写入 hosts: ${HOSTS_FILE}（未发起任何网络请求）"
      info "可使用 gh-cn hosts update --dry-run 预览（无需 sudo），或 gh-cn setup --no-hosts（不依赖 hosts）"
      return 1
    fi
  fi

  local raw520="" vdir entries="" eparsed="" n=0 i=0 ip dom blk="" running
  vdir="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-hostsv.XXXXXX" 2>/dev/null)" || return 1
  chmod 700 "${vdir}" 2>/dev/null || true

  raw520="$(LC_ALL=C curl -sS -m 15 "${HOSTS520_URL}" 2>/dev/null)" || raw520=""
  eparsed="$(parse_hosts520_lines "${raw520}")"
  if [ -z "${eparsed}" ]; then
    # 拉取失败时的兜底：仅为 github.com 生成探活候选
    while IFS= read -r ip; do
      [ -n "${ip}" ] && eparsed="${eparsed}${ip} github.com
"
    done < <(candidate_ips 2>/dev/null || true)
  fi

  i=0
  while IFS= read -r line || [ -n "${line}" ]; do
    [ -n "${line}" ] || continue
    i=$((i + 1))
    ip="${line%% *}"
    dom="${line#* }"
    (
      if validate_host_entry "${ip}" "${dom}"; then
        printf '%s %s\n' "${ip}" "${dom}" > "${vdir}/${i}.pass"
      else
        printf '[gh-cn] hosts 候选未通过协议/HTTPS 校验，已剔除: %s %s\n' "${ip}" "${dom}" >&2
      fi
    ) &
    # 限制并发不超过 10（bash 3.2 无 wait -n）
    while :; do
      running="$(jobs -rp | wc -l | tr -d ' ')"
      [ "${running}" -lt 10 ] && break
      sleep 0.05
    done
  done <<EOF
${eparsed}
EOF
  wait || true

  # 按候选顺序（而非完成先后）收集通过项，保证第一个合法映射胜出
  n=0
  local idx_seq=0
  while IFS= read -r line || [ -n "${line}" ]; do
    [ -n "${line}" ] || continue
    idx_seq=$((idx_seq + 1))
    if [ -f "${vdir}/${idx_seq}.pass" ]; then
      entries="${entries}$(cat "${vdir}/${idx_seq}.pass")
"
      n=$((n + 1))
    fi
  done <<EOF
${eparsed}
EOF
  safe_rm_tmpdir "${vdir}"

  if [ "${n}" -eq 0 ]; then
    err "没有任何候选 hosts 映射通过校验，已放弃修改"
    return 1
  fi

  blk="# === gh-cn BEGIN ===
${entries%$'\n'}
# === gh-cn END ==="

  if [ "${dry}" = "1" ]; then
    MSG_TO_STDERR=1
    # stdout 只输出干净 hosts 块，方便管道预览/审计
    printf '%s\n' "${blk}"
    return 0
  fi

  local merged_tmp=""
  merged_tmp="$(mktemp "${TMPDIR:-/tmp}/gh-cn-hmerge.XXXXXX" 2>/dev/null)" || return 1
  filter_existing_hosts > "${merged_tmp}" || { rm -f -- "${merged_tmp}"; return 1; }
  printf '%s\n' "${blk}" >> "${merged_tmp}"

  if [ ! -f "${HOSTS_BACKUP}" ]; then
    if ! ensure_dirs; then
      rm -f -- "${merged_tmp}"
      err "无法创建配置目录以存放 hosts 原始备份: ${CONFIG_DIR}"
      return 1
    fi
    if [ -f "${HOSTS_FILE}" ]; then
      if ! cp -p "${HOSTS_FILE}" "${HOSTS_BACKUP}" 2>/dev/null; then
        rm -f -- "${merged_tmp}"
        err "无法创建原始 hosts 备份: ${HOSTS_BACKUP}（已中止写入）"
        return 1
      fi
      chmod 600 "${HOSTS_BACKUP}" 2>/dev/null || true
      fix_owner "${HOSTS_BACKUP}"
    fi
  fi

  if write_root_file "${merged_tmp}" "${HOSTS_FILE}"; then
    rm -f -- "${merged_tmp}" 2>/dev/null || true
    ok "已更新 hosts（写入 ${n} 条校验通过的映射；原始备份: ${HOSTS_BACKUP}）"
    return 0
  fi
  rm -f -- "${merged_tmp}" 2>/dev/null || true
  err "写入 hosts 失败（原备份保留在 ${HOSTS_BACKUP}）"
  return 1
}

cmd_hosts() {
  local sub="${1:-}" a
  if [ -z "${sub}" ]; then usage_hosts; return 0; fi
  case "${sub}" in
    -h|--help) usage_hosts; return 0 ;;
    status)
      for a in "$@"; do
        case "${a}" in -h|--help) usage_hosts; return 0 ;; esac
      done
      printf '%s\n' "$(hosts_status_text)"
      return 0
      ;;
    update)
      shift
      cmd_hosts_update "$@"
      return $?
      ;;
    restore)
      shift
      for a in "$@"; do
        case "${a}" in
          -h|--help) usage_hosts; return 0 ;;
          *) err "未知参数: ${a}"; usage_hosts >&2; return 2 ;;
        esac
      done
      if ! sudo_ready; then
        err "需要 root 或免密 sudo 权限才能还原 hosts"
        return 1
      fi
      if [ ! -f "${HOSTS_BACKUP}" ]; then
        err "未找到 hosts 备份文件: ${HOSTS_BACKUP}"
        return 1
      fi
      if write_root_file "${HOSTS_BACKUP}" "${HOSTS_FILE}"; then
        ok "已从 ${HOSTS_BACKUP} 还原 hosts（gh-cn / GitHub520 块已移除）"
        return 0
      fi
      err "hosts 还原失败"
      return 1
      ;;
    *)
      err "未知 hosts 子命令: ${sub}（可选 update / restore / status）"
      return 2
      ;;
  esac
}

cmd_setup() {
  local no_hosts=0 a
  for a in "$@"; do
    case "${a}" in
      --no-hosts|--skip-hosts) no_hosts=1 ;;
      -h|--help) usage_setup; return 0 ;;
      *) err "未知参数: ${a}"; usage_setup >&2; return 2 ;;
    esac
  done

  if ! ensure_default_config; then
    err "初始化默认配置失败: ${CONFIG_FILE}"
    return 1
  fi
  local ips=""
  ips="$(probe_all_live 2>/dev/null)" || ips=""
  cache_write "${ips}"
  local live_n=0 ip_tmp
  while IFS= read -r ip_tmp; do [ -n "${ip_tmp}" ] && live_n=$((live_n + 1)); done <<EOF
${ips}
EOF
  info "协议级探测完成，缓存活 IP 数: ${live_n}（TTL ${TTL}s）"

  if [ "${no_hosts}" = "0" ]; then
    if sudo_ready; then
      if ! cmd_hosts_update; then
        warn "hosts 更新未完成（不影响基于 curloptResolve 的直连路由）"
      fi
    else
      info "未获得免密 sudo/root，跳过 hosts 写入（gh-cn 直连路由不依赖 hosts）"
    fi
  else
    info "已指定 --no-hosts，完全跳过 hosts 读写"
  fi

  info "初始化汇总: route=$(config_get route) push_policy=$(config_get push_policy) mirror_base=$(config_get mirror_base)"
  cmd_doctor --use-cache
  return $?
}

# ---------------------------------------------------------------------------
# status / disable / config / mirror
# ---------------------------------------------------------------------------
count_jobs_running() {
  local f st running=0 total=0
  for f in "${JOBS_DIR}"/*.state; do
    [ -e "${f}" ] || continue
    total=$((total + 1))
  done
  if [ -d "${JOBS_DIR}" ]; then
    for f in "${JOBS_DIR}"/*.state; do
      [ -e "${f}" ] || continue
      reconcile_job_state "${f}"
      st="$(job_state_field "${f}" state)"
      [ "${st}" = "running" ] && running=$((running + 1))
    done
  fi
  LAST_RUNNING_JOBS="${running}"
  LAST_TOTAL_JOBS="${total}"
  return 0
}

LAST_RUNNING_JOBS=0
LAST_TOTAL_JOBS=0

cmd_status() {
  local json=0 a
  for a in "$@"; do
    case "${a}" in
      --json) json=1 ;;
      -h|--help) usage_status; return 0 ;;
      *) err "未知参数: ${a}"; usage_status >&2; return 2 ;;
    esac
  done
  if [ "${json}" = "1" ]; then JSON_MODE=1; fi

  local route mirror policy ips cached_list iosf inst_count=0
  route="$(config_get route)" || route="${DEFAULT_ROUTE}"
  mirror="$(config_get mirror_base)" || mirror="${DEFAULT_MIRROR_BASE}"
  policy="$(config_get push_policy)" || policy="deny"
  ips="$(read_cache 2>/dev/null)" || ips=""
  cached_list="$(json_array_from_lines "${ips}")"
  count_jobs_running
  iosf="$(github_insteadof_pairs)" || iosf=""
  [ -n "${iosf}" ] && inst_count="$(printf '%s\n' "${iosf}" | wc -l | tr -d ' ')"

  if [ "${json}" = "1" ]; then
    printf '{"route":"%s","mirror_base":"%s","push_policy":"%s","cached_ips":%s,"jobs":%s,"jobs_total":%s,"insteadof_count":%s,"hosts_status":"%s","version":"%s"}\n' \
      "$(json_escape "${route}")" "$(json_escape "${mirror}")" "$(json_escape "${policy}")" \
      "${cached_list}" "${LAST_RUNNING_JOBS}" "${LAST_TOTAL_JOBS}" "${inst_count}" \
      "$(json_escape "$(hosts_status_text)")" "$(json_escape "${VERSION}")"
    return 0
  fi

  section "gh-cn status (v${VERSION})"
  printf '  路由配置   : %s\n' "${route}"
  printf '  镜像前缀   : %s\n' "${mirror}"
  printf '  push 策略  : %s\n' "${policy}"
  if [ -n "${ips}" ]; then
    printf '  缓存活 IP  : %s\n' "$(printf '%s' "${ips}" | tr '\n' ' ')"
  else
    printf '  缓存活 IP  : 无（执行 gh-cn probe 可刷新）\n'
  fi
  printf '  hosts 状态 : %s\n' "$(hosts_status_text)"
  printf '  遗留重写   : %s 条指向 github.com 的全局 insteadOf\n' "${inst_count}"
  printf '  后台任务   : 运行中 %s / 共 %s\n' "${LAST_RUNNING_JOBS}" "${LAST_TOTAL_JOBS}"
  return 0
}

cmd_disable() {
  local a
  for a in "$@"; do
    case "${a}" in
      -h|--help) usage_disable; return 0 ;;
      *) err "未知参数: ${a}"; usage_disable >&2; return 2 ;;
    esac
  done
  local overall_rc=0

  section "1/2 清理指向 github.com 的全局 insteadOf"
  local pairs="" keys=" " k vals v keep
  pairs="$(github_insteadof_pairs)" || pairs=""
  if [ -z "${pairs}" ]; then
    info "未发现指向 github.com 的全局 insteadOf 重写"
  else
    while IFS=$'\t' read -r k v; do
      [ -n "${k}" ] || continue
      case "${keys}" in *" ${k} "*) ;; *) keys="${keys}${k} " ;; esac
    done <<EOF
${pairs}
EOF
    for k in ${keys}; do
      [ -n "${k}" ] || continue
      vals="$(git config --global --get-all "${k}" 2>/dev/null)" || vals=""
      keep=""
      while IFS= read -r v || [ -n "${v}" ]; do
        [ -n "${v}" ] || continue
        if insteadof_value_touches_github "${v}"; then
          printf '  删除 %s = %s\n' "${k}" "$(redact_userinfo "${v}")"
        else
          keep="${keep}${v}
"
        fi
      done <<EOF
${vals}
EOF
      # 若整个 key 没有剩余非 github 值则删除整键，否则保留非 github 值
      if git config --global --unset-all "${k}" 2>/dev/null || [ -z "${vals}" ]; then
        if [ -n "${keep}" ]; then
          while IFS= read -r v || [ -n "${v}" ]; do
            [ -n "${v}" ] || continue
            if ! git config --global --add "${k}" "${v}" 2>/dev/null; then
              warn "回写保留的 insteadOf 失败: ${k}"
              overall_rc=1
            fi
          done <<EOF
${keep}
EOF
        fi
      else
        warn "移除配置项失败: ${k}"
        overall_rc=1
      fi
    done
  fi

  section "2/2 清理 hosts 中的 gh-cn / GitHub520 管理块"
  if hosts_has_ghcn || hosts_has_520; then
    if ! sudo_ready; then
      err "hosts 中存在管理块但当前无 root/免密 sudo，未清理 hosts（可执行 sudo gh-cn disable）"
      overall_rc=1
    else
      local tmpf=""
      tmpf="$(mktemp "${TMPDIR:-/tmp}/gh-cn-hclean.XXXXXX" 2>/dev/null)" || tmpf=""
      if [ -n "${tmpf}" ] && filter_existing_hosts > "${tmpf}" && write_root_file "${tmpf}" "${HOSTS_FILE}"; then
        rm -f -- "${tmpf}" 2>/dev/null || true
        ok "已从 hosts 移除 gh-cn / GitHub520 管理块"
      else
        [ -n "${tmpf}" ] && rm -f -- "${tmpf}" 2>/dev/null || true
        err "清理 hosts 管理块失败"
        overall_rc=1
      fi
    fi
  else
    info "hosts 中无 gh-cn / GitHub520 管理块"
  fi
  return "${overall_rc}"
}

has_help_arg() {
  local a
  for a in "$@"; do
    case "${a}" in -h|--help) return 0 ;; esac
  done
  return 1
}

cmd_config() {
  local sub="${1:-}"
  if [ -z "${sub}" ]; then
    cmd_config_list
    return 0
  fi
  shift
  if has_help_arg "$@"; then
    usage_config
    return 0
  fi
  case "${sub}" in
    -h|--help) usage_config; return 0 ;;
    get)
      if [ "$#" -ne 1 ]; then
        err "用法: gh-cn config get <key>（key: route / mirror_base / push_policy）"
        return 2
      fi
      local v rc_g
      v="$(config_get "$1")"
      rc_g=$?
      if [ "${rc_g}" -ne 0 ]; then
        err "未知配置键: $1（可用: route, mirror_base, push_policy）"
        return 2
      fi
      printf '%s\n' "${v}"
      return 0
      ;;
    set)
      if [ "$#" -ne 2 ]; then
        err "用法: gh-cn config set <key> <value>"
        return 2
      fi
      config_set "$1" "$2"
      return $?
      ;;
    list)
      if [ "$#" -ne 0 ]; then
        err "config list 不接受额外参数"
        return 2
      fi
      cmd_config_list
      return 0
      ;;
    *)
      err "未知 config 子命令: ${sub}（可选 get / set / list）"
      return 2
      ;;
  esac
}

cmd_config_list() {
  printf 'route=%s\n' "$(config_get route)"
  printf 'mirror_base=%s\n' "$(config_get mirror_base)"
  printf 'push_policy=%s\n' "$(config_get push_policy)"
}

built_in_mirrors() {
  cat <<'EOF'
https://gh-proxy.org/https://github.com/
https://hk.gh-proxy.org/https://github.com/
https://edgeone.gh-proxy.org/https://github.com/
https://cdn.gh-proxy.org/https://github.com/
https://ghfast.top/https://github.com/
https://gitclone.com/github.com/
EOF
}

mirror_test_one() {
  # 子进程内执行：输出 "ok<TAB>pkt<TAB>http_code<TAB>time_ms" 到 $2
  local base="$1" outf="$2" url bf code="" tsec="0" tms="0" out crc=0
  local okb="false" pktb="false"
  url="${base}octocat/Hello-World.git/info/refs?service=git-upload-pack"
  bf="$(mktemp "${TMPDIR:-/tmp}/gh-cn-mtest.XXXXXX" 2>/dev/null)" || {
    printf 'false\tfalse\t000\t0\n' > "${outf}"
    return 0
  }
  mout="$(LC_ALL=C curl -sS -m 6 -o "${bf}" -w '%{http_code} %{time_total}' "${url}" 2>/dev/null)" || crc=$?
  code="${mout%% *}"
  if [ "${mout}" != "${code}" ]; then tsec="${mout#* }"; else tsec="0"; fi
  case "${code}" in ''|*[!0-9]*) code="000" ;; esac
  tms="$(awk -v t="${tsec}" 'BEGIN { if (t !~ /^[0-9.]+$/) t=0; if (t < 0) t=0; printf "%d", t*1000 }' 2>/dev/null)" || tms="0"
  case "${tms}" in ''|*[!0-9]*) tms="0" ;; esac
  if pkt_prefix_ok_file "${bf}"; then pktb="true"; fi
  if [ "${crc}" -eq 0 ] && [ "${code}" = "200" ] && [ "${pktb}" = "true" ]; then okb="true"; fi
  rm -f -- "${bf}" 2>/dev/null || true
  printf '%s\t%s\t%s\t%s\n' "${okb}" "${pktb}" "${code}" "${tms}" > "${outf}"
  return 0
}

cmd_mirror() {
  local sub="${1:-}"
  if [ -z "${sub}" ]; then usage_mirror; return 0; fi
  case "${sub}" in
    -h|--help) usage_mirror; return 0 ;;
    list)
      shift
      if has_help_arg "$@"; then usage_mirror; return 0; fi
      if [ "$#" -ne 0 ]; then err "mirror list 不接受额外参数"; return 2; fi
      printf '当前配置镜像: %s\n' "$(config_get mirror_base)"
      printf '内置参考镜像前缀:\n'
      built_in_mirrors | sed 's/^/  /'
      return 0
      ;;
    test)
      shift
      local json=0 a
      for a in "$@"; do
        case "${a}" in
          --json) json=1 ;;
          -h|--help) usage_mirror; return 0 ;;
          *) err "未知参数: ${a}"; usage_mirror >&2; return 2 ;;
        esac
      done
      if [ "${json}" = "1" ]; then JSON_MODE=1; MSG_TO_STDERR=1; else MSG_TO_STDERR=1; fi

      local all_bases="" b seen_b=" " mdir idx=0
      all_bases="$(config_get mirror_base)
$(built_in_mirrors)"
      mdir="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-mtest.XXXXXX" 2>/dev/null)" || return 1
      chmod 700 "${mdir}" 2>/dev/null || true
      local uniq_bases=""
      while IFS= read -r b || [ -n "${b}" ]; do
        [ -n "${b}" ] || continue
        case "${b}" in */) ;; *) b="${b}/" ;; esac
        case "${seen_b}" in *" ${b} "*) continue ;; esac
        seen_b="${seen_b}${b} "
        uniq_bases="${uniq_bases}${b}
"
      done <<EOF
${all_bases}
EOF

      # 并行测试最多 6 个镜像（2C/2GiB ECS 友好，总体约 6s 内完成）
      while IFS= read -r b || [ -n "${b}" ]; do
        [ -n "${b}" ] || continue
        idx=$((idx + 1))
        mirror_test_one "${b}" "${mdir}/${idx}.res" &
      done <<EOF
${uniq_bases}
EOF
      wait || true

      local count="${idx}" i res okb pktb hcode tms any_ok=0 out_json="[" sep="" base_cur
      i=1
      while [ "${i}" -le "${count}" ]; do
        res=""
        [ -f "${mdir}/${i}.res" ] && IFS= read -r res < "${mdir}/${i}.res" || true
        okb="false"; pktb="false"; hcode="000"; tms="0"
        if [ -n "${res}" ]; then
          IFS=$'\t' read -r okb pktb hcode tms <<EOF
${res}
EOF
        fi
        case "${tms}" in ''|*[!0-9]*) tms="0" ;; esac
        if [ "${okb}" = "true" ]; then any_ok=1; fi
        # 提取该序号的 base
        base_cur="$(printf '%s' "${uniq_bases}" | sed -n "${i}p")"
        if [ "${json}" = "1" ]; then
          out_json="${out_json}${sep}{\"mirror_base\":\"$(json_escape "${base_cur}")\",\"ok\":${okb},\"http_code\":\"$(json_escape "${hcode}")\",\"pkt\":${pktb},\"time_ms\":${tms}}"
          sep=","
        else
          if [ "${okb}" = "true" ]; then
            printf '%-44s 可用   HTTP %-3s pkt=%-5s %5d ms\n' "${base_cur}" "${hcode}" "${pktb}" "${tms}"
          else
            printf '%-44s 不可用 HTTP %-3s pkt=%-5s %5d ms\n' "${base_cur}" "${hcode}" "${pktb}" "${tms}"
          fi
        fi
        i=$((i + 1))
      done
      safe_rm_tmpdir "${mdir}"

      if [ "${json}" = "1" ]; then
        printf '%s]\n' "${out_json}"
      fi
      [ "${any_ok}" = "1" ] && return 0
      return 1
      ;;
    *)
      err "未知 mirror 子命令: ${sub}（可选 list / test）"
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# jobs / job / job cancel
# ---------------------------------------------------------------------------
json_num_or() {
  local v="${1:-}" def="${2:-0}"
  case "${v}" in
    -*)
      case "${v#-}" in ''|*[!0-9]*) printf '%s' "${def}" ;; *) printf '%s' "${v}" ;; esac
      ;;
    *)
      if is_digits "${v}"; then printf '%s' "${v}"; else printf '%s' "${def}"; fi
      ;;
  esac
}

job_default_rc_for_state() {
  case "${1:-}" in
    done) printf '0' ;;
    failed) printf '1' ;;
    cancelled) printf '143' ;;
    *) printf '%s' "-1" ;;
  esac
}

job_json_object() {
  local sf="$1" id="$2"
  local st op argsd s e el rc rcdef
  st="$(job_state_field "${sf}" state)"
  op="$(job_state_field "${sf}" op)"
  argsd="$(job_state_field "${sf}" args)"
  s="$(json_num_or "$(job_state_field "${sf}" start)" 0)"
  e="$(json_num_or "$(job_state_field "${sf}" end)" 0)"
  el="$(job_elapsed_calc "${s}" "${e}")"
  rcdef="$(job_default_rc_for_state "${st}")"
  rc="$(json_num_or "$(job_state_field "${sf}" rc)" "${rcdef}")"
  printf '{"id":"%s","state":"%s","op":"%s","args":"%s","start":%s,"end":%s,"elapsed":%s,"rc":%s}' \
    "$(json_escape "${id}")" "$(json_escape "${st}")" "$(json_escape "${op}")" "$(json_escape "${argsd}")" \
    "${s}" "${e}" "${el}" "${rc}"
}

cmd_jobs() {
  local json=0 a
  for a in "$@"; do
    case "${a}" in
      --json) json=1 ;;
      -h|--help) usage_jobs; return 0 ;;
      *) err "未知参数: ${a}"; usage_jobs >&2; return 2 ;;
    esac
  done
  if [ "${json}" = "1" ]; then JSON_MODE=1; MSG_TO_STDERR=1; fi

  local f st op argsd el startf endf rc fbase
  local -a files=()
  if [ -d "${JOBS_DIR}" ]; then
    for f in "${JOBS_DIR}"/*.state; do
      [ -e "${f}" ] || continue
      reconcile_job_state "${f}"
      files+=("${f}")
    done
  fi

  if [ "${json}" = "1" ]; then
    local out="[" sep="" i
    i=${#files[@]}
    while [ "${i}" -gt 0 ]; do
      i=$((i - 1))
      f="${files[$i]}"
      fbase="${f##*/}"; fbase="${fbase%.state}"
      st="$(job_state_field "${f}" state)"
      op="$(job_state_field "${f}" op)"
      argsd="$(job_state_field "${f}" args)"
      el="$(json_num_or "$(job_state_field "${f}" elapsed)" 0)"
      if [ "${el}" = "0" ]; then el="$(job_elapsed_calc "$(job_state_field "${f}" start)" "$(job_state_field "${f}" end)")"; fi
      startf="$(json_num_or "$(job_state_field "${f}" start)" 0)"
      endf="$(json_num_or "$(job_state_field "${f}" end)" 0)"
      rc="$(json_num_or "$(job_state_field "${f}" rc)" "$(job_default_rc_for_state "${st}")")"
      # 兼容原版 jobs --json 的字符串型 elapsed，并补充数值 start/end/rc
      out="${out}${sep}{\"id\":\"$(json_escape "${fbase}")\",\"state\":\"$(json_escape "${st}")\",\"op\":\"$(json_escape "${op}")\",\"args\":\"$(json_escape "${argsd}")\",\"elapsed\":\"${el}\",\"start\":${startf},\"end\":${endf},\"rc\":${rc}}"
      sep=","
    done
    printf '%s]\n' "${out}"
    return 0
  fi

  if [ "${#files[@]}" -eq 0 ]; then
    info "暂无后台任务（gh-cn clone --async ... 可转入后台）"
    return 0
  fi
  section "后台任务"
  printf '  %-16s %-10s %-8s %s\n' "任务ID" "状态" "耗时s" "内容"
  local i=${#files[@]}
  while [ "${i}" -gt 0 ]; do
    i=$((i - 1))
    f="${files[$i]}"
    fbase="${f##*/}"; fbase="${fbase%.state}"
    st="$(job_state_field "${f}" state)"
    op="$(job_state_field "${f}" op)"
    argsd="$(job_state_field "${f}" args)"
    el="$(job_elapsed_calc "$(job_state_field "${f}" start)" "$(job_state_field "${f}" end)")"
    printf '  %-16s %-10s %-8s %s\n' "${fbase}" "${st}" "${el}" "${op} ${argsd}"
  done
  info "跟踪任务: gh-cn job <id> --follow；取消: gh-cn job cancel <id>"
  return 0
}

DRAIN_OFFSET=0
drain_job_log() {
  # 日志增量直接写到 stdout；新 offset 通过全局 DRAIN_OFFSET 返回（避免被 $() 混入日志内容）
  local logf="${1}" offset="${2}" size delta
  DRAIN_OFFSET="${offset}"
  [ -f "${logf}" ] || return 0
  size="$(wc -c < "${logf}" 2>/dev/null | tr -d ' ')"
  case "${size}" in ''|*[!0-9]*) size=0 ;; esac
  if [ "${size}" -lt "${offset}" ]; then
    offset=0
  fi
  if [ "${size}" -gt "${offset}" ]; then
    delta=$((size - offset))
    { tail -c "+$((offset + 1))" "${logf}" 2>/dev/null | head -c "${delta}"; } || true
    offset="${size}"
  fi
  DRAIN_OFFSET="${offset}"
}

cmd_job_show() {
  local id="$1" follow="$2" json="$3"
  local sf="${JOBS_DIR}/${id}.state" logf="${JOBS_DIR}/${id}.log"
  local st offset=0

  if [ "${follow}" = "1" ]; then
    [ "${JSON_MODE:-0}" = "1" ] || MSG_TO_STDERR=1
    # 循环内持续增量读日志，状态离开 running 后再补读一次尾部，绝不丢最后几行
    local max_ticks=0
    while :; do
      drain_job_log "${logf}" "${offset}"; offset="${DRAIN_OFFSET}"
      reconcile_job_state "${sf}"
      st="$(job_state_field "${sf}" state)"
      if [ "${st}" != "running" ]; then
        break
      fi
      sleep 0.3
      max_ticks=$((max_ticks + 1))
      # 防御性上限（极端情况 2 小时仍未结束则报告超时失败，避免永久挂起调用者）
      if [ "${max_ticks}" -gt 24000 ]; then
        break
      fi
    done
    drain_job_log "${logf}" "${offset}"; offset="${DRAIN_OFFSET}"

    st="$(job_state_field "${sf}" state)"
    local r c
    r="$(json_num_or "$(job_state_field "${sf}" rc)" "$(job_default_rc_for_state "${st}")")"
    c="$(job_elapsed_calc "$(job_state_field "${sf}" start)" "$(job_state_field "${sf}" end)")"
    if [ "${JSON_MODE:-0}" = "1" ] || [ "${json}" = "1" ]; then
      job_json_object "${sf}" "${id}"
      printf '\n'
    else
      printf '\n[gh-cn] 任务 %s 结束: state=%s rc=%s elapsed=%ss\n' "${id}" "${st}" "${r}" "${c}"
    fi
    if [ "${st}" = "done" ]; then
      return 0
    fi
    return 1
  fi

  reconcile_job_state "${sf}"
  if [ "${json}" = "1" ]; then
    job_json_object "${sf}" "${id}"
    printf '\n'
    return 0
  fi

  printf '任务 ID : %s\n' "${id}"
  printf '状态    : %s\n' "$(job_state_field "${sf}" state)"
  printf '命令    : %s %s\n' "$(job_state_field "${sf}" op)" "$(job_state_field "${sf}" args)"
  printf '开始时间: %s\n' "$(job_state_field "${sf}" start)"
  printf '结束时间: %s\n' "$(job_state_field "${sf}" end)"
  printf '耗时(s) : %s\n' "$(job_elapsed_calc "$(job_state_field "${sf}" start)" "$(job_state_field "${sf}" end)")"
  printf '退出码  : %s\n' "$(job_state_field "${sf}" rc)"
  printf '%s\n' '--- 日志尾部（最多 40 行）---'
  if [ -f "${logf}" ]; then
    tail -n 40 "${logf}" 2>/dev/null || true
  fi
  return 0
}

kill_children_of() {
  # 非独立进程组时按子进程树补杀（pgrep -P 兼容 bash 3.2 递归）
  local pid="$1" sig="$2" cp
  have pgrep || return 0
  for cp in $(pgrep -P "${pid}" 2>/dev/null || true); do
    case "${cp}" in ''|*[!0-9]*) continue ;; esac
    kill_children_of "${cp}" "${sig}"
    kill "-${sig}" "${cp}" 2>/dev/null || true
  done
  return 0
}

cmd_job_cancel() {
  local endopts=0 id="" a
  for a in "$@"; do
    if [ "${endopts}" = "0" ]; then
      case "${a}" in
        -h|--help) usage_job; return 0 ;;
        --) endopts=1; continue ;;
      esac
    fi
    if [ -z "${id}" ]; then id="${a}"; else err "job cancel 只接受一个任务 ID"; return 2; fi
  done
  if [ -z "${id}" ]; then
    err "用法: gh-cn job cancel <id>"
    return 2
  fi
  if ! valid_job_id "${id}"; then
    err "非法任务 ID（必须形如 j<数字> 或 j<数字>-<序号>）: ${id}"
    return 2
  fi

  local sf="${JOBS_DIR}/${id}.state" pf="${JOBS_DIR}/${id}.pid" cf="${JOBS_DIR}/${id}.cancel"
  if [ ! -f "${sf}" ]; then
    err "任务不存在: ${id}"
    return 1
  fi
  reconcile_job_state "${sf}"
  local st
  st="$(job_state_field "${sf}" state)"
  if [ "${st}" != "running" ]; then
    info "任务 ${id} 当前状态为 ${st}，无需取消"
    return 0
  fi

  local pid=""
  if [ -f "${pf}" ]; then IFS= read -r pid < "${pf}" || pid=""; fi

  if pid_matches_job "${pid}" "${id}"; then
    ( umask 077; : > "${cf}" ) 2>/dev/null || : >> "${cf}"
    chmod 600 "${cf}" 2>/dev/null || true

    local pgid
    pgid="$(ps -p "${pid}" -o pgid= 2>/dev/null | tr -d ' ')"
    local is_group=0
    if is_digits "${pgid}" && [ "${pgid}" = "${pid}" ]; then
      is_group=1
    fi

    info "向任务 ${id} 发送终止信号（PID ${pid}，独立进程组: ${is_group}）"
    if [ "${is_group}" = "1" ]; then
      kill -TERM -- "-${pid}" 2>/dev/null || true
    else
      kill_children_of "${pid}" TERM
      kill -TERM "${pid}" 2>/dev/null || true
    fi

    local w=0
    while [ "${w}" -lt 20 ]; do
      if ! pid_matches_job "${pid}" "${id}"; then break; fi
      sleep 0.1
      w=$((w + 1))
    done
    if pid_matches_job "${pid}" "${id}"; then
      if [ "${is_group}" = "1" ]; then
        kill -KILL -- "-${pid}" 2>/dev/null || true
      else
        kill_children_of "${pid}" KILL
        kill -KILL "${pid}" 2>/dev/null || true
      fi
    fi
  fi

  # 只有仍在 running（例如尚在 5s 启动宽限期、还没写 pid 的刚启动任务）时才写取消终态
  reconcile_job_state "${sf}"
  st="$(job_state_field "${sf}" state)"
  if [ "${st}" = "running" ]; then
    ( umask 077; : > "${cf}" ) 2>/dev/null || true
    local sop sargs sstart now_ts
    sop="$(job_state_field "${sf}" op)"
    sargs="$(job_state_field "${sf}" args)"
    sstart="$(job_state_field "${sf}" start)"
    now_ts="$(now_epoch)"
    job_write_state "${sf}" "cancelled" "${sop}" "${sargs}" "${sstart}" "${now_ts}" "143" || true
  elif [ "${st}" != "cancelled" ] && [ -f "${cf}" ]; then
    # 子进程刚好在取消过程中自行结束但写成了 failed（EXIT trap 会读 cancel 标记，这里兜底确保 cancelled）
    local rc_cur
    rc_cur="$(job_state_field "${sf}" rc)"
    case "${rc_cur}" in ''|*[!0-9-]*) rc_cur=143 ;; esac
    job_write_state "${sf}" "cancelled" "$(job_state_field "${sf}" op)" "$(job_state_field "${sf}" args)" "$(job_state_field "${sf}" start)" "$(job_state_field "${sf}" end)" "${rc_cur}" || true
  fi
  ok "任务 ${id} 已标记取消"
  return 0
}

cmd_job() {
  local id="" follow=0 json=0 after_dd=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    if [ "${after_dd}" = "0" ]; then
      case "${a}" in
        --) after_dd=1; shift; continue ;;
        -h|--help) usage_job; return 0 ;;
        cancel)
          shift
          cmd_job_cancel "$@"
          return $?
          ;;
        --follow|-f) follow=1; shift; continue ;;
        --json) json=1; shift; continue ;;
        -*) err "未知参数: ${a}"; usage_job >&2; return 2 ;;
      esac
    fi
    if [ -z "${id}" ]; then
      id="${a}"
    else
      err "多余参数: ${a}"
      return 2
    fi
    shift
  done

  if [ -z "${id}" ]; then
    err "缺少任务 ID（用法: gh-cn job <id> [--follow] [--json]）"
    return 2
  fi
  if ! valid_job_id "${id}"; then
    err "非法任务 ID（必须形如 j<数字> 或 j<数字>-<序号>）"
    return 2
  fi
  if [ ! -f "${JOBS_DIR}/${id}.state" ]; then
    err "任务不存在: ${id}"
    return 1
  fi
  if [ "${json}" = "1" ]; then JSON_MODE=1; MSG_TO_STDERR=1; fi
  cmd_job_show "${id}" "${follow}" "${json}"
  return $?
}

# ---------------------------------------------------------------------------
# 帮助文本
# ---------------------------------------------------------------------------
usage_main() {
  cat <<EOF
gh-cn v${VERSION} — GitHub 中国网络加速 CLI（包装原生 git，智能路由直连/镜像）

用法:
  gh-cn <命令> [参数]

命令:
  clone <url> [目录] [git 参数]   智能路由克隆（活 IP 直连 → 公开仓库镜像回退）
  pull [remote] [git 参数]        智能路由拉取（支持 branch.<name>.remote 跟踪远端）
  fetch [remote] [git 参数]       智能路由抓取（按目标远端 URL 判断路由，不误查 origin）
  ls-remote [url] [git 参数]      智能路由列举远端引用（stdout 只输出纯 refs）
  push [remote] [git 参数]        按 push_policy 推送（永不走镜像；透传 git 原生 --dry-run）
  probe [--json] [--no-cache]     协议级探测可用直连 IP（smart-HTTP pkt 头校验，缓存 ${TTL}s）
  doctor [--json]                 诊断直连/镜像/全局重写/hosts（全挂退出 1，镜像可用退出 0）
  hosts update [--dry-run]        拉取 GitHub520 并逐条协议校验后写 hosts（需 root/sudo）
  hosts restore                   从首次写入前的原始备份整体还原 hosts（需 root/sudo）
  hosts status                    查看当前 hosts 管理块状态（无需 sudo）
  setup [--no-hosts]              初始化默认配置 + 强刷探测缓存 + 可选 hosts + doctor
  status [--json]                 查看路由、镜像、缓存 IP、hosts、后台任务概览
  disable                         清理指向 github.com 的全局 insteadOf 与 hosts 管理块
  config get <key>                读取配置（route / mirror_base / push_policy）
  config set <key> <value>        原子写入配置（校验格式，非法输入退出 2 且不修改旧值）
  config list                     列出全部配置
  mirror list                     显示配置镜像与内置参考镜像前缀
  mirror test [--json]            实测各镜像 smart-HTTP pkt 可用性与耗时
  jobs [--json]                   后台任务列表
  job <id> [--follow] [--json]    查看任务详情；--follow 跟踪到结束（done 退 0，其它退 1）
  job cancel <id>                 安全取消后台任务（校验 PID 进程签名与进程组）
  version | -v                    显示版本
  help | -h | --help              显示本帮助

通用 flags（clone / pull / fetch / ls-remote）:
  --async                      后台执行（无 setsid 时自动用 python3 os.setsid 脱离会话）
  --route=auto|direct|mirror    本次指定路由策略（缺省读 config route）
  --ip <IPv4>                  指定直连 IPv4（仅对该 IP 直连尝试，不回退镜像）
  --progress / --no-progress   透传给原生 git（ls-remote 不注入 --progress）
  --no-cache                   跳过读取 IP 探测缓存，强制重新探活
  --dry-run                    仅向 stdout 打印路由计划，不执行任何 git 网络动作
  --                           分隔符：之后所有参数原样传给 git，不再解析 gh-cn 专有参数
EOF
}

usage_clone() {
  cat <<EOF
gh-cn v${VERSION} clone — 智能路由克隆

用法: gh-cn clone [flags] <url> [目录] [git 参数] [-- git 原生参数]

路由规则:
  • HTTPS GitHub 公开仓库: 默认先活 IP 直连（http.curloptResolve），失败自动换活 IP，
    缓存 IP 全部失败时重做一次新探活；仍失败且仓库公开可匿名访问、参数无 http.extraHeader 时回退镜像。
  • SSH（git@github.com:... / ssh://...）与非 GitHub URL: 原生透传一次执行，零 curl 探测、不走镜像。
  • 本地目标目录已存在且非空时在发起网络/git 操作前直接拒绝（退出 1）。
  • 重试前自动清理上一次失败留下的 .git / bare 半成品；原本存在的空目录只清本次 git 痕迹、保留目录本身。
  • 镜像回退使用精确到当前 owner/repo.git 的一次性 insteadOf，清空 credential.helper、
    过滤全局 extraHeader 与 github insteadOf，并不拉取递归子模块（主仓库完成后请用直连拉子模块）。

专属参数: --async --route=auto|direct|mirror --ip <IPv4> --no-cache --dry-run -h/--help
退出码: 0 成功；1 路由耗尽/拒绝执行；2 参数错误；其余为原生 git 原始退出码（如 128/129）。
EOF
}

usage_pull() {
  cat <<EOF
gh-cn v${VERSION} pull — 智能路由拉取
用法: gh-cn pull [flags] [remote] [refspec...] [git 参数] [-- git 原生参数]
  未指定 remote 时依次查 branch.<当前分支>.remote（非 "."）与 origin。
  目标为 SSH 或非 GitHub 时原生透传。冲突、本地修改将被覆盖等非网络错误不重试不换路，原样返回 git 退出码。
专属参数: --async --route=... --ip <IPv4> --no-cache --dry-run -h/--help
EOF
}

usage_fetch() {
  cat <<EOF
gh-cn v${VERSION} fetch — 智能路由抓取
用法: gh-cn fetch [flags] [remote] [refspec...] [git 参数] [-- git 原生参数]
  未指定 remote 时依次查 branch.<当前分支>.remote（非 "."）与 origin；指定 upstream 等远端名时按该远端 URL 判定。
专属参数: --async --route=... --ip <IPv4> --no-cache --dry-run -h/--help
EOF
}

usage_lsremote() {
  cat <<EOF
gh-cn v${VERSION} ls-remote — 智能路由列举远端引用
用法: gh-cn ls-remote [flags] [url|remote] [patterns...] [git 参数] [-- git 原生参数]
  stdout 只包含原生 git ls-remote 输出（所有 gh-cn 提示均走 stderr），适合管道/脚本解析。
  -b/--branches、-t/--tags 视为布尔参数（不吞掉后续 URL）。不注入 --progress。
EOF
}

usage_push() {
  cat <<EOF
gh-cn v${VERSION} push — 按 push_policy 推送（永不走第三方镜像）
用法: gh-cn push [flags] [remote|url] [refspec...] [git 参数] [-- git 原生参数]

  • push 候选目标取自 --repo / --repo= / 第一个位置参数（远端名含斜杠亦可），
    其次 branch.<cur>.pushRemote → remote.pushDefault → branch.<cur>.remote → origin。
  • 远端名会解析其 pushurl（无 pushurl 则用 url），并识别 SSH 配置 Host 别名（ssh -G 指向 github.com）。
  • push_policy=deny 或配置损坏值时，只要任一推送目标指向 GitHub 即立即拒绝（rc=1），
    不做任何 curl 探测、不执行任何 git push，不能被全局 insteadOf 绕过。
  • push_policy=allow 时 GitHub 推送只走直连（过滤全局 github insteadOf + curloptResolve 活 IP），永不走镜像；
    纯非 GitHub 远端原环境原生透传。
  • --dry-run 是 git push 原生预演（透传给 git），gh-cn 不在 push 子命令截获 --dry-run。
专属参数: --async --ip <IPv4> --no-cache --route=... -h/--help
EOF
}

usage_probe() {
  cat <<EOF
gh-cn v${VERSION} probe — 协议级直连探活
用法: gh-cn probe [--json] [--no-cache] [-h]
  校验 curl 退出码 0 + HTTP 200 + 精确 git smart-HTTP pkt 头（拒绝伪造的 HTML 200）。
  --json 输出 {"live":[...],"ttl":300}，无活 IP 时退出 1，有活 IP 退出 0。
EOF
}

usage_doctor() {
  cat <<EOF
gh-cn v${VERSION} doctor — 环境与网络诊断
用法: gh-cn doctor [--json] [-h]
  --json  stdout 输出单行 JSON（https_ok/direct_ips/mirror_ok/verdict 等，布尔字段为 JSON true/false）
  退出码: verdict=direct 或 mirror 时 0；verdict=unavailable（直连与镜像均不可用）时 1；参数错误 2。
EOF
}

usage_hosts() {
  cat <<EOF
gh-cn v${VERSION} hosts — 可选的 hosts 管理（直连路由本身不依赖 hosts）
用法:
  gh-cn hosts update [--dry-run]
  gh-cn hosts restore
  gh-cn hosts status

  • update 拉取 GitHub520 列表，按域名去重后逐条做协议/HTTPS 校验（并发上限 10），只写通过项。
  • 非 dry-run 在任何网络请求前先检查 root 或免密 sudo（不满足立即退出 1，零网络请求）。
  • --dry-run 无需 sudo、不修改 hosts，stdout 只输出干净管理块（便于审计/管道）。
  • 首次写入前自动保存原始 hosts 备份（之后多次 update 绝不覆盖备份），hosts restore 从该原始备份整体还原。
  • 清理旧管理块时只移除完整闭合的块；遇到未闭合块保留全部行，绝不吞行；兼容 CRLF。
EOF
}

usage_setup() {
  cat <<EOF
gh-cn v${VERSION} setup — 初始化配置与缓存
用法: gh-cn setup [--no-hosts] [-h]
  默认流程: 写默认配置 → 强刷直连探测缓存 → 有权限时尽力更新 hosts（无 sudo 跳过并提示） → 复用缓存运行 doctor。
  --no-hosts（或 --skip-hosts）: 完全跳过 hosts 读写，适合无 root 容器、服务器或权限受限环境。
EOF
}

usage_status() {
  cat <<EOF
gh-cn v${VERSION} status — 当前配置与运行状态概览
用法: gh-cn status [--json] [-h]
  --json 输出 route、mirror_base、push_policy、cached_ips、jobs（运行中数量，已对账死进程）等字段。
EOF
}

usage_disable() {
  cat <<EOF
gh-cn v${VERSION} disable — 清理 GitHub 全局重写与 hosts 管理块
用法: gh-cn disable [-h]
  移除指向 github.com 的全局 url.*.insteadOf（同一键上的非 GitHub value 会保留）并清除 hosts 管理块。
  hosts 清理需要 root/sudo；无权限而未能清理 hosts 时返回非零。
EOF
}

usage_config() {
  cat <<EOF
gh-cn v${VERSION} config — 配置读写
用法:
  gh-cn config get <key>          读取 route / mirror_base / push_policy
  gh-cn config set <key> <value>  校验并原子写入（0600 权限）
  gh-cn config list               列出全部配置

键与取值:
  route        auto（默认，直连优先回退镜像）/ direct（仅直连）/ mirror（仅镜像）
  mirror_base  http(s):// 镜像前缀，不允许 userinfo（user:pass@）、空格/换行/控制字符；自动补尾部 /
  push_policy  allow（默认，GitHub 推送允许走直连）/ deny（禁止向 GitHub 推送）；
               文件中该值损坏或非法时 fail-closed 按 deny 处理。
配置目录默认为 \$HOME/.config/gh-cn（可用 GH_CN_CONFIG_DIR 覆盖）。
EOF
}

usage_mirror() {
  cat <<EOF
gh-cn v${VERSION} mirror — 公共镜像参考与实测
用法:
  gh-cn mirror list             显示当前配置镜像与内置参考前缀
  gh-cn mirror test [--json]    对配置镜像与内置镜像实测 git smart-HTTP pkt 可用性和耗时

  mirror test --json 输出数组：[{"mirror_base":"...","ok":true/false,"http_code":"...","pkt":true/false,"time_ms":N}]
  至少一个镜像可用退出 0，全部不可用退出 1。
  提醒：第三方镜像只用于公开仓库拉取加速，可能缓存旧 commit（如缓存型镜像）；重要生产环境请核对 commit hash 并优先直连。
EOF
}

usage_jobs() {
  cat <<EOF
gh-cn v${VERSION} jobs — 后台任务列表
用法: gh-cn jobs [--json] [-h]
  --json 输出数组，元素含 id、state、op、args、elapsed（字符串，兼容 v1.0）以及数值 start、end、rc。
  读取前会自动对账（reconcile）死进程 running 任务为 failed。
EOF
}

usage_job() {
  cat <<EOF
gh-cn v${VERSION} job — 后台任务详情、跟踪与取消
用法:
  gh-cn job <id> [--json]          查看单个任务状态、参数、退出码与日志尾部（存在即退出 0）
  gh-cn job <id> --follow          增量输出完整日志并跟踪到终态：done 退出 0，failed/cancelled 退出 1
  gh-cn job <id> --follow --json   跟踪结束后输出该任务的 JSON 对象
  gh-cn job cancel <id>            取消运行中的任务（需要 root/本人权限可读配置目录）

  合法任务 ID 格式: j<数字> 或 j<数字>-<数字>；其他形式（含 ../ 路径穿越）一律返回退出码 2。
  任务不存在返回 1；参数非法返回 2。
  安全机制: 取消前核对 PID 存活且 ps 命令行是本任务的 __run <id> 子进程，仅独立进程组才按组发信号，
            防止 PID 复用误杀无关进程。无 .pid 的新建任务有 5 秒宽限期不会被误判为死任务。
EOF
}

# ---------------------------------------------------------------------------
# 子命令分发与 main
# ---------------------------------------------------------------------------
has_async_flag() {
  local a endopts=0
  for a in "$@"; do
    if [ "${endopts}" = "0" ] && [ "${a}" = "--" ]; then endopts=1; continue; fi
    if [ "${endopts}" = "0" ] && [ "${a}" = "--async" ]; then return 0; fi
  done
  return 1
}

async_precheck() {
  # 在派生后台任务前同步校验参数合法性（不触发网络探测）。
  local op="$1"
  shift
  if [ "${op}" = "push" ]; then
    parse_push_flags "$@" || return $?
    return 0
  fi
  parse_common_flags "${op}" "$@" || return $?
  if [ "${op}" = "clone" ]; then
    collect_pos_indices clone
    if [ "${#POS_INDICES[@]}" -eq 0 ]; then
      err "clone --async 缺少仓库 URL（后台任务无法交互补全目标）"
      return 2
    fi
    resolve_operation_target clone
    if [ -n "${CLONE_DIR}" ] && [ -e "${CLONE_DIR}" ] && [ ! -L "${CLONE_DIR}" ] && [ -d "${CLONE_DIR}" ]; then
      if [ "${CLONE_DIR_INITIALLY_EMPTY}" != "1" ]; then
        err "clone 目标目录已存在且非空: ${CLONE_DIR}（已在后台启动前拒绝）"
        return 1
      fi
    fi
  fi
  return 0
}

dispatch_cmd() {
  local cmd="${1:-}"
  if [ -z "${cmd}" ]; then
    usage_main
    return 2
  fi
  shift

  case "${cmd}" in
    clone|pull|fetch|ls-remote|push)
      if has_async_flag "$@"; then
        async_precheck "${cmd}" "$@" || return $?
        start_async "${cmd}" "$@"
        return $?
      fi
      case "${cmd}" in
        clone) cmd_clone "$@"; return $? ;;
        push) cmd_push "$@"; return $? ;;
        *) cmd_relay "${cmd}" "$@"; return $? ;;
      esac
      ;;
    probe) cmd_probe "$@"; return $? ;;
    doctor) cmd_doctor "$@"; return $? ;;
    hosts) cmd_hosts "$@"; return $? ;;
    setup) cmd_setup "$@"; return $? ;;
    status) cmd_status "$@"; return $? ;;
    disable) cmd_disable "$@"; return $? ;;
    config) cmd_config "$@"; return $? ;;
    mirror) cmd_mirror "$@"; return $? ;;
    jobs) cmd_jobs "$@"; return $? ;;
    job) cmd_job "$@"; return $? ;;
    version|-v|--version)
      printf '%s v%s\n' "${PROG}" "${VERSION}"
      return 0
      ;;
    help|-h|--help)
      usage_main
      return 0
      ;;
    __run)
      job_run_child "$@"
      return $?
      ;;
    *)
      err "未知命令: ${cmd}"
      usage_main >&2
      return 2
      ;;
  esac
}

main() {
  resolve_script_path
  if [ "$#" -eq 0 ]; then
    usage_main
    return 0
  fi
  case "${1:-}" in
    -h|--help|help) usage_main; return 0 ;;
    -v|--version) printf '%s v%s\n' "${PROG}" "${VERSION}"; return 0 ;;
  esac

  runtime_precheck
  apply_noninteractive_defaults
  dispatch_cmd "$@"
  return $?
}

main "$@"
_rc_main=$?
cleanup_run_tmp
exit "${_rc_main}"
