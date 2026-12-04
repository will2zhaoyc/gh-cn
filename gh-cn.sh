#!/usr/bin/env bash
# gh-cn — GitHub 中国网络加速 CLI
# 单文件 Bash 实现；兼容 macOS 自带 bash 3.2。
# 版本: 1.0.0
set -euo pipefail

VERSION="1.0.0"
PROG="gh-cn"

# 在 sudo 下尽可能沿用调用者的 HOME：配置、探测缓存、hosts 备份与全局
# gitconfig 都应作用在用户环境，而不是 /root。
if [ "$(id -u 2>/dev/null)" = "0" ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
  _ghcn_sudo_home=""
  if command -v getent >/dev/null 2>&1; then
    _ghcn_rec="$(getent passwd "$SUDO_USER" 2>/dev/null)" || _ghcn_rec=""
    if [ -n "$_ghcn_rec" ]; then
      IFS=':' read -r _ghcn_f1 _ghcn_f2 _ghcn_f3 _ghcn_f4 _ghcn_f5 _ghcn_sudo_home _ghcn_f7 <<EOF
$_ghcn_rec
EOF
    fi
  fi
  if [ -z "$_ghcn_sudo_home" ] && command -v dscl >/dev/null 2>&1; then
    _ghcn_rec="$(dscl . -read "/Users/$SUDO_USER" NFSHomeDirectory 2>/dev/null)" || _ghcn_rec=""
    case "$_ghcn_rec" in
      *"NFSHomeDirectory:"*)
        _ghcn_sudo_home="${_ghcn_rec##*NFSHomeDirectory:}"
        _ghcn_sudo_home="${_ghcn_sudo_home# }"
        ;;
    esac
  fi
  case "$_ghcn_sudo_home" in
    /*) if [ -d "$_ghcn_sudo_home" ]; then HOME="$_ghcn_sudo_home"; export HOME; fi ;;
  esac
  unset _ghcn_sudo_home _ghcn_rec _ghcn_f1 _ghcn_f2 _ghcn_f3 _ghcn_f4 _ghcn_f5 _ghcn_f7 2>/dev/null || true
fi

CONFIG_DIR="${HOME:-/tmp}/.config/gh-cn"
CONFIG_FILE="${CONFIG_DIR}/config"
IPCACHE="${CONFIG_DIR}/ipcache"
JOBS_DIR="${CONFIG_DIR}/jobs"
HOSTS_BACKUP="${CONFIG_DIR}/hosts.backup"
HOSTS_FILE="/etc/hosts"
HOSTS520_URL="https://raw.hellogithub.com/hosts"

DEFAULT_ROUTE="auto"
DEFAULT_MIRROR_BASE="https://gh-proxy.org/https://github.com/"
DEFAULT_PUSH_POLICY="allow"

TTL=300
PROBE_TIMEOUT=6
MIRROR_CHECK_TIMEOUT=8

# ---------------------------------------------------------------------------
# 全局运行状态
# ---------------------------------------------------------------------------
SCRIPT_PATH=""
NEED_HELP=0
OPT_ASYNC=0
OPT_ROUTE=""
OPT_IP=""
OPT_PROGRESS=""
OPT_NOCACHE=0
OPT_DRY=0
GIT_ARGS=()
POSITIONALS=()
MIRROR_ARGS=()

OP=""
TARGET_URL=""
REPO_PATH=""
URL_ARG_IDX=-1
CLONE_DIR=""
CLONE_DIR_PREEXISTED=0
MIRROR_BASE="$DEFAULT_MIRROR_BASE"

DIRECT_RESOLVE_SUPPORTED=1
GIT_VERSION=""
CURL_VERSION=""

JOB_ID=""
JOB_OP=""
JOB_START=""
JOB_ARGSDESC=""
JOB_CHILD_ACTIVE=""
JOB_STATE_FILE=""
JOB_LOG=""
SPAWNED_PID=""

# ---------------------------------------------------------------------------
# 颜色与输出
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

JSON_MODE=0

# JSON_MODE=1 时，所有人类可读消息改走 stderr，保证 stdout 只有 JSON
_msg_out() {
  if [ "${JSON_MODE:-0}" = "1" ]; then
    printf '%s\n' "$*" >&2
  else
    printf '%s\n' "$*"
  fi
}

ok()      { _msg_out "${C_GREEN}✔${C_RESET} $*"; }
err()     { printf '%s✘%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
info()    { _msg_out "${C_CYAN}ℹ${C_RESET} $*"; }
warn()    { _msg_out "${C_YELLOW}⚠${C_RESET} $*"; }
section() {
  if [ "${JSON_MODE:-0}" = "1" ]; then
    printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET" >&2
  else
    printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"
  fi
}

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

now_epoch() { date +%s; }

json_escape() {
  local s="${1:-}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

redact_userinfo() {
  # 把 URL 中的 user[:password]@ 替换为 ***@（用于日志/状态展示）
  local s="${1:-}"
  case "$s" in
    *://*@*)
      local scheme="${s%%://*}"
      local rest="${s#*://}"
      local tail="${rest#*@}"
      s="${scheme}://***@${tail}"
      ;;
  esac
  printf '%s' "$s"
}

version_ge() {
  # $1 实际版本  $2 要求版本；均形如 2.47.3
  local i=0 x y
  local -a av=()
  local -a bv=()
  local IFS='.'
  local sa="$1"
  local sb="$2"
  set -- $sa
  av=("$@")
  set -- $sb
  bv=("$@")
  while [ "$i" -lt "${#av[@]}" ] || [ "$i" -lt "${#bv[@]}" ]; do
    x=0
    y=0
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
}

ensure_dirs() {
  mkdir -p "$CONFIG_DIR" "$JOBS_DIR" 2>/dev/null
}

is_ipv4() {
  local ip="${1:-}" x
  case "$ip" in
    ''|*[!0-9.]*) return 1 ;;
  esac
  local IFS='.'
  set -- $ip
  [ "$#" -eq 4 ] || return 1
  for x in "$@"; do
    case "$x" in
      ''|*[!0-9]*) return 1 ;;
    esac
    [ "${#x}" -le 3 ] || return 1
    if [ "$((10#$x))" -gt 255 ]; then return 1; fi
  done
  return 0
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
  GIT_VERSION="${v%% *}"
  case "$GIT_VERSION" in
    ''|*[!0-9.]*) GIT_VERSION="0.0.0" ;;
  esac
  if ! version_ge "$GIT_VERSION" "2.37"; then
    DIRECT_RESOLVE_SUPPORTED=0
    warn "git 版本 $GIT_VERSION < 2.37，http.curloptResolve 会被静默忽略"
    warn "直连路由降级：依赖系统 DNS/hosts；建议升级 git 或执行 gh-cn hosts update"
  fi

  v="$(curl --version 2>/dev/null)" || v=""
  v="${v%%$'\n'*}"
  v="${v#curl }"
  CURL_VERSION="${v%% *}"
  case "$CURL_VERSION" in
    ''|*[!0-9.]*) CURL_VERSION="0.0.0" ;;
  esac
  if ! version_ge "$CURL_VERSION" "7.21.3"; then
    err "curl 版本 $CURL_VERSION < 7.21.3（缺少 --resolve 支持），无法进行协议级探活"
    exit 1
  fi
}

sudo_ready() {
  have sudo || return 1
  sudo -n true >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# 配置
# ---------------------------------------------------------------------------
config_key_ok() {
  case "${1:-}" in
    route|mirror_base|push_policy) return 0 ;;
  esac
  return 1
}

config_get() {
  local key="${1:-}" line v=""
  if ! config_key_ok "$key"; then
    return 2
  fi
  if [ -f "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$key"=*) v="${line#*=}" ;;
      esac
    done < "$CONFIG_FILE"
  fi
  if [ -z "$v" ]; then
    case "$key" in
      route) v="$DEFAULT_ROUTE" ;;
      mirror_base) v="$DEFAULT_MIRROR_BASE" ;;
      push_policy) v="$DEFAULT_PUSH_POLICY" ;;
    esac
  fi
  printf '%s' "$v"
  return 0
}

config_set() {
  local key="${1:-}" value="${2:-}" tmp line
  if ! config_key_ok "$key"; then
    err "未知配置键: $key"
    info "可用键: route, mirror_base, push_policy"
    return 2
  fi
  case "$key" in
    route)
      case "$value" in
        auto|direct|mirror) ;;
        *) err "route 只能是 auto / direct / mirror"; return 2 ;;
      esac
      ;;
    push_policy)
      case "$value" in
        allow|deny) ;;
        *) err "push_policy 只能是 allow / deny"; return 2 ;;
      esac
      ;;
    mirror_base)
      case "$value" in
        http://*|https://*) ;;
        *) err "mirror_base 必须是 http(s):// 前缀 URL"; return 2 ;;
      esac
      case "$value" in
        */) ;;
        *) value="$value/" ;;
      esac
      ;;
  esac
  if ! ensure_dirs; then
    err "无法创建配置目录: $CONFIG_DIR（请检查该路径权限）"
    return 1
  fi
  tmp="$CONFIG_FILE.tmp.$$"
  {
    if [ -f "$CONFIG_FILE" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          "$key"=*) continue ;;
        esac
        printf '%s\n' "$line"
      done < "$CONFIG_FILE"
    fi
    printf '%s=%s\n' "$key" "$value"
  } > "$tmp"
  mv "$tmp" "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE" 2>/dev/null || true
  ok "已设置 $key=$value"
  return 0
}

ensure_default_config() {
  if ! ensure_dirs; then
    return 1
  fi
  if [ ! -f "$CONFIG_FILE" ]; then
    {
      printf 'route=%s\n' "$DEFAULT_ROUTE"
      printf 'mirror_base=%s\n' "$DEFAULT_MIRROR_BASE"
      printf 'push_policy=%s\n' "$DEFAULT_PUSH_POLICY"
    } > "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE" 2>/dev/null || true
    return 0
  fi
  local has_route=0 line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      route=*) has_route=1 ;;
    esac
  done < "$CONFIG_FILE"
  if [ "$has_route" = 0 ]; then
    printf 'route=%s\n' "$DEFAULT_ROUTE" >> "$CONFIG_FILE"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# URL 解析
# ---------------------------------------------------------------------------
_url_parts() {
  # 输出：_URL_HOST / _URL_PATH
  local u="${1:-}" rest host path had=0
  _URL_HOST=""
  _URL_PATH=""
  [ -n "$u" ] || return 1
  rest="$u"
  case "$rest" in
    *://*) rest="${rest#*://}"; had=1 ;;
  esac
  case "$rest" in
    *@*) rest="${rest#*@}" ;;
  esac
  if [ "$had" = 1 ]; then
    case "$rest" in
      */*) host="${rest%%/*}"; path="${rest#*/}" ;;
      *) host="$rest"; path="" ;;
    esac
  else
    case "$rest" in
      *:*) host="${rest%%:*}"; path="${rest#*:}" ;;
      */*) host="${rest%%/*}"; path="${rest#*/}" ;;
      *) host="$rest"; path="" ;;
    esac
  fi
  host="${host%%:*}"
  _URL_HOST="$host"
  _URL_PATH="$path"
  return 0
}

is_github_url() {
  _url_parts "${1:-}" || return 1
  if [ "$_URL_HOST" = "github.com" ] && [ -n "$_URL_PATH" ]; then
    return 0
  fi
  return 1
}

looks_like_url() {
  case "${1:-}" in
    *://*) return 0 ;;
    *@*:*) return 0 ;;
    *github.com*) return 0 ;;
    *.git) return 0 ;;
    */*) return 0 ;;
  esac
  return 1
}

github_repo_path() {
  # 输出 owner/repo.git；失败返回 1
  local path owner rest repo
  _url_parts "${1:-}" || return 1
  [ "$_URL_HOST" = "github.com" ] || return 1
  path="$_URL_PATH"
  path="${path%%\?*}"
  path="${path%%#*}"
  path="${path#/}"
  path="${path%/}"
  case "$path" in
    */*) ;;
    *) return 1 ;;
  esac
  owner="${path%%/*}"
  rest="${path#*/}"
  repo="${rest%%/*}"
  [ -n "$owner" ] || return 1
  [ -n "$repo" ] || return 1
  case "$repo" in
    *.git) ;;
    *) repo="${repo}.git" ;;
  esac
  printf '%s/%s' "$owner" "$repo"
  return 0
}

repo_dir_name() {
  local p="${1:-}" b
  p="${p%/}"
  b="${p##*/}"
  case "$b" in
    *.git) b="${b%.git}" ;;
  esac
  printf '%s' "$b"
}

github_https_url() {
  local repo="$1"
  printf 'https://github.com/%s' "$repo"
}

origin_url() {
  local u=""
  if git rev-parse --git-dir >/dev/null 2>&1; then
    u="$(git remote get-url origin 2>/dev/null)" || u=""
  fi
  printf '%s' "$u"
}

in_git_repo() {
  git rev-parse --git-dir >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# IP 缓存与协议级探活
# ---------------------------------------------------------------------------
candidate_ips() {
  local line ip dom seen=" " first
  if [ -r "$HOSTS_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%#*}"
      set -- $line
      [ "$#" -ge 2 ] || continue
      ip="$1"
      shift
      is_ipv4 "$ip" || continue
      for dom in "$@"; do
        if [ "$dom" = "github.com" ]; then
          case "$seen" in
            *" $ip "*) ;;
            *) seen="$seen$ip "; printf '%s\n' "$ip" ;;
          esac
          break
        fi
      done
    done < "$HOSTS_FILE"
  fi
  for ip in 140.82.112.21 140.82.113.21 140.82.114.21 20.205.243.165 20.205.243.166; do
    case "$seen" in
      *" $ip "*) ;;
      *) seen="$seen$ip "; printf '%s\n' "$ip" ;;
    esac
  done
  return 0
}

probe_ip() {
  # 真实 git 协议判据：响应前 60 字节包含 service=git-upload-pack
  local ip="${1:-}" body=""
  body="$(curl -sS -m "$PROBE_TIMEOUT" --resolve "github.com:443:$ip" \
    "https://github.com/octocat/Hello-World.git/info/refs?service=git-upload-pack" 2>/dev/null | head -c 60 || true)"
  case "$body" in
    *service=git-upload-pack*) return 0 ;;
  esac
  return 1
}

probe_all_live() {
  # 并行探测候选池，按候选顺序输出可用 IP；无可用返回 1
  local tmpd cands i ip out rc=1
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-probe.XXXXXX" 2>/dev/null)" || return 1
  cands="$(candidate_ips)"
  i=0
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    i=$((i + 1))
    (
      if probe_ip "$ip"; then
        : > "$tmpd/$i.ok"
      fi
    ) &
  done <<EOF
$cands
EOF
  wait || true
  i=0
  out=""
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    i=$((i + 1))
    if [ -f "$tmpd/$i.ok" ]; then
      out="${out}${ip}
"
      rc=0
    fi
  done <<EOF
$cands
EOF
  rm -f "$tmpd"/*.ok 2>/dev/null || true
  rmdir "$tmpd" 2>/dev/null || true
  printf '%s' "$out"
  return $rc
}

cache_write() {
  local ips="${1:-}" tmp
  # 缓存是可选的：配置目录不可写时静默跳过，不影响探测/路由本身
  if ! ensure_dirs; then
    return 0
  fi
  tmp="$IPCACHE.tmp.$$"
  if ! {
    now_epoch
    if [ -n "$ips" ]; then
      printf '%s\n' "$ips"
    fi
  } > "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  if ! mv "$tmp" "$IPCACHE" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
  fi
  return 0
}

read_cache() {
  # 缓存新鲜（≤TTL）时输出 IP 列表并返回 0
  local ts="" line first=1 now
  [ -f "$IPCACHE" ] || return 1
  IFS= read -r ts < "$IPCACHE" || true
  case "$ts" in
    ''|*[!0-9]*) return 1 ;;
  esac
  now="$(now_epoch)"
  if [ "$((now - ts))" -lt 0 ] || [ "$((now - ts))" -ge "$TTL" ]; then
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$first" = 1 ]; then
      first=0
      continue
    fi
    if is_ipv4 "$line"; then
      printf '%s\n' "$line"
    fi
  done < "$IPCACHE"
  return 0
}

get_live_ips() {
  local use_cache="${1:-1}" ips="" cached=0
  if [ "$use_cache" = 1 ]; then
    if ips="$(read_cache 2>/dev/null)"; then
      cached=1
    fi
  fi
  if [ "$cached" = 0 ]; then
    ips="$(probe_all_live 2>/dev/null)" || ips=""
    cache_write "$ips"
  fi
  if [ -n "$ips" ]; then
    printf '%s' "$ips"
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
# hosts / insteadOf 状态
# ---------------------------------------------------------------------------
hosts_has_ghcn() {
  local line
  [ -r "$HOSTS_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "# === gh-cn BEGIN ===") return 0 ;;
    esac
  done < "$HOSTS_FILE"
  return 1
}

hosts_has_520() {
  local line
  [ -r "$HOSTS_FILE" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "# GitHub520 Host Start"*) return 0 ;;
    esac
  done < "$HOSTS_FILE"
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
  # 输出去掉 gh-cn 块与 GitHub520 块后的 hosts 内容
  local line skip=0
  [ -r "$HOSTS_FILE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "# === gh-cn BEGIN ===") skip=1; continue ;;
      "# === gh-cn END ===") skip=0; continue ;;
      "# GitHub520 Host Start"*) skip=1; continue ;;
      "# GitHub520 Host End"*) skip=0; continue ;;
    esac
    if [ "$skip" = 0 ]; then
      printf '%s\n' "$line"
    fi
  done < "$HOSTS_FILE"
  return 0
}

github_insteadof_pairs() {
  # 输出 "key<TAB>value"（仅指向 github.com 的全局重写）
  local out="" line k v
  out="$(git config --global --get-regexp '^url\..*\.insteadof$' 2>/dev/null)" || out=""
  if [ -z "$out" ]; then
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    k="${line%% *}"
    v="${line#* }"
    case "$v" in
      https://github.com/*|http://github.com/*)
        printf '%s\t%s\n' "$k" "$v"
        ;;
    esac
  done <<EOF
$out
EOF
  return 0
}

# ---------------------------------------------------------------------------
# 镜像
# ---------------------------------------------------------------------------
mirror_repo_available() {
  local repo="${1:-}" code=""
  code="$(curl -sS -m "$MIRROR_CHECK_TIMEOUT" -o /dev/null -w '%{http_code}' \
    "${MIRROR_BASE}${repo}/info/refs?service=git-upload-pack" 2>/dev/null)" || code="000"
  if [ "$code" = "200" ]; then
    return 0
  fi
  return 1
}

prepare_mirror_args() {
  # 生成 MIRROR_ARGS；返回 1 表示该远端不适配镜像
  local i=0
  MIRROR_ARGS=()
  if [ "$URL_ARG_IDX" -ge 0 ] 2>/dev/null && [ -n "$REPO_PATH" ]; then
    while [ "$i" -lt "${#GIT_ARGS[@]}" ]; do
      if [ "$i" -eq "$URL_ARG_IDX" ]; then
        MIRROR_ARGS+=("$(github_https_url "$REPO_PATH")")
      else
        MIRROR_ARGS+=("${GIT_ARGS[$i]}")
      fi
      i=$((i + 1))
    done
    return 0
  fi
  case "$TARGET_URL" in
    https://github.com/*)
      MIRROR_ARGS=("${GIT_ARGS[@]+"${GIT_ARGS[@]}"}")
      return 0
      ;;
  esac
  return 1
}

# ---------------------------------------------------------------------------
# 路由核心
# ---------------------------------------------------------------------------
op_progress() {
  local op="$1" i a
  case "$op" in
    clone|fetch|pull) ;;
    *) return 1 ;;
  esac
  case "${OPT_PROGRESS:-}" in
    1) return 0 ;;
    0) return 1 ;;
  esac
  i=0
  while [ "$i" -lt "${#GIT_ARGS[@]}" ]; do
    a="${GIT_ARGS[$i]}"
    case "$a" in
      --progress) return 0 ;;
      --quiet|-q|--no-progress) return 1 ;;
    esac
    i=$((i + 1))
  done
  return 0
}

direct_attempt() {
  local op="$1" ip="$2"
  local -a cmd=(git)
  if [ "$DIRECT_RESOLVE_SUPPORTED" = 1 ]; then
    cmd+=(-c "http.curloptResolve=github.com:443:$ip")
  fi
  cmd+=(-c "http.lowSpeedLimit=1000" -c "http.lowSpeedTime=45" "$op")
  if op_progress "$op"; then
    cmd+=(--progress)
  fi
  cmd+=("${GIT_ARGS[@]+"${GIT_ARGS[@]}"}")
  "${cmd[@]}"
}

mirror_attempt() {
  local op="$1"
  local -a cmd=(git)
  cmd+=(-c "url.${MIRROR_BASE}.insteadOf=https://github.com/")
  cmd+=(-c "http.lowSpeedLimit=1000" -c "http.lowSpeedTime=45" "$op")
  if op_progress "$op"; then
    cmd+=(--progress)
  fi
  cmd+=("${MIRROR_ARGS[@]+"${MIRROR_ARGS[@]}"}")
  "${cmd[@]}"
}

cleanup_partial_clone() {
  local content
  [ "${OP:-}" = "clone" ] || return 0
  [ -n "${CLONE_DIR:-}" ] || return 0
  [ "${CLONE_DIR_PREEXISTED:-0}" = "1" ] && return 0
  case "$CLONE_DIR" in
    ""|"/"|"."|"..") return 0 ;;
    *..*) return 0 ;;
  esac
  [ -e "$CLONE_DIR" ] || return 0
  if [ -d "$CLONE_DIR/.git" ]; then
    rm -rf -- "$CLONE_DIR"
    info "已清理失败克隆留下的目录: $CLONE_DIR"
    return 0
  fi
  content="$(ls -A "$CLONE_DIR" 2>/dev/null)" || content=""
  if [ -z "$content" ]; then
    rmdir "$CLONE_DIR" 2>/dev/null || true
    info "已清理失败克隆留下的空目录: $CLONE_DIR"
  fi
  return 0
}

print_route_plan() {
  local op="$1" route="$2" allow_direct="$3" allow_mirror="$4"
  local ips="" ip joined="" n=0
  ips="$(read_cache 2>/dev/null)" || ips=""
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    joined="${joined}${joined:+, }$ip"
  done <<EOF
$ips
EOF
  section "路由计划（${op}，route=${route}，仅打印不执行）"
  if [ "$allow_direct" = 1 ]; then
    n=$((n + 1))
    if [ -n "$OPT_IP" ]; then
      printf '  %d) 直连 %s（--ip 钉死，执行前先做协议校验，失败即退出）\n' "$n" "$OPT_IP"
    elif [ -n "$joined" ]; then
      printf '  %d) 直连 缓存活 IP: %s（http.curloptResolve，失败依次换 IP）\n' "$n" "$joined"
    else
      printf '  %d) 直连 并行探测候选池后取活 IP（http.curloptResolve，失败依次换 IP）\n' "$n"
    fi
  fi
  if [ "$allow_mirror" = 1 ]; then
    n=$((n + 1))
    if [ -n "${REPO_PATH:-}" ]; then
      printf '  %d) 镜像 %s%s（仅当仓库公开、未认证即可访问）\n' "$n" "$MIRROR_BASE" "$REPO_PATH"
    else
      printf '  %d) 镜像 %s（仅当仓库公开、未认证即可访问）\n' "$n" "$MIRROR_BASE"
    fi
  fi
  if [ "$n" -eq 0 ]; then
    printf '  （当前配置下无可用路由）\n'
  fi
  info "未执行任何 git 网络动作"
  return 0
}

routed_dispatch() {
  local op="$1" route live use_cache ip
  OP="$op"
  route="${OPT_ROUTE:-}"
  if [ -z "$route" ]; then
    route="$(config_get route)" || route="$DEFAULT_ROUTE"
  fi
  case "$route" in
    auto|direct|mirror) ;;
    *) route=auto ;;
  esac
  MIRROR_BASE="$(config_get mirror_base)" || MIRROR_BASE="$DEFAULT_MIRROR_BASE"
  case "$MIRROR_BASE" in
    */) ;;
    *) MIRROR_BASE="$MIRROR_BASE/" ;;
  esac

  local allow_direct=1 allow_mirror=1
  case "$route" in
    direct) allow_mirror=0 ;;
    mirror) allow_direct=0 ;;
  esac
  if [ -n "$OPT_IP" ]; then
    if [ "$route" = "mirror" ]; then
      warn "--ip 与 --route=mirror 冲突，已按直连钉 IP 执行"
    fi
    allow_direct=1
    allow_mirror=0
  fi

  if [ "$OPT_DRY" = 1 ]; then
    print_route_plan "$op" "$route" "$allow_direct" "$allow_mirror"
    return 0
  fi

  use_cache=1
  if [ "$OPT_NOCACHE" = 1 ]; then
    use_cache=0
  fi

  if [ "$allow_direct" = 1 ]; then
    live=""
    if [ -n "$OPT_IP" ]; then
      info "校验指定直连 IP: $OPT_IP"
      if probe_ip "$OPT_IP"; then
        live="$OPT_IP"
      else
        err "指定 IP $OPT_IP 未通过 git 协议校验（可能被伪造响应），拒绝执行"
        return 1
      fi
    else
      if ! live="$(get_live_ips "$use_cache")"; then
        live=""
      fi
    fi
    if [ -n "$live" ]; then
      while IFS= read -r ip; do
        [ -n "$ip" ] || continue
        info "直连尝试: $ip"
        if direct_attempt "$op" "$ip"; then
          ok "完成（直连 ${ip}）"
          return 0
        fi
        warn "直连 $ip 失败，切换下一条路由"
        cleanup_partial_clone
      done <<EOF
$live
EOF
    else
      warn "当前无可用的协议级直连 IP"
    fi
  fi

  if [ "$allow_mirror" = 1 ]; then
    if [ -z "${REPO_PATH:-}" ]; then
      warn "无法解析仓库路径，跳过镜像路由"
    elif prepare_mirror_args; then
      info "校验镜像可用性与仓库公开性: ${MIRROR_BASE}${REPO_PATH}"
      if mirror_repo_available "$REPO_PATH"; then
        info "镜像可用且仓库未认证即可访问，使用镜像路由"
        if mirror_attempt "$op"; then
          ok "完成（镜像 ${MIRROR_BASE}）"
          return 0
        fi
        warn "镜像路由失败"
      else
        warn "凭据不可过公网镜像，已跳过镜像路由"
      fi
    else
      info "远端不是 HTTPS 形式，镜像路由不适用，已跳过"
    fi
  fi

  err "全部路由均失败"
  if [ -z "$OPT_IP" ] && [ "$allow_direct" = 1 ]; then
    info "可稍后重试，或执行 gh-cn probe 查看直连窗口；公开仓库可 --route=mirror 强制走镜像"
  fi
  return 1
}

# ---------------------------------------------------------------------------
# 异步任务
# ---------------------------------------------------------------------------
job_state_field() {
  local f="${1:-}" key="${2:-}" line out=""
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key"=*) out="${line#*=}" ;;
    esac
  done < "$f"
  printf '%s' "$out"
  return 0
}

job_elapsed() {
  local f="${1:-}" st end start now
  st="$(job_state_field "$f" state)" || st=""
  start="$(job_state_field "$f" start)" || start=""
  end="$(job_state_field "$f" end)" || end=""
  case "$start" in
    ''|*[!0-9]*) start=0 ;;
  esac
  if [ -n "$end" ]; then
    case "$end" in
      *[!0-9]*) end=0 ;;
    esac
    printf '%s' "$((end - start))"
    return 0
  fi
  if [ "$st" = "running" ]; then
    now="$(now_epoch)"
    printf '%s' "$((now - start))"
    return 0
  fi
  printf '0'
  return 0
}

notify_desktop() {
  local title="${1:-gh-cn}" body="${2:-}"
  [ "${GH_CN_NO_NOTIFY:-0}" = "1" ] && return 0
  title="${title//\"/}"
  body="${body//\"/}"
  body="${body//$'\n'/ }"
  case "$(uname -s 2>/dev/null || echo unknown)" in
    Darwin)
      have osascript || return 0
      osascript -e "display notification \"$body\" with title \"$title\"" >/dev/null 2>&1 || true
      ;;
    *)
      have notify-send || return 0
      notify-send "$title" "$body" >/dev/null 2>&1 || true
      ;;
  esac
  return 0
}

job_child_exit() {
  local rc=$?
  [ -n "${JOB_CHILD_ACTIVE:-}" ] || return 0
  JOB_CHILD_ACTIVE=""
  local state="done"
  if [ "$rc" -ne 0 ]; then
    state="failed"
  fi
  if [ -f "$JOBS_DIR/$JOB_ID.cancel" ]; then
    state="cancelled"
  fi
  local now elapsed f tmp
  now="$(now_epoch)"
  case "${JOB_START:-}" in
    ''|*[!0-9]*) JOB_START="$now" ;;
  esac
  elapsed=$((now - JOB_START))
  if [ "$elapsed" -lt 0 ]; then elapsed=0; fi
  f="$JOBS_DIR/$JOB_ID.state"
  tmp="$f.tmp.$$"
  {
    printf 'state=%s\n' "$state"
    printf 'op=%s\n' "${JOB_OP:-unknown}"
    printf 'args=%s\n' "${JOB_ARGSDESC:-}"
    printf 'start=%s\n' "$JOB_START"
    printf 'end=%s\n' "$now"
    printf 'elapsed=%s\n' "$elapsed"
  } > "$tmp" 2>/dev/null || true
  mv "$tmp" "$f" 2>/dev/null || true
  case "$state" in
    done) notify_desktop "gh-cn 任务完成" "${JOB_OP:-git} ${JOB_ID}（${elapsed}s）" ;;
    failed) notify_desktop "gh-cn 任务失败" "${JOB_OP:-git} ${JOB_ID}" ;;
    cancelled) notify_desktop "gh-cn 任务已取消" "${JOB_OP:-git} ${JOB_ID}" ;;
  esac
  return 0
}

job_run_child() {
  local id="${1:-}" cmd="${2:-}"
  if [ "$#" -lt 2 ] || [ -z "$id" ] || [ -z "$cmd" ]; then
    err "内部错误: __run 参数不完整"
    return 2
  fi
  shift 2
  [ "${1:-}" = "--" ] && shift
  JOB_ID="$id"
  JOB_OP="$cmd"
  JOB_STATE_FILE="$JOBS_DIR/$id.state"
  JOB_LOG="$JOBS_DIR/$id.log"
  JOB_ARGSDESC="$(job_state_field "$JOB_STATE_FILE" args)" || JOB_ARGSDESC=""
  JOB_START="$(job_state_field "$JOB_STATE_FILE" start)" || JOB_START=""
  case "$JOB_START" in
    ''|*[!0-9]*) JOB_START="$(now_epoch)" ;;
  esac
  JOB_CHILD_ACTIVE=1
  printf '%s\n' "$$" > "$JOBS_DIR/$id.pid" 2>/dev/null || true
  trap job_child_exit EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  local rc=0
  dispatch_cmd "$cmd" "$@" || rc=$?
  exit "$rc"
}

spawn_detached() {
  # $1 日志文件，其余为命令
  local log="$1"
  shift
  if have setsid; then
    ( setsid "$@" ) >"$log" 2>&1 &
  elif have python3; then
    ( python3 -c 'import os,sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' "$@" ) >"$log" 2>&1 &
  else
    ( nohup "$@" ) >"$log" 2>&1 &
  fi
  SPAWNED_PID=$!
  return 0
}

start_async() {
  local cmd="$1"
  shift
  if ! ensure_dirs; then
    err "无法创建任务目录: $JOBS_DIR（请检查 ~/.config 权限）"
    return 1
  fi
  if [ -z "$SCRIPT_PATH" ] || [ ! -f "$SCRIPT_PATH" ]; then
    err "无法定位脚本文件，--async 不可用"
    return 1
  fi
  local id="j$(now_epoch)" n=1
  while [ -e "$JOBS_DIR/$id.state" ]; do
    id="j$(now_epoch)-$n"
    n=$((n + 1))
  done
  local log="$JOBS_DIR/$id.log"
  local argsdesc="$cmd" _a
  for _a in "$@"; do
    argsdesc="$argsdesc $(redact_userinfo "$_a")"
  done
  argsdesc="${argsdesc//$'\n'/ }"
  argsdesc="${argsdesc//$'\r'/ }"
  {
    printf 'state=running\n'
    printf 'op=%s\n' "$cmd"
    printf 'args=%s\n' "$argsdesc"
    printf 'start=%s\n' "$(now_epoch)"
  } > "$JOBS_DIR/$id.state"
  : > "$log"
  local -a child=(bash "$SCRIPT_PATH" __run "$id" "$cmd" -- "$@")
  spawn_detached "$log" "${child[@]}"
  printf '%s\n' "$SPAWNED_PID" > "$JOBS_DIR/$id.pid" 2>/dev/null || true
  ok "已启动后台任务 ${id}（${cmd}）"
  info "查看进度: gh-cn job $id --follow"
  return 0
}

# ---------------------------------------------------------------------------
# 命令：clone / pull / fetch / ls-remote
# ---------------------------------------------------------------------------
opt_takes_value() {
  case "${1:-}" in
    -o|--origin|-b|--branch|-u|--upload-pack|--depth|--reference|--reference-if-able|--separate-git-dir|-c|--config|--template|--shallow-since|--shallow-exclude|--filter|--server-option|-j|--jobs|--bundle-uri|--revision)
      return 0 ;;
  esac
  return 1
}

parse_positionals() {
  POSITIONALS=()
  local endopts=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    if [ "$endopts" = 0 ]; then
      case "$a" in
        --) endopts=1; shift; continue ;;
        --*=*) shift; continue ;;
        --*)
          if opt_takes_value "$a"; then
            if [ "$#" -ge 2 ]; then shift 2; else shift; fi
          else
            shift
          fi
          continue
          ;;
        -?*)
          case "$a" in
            -o|-b|-u|-c|-j)
              if [ "$#" -ge 2 ]; then shift 2; else shift; fi
              continue
              ;;
          esac
          shift
          continue
          ;;
      esac
    fi
    POSITIONALS+=("$a")
    shift
  done
  return 0
}

find_arg_index() {
  local want="${1:-}" i=0
  while [ "$i" -lt "${#GIT_ARGS[@]}" ]; do
    if [ "${GIT_ARGS[$i]}" = "$want" ]; then
      printf '%s' "$i"
      return 0
    fi
    i=$((i + 1))
  done
  printf '%s' -1
  return 1
}

derive_clone_dir() {
  local repo="$1" name a
  shift
  name="$(repo_dir_name "$repo")"
  for a in "$@"; do
    case "$a" in
      --bare|--mirror) name="${name}.git" ;;
    esac
  done
  printf '%s' "$name"
}

parse_common_flags() {
  NEED_HELP=0
  OPT_ASYNC=0
  OPT_ROUTE=""
  OPT_IP=""
  OPT_PROGRESS=""
  OPT_NOCACHE=0
  OPT_DRY=0
  GIT_ARGS=()
  local a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --async) OPT_ASYNC=1; shift ;;
      --route)
        if [ "$#" -lt 2 ]; then err "--route 需要一个值（auto|direct|mirror）"; exit 2; fi
        OPT_ROUTE="$2"; shift 2
        ;;
      --route=*) OPT_ROUTE="${a#--route=}"; shift ;;
      --ip)
        if [ "$#" -lt 2 ]; then err "--ip 需要一个 IPv4 地址"; exit 2; fi
        OPT_IP="$2"; shift 2
        ;;
      --ip=*) OPT_IP="${a#--ip=}"; shift ;;
      --progress) OPT_PROGRESS=1; shift ;;
      --no-progress) OPT_PROGRESS=0; shift ;;
      --no-cache) OPT_NOCACHE=1; shift ;;
      --dry-run) OPT_DRY=1; shift ;;
      -h|--help) NEED_HELP=1; shift ;;
      --)
        shift
        while [ "$#" -gt 0 ]; do GIT_ARGS+=("$1"); shift; done
        ;;
      *) GIT_ARGS+=("$a"); shift ;;
    esac
  done
  case "$OPT_ROUTE" in
    ""|auto|direct|mirror) ;;
    *) err "无效的 --route 值: ${OPT_ROUTE}（可选 auto|direct|mirror）"; exit 2 ;;
  esac
  if [ -n "$OPT_IP" ]; then
    if ! is_ipv4 "$OPT_IP"; then
      err "--ip 需要合法的 IPv4 地址: $OPT_IP"
      exit 2
    fi
  fi
  return 0
}

cmd_clone() {
  parse_common_flags "$@"
  if [ "$NEED_HELP" = 1 ]; then
    usage_clone
    return 0
  fi
  if [ "${#GIT_ARGS[@]}" -eq 0 ]; then
    err "缺少仓库 URL"
    usage_clone >&2
    return 2
  fi
  parse_positionals "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"
  if [ "${#POSITIONALS[@]}" -eq 0 ]; then
    err "缺少仓库 URL"
    usage_clone >&2
    return 2
  fi
  local url="${POSITIONALS[0]}"
  if ! looks_like_url "$url"; then
    err "无法识别的仓库 URL: $url"
    usage_clone >&2
    return 2
  fi

  if ! is_github_url "$url"; then
    if [ "$OPT_DRY" = 1 ]; then
      info "非 GitHub 远端，将透传原生 git clone"
      return 0
    fi
    info "非 GitHub 远端，透传原生 git clone"
    git clone "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"
    return $?
  fi

  REPO_PATH="$(github_repo_path "$url")" || {
    err "无法解析 GitHub 仓库路径: $url"
    return 1
  }
  TARGET_URL="$url"
  URL_ARG_IDX="$(find_arg_index "$url")" || URL_ARG_IDX=-1

  CLONE_DIR=""
  if [ "${#POSITIONALS[@]}" -ge 2 ]; then
    CLONE_DIR="${POSITIONALS[1]}"
  else
    CLONE_DIR="$(derive_clone_dir "$REPO_PATH" "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}")"
  fi
  CLONE_DIR_PREEXISTED=0
  if [ -n "$CLONE_DIR" ] && [ -e "$CLONE_DIR" ]; then
    CLONE_DIR_PREEXISTED=1
    local content=""
    content="$(ls -A "$CLONE_DIR" 2>/dev/null)" || content=""
    if [ -f "$CLONE_DIR/.git" ] || [ -d "$CLONE_DIR/.git" ]; then
      :
    elif [ -n "$content" ]; then
      err "目标目录已存在且非空: $CLONE_DIR"
      return 1
    fi
  fi

  routed_dispatch clone
  return $?
}

cmd_relay() {
  local op="$1"
  shift
  parse_common_flags "$@"
  if [ "$NEED_HELP" = 1 ]; then
    usage_for "$op"
    return 0
  fi

  local i a found=0
  TARGET_URL=""
  URL_ARG_IDX=-1
  REPO_PATH=""
  i=0
  while [ "$i" -lt "${#GIT_ARGS[@]}" ]; do
    a="${GIT_ARGS[$i]}"
    if is_github_url "$a"; then
      TARGET_URL="$a"
      URL_ARG_IDX="$i"
      found=1
      break
    fi
    i=$((i + 1))
  done

  if [ "$found" = 0 ]; then
    TARGET_URL="$(origin_url)"
    if [ -n "$TARGET_URL" ] && is_github_url "$TARGET_URL"; then
      found=1
    else
      found=0
    fi
  fi

  if [ "$found" = 0 ]; then
    if [ "$OPT_DRY" = 1 ]; then
      info "非 GitHub 远端，将透传原生 git $op"
      return 0
    fi
    info "非 GitHub 远端，透传原生 git $op"
    git "$op" "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"
    return $?
  fi

  REPO_PATH="$(github_repo_path "$TARGET_URL")" || {
    err "无法解析 GitHub 仓库路径: $TARGET_URL"
    return 1
  }
  routed_dispatch "$op"
  return $?
}

# ---------------------------------------------------------------------------
# 命令：push
# ---------------------------------------------------------------------------
push_first_positional() {
  local endopts=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    if [ "$endopts" = 0 ]; then
      case "$a" in
        --) endopts=1; shift; continue ;;
        --*=*|-?*=*) shift; continue ;;
        --*)
          case "$a" in
            --push-option|--receive-pack|--exec|--repo)
              if [ "$#" -ge 2 ]; then shift 2; else shift; fi
              continue
              ;;
          esac
          shift
          continue
          ;;
        -?*)
          case "$a" in
            -o)
              if [ "$#" -ge 2 ]; then shift 2; else shift; fi
              continue
              ;;
          esac
          shift
          continue
          ;;
      esac
    fi
    printf '%s' "$a"
    return 0
  done
  return 1
}

cmd_push() {
  local want_help=0
  OPT_NOCACHE=0
  OPT_IP=""
  OPT_ASYNC=0
  GIT_ARGS=()
  local a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      -h|--help) want_help=1; shift ;;
      --async) OPT_ASYNC=1; shift ;;
      --no-cache) OPT_NOCACHE=1; shift ;;
      --ip)
        if [ "$#" -lt 2 ]; then err "--ip 需要一个 IPv4 地址"; exit 2; fi
        OPT_IP="$2"; shift 2
        ;;
      --ip=*) OPT_IP="${a#--ip=}"; shift ;;
      --)
        shift
        while [ "$#" -gt 0 ]; do GIT_ARGS+=("$1"); shift; done
        ;;
      *) GIT_ARGS+=("$a"); shift ;;
    esac
  done
  if [ "$want_help" = 1 ]; then
    usage_push
    return 0
  fi
  if ! in_git_repo; then
    err "当前目录不是 git 仓库"
    return 1
  fi

  local remote_arg=""
  remote_arg="$(push_first_positional "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}")" || remote_arg=""
  local remote_url=""
  if [ -z "$remote_arg" ]; then
    remote_url="$(origin_url)"
    if [ -z "$remote_url" ]; then
      err "当前仓库没有可用的 remote（origin 未配置）"
      return 1
    fi
  elif looks_like_url "$remote_arg"; then
    remote_url="$remote_arg"
  else
    remote_url="$(git remote get-url "$remote_arg" 2>/dev/null)" || remote_url=""
    if [ -z "$remote_url" ]; then
      err "未找到 remote: $remote_arg"
      return 1
    fi
  fi

  if ! is_github_url "$remote_url"; then
    info "非 GitHub 远端，透传原生 git push"
    git push "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"
    return $?
  fi

  local policy=""
  policy="$(config_get push_policy)" || policy="$DEFAULT_PUSH_POLICY"
  if [ "$policy" = "deny" ]; then
    err "当前为 deny 模式（push_policy=deny），已拒绝向 github 远端推送"
    info "这是合规模式的设计行为，零网络动作、不做任何降级尝试"
    info "个人设备如需推送: gh-cn config set push_policy allow"
    return 1
  fi

  case "$remote_url" in
    http://*|https://*)
      ;;
    *)
      info "SSH 远端，直接走直连推送（永不经过镜像）"
      git push "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"
      return $?
      ;;
  esac

  local live="" use_cache=1
  if [ "$OPT_NOCACHE" = 1 ]; then
    use_cache=0
  fi
  if [ -n "$OPT_IP" ]; then
    if probe_ip "$OPT_IP"; then
      live="$OPT_IP"
    else
      err "指定 IP $OPT_IP 未通过 git 协议校验，拒绝执行"
      return 1
    fi
  else
    if ! live="$(get_live_ips "$use_cache")"; then
      live=""
    fi
  fi
  if [ -z "$live" ]; then
    err "无可用直连 IP，无法推送（push 永不走镜像）"
    info "可稍后重试，或执行 gh-cn hosts update / gh-cn probe 检查直连窗口"
    return 1
  fi

  local ip
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    info "直连推送尝试: $ip"
    if git -c "http.curloptResolve=github.com:443:$ip" \
      -c "http.lowSpeedLimit=1000" -c "http.lowSpeedTime=45" \
      push "${GIT_ARGS[@]+"${GIT_ARGS[@]}"}"; then
      ok "完成（直连推送 ${ip}）"
      return 0
    fi
    warn "直连 $ip 推送失败，切换下一条路由"
  done <<EOF
$live
EOF

  err "推送失败"
  return 1
}

# ---------------------------------------------------------------------------
# 命令：probe
# ---------------------------------------------------------------------------
cmd_probe() {
  local json=0 nocache=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --json) json=1; shift ;;
      --no-cache) nocache=1; shift ;;
      -h|--help) usage_probe; return 0 ;;
      *) err "未知参数: $a"; usage_probe >&2; return 2 ;;
    esac
  done
  local ips="" cached=0 use_cache=1
  if [ "$nocache" = 1 ]; then
    use_cache=0
  fi
  if [ "$use_cache" = 1 ]; then
    if ips="$(read_cache 2>/dev/null)"; then
      cached=1
    fi
  fi
  if [ "$cached" = 0 ]; then
    info "协议级探测中（并行，超时 ${PROBE_TIMEOUT}s/个）..."
    ips="$(probe_all_live 2>/dev/null)" || ips=""
    cache_write "$ips"
  else
    info "使用 5 分钟内的探测缓存（--no-cache 可强制刷新）"
  fi

  local list="" ip sep=""
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    list="${list}${sep}\"${ip}\""
    sep=","
  done <<EOF
$ips
EOF

  if [ "$json" = 1 ]; then
    printf '{"live":[%s],"ttl":%s}\n' "$list" "$TTL"
    if [ -z "$ips" ]; then
      return 1
    fi
    return 0
  fi

  if [ -n "$ips" ]; then
    section "真实可用直连 IP"
    while IFS= read -r ip; do
      [ -n "$ip" ] || continue
      ok "$ip"
    done <<EOF
$ips
EOF
    info "缓存文件: ${IPCACHE}（TTL ${TTL}s）"
    return 0
  fi

  warn "未发现可用的协议级直连 IP"
  info "公开仓库可临时走镜像: gh-cn clone --route=mirror <url>"
  info "私有仓库请稍后重试（凭据不可过公网镜像，不会自动降级到镜像）"
  info "也可执行 gh-cn hosts update 写入校验过的 hosts 后重试"
  return 1
}

# ---------------------------------------------------------------------------
# 命令：doctor
# ---------------------------------------------------------------------------
cmd_doctor() {
  local a
  for a in "$@"; do
    case "$a" in
      -h|--help) usage_doctor; return 0 ;;
      *) err "未知参数: $a"; usage_doctor >&2; return 2 ;;
    esac
  done

  section "gh-cn doctor — 深度诊断"
  info "bash ${BASH_VERSION:-unknown} / git ${GIT_VERSION:-unknown} / curl ${CURL_VERSION:-unknown}"

  section "1. HTTPS 直连"
  local code="" https_ok=0
  code="$(curl -sS -m 10 -o /dev/null -w '%{http_code}' https://github.com 2>/dev/null)" || code="000"
  case "$code" in
    2??|3??)
      ok "https://github.com 可达（HTTP ${code}）"
      https_ok=1
      ;;
    *)
      warn "https://github.com 不可达（HTTP ${code}）"
      ;;
  esac
  info "说明：HTTPS 可达 ≠ git 协议可用，最终以协议级探活为准"

  section "2. 真实可用直连 IP（协议级）"
  local ips="" ip count=0
  ips="$(probe_all_live 2>/dev/null)" || ips=""
  cache_write "$ips"
  while IFS= read -r ip; do
    [ -n "$ip" ] || continue
    count=$((count + 1))
    ok "$ip"
  done <<EOF
$ips
EOF
  if [ "$count" -eq 0 ]; then
    warn "无可用直连 IP（中间设备可能伪造了 HTTP 200）"
  else
    info "共 $count 个可用直连 IP"
  fi
  if [ "$DIRECT_RESOLVE_SUPPORTED" = 0 ]; then
    warn "git ${GIT_VERSION} < 2.37，直连将依赖系统 DNS/hosts，http.curloptResolve 不生效"
  fi

  section "3. 配置镜像可用性"
  MIRROR_BASE="$(config_get mirror_base)" || MIRROR_BASE="$DEFAULT_MIRROR_BASE"
  case "$MIRROR_BASE" in
    */) ;;
    *) MIRROR_BASE="$MIRROR_BASE/" ;;
  esac
  local mirror_ok=0
  info "镜像前缀: $MIRROR_BASE"
  if mirror_repo_available "octocat/Hello-World.git"; then
    ok "镜像对该公开仓库返回 HTTP 200（未认证即可访问）"
    mirror_ok=1
  else
    warn "镜像不可用或返回非 200（私有仓库同样会得到非 200，属预期）"
  fi

  section "4. 遗留 insteadOf 重写"
  local pairs="" k v n=0
  pairs="$(github_insteadof_pairs)"
  if [ -z "$pairs" ]; then
    ok "未发现指向 github.com 的全局 insteadOf 重写"
  else
    warn "发现全局 insteadOf 重写（可能影响原生 git 行为）:"
    while IFS=$'\t' read -r k v; do
      [ -n "$k" ] || continue
      n=$((n + 1))
      printf '    %s = %s\n' "$k" "$v"
    done <<EOF
$pairs
EOF
    info "可执行 gh-cn disable 清理"
  fi

  section "5. hosts 状态"
  info "$(hosts_status_text)"
  if hosts_has_ghcn || hosts_has_520; then
    info "hosts 仅影响直连解析；gh-cn 路由不依赖 hosts"
  fi

  section "结论"
  if [ "$count" -gt 0 ]; then
    ok "直连可用：clone/pull/fetch 将优先使用活 IP 直连（私有仓库可用）"
  elif [ "$mirror_ok" = 1 ]; then
    warn "走镜像：直连不可用，公开仓库可走镜像；私有仓库需等待直连窗口"
  else
    err "均不可用：直连与镜像都不可用，请检查网络或稍后重试"
  fi
  if [ "$https_ok" = 0 ] && [ "$count" -gt 0 ]; then
    info "注：HTTPS 首页失败但 git 协议可用，以 git 协议结果为准"
  fi
  return 0
}

# ---------------------------------------------------------------------------
# 命令：hosts
# ---------------------------------------------------------------------------
validate_host_entry() {
  local ip="$1" dom="$2" code=""
  if [ "$dom" = "github.com" ]; then
    if probe_ip "$ip"; then return 0; fi
    return 1
  fi
  code="$(curl -sS -m 5 --resolve "$dom:443:$ip" -o /dev/null -w '%{http_code}' "https://$dom/" 2>/dev/null)" || code="000"
  if [ "$code" = "000" ] || [ -z "$code" ]; then
    return 1
  fi
  return 0
}

cmd_hosts_update() {
  local dry=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --dry-run) dry=1; shift ;;
      -h|--help) usage_hosts_update; return 0 ;;
      *) err "未知参数: $a"; usage_hosts_update >&2; return 2 ;;
    esac
  done

  info "拉取 GitHub520 列表: $HOSTS520_URL"
  local list=""
  list="$(curl -sS -m 15 "$HOSTS520_URL" 2>/dev/null)" || list=""
  if [ -z "$list" ]; then
    err "拉取 GitHub520 列表失败（网络不可达或返回为空）"
    return 1
  fi

  local tmpd=""
  tmpd="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-hosts.XXXXXX" 2>/dev/null)" || {
    err "无法创建临时目录"
    return 1
  }
  : > "$tmpd/all"

  local line ip dom
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    set -- $line
    [ "$#" -ge 2 ] || continue
    ip="$1"
    dom="$2"
    is_ipv4 "$ip" || continue
    case "$dom" in
      *[!A-Za-z0-9.-]*) continue ;;
    esac
    printf '%s %s\n' "$ip" "$dom" >> "$tmpd/all"
  done <<EOF
$list
EOF

  # 域名去重（保留首个）
  : > "$tmpd/uniq"
  local seen=" " found_dom
  while IFS=' ' read -r ip dom; do
    [ -n "${ip:-}" ] || continue
    case "$seen" in
      *" $dom "*)
        info "跳过重复域名: ${dom}（保留首个条目）"
        continue
        ;;
    esac
    seen="$seen$dom "
    printf '%s %s\n' "$ip" "$dom" >> "$tmpd/uniq"
  done < "$tmpd/all"

  local total=0
  total="$(wc -l < "$tmpd/uniq" 2>/dev/null)" || total=0
  total="${total// /}"
  case "$total" in
    ''|*[!0-9]*) total=0 ;;
  esac
  info "共 $total 条候选，逐条校验中（并行）..."

  local i=0
  while IFS=' ' read -r ip dom; do
    [ -n "${ip:-}" ] || continue
    i=$((i + 1))
    (
      if validate_host_entry "$ip" "$dom"; then
        : > "$tmpd/$i.ok"
      fi
    ) &
  done < "$tmpd/uniq"
  wait || true

  : > "$tmpd/valid"
  : > "$tmpd/invalid"
  local idx=0
  while IFS=' ' read -r ip dom; do
    [ -n "${ip:-}" ] || continue
    idx=$((idx + 1))
    if [ -f "$tmpd/$idx.ok" ]; then
      printf '%s %s\n' "$ip" "$dom" >> "$tmpd/valid"
    else
      printf '%s %s\n' "$ip" "$dom" >> "$tmpd/invalid"
    fi
  done < "$tmpd/uniq"

  local ok_count=0 bad_count=0
  ok_count="$(wc -l < "$tmpd/valid" 2>/dev/null)" || ok_count=0
  ok_count="${ok_count// /}"
  case "$ok_count" in ''|*[!0-9]*) ok_count=0 ;; esac
  bad_count="$(wc -l < "$tmpd/invalid" 2>/dev/null)" || bad_count=0
  bad_count="${bad_count// /}"
  case "$bad_count" in ''|*[!0-9]*) bad_count=0 ;; esac

  if [ "$bad_count" -gt 0 ]; then
    warn "校验未通过、已剔除的条目（$bad_count 条）:"
    while IFS=' ' read -r ip dom; do
      [ -n "${ip:-}" ] || continue
      printf '    %s %s\n' "$ip" "$dom"
    done < "$tmpd/invalid"
  fi

  if [ "$ok_count" -eq 0 ]; then
    err "没有任何条目通过校验，不写入 hosts"
    rm -f "$tmpd"/* 2>/dev/null || true
    rmdir "$tmpd" 2>/dev/null || true
    return 1
  fi

  local blockfile="$tmpd/block"
  {
    printf '# === gh-cn BEGIN ===\n'
    printf '# generated by gh-cn at %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf '# 条目均经过逐条校验；gh-cn hosts restore 可还原\n'
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      printf '%s\n' "$line"
    done < "$tmpd/valid"
    printf '# === gh-cn END ===\n'
  } > "$blockfile"

  if [ "$dry" = 1 ]; then
    section "hosts 预览块（--dry-run，未写入 ${HOSTS_FILE}）"
    while IFS= read -r line || [ -n "$line" ]; do
      printf '%s\n' "$line"
    done < "$blockfile"
    info "通过校验 $ok_count 条，剔除 $bad_count 条"
    rm -f "$tmpd"/* 2>/dev/null || true
    rmdir "$tmpd" 2>/dev/null || true
    return 0
  fi

  if ! sudo_ready; then
    err "写入 $HOSTS_FILE 需要 sudo 权限，当前无法非交互使用 sudo"
    info "请在您自己的终端中执行: sudo gh-cn hosts update"
    rm -f "$tmpd"/* 2>/dev/null || true
    rmdir "$tmpd" 2>/dev/null || true
    return 1
  fi

  if ! ensure_dirs; then
    err "无法创建备份目录: $CONFIG_DIR"
    rm -f "$tmpd"/* 2>/dev/null || true
    rmdir "$tmpd" 2>/dev/null || true
    return 1
  fi
  if ! cp -p "$HOSTS_FILE" "$HOSTS_BACKUP" 2>/dev/null; then
    err "备份 $HOSTS_FILE 失败，已中止写入"
    rm -f "$tmpd"/* 2>/dev/null || true
    rmdir "$tmpd" 2>/dev/null || true
    return 1
  fi
  ok "已备份到 $HOSTS_BACKUP"

  local merged="$tmpd/hosts.new"
  {
    filter_existing_hosts
    printf '\n'
    cat "$blockfile"
  } > "$merged"

  if sudo tee "$HOSTS_FILE" < "$merged" >/dev/null 2>&1; then
    ok "已写入 gh-cn 管理块（$ok_count 条校验通过的记录）"
  else
    err "写入 $HOSTS_FILE 失败"
    rm -f "$tmpd"/* 2>/dev/null || true
    rmdir "$tmpd" 2>/dev/null || true
    return 1
  fi

  rm -f "$tmpd"/* 2>/dev/null || true
  rmdir "$tmpd" 2>/dev/null || true
  return 0
}

cmd_hosts_restore() {
  local a
  for a in "$@"; do
    case "$a" in
      -h|--help) usage_hosts_restore; return 0 ;;
      *) err "未知参数: $a"; usage_hosts_restore >&2; return 2 ;;
    esac
  done
  if [ ! -f "$HOSTS_BACKUP" ]; then
    err "未找到 hosts 备份: $HOSTS_BACKUP"
    info "请先执行 gh-cn hosts update（写入前会自动备份）"
    return 1
  fi
  if ! sudo_ready; then
    err "还原 $HOSTS_FILE 需要 sudo 权限，当前无法非交互使用 sudo"
    info "请在您自己的终端中执行: sudo gh-cn hosts restore"
    return 1
  fi
  if sudo tee "$HOSTS_FILE" < "$HOSTS_BACKUP" >/dev/null 2>&1; then
    ok "已从备份还原 $HOSTS_FILE"
    return 0
  fi
  err "还原 $HOSTS_FILE 失败"
  return 1
}

cmd_hosts() {
  local sub="${1:-}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$sub" in
    update) cmd_hosts_update "$@" ;;
    restore) cmd_hosts_restore "$@" ;;
    -h|--help) usage_hosts; return 0 ;;
    "") usage_hosts >&2; return 2 ;;
    *) err "未知子命令: hosts $sub"; usage_hosts >&2; return 2 ;;
  esac
}

# ---------------------------------------------------------------------------
# 命令：setup / status / disable
# ---------------------------------------------------------------------------
cmd_setup() {
  local a
  for a in "$@"; do
    case "$a" in
      -h|--help) usage_setup; return 0 ;;
      *) err "未知参数: $a"; usage_setup >&2; return 2 ;;
    esac
  done

  section "1/4 环境与配置目录"
  if ! ensure_dirs; then
    err "无法创建配置目录: $CONFIG_DIR（请检查权限）"
    return 1
  fi
  ok "配置目录: $CONFIG_DIR"

  section "2/4 强制刷新 IP 探测"
  local ips=""
  ips="$(probe_all_live 2>/dev/null)" || ips=""
  cache_write "$ips"
  if [ -n "$ips" ]; then
    local joined="" ip
    while IFS= read -r ip; do
      [ -n "$ip" ] || continue
      joined="${joined}${joined:+ }$ip"
    done <<EOF
$ips
EOF
    ok "可用直连 IP: $joined"
  else
    warn "当前无可用的协议级直连 IP"
  fi

  section "3/4 尽力写入 hosts"
  if sudo_ready; then
    if cmd_hosts_update; then
      ok "hosts 已更新"
    else
      warn "hosts 更新失败，可稍后手动重试"
    fi
  else
    info "未检测到可非交互使用的 sudo，已跳过自动写入 hosts"
    info "请在您自己的终端执行: sudo gh-cn hosts update"
  fi

  section "4/4 写入默认配置并运行诊断"
  if ! ensure_default_config; then
    err "写入默认配置失败: $CONFIG_FILE"
    return 1
  fi
  info "route=$(config_get route)  mirror_base=$(config_get mirror_base)  push_policy=$(config_get push_policy)"
  cmd_doctor
  return 0
}

cmd_status() {
  local json=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --json) json=1; shift ;;
      -h|--help) usage_status; return 0 ;;
      *) err "未知参数: $a"; usage_status >&2; return 2 ;;
    esac
  done

  local route mirror ips ip running=0 total=0
  route="$(config_get route)" || route="$DEFAULT_ROUTE"
  mirror="$(config_get mirror_base)" || mirror="$DEFAULT_MIRROR_BASE"
  ips="$(read_cache 2>/dev/null)" || ips=""

  local f st
  local -a files=()
  for f in "$JOBS_DIR"/*.state; do
    [ -e "$f" ] || continue
    files+=("$f")
  done
  local i=0
  while [ "$i" -lt "${#files[@]}" ]; do
    f="${files[$i]}"
    st="$(job_state_field "$f" state)" || st=""
    total=$((total + 1))
    if [ "$st" = "running" ]; then
      running=$((running + 1))
    fi
    i=$((i + 1))
  done

  if [ "$json" = 1 ]; then
    local list="" sep=""
    while IFS= read -r ip; do
      [ -n "$ip" ] || continue
      list="${list}${sep}\"${ip}\""
      sep=","
    done <<EOF
$ips
EOF
    printf '{"route":"%s","mirror_base":"%s","cached_ips":[%s],"jobs":%s}\n' \
      "$(json_escape "$route")" "$(json_escape "$mirror")" "$list" "$running"
    return 0
  fi

  section "gh-cn status"
  printf '  路由配置   : %s\n' "$route"
  printf '  镜像前缀   : %s\n' "$mirror"
  if [ -n "$ips" ]; then
    local joined="" ip2
    while IFS= read -r ip2; do
      [ -n "$ip2" ] || continue
      joined="${joined}${joined:+ }$ip2"
    done <<EOF
$ips
EOF
    printf '  缓存活 IP  : %s\n' "$joined"
  else
    printf '  缓存活 IP  : 无（可执行 gh-cn probe 刷新）\n'
  fi
  printf '  hosts 状态 : %s\n' "$(hosts_status_text)"
  printf '  后台任务   : 运行中 %s / 共 %s\n' "$running" "$total"
  printf '  push 策略  : %s\n' "$(config_get push_policy)"
  return 0
}

cmd_disable() {
  local a
  for a in "$@"; do
    case "$a" in
      -h|--help) usage_disable; return 0 ;;
      *) err "未知参数: $a"; usage_disable >&2; return 2 ;;
    esac
  done

  section "1/2 清理全局 insteadOf 重写"
  local pairs="" k v removed=0
  pairs="$(github_insteadof_pairs)"
  if [ -z "$pairs" ]; then
    info "未发现指向 github.com 的全局 insteadOf 重写"
  else
    while IFS=$'\t' read -r k v; do
      [ -n "$k" ] || continue
      if git config --global --unset-all "$k" 2>/dev/null; then
        removed=$((removed + 1))
        ok "已移除: $k = $v"
      else
        warn "移除失败: $k = $v"
      fi
    done <<EOF
$pairs
EOF
  fi

  section "2/2 清理 hosts 管理块"
  if hosts_has_ghcn || hosts_has_520; then
    if sudo_ready; then
      local tmp=""
      tmp="$(mktemp "${TMPDIR:-/tmp}/gh-cn-hosts.XXXXXX" 2>/dev/null)" || tmp=""
      if [ -n "$tmp" ]; then
        ensure_dirs 2>/dev/null || true
        cp -p "$HOSTS_FILE" "$HOSTS_BACKUP" 2>/dev/null || true
        filter_existing_hosts > "$tmp"
        if sudo tee "$HOSTS_FILE" < "$tmp" >/dev/null 2>&1; then
          ok "已移除 hosts 中的 gh-cn / GitHub520 管理块"
        else
          warn "移除 hosts 管理块失败"
        fi
        rm -f "$tmp" 2>/dev/null || true
      fi
    else
      warn "检测到 hosts 管理块，但当前无法非交互使用 sudo"
      info "请在您自己的终端执行: sudo gh-cn disable"
    fi
  else
    info "hosts 中未发现 gh-cn 或 GitHub520 管理块"
  fi

  ok "gh-cn 已禁用（git 与 hosts 环境已尽量还原为原生行为）"
  return 0
}

# ---------------------------------------------------------------------------
# 命令：config / mirror
# ---------------------------------------------------------------------------
cmd_config() {
  local sub="${1:-}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$sub" in
    get)
      case "${1:-}" in
        -h|--help) usage_config; return 0 ;;
      esac
      if [ "$#" -lt 1 ]; then
        err "用法: gh-cn config get <key>"
        return 2
      fi
      if ! config_key_ok "$1"; then
        err "未知配置键: $1"
        info "可用键: route, mirror_base, push_policy"
        return 2
      fi
      config_get "$1"
      printf '\n'
      return 0
      ;;
    set)
      case "${1:-}" in
        -h|--help) usage_config; return 0 ;;
      esac
      if [ "$#" -lt 2 ]; then
        err "用法: gh-cn config set <key> <value>"
        return 2
      fi
      config_set "$1" "$2"
      return $?
      ;;
    list)
      case "${1:-}" in
        -h|--help) usage_config; return 0 ;;
      esac
      local route mirror policy
      route="$(config_get route)"
      mirror="$(config_get mirror_base)"
      policy="$(config_get push_policy)"
      section "配置（${CONFIG_FILE}）"
      printf '  %-14s = %-52s # 通道偏好: auto | direct | mirror\n' "route" "$route"
      printf '  %-14s = %-52s # 镜像前缀 URL\n' "mirror_base" "$mirror"
      printf '  %-14s = %-52s # github 推送策略: allow | deny\n' "push_policy" "$policy"
      info "可用键: route, mirror_base, push_policy"
      info "示例: gh-cn config set route direct"
      return 0
      ;;
    -h|--help)
      usage_config
      return 0
      ;;
    "")
      usage_config >&2
      return 2
      ;;
    *)
      err "未知子命令: config $sub"
      usage_config >&2
      return 2
      ;;
  esac
}

cmd_mirror() {
  local sub="${1:-}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$sub" in
    list)
      local a
      for a in "$@"; do
        case "$a" in
          -h|--help) usage_mirror_list; return 0 ;;
          *) err "未知参数: $a"; return 2 ;;
        esac
      done
      section "内置镜像站参考表（名称 [类型] 前缀 — 备注）"
      printf '  · %s\n' "GH-Proxy 主站 [File] https://gh-proxy.org/https://github.com/ — Cloudflare 全球加速"
      printf '  · %s\n' "GH-Proxy 香港 [File] https://hk.gh-proxy.org/https://github.com/ — 国内线路优化"
      printf '  · %s\n' "GH-Proxy EdgeOne [File] https://edgeone.gh-proxy.org/https://github.com/ — EdgeOne 全球加速"
      printf '  · %s\n' "GH-Proxy Fastly [File] https://cdn.gh-proxy.org/https://github.com/ — Fastly CDN"
      printf '  · %s\n' "GHFast [File] https://ghfast.top/https://github.com/ — GitHub 文件代理加速"
      printf '  · %s\n' "GitClone [Clone] https://gitclone.com/github.com/ — 专注 git clone 加速"
      info "内置列表仅作展示参考，实际路由使用 mirror_base"
      info "当前 mirror_base: $(config_get mirror_base)"
      info "切换示例: gh-cn config set mirror_base https://ghfast.top/https://github.com/"
      return 0
      ;;
    -h|--help)
      usage_mirror
      return 0
      ;;
    "")
      usage_mirror >&2
      return 2
      ;;
    *)
      err "未知子命令: mirror $sub"
      usage_mirror >&2
      return 2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 命令：jobs / job
# ---------------------------------------------------------------------------
cmd_jobs() {
  local json=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --json) json=1; shift ;;
      -h|--help) usage_jobs; return 0 ;;
      *) err "未知参数: $a"; usage_jobs >&2; return 2 ;;
    esac
  done

  local f st op argsdesc el base
  local -a files=()
  for f in "$JOBS_DIR"/*.state; do
    [ -e "$f" ] || continue
    files+=("$f")
  done

  if [ "$json" = 1 ]; then
    printf '['
    local i sep=""
    i=${#files[@]}
    while [ "$i" -gt 0 ]; do
      i=$((i - 1))
      f="${files[$i]}"
      base="${f##*/}"
      base="${base%.state}"
      st="$(job_state_field "$f" state)" || st=""
      op="$(job_state_field "$f" op)" || op=""
      argsdesc="$(job_state_field "$f" args)" || argsdesc=""
      el="$(job_elapsed "$f")"
      printf '%s{"id":"%s","state":"%s","op":"%s","args":"%s","elapsed":"%s"}' \
        "$sep" "$(json_escape "$base")" "$(json_escape "$st")" \
        "$(json_escape "$op")" "$(json_escape "$argsdesc")" "$(json_escape "$el")"
      sep=","
    done
    printf ']\n'
    return 0
  fi

  if [ "${#files[@]}" -eq 0 ]; then
    info "暂无后台任务（--async 可把 git 操作转入后台）"
    return 0
  fi

  section "后台任务"
  printf '  %-14s %-10s %-8s %s\n' "任务ID" "状态" "耗时s" "内容"
  local i=${#files[@]}
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    f="${files[$i]}"
    base="${f##*/}"
    base="${base%.state}"
    st="$(job_state_field "$f" state)" || st=""
    op="$(job_state_field "$f" op)" || op=""
    argsdesc="$(job_state_field "$f" args)" || argsdesc=""
    el="$(job_elapsed "$f")"
    printf '  %-14s %-10s %-8s %s\n' "$base" "$st" "$el" "$op $argsdesc"
  done
  info "查看详情: gh-cn job <id>；跟踪: gh-cn job <id> --follow"
  return 0
}

cmd_job_cancel() {
  local id="${1:-}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$id" in
    -h|--help) usage_job; return 0 ;;
  esac
  if [ -z "$id" ]; then
    err "用法: gh-cn job cancel <id>"
    return 2
  fi
  local f="$JOBS_DIR/$id.state"
  if [ ! -f "$f" ]; then
    err "任务不存在: $id"
    return 1
  fi
  local st=""
  st="$(job_state_field "$f" state)" || st=""
  if [ "$st" != "running" ]; then
    warn "任务已结束（${st}），无需取消"
    return 0
  fi
  local pid=""
  if [ -f "$JOBS_DIR/$id.pid" ]; then
    pid="$(cat "$JOBS_DIR/$id.pid" 2>/dev/null)" || pid=""
  fi
  case "$pid" in
    ''|*[!0-9]*) pid="" ;;
  esac
  if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
    warn "进程已不在，请以 gh-cn job $id 的状态为准"
    return 0
  fi
  : > "$JOBS_DIR/$id.cancel"
  kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  sleep 1
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  fi
  local start now elapsed tmp
  start="$(job_state_field "$f" start)" || start=""
  case "$start" in
    ''|*[!0-9]*) start="$(now_epoch)" ;;
  esac
  now="$(now_epoch)"
  elapsed=$((now - start))
  if [ "$elapsed" -lt 0 ]; then elapsed=0; fi
  tmp="$f.tmp.$$"
  {
    printf 'state=cancelled\n'
    printf 'op=%s\n' "$(job_state_field "$f" op)"
    printf 'args=%s\n' "$(job_state_field "$f" args)"
    printf 'start=%s\n' "$start"
    printf 'end=%s\n' "$now"
    printf 'elapsed=%s\n' "$elapsed"
  } > "$tmp" 2>/dev/null || true
  mv "$tmp" "$f" 2>/dev/null || true
  ok "已取消任务 $id"
  return 0
}

cmd_job_show() {
  local id="$1" follow="$2"
  local f="$JOBS_DIR/$id.state"
  local log="$JOBS_DIR/$id.log"
  local st op argsdesc start end el
  st="$(job_state_field "$f" state)" || st=""
  op="$(job_state_field "$f" op)" || op=""
  argsdesc="$(job_state_field "$f" args)" || argsdesc=""
  start="$(job_state_field "$f" start)" || start=""
  end="$(job_state_field "$f" end)" || end=""
  el="$(job_elapsed "$f")"

  section "任务 $id"
  printf '  状态   : %s\n' "$st"
  printf '  操作   : %s\n' "$op"
  printf '  参数   : %s\n' "$argsdesc"
  printf '  开始   : %s\n' "$start"
  if [ -n "$end" ]; then
    printf '  结束   : %s\n' "$end"
  fi
  printf '  耗时   : %ss\n' "$el"
  printf '  日志   : %s\n' "$log"

  printf '\n%s日志尾部 40 行%s\n' "$C_BOLD" "$C_RESET"
  if [ -f "$log" ]; then
    tail -n 40 "$log" 2>/dev/null || true
  else
    info "日志文件尚不存在"
  fi

  if [ "$follow" = 1 ]; then
    local offset=0 size=0 newsize
    if [ -f "$log" ]; then
      size="$(wc -c < "$log" 2>/dev/null)" || size=0
    fi
    size="${size// /}"
    case "$size" in
      ''|*[!0-9]*) size=0 ;;
    esac
    offset="$size"
    printf '\n%s跟踪日志（Ctrl-C 退出）%s\n' "$C_BOLD" "$C_RESET"
    while :; do
      st="$(job_state_field "$f" state)" || st=""
      if [ "$st" != "running" ]; then
        break
      fi
      sleep 1
      if [ -f "$log" ]; then
        size="$(wc -c < "$log" 2>/dev/null)" || size=0
        size="${size// /}"
        case "$size" in
          ''|*[!0-9]*) size=0 ;;
        esac
        if [ "$size" -gt "$offset" ]; then
          newsize="$size"
          tail -c +$((offset + 1)) "$log" 2>/dev/null | head -c $((newsize - offset)) || true
          offset="$newsize"
        fi
      fi
    done
    st="$(job_state_field "$f" state)" || st=""
    ok "任务结束: ${st}（耗时 $(job_elapsed "$f")s）"
    return 0
  fi
  return 0
}

cmd_job() {
  local id="" follow=0 a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      -h|--help) usage_job; return 0 ;;
      --follow|-f) follow=1; shift ;;
      cancel)
        shift
        cmd_job_cancel "$@"
        return $?
        ;;
      -*)
        err "未知参数: $a"
        usage_job >&2
        return 2
        ;;
      *)
        if [ -n "$id" ]; then
          err "多余参数: $a"
          return 2
        fi
        id="$a"
        shift
        ;;
    esac
  done
  if [ -z "$id" ]; then
    err "缺少任务 ID"
    usage_job >&2
    return 2
  fi
  case "$id" in
    j*) ;;
    *) err "任务不存在: $id"; return 1 ;;
  esac
  if [ ! -f "$JOBS_DIR/$id.state" ]; then
    err "任务不存在: $id"
    return 1
  fi
  cmd_job_show "$id" "$follow"
  return $?
}

# ---------------------------------------------------------------------------
# 帮助文本
# ---------------------------------------------------------------------------
usage_main() {
  cat <<'EOF'
gh-cn v1.0.0 — GitHub 中国网络加速 CLI（智能路由包装原生 git）

用法:
  gh-cn <命令> [参数]

命令:
  clone <url> [目录] [git 参数]   智能路由克隆（直连活 IP → 公开仓库镜像，失败自动换路）
  pull [参数]                     智能路由拉取当前仓库
  fetch [参数]                    智能路由抓取当前仓库
  ls-remote [url] [参数]          智能路由列举远端引用（不输出进度）
  push [remote] [参数]            按 push_policy 推送（仅直连，永不镜像）
  probe [--json] [--no-cache]     协议级探测可用直连 IP（缓存 300s）
  doctor                          深度诊断（HTTPS / 探活 / 镜像 / 遗留 insteadOf / hosts）
  hosts update [--dry-run]        拉取 GitHub520 列表，逐条校验后写入 /etc/hosts（需 sudo）
  hosts restore                   从备份还原 /etc/hosts（需 sudo）
  setup                           非交互初始化：强刷探测 + 尽力写 hosts + 默认配置 + doctor
  status [--json]                 速览路由、镜像、缓存活 IP、hosts 状态、后台任务数
  disable                         清理 github insteadOf 重写与 hosts 管理块
  config get <key>                读取配置
  config set <key> <value>        写入配置
  config list                     列出全部配置键与取值说明
  mirror list                     输出内置镜像站参考表
  jobs [--json]                   后台任务列表
  job <id> [--follow]             任务状态 + 日志尾部 40 行；--follow 跟踪到结束
  job cancel <id>                 取消任务
  version                         显示版本（等同 -v）
  help                            显示本帮助

通用 flags（clone / pull / fetch / ls-remote）:
  --async                      后台执行，完成后桌面通知
  --route=auto|direct|mirror   本次强制通道（缺省读 config route）
  --ip <ip>                    钉死直连 IP（执行前仍做协议校验）
  --progress / --no-progress   进度开关（默认开，管道下也保持输出）
  --no-cache                   跳过读取探测缓存（探测结果仍回写）
  --dry-run                    仅打印路由计划，不执行任何 git 网络动作
  -h, --help                   查看帮助

示例:
  gh-cn clone https://github.com/octocat/Hello-World.git
  gh-cn clone --async --depth 1 https://github.com/octocat/Hello-World.git /tmp/hello
  gh-cn fetch --route=mirror
  gh-cn probe --json
  gh-cn push origin main

说明:
  push 永不经过镜像；私有仓库凭据不会发往任何第三方镜像。
  非 GitHub 远端自动透传原生 git，行为不受影响。
EOF
}

usage_for() {
  case "${1:-}" in
    clone) usage_clone ;;
    pull) usage_pull ;;
    fetch) usage_fetch ;;
    ls-remote) usage_ls_remote ;;
    push) usage_push ;;
    probe) usage_probe ;;
    doctor) usage_doctor ;;
    hosts) usage_hosts ;;
    setup) usage_setup ;;
    status) usage_status ;;
    disable) usage_disable ;;
    config) usage_config ;;
    mirror) usage_mirror ;;
    jobs) usage_jobs ;;
    job) usage_job ;;
    version) printf '用法: gh-cn version\n\n输出当前版本号。\n' ;;
    *) usage_main ;;
  esac
}

usage_clone() {
  cat <<'EOF'
用法: gh-cn clone <url> [目录] [git 参数]

GitHub URL 走智能路由；非 GitHub URL 透传原生 git clone。
克隆后 origin 保持官方 URL（不会被改写为镜像地址）。

选项:
  --async                      后台执行
  --route=auto|direct|mirror   本次强制通道
  --ip <ip>                    钉死直连 IP（执行前协议校验）
  --progress / --no-progress   进度开关
  --no-cache                   跳过探测缓存
  --dry-run                    仅打印路由计划
  -h, --help                   显示本帮助

示例:
  gh-cn clone https://github.com/octocat/Hello-World.git
  gh-cn clone --depth 1 https://github.com/octocat/Hello-World.git /tmp/hello
  gh-cn clone --async https://github.com/octocat/Hello-World.git
EOF
}

usage_pull() {
  cat <<'EOF'
用法: gh-cn pull [git 参数]

当前仓库 origin 为 GitHub 时走智能路由，否则透传原生 git pull。

选项: 同 clone（--async / --route / --ip / --progress / --no-cache / --dry-run / -h）
示例:
  gh-cn pull
  gh-cn pull --rebase
  gh-cn pull --async
EOF
}

usage_fetch() {
  cat <<'EOF'
用法: gh-cn fetch [git 参数]

当前仓库 origin 为 GitHub 时走智能路由，否则透传原生 git fetch。

选项: 同 clone（--async / --route / --ip / --progress / --no-cache / --dry-run / -h）
示例:
  gh-cn fetch
  gh-cn fetch --prune
  gh-cn fetch --route=mirror
EOF
}

usage_ls_remote() {
  cat <<'EOF'
用法: gh-cn ls-remote [url] [git 参数]

与 pull/fetch 相同的路由逻辑，但不输出进度。
未给出 URL 时使用当前仓库 origin。

选项: 同 clone（--async / --route / --ip / --no-cache / --dry-run / -h）
示例:
  gh-cn ls-remote
  gh-cn ls-remote https://github.com/octocat/Hello-World.git
  gh-cn ls-remote --heads
EOF
}

usage_push() {
  cat <<'EOF'
用法: gh-cn push [remote] [git push 参数]

按 push_policy 处理 GitHub 远端：
  allow（默认）: 直连推送（活 IP + http.curloptResolve，失败换路重试），绝不走镜像
  deny         : 直接报错 exit 1，零网络动作（合规模式）

其他远端一律透传原生 git push。
SSH 形式的 GitHub 远端直接走直连（不使用镜像）。

选项:
  --async / --no-cache / --ip <ip> / -h, --help
  其余参数原样透传给 git push

示例:
  gh-cn push
  gh-cn push origin main
  gh-cn push origin --force-with-lease
  gh-cn config set push_policy deny
EOF
}

usage_probe() {
  cat <<'EOF'
用法: gh-cn probe [--json] [--no-cache]

对候选池（/etc/hosts 中 github.com 的 IP + 内置官方前端 IP）并行做
git 协议级探活，只把响应前 60 字节包含 service=git-upload-pack 的 IP
视为真实可用。结果缓存 300 秒。

选项:
  --json      输出 {"live":["ip",...],"ttl":300}
  --no-cache  跳过读取缓存（仍回写）
  -h, --help  显示本帮助

示例:
  gh-cn probe
  gh-cn probe --json
  gh-cn probe --no-cache
EOF
}

usage_doctor() {
  cat <<'EOF'
用法: gh-cn doctor

深度诊断并给出结论：
  1. HTTPS 直连可达性（独立于协议探活）
  2. 真实可用直连 IP（协议级）
  3. 配置镜像的可用性
  4. 遗留的全局 insteadOf 重写
  5. hosts 管理块状态
结论：直连可用 / 走镜像 / 均不可用

示例:
  gh-cn doctor
EOF
}

usage_hosts() {
  cat <<'EOF'
用法: gh-cn hosts <子命令>

子命令:
  update [--dry-run]   拉取 GitHub520 列表，逐条校验后写入 /etc/hosts（需 sudo）
  restore              从 ~/.config/gh-cn/hosts.backup 整体还原（需 sudo）

说明:
  写入前先备份；以 "# === gh-cn BEGIN/END ===" 标记块管理，并清理 GitHub520 遗留块。
  --dry-run 只预览将要写入的块，不修改 /etc/hosts。

示例:
  gh-cn hosts update --dry-run
  sudo gh-cn hosts update
  sudo gh-cn hosts restore
EOF
}

usage_hosts_update() {
  cat <<'EOF'
用法: gh-cn hosts update [--dry-run]

拉取 https://raw.hellogithub.com/hosts，解析 "IP 域名" 行，逐条校验：
  - github.com 条目：git 协议级探活
  - 其他域名：curl --resolve <domain>:443:<ip> 检查 HTTPS 可达（HTTP code ≠ 000）
仅写入校验通过的条目；无任何通过条目时报错且不写入。

选项:
  --dry-run   仅预览 hosts 块
  -h, --help  显示本帮助

示例:
  gh-cn hosts update --dry-run
  sudo gh-cn hosts update
EOF
}

usage_hosts_restore() {
  cat <<'EOF'
用法: gh-cn hosts restore

从 ~/.config/gh-cn/hosts.backup 整体还原 /etc/hosts（需 sudo）。

示例:
  sudo gh-cn hosts restore
EOF
}

usage_setup() {
  cat <<'EOF'
用法: gh-cn setup

非交互初始化：
  1. 创建配置目录并写入默认配置（route=auto）
  2. 强制刷新协议级 IP 探测（写入探测缓存）
  3. 尽力写入 hosts（无 sudo 时提示你在自己的终端执行）
  4. 运行 doctor 给出结论

示例:
  gh-cn setup
EOF
}

usage_status() {
  cat <<'EOF'
用法: gh-cn status [--json]

速览：路由配置、镜像前缀、缓存活 IP、hosts 状态、后台任务数。

选项:
  --json      输出 {"route":"auto","mirror_base":"...","cached_ips":[...],"jobs":<n>}
  -h, --help  显示本帮助

示例:
  gh-cn status
  gh-cn status --json
EOF
}

usage_disable() {
  cat <<'EOF'
用法: gh-cn disable

清理：
  1. 所有指向 https://github.com/ 的全局 insteadOf 重写
  2. /etc/hosts 中的 gh-cn 管理块与 GitHub520 遗留块（需 sudo，否则提示手动执行）

示例:
  gh-cn disable
  sudo gh-cn disable
EOF
}

usage_config() {
  cat <<'EOF'
用法:
  gh-cn config get <key>
  gh-cn config set <key> <value>
  gh-cn config list

可用键:
  route         auto | direct | mirror         通道偏好（默认 auto）
  mirror_base   镜像前缀 URL                   实际镜像路由使用的前缀
  push_policy   allow | deny                   github 远端推送策略（默认 allow）

示例:
  gh-cn config list
  gh-cn config get route
  gh-cn config set route direct
  gh-cn config set mirror_base https://ghfast.top/https://github.com/
  gh-cn config set push_policy deny
EOF
}

usage_mirror() {
  cat <<'EOF'
用法: gh-cn mirror list

输出内置镜像站参考表（名称/类型/前缀/备注），并注明实际路由使用 mirror_base。

示例:
  gh-cn mirror list
EOF
}

usage_mirror_list() {
  cat <<'EOF'
用法: gh-cn mirror list

输出内置镜像站参考表。内置列表仅作展示参考，实际路由使用配置项 mirror_base。

示例:
  gh-cn mirror list
EOF
}

usage_jobs() {
  cat <<'EOF'
用法: gh-cn jobs [--json]

列出后台任务：任务ID / 状态 / 耗时s / 内容。
状态：running | done | failed | cancelled

选项:
  --json      输出 [{"id":"j...","state":"...","op":"...","args":"...","elapsed":"..."}]
  -h, --help  显示本帮助

示例:
  gh-cn jobs
  gh-cn jobs --json
EOF
}

usage_job() {
  cat <<'EOF'
用法:
  gh-cn job <id> [--follow]
  gh-cn job cancel <id>

显示任务状态与日志尾部 40 行；--follow 循环轮询直到任务结束并跟踪日志。
job cancel 会 kill 主进程及其子进程并标记 cancelled。

示例:
  gh-cn job j1733456789
  gh-cn job j1733456789 --follow
  gh-cn job cancel j1733456789
EOF
}

# ---------------------------------------------------------------------------
# 分发
# ---------------------------------------------------------------------------
dispatch_cmd() {
  local cmd="$1"
  shift
  case "$cmd" in
    clone) cmd_clone "$@" ;;
    pull) cmd_relay pull "$@" ;;
    fetch) cmd_relay fetch "$@" ;;
    ls-remote) cmd_relay ls-remote "$@" ;;
    push) cmd_push "$@" ;;
    probe) cmd_probe "$@" ;;
    doctor) cmd_doctor "$@" ;;
    hosts) cmd_hosts "$@" ;;
    setup) cmd_setup "$@" ;;
    status) cmd_status "$@" ;;
    disable) cmd_disable "$@" ;;
    config) cmd_config "$@" ;;
    mirror) cmd_mirror "$@" ;;
    jobs) cmd_jobs "$@" ;;
    job) cmd_job "$@" ;;
    version)
      case "${1:-}" in
        -h|--help) printf '用法: gh-cn version\n\n输出当前版本号，等同 -v / --version。\n' ;;
        *) printf 'gh-cn v%s\n' "$VERSION" ;;
      esac
      ;;
    help)
      if [ "$#" -gt 0 ]; then
        usage_for "$1"
      else
        usage_main
      fi
      ;;
    __run) job_run_child "$@" ;;
    *)
      err "未知命令: $cmd"
      info "运行 gh-cn --help 查看可用命令"
      return 2
      ;;
  esac
}

has_arg() {
  local want="$1"
  shift
  local a
  for a in "$@"; do
    if [ "$a" = "$want" ]; then
      return 0
    fi
  done
  return 1
}

async_clone_has_url() {
  local a
  for a in "$@"; do
    case "$a" in
      -*) continue ;;
    esac
    if looks_like_url "$a"; then
      return 0
    fi
  done
  return 1
}

main() {
  local cmd="${1:-}"
  if [ "$#" -gt 0 ]; then shift; fi

  # 机器可读模式下把所有人类消息推到 stderr，保证 stdout 只有 JSON
  if has_arg --json "$@"; then
    JSON_MODE=1
  fi

  resolve_script_path

  case "$cmd" in
    ""|-h|--help|help)
      if [ "$cmd" = "help" ] && [ "$#" -gt 0 ]; then
        usage_for "$1"
        return 0
      fi
      usage_main
      return 0
      ;;
    -v|--version|version)
      case "${1:-}" in
        -h|--help) printf '用法: gh-cn version\n\n输出当前版本号，等同 -v / --version。\n' ;;
        *) printf 'gh-cn v%s\n' "$VERSION" ;;
      esac
      return 0
      ;;
  esac

  runtime_precheck

  case "$cmd" in
    clone|pull|fetch|ls-remote|push)
      if has_arg --async "$@" && ! has_arg -h "$@" && ! has_arg --help "$@"; then
        if [ "$cmd" != "clone" ] || async_clone_has_url "$@"; then
          start_async "$cmd" "$@"
          return $?
        fi
      fi
      dispatch_cmd "$cmd" "$@"
      return $?
      ;;
    probe|doctor|hosts|setup|status|disable|config|mirror|jobs|job|__run)
      dispatch_cmd "$cmd" "$@"
      return $?
      ;;
    *)
      err "未知命令: $cmd"
      info "运行 gh-cn --help 查看可用命令"
      return 2
      ;;
  esac
}

if main "$@"; then
  exit 0
else
  exit $?
fi
