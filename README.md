# gh-cn

[![CI](https://github.com/will2zhaoyc/gh-cn/actions/workflows/ci.yml/badge.svg)](https://github.com/will2zhaoyc/gh-cn/actions/workflows/ci.yml)
[![GitHub release](https://img.shields.io/github/v/release/will2zhaoyc/gh-cn)](https://github.com/will2zhaoyc/gh-cn/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

`gh-cn` 是一个面向中国大陆网络环境的 GitHub git 加速命令行工具。它不永久改动你的 git 配置，而是按每次操作**智能选路**：优先用真实可用的 GitHub IP 直连，直连全部失败时，仅对**公开 HTTPS 仓库**回退到公网镜像。

当前版本：`1.1.0`（在 `1.0.0` 基础上完成安全、路由与异步可靠性系统性修复；变更详情见 [CHANGELOG.md](CHANGELOG.md)）。

- **单文件 Bash 脚本**：兼容 bash 3.2（macOS 自带）到 bash 5.x，无编译、无常驻守护进程。
- **智能路由**：`clone` / `pull` / `fetch` / `ls-remote` 走「直连活 IP → 公开仓库镜像」；SSH URL 与非 GitHub 远端单次原生透传，不做多余探测。
- **协议级探活与镜像校验**：只认 git smart-HTTP `001e# service=git-upload-pack` pkt 头 + HTTP 200，中间盒伪造的 HTML 200 页面不会误判为可用。
- **凭据与推送安全**：私有仓库绝不走公共镜像；镜像调用强制禁用 `credential.helper`、过滤 `http.extraHeader` 与递归子模块；`push` 永不走镜像；`push_policy=deny` 不可被全局 `insteadOf` 绕过。
- **面向 Agent / 非交互设计**：`ls-remote` stdout 只输出纯 refs；`--json` 输出纯 JSON；非 tty / 后台默认 `GIT_TERMINAL_PROMPT=0`；`--` 分隔符完整透传；退出码区分用法错误（2）、运行期失败（1）与 git 原生非网络错误码。
- **可靠的后台任务**：`--async` 同秒并发不串号、job ID 防路径穿越、PID 签名校验防误杀、取消时终止整个进程组、自动对账死 PID 状态、`--follow` 从第 0 字节完整跟到结束并按真实结果退出。
- **无损 hosts 管理（可选）**：GitHub520 列表逐条校验通过才写入；首次写前备份原始 hosts 且永不覆盖该备份；未闭合/CRLF 块安全处理；无 sudo 权限在任何网络请求前直接报错。

### 深入文档

| 文档 | 面向读者 | 内容 |
|---|---|---|
| [`docs/agent-guide.md`](docs/agent-guide.md) | **调用 gh-cn 的 AI Agent / 脚本 / CI** | `--json` 精确字段与类型、stdout/stderr 契约、退出码表、异步状态机、环境变量、安全清单与 Python 模板 |
| [`docs/ecs-deployment.md`](docs/ecs-deployment.md) | **在 Linux 云服务器（ECS）部署/运维** | 不影响现有 Web 服务的安装步骤、systemd 定时预热 IP 缓存模板、无头凭据（SSH deploy key / PAT）、公共镜像实测与供应链风险、回滚卸载 |
| [`AGENTS.md`](AGENTS.md) | **修改 gh-cn 代码的 AI 编程助手** | 测试/ShellCheck 命令、bash 3.2 兼容坑、git 路由与全局配置规则、安全不变量、版本与 tag 纪律 |

## 环境要求

| 依赖 | 要求 | 说明 |
|---|---|---|
| 操作系统 | macOS / Linux / WSL | 原生 Windows（Git Bash、MSYS2、Cygwin）不支持 |
| bash | **≥ 3.2** | 兼容 macOS 自带 `/bin/bash` 3.2 与 Linux bash 5.x |
| git | 建议 **≥ 2.37** | 自 git 2.37 起支持 `http.curloptResolve`（支持识别 `2.54.0-rc1` 等预发布版本号）；更低版本不中止，但直连只按系统 DNS 尝试一次（禁用镜像时用直连 IP 绑定不可用，建议升级 git 或用 hosts） |
| curl | **≥ 7.21.3** | 需要 `--resolve` 支持 |

可选工具（有则更好，无则自动降级）：
- `setsid`（Linux `util-linux` 一般自带）或 `python3`：用于 `--async` 脱离会话与进程组；两者皆无时退化 `nohup`（父终端关闭有中断风险）。
- `sudo`：仅 `hosts update` / `hosts restore` 非 root 写系统 hosts 时需要（以 `sudo -n` 非交互方式调用，不弹密码框）。
- `notify-send` / `osascript`：仅桌面通知使用；无显示环境或设 `GH_CN_NO_NOTIFY=1` 时静默跳过。

## 安装

推荐使用自带的 `install.sh`——它复制**实体文件**原子替换目标路径，**不创建指向用户目录的软链接**（避免 root 执行普通用户可改写脚本的本地提权风险），不会覆盖非 gh-cn 文件，也不动配置目录。

```bash
git clone https://github.com/will2zhaoyc/gh-cn.git
cd gh-cn
```

### 安装方式 A：用户级（免 sudo，默认非 root 行为）

安装到 `~/.local/bin/gh-cn`：

```bash
./install.sh --user
gh-cn -v
```

确保 `~/.local/bin` 在 `PATH` 中（如 `~/.zshrc` / `~/.bashrc` 加 `export PATH="$HOME/.local/bin:$PATH"`）。

### 安装方式 B：系统级（root 安装到 `/usr/local/bin`）

```bash
sudo ./install.sh --system
gh-cn -v
```

### 自定义安装目录与卸载

```bash
# 安装到指定 bin 目录（<dir> 本身就是存放 gh-cn 的目录，支持路径含空格）
./install.sh --prefix "$HOME/my bin"
# 同义参数：--bindir <dir> / --prefix=<dir> / --bindir=<dir>

# 卸载（幂等：已不存在也返回 0；只删确认为 gh-cn 的文件，绝不删 ~/.config/gh-cn）
./install.sh --uninstall --user
sudo ./install.sh --uninstall --system
./install.sh --uninstall --prefix "$HOME/my bin"
```

参数互斥规则：`--user`、`--system`、`--prefix` 三种模式不可混用，未知参数或 `--prefix` 缺值返回 `2`。不传模式时 root 默认 `--system`、普通用户默认 `--user`。卸载时若目标不是 gh-cn 文件拒绝删除（`--force` 可强制）。

也可以直接下载 Release 的 `gh-cn.sh`（发布版附带 `SHA256SUMS` 校验），放进任意 `PATH` 目录并 `chmod 0755`。

## 快速上手

```bash
# 1) 非交互初始化：写默认配置 + 强刷 IP 探活缓存 + 运行 doctor
#    服务器/ECS 强烈推荐 --no-hosts（不碰 /etc/hosts，也不依赖 hosts）
gh-cn setup --no-hosts

#    个人桌面若希望同时校验并写入 hosts，可不带 --no-hosts（需 sudo -n 可用）
# gh-cn setup

# 2) 诊断当前网络结论（人类可读或 JSON）
gh-cn doctor
gh-cn doctor --json

# 3) 克隆公开仓库（自动选路；origin 保留官方地址）
gh-cn clone https://github.com/octocat/Hello-World.git

# 4) 后台克隆 + 跟踪到结束（done 退出 0，失败/取消退出 1）
gh-cn clone --async --depth 1 https://github.com/octocat/Hello-World.git /tmp/hello
gh-cn jobs
gh-cn job <任务ID> --follow

# 5) 只拿远端 refs（stdout 纯净，可直接管道）
gh-cn ls-remote https://github.com/octocat/Hello-World.git HEAD
```

## 命令参考

| 命令 | 行为与退出码要点 |
|---|---|
| `gh-cn clone <url> [目录] [git 参数]` | GitHub HTTPS 走智能路由；SSH / 非 GitHub URL 原生单次透传；无 URL 返回 `2`；目标目录已存在非空/符号链接/同名文件在探测前返回 `1` |
| `gh-cn pull [远端或参数]` / `fetch` / `ls-remote` | 按指定远端名（含 `branch.<cur>.remote` 跟踪远端、带 `/` 的远端名）或显式 URL 路由；`ls-remote` 不输出进度、stdout 仅 refs |
| `gh-cn push [远端] [参数]` | 按 `push_policy` 处理 GitHub 目标（永不走镜像）；非 GitHub 目标原生透传；`--dry-run` 透传给原生 `git push` |
| `gh-cn probe [--json] [--no-cache]` | 协议级探测候选 IP（TTL 300s 缓存）；`--json` 输出 `{"live":[...],"ttl":300}`；无活 IP 返回 `1` |
| `gh-cn doctor [--json] [--use-cache]` | 诊断首页 HTTPS、协议级直连 IP、镜像 pkt 可用性、全局 `insteadOf`、hosts、git/curl 版本；`verdict` 为 `direct`/`mirror` 返回 `0`，`unavailable` 返回 `1`（`--use-cache` 优先读 IP 缓存） |
| `gh-cn mirror list` | 显示当前 `mirror_base` 与 6 个内置参考镜像前缀 |
| `gh-cn mirror test [--json]` | 并发实测配置镜像 + 内置镜像的 HTTP 200 + pkt 头与耗时；至少一个可用返回 `0`，全挂 `1` |
| `gh-cn hosts update [--dry-run]` | 拉取 GitHub520 并逐条校验后写入 hosts（先验 root/`sudo -n` 权限，再做网络请求）；`--dry-run` 不需要 sudo，stdout 只输出待写入块 |
| `gh-cn hosts restore` | 用首次写入前的原始备份整体还原 hosts（需 root/`sudo -n`） |
| `gh-cn hosts status` | 查看 hosts 管理块状态（无需 sudo） |
| `gh-cn setup [--no-hosts\|--skip-hosts]` | 补齐默认配置（不覆盖已有键值并修 `0600`）→ 强刷探活缓存 → 可选 hosts → `doctor --use-cache` |
| `gh-cn status [--json]` | 路由、`mirror_base`、`push_policy`、缓存 IP、对账后运行中任务数与总任务数、`insteadOf` 数、hosts 状态、版本 |
| `gh-cn disable` | 清理指向 github 的全局 `insteadOf`（同 key 非 github 值保留）并移除 hosts 管理块；hosts 有管理块但无权限时返回非零，不虚报成功 |
| `gh-cn config get <key>` | 输出纯配置值；未知键返回 `2` |
| `gh-cn config set <key> <value>` | 校验并原子写入（同目录 mktemp + `0600` + mv，失败不改旧值）；非法键/值返回 `2` |
| `gh-cn config list` / 裸 `gh-cn config` | 按 `key=value` 列出全部配置 |
| `gh-cn jobs [--json]` | 后台任务列表（先对账死 PID 状态）；JSON 按新到旧排序，无任务精确输出 `[]` |
| `gh-cn job <id>` / `--json` | 人类模式输出字段 + 日志末尾 40 行；`--json` 输出单个对象（`start/end/elapsed/rc` 均为整数）；任务存在返回 `0`，不存在返回 `1`，id 格式非法返回 `2` |
| `gh-cn job <id> --follow` | 从第 0 字节增量跟踪完整日志直到结束并补读尾部；`done` 返回 `0`，`failed`/`cancelled` 返回 `1` |
| `gh-cn job cancel <id>` | 校验 PID 进程签名后终止整个独立进程组（兜底递归清理并 SIGKILL），标记 `cancelled`；已非 `running` 的任务不再发信号 |
| `gh-cn -v` / `--version` / `version` | 输出 `gh-cn v<VERSION>`（当前 `gh-cn v1.1.0`） |
| `gh-cn -h` / `--help` / `help` / 裸 `gh-cn` | 打印帮助，返回 `0`；所有子命令（含 `hosts update`、`job cancel` 等下级子命令）支持 `-h` 返回 `0` |

完整机器契约（含 `jobs --json` 的 `elapsed` 为字符串等细节差异）见 [`docs/agent-guide.md`](docs/agent-guide.md)。

## 通用 flags 与 `--` 边界

适用于 `clone` / `pull` / `fetch` / `ls-remote`（`push` 支持 `--async` 与 push 选项，见下）：

| flag | 说明 |
|---|---|
| `--async` | 后台执行（支持 `clone/pull/fetch/ls-remote/push`）；派生前同步预检参数，非法参数同步报错不建后台任务 |
| `--route=auto\|direct\|mirror` 或 `--route <值>` | 本次强制路由；`direct` 禁用镜像，`mirror` 只走镜像，`auto` 先直连后公开镜像（优先级高于 config `route`） |
| `--ip <IPv4>` | 钉死一个直连 IPv4（非 IPv4 格式立即返回 `2`、零探测）；只对该 IP 直连尝试，不回退镜像 |
| `--progress` / `--no-progress` | 原生透传给 `clone`/`pull`/`fetch`；对 `ls-remote` 两者都不传给 git（避免 `git ls-remote` 报 unknown option） |
| `--no-cache` | 跳过读取探测缓存，强制重新探活并回写缓存 |
| `--dry-run` | 仅向 stdout 打印路由计划（0 网络探测、0 git 传输、不建目录）。**注意 `push --dry-run` 是原生 git 行为，透传给 git** |
| `--` | 分隔符：之后所有参数原样传给 git，不再解析 gh-cn 专有参数（如 `gh-cn ls-remote URL -- --async` 不触发后台任务） |

取值型选项（如 `--upload-pack`、`--receive-pack`、`--exec`、`-o`、`--push-option`、`--repo` 等）的参数值不会被误判为目标 URL；`ls-remote -b` 等布尔短选项正确识别。`--json` 用于 `probe`/`doctor`/`status`/`mirror test`/`jobs`/`job`。

## 路由细节与重试策略

1. **目标判定**：
   - HTTPS GitHub URL 或 GitHub 远端名 → 进入智能路由。
   - SSH URL（`git@github.com:...`）与非 GitHub URL → **单次原生 `git` 透传**（保留原 gitconfig 环境、不做 curl 探测、不改镜像、不换 IP 重试），返回 git 真实退出码。
2. **直连阶段**：
   - 候选 IPv4 顺序：`hosts` 中 `github.com` 的合法 IPv4 → `GH_CN_EXTRA_IPS` → 5 个内置官方前端 IP（`140.82.112.21`、`140.82.113.21`、`140.82.114.21`、`20.205.243.165`、`20.205.243.166`，去重）。
   - 并行探活：curl `-m 6 --resolve github.com:443:<ip>` 且 HTTP 200 且响应体首 29 字节精确等于 `001e# service=git-upload-pack`。缓存写 `~/.config/gh-cn/ipcache`（首行 epoch，后续 IP，TTL 300s，`0600`）。
   - 传输注入一次性 `git -c http.curloptResolve=github.com:443:<ip> -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=45 <op> ...`（git ≥ 2.37）；stderr 捕获后回放、stdout 直通，拿真实 git rc。
   - 若缓存 IP 全部网络失败且本次用了缓存，自动做一次 fresh 探活，对**尚未试过的新 IP**再试一轮，然后才考虑镜像。
   - 直连/镜像均通过临时过滤后的 `GIT_CONFIG_GLOBAL` 副本剥离指向 github 的全局 `url.*.insteadOf` 并置 `GIT_CONFIG_COUNT=0`（保留 `http.proxy` 等非 github 配置），**绝不修改磁盘上的 gitconfig 文件**。
3. **镜像阶段**（仅在 `route` 允许镜像、HTTPS GitHub 目标、用户未传 `extraHeader` 时启用）：
   - 先用 `curl -fsS -m 8`（不跟随跳转 `-L`）请求 `<mirror_base><owner/repo.git>/info/refs?service=git-upload-pack` 未认证响应；必须 HTTP 200 且 pkt 头正确（证明公开可匿名拉取且真讲 git 协议）。HTML 假 200、登录页 302、私有 401/404、超时一律跳过镜像返回非零，不动 git。
   - 镜像 git 调用带 `-c url.<mirror_repo>.insteadOf=<本仓库官方URL>` 精确映射（只影响本仓库，命名远端如 `upstream` 参数保留）、`-c credential.helper=`、`-c submodule.recurse=false -c fetch.recurseSubmodules=false`、低速超时，并剔除 `--recurse-submodules`/`--recursive` 参数与全局 `extraHeader`/`credential.helper`。克隆完成后 `remote.origin.url` 仍为官方 URL。
4. **非网络错误立即退出、不重试**：
   - 分支/引用不存在、merge 冲突、本地修改将被覆盖、认证失败/提示禁用、仓库无权限/404、non-fast-forward、受保护分支、pre-push hook 拒绝、未知 git 选项/用法错误、磁盘满、非 git 仓库、`ls-remote --exit-code` 无匹配（rc=2）等 → **立即返回 git 原始退出码**，不盲目换 IP/换镜像，也避免把 push 冲突或脚本错误放大成多分钟超时。
   - 只有明确的网络层特征（DNS 失败、连接超时/拒绝/重置、TLS/GnuTLS 握手失败、RPC early EOF、HTTP 5xx URL 错误、HTTP/2 流错误、低速超时、index-pack 网络中断等）才换路重试。
   - `clone` 在每次换路前安全清理**本次产生的**半成品目录/`.git` 痕迹（原本已存在的非空目录在更早预检已拒绝；原本已存在的空目录保留目录本身，路径带 `..` 或符号链接绝不清理）。

## 异步任务

```bash
gh-cn clone --async --depth 1 https://github.com/octocat/Hello-World.git /tmp/hello
gh-cn jobs                       # 人类可读列表（先对账死 PID）
gh-cn jobs --json                # JSON 数组（注意其中 elapsed 为字符串以兼容 v1.0）
gh-cn job j1733456789            # 字段 + 日志尾部 40 行
gh-cn job j1733456789 --json     # 单对象 JSON（start/end/elapsed/rc 为数值）
gh-cn job j1733456789 --follow   # 全量日志跟踪到结束；done→0，失败/取消→1
gh-cn job cancel j1733456789     # 安全取消整个进程组
```

- **ID 与文件**：ID 形如 `j<epoch秒>`，同秒并发冲突自动追加 `-1`、`-2`（原子 `noclobber` 抢占 `.state`，绝不互相覆盖）。文件在 `~/.config/gh-cn/jobs/`（目录 `0700`、文件 `0600`）：`<id>.state`、`<id>.log`、运行期 `<id>.pid`、取消标记 `<id>.cancel`。
- **参数与脱敏**：`.state` 的 `args` 不重复写 `clone` 命令名前缀；URL 中 `user:pass@` 的 userinfo 替换为 `***`（密码含 `@` 也不会漏出后半段），换行/回车/制表符替换为空格，`json_escape` 转义全部 `0x00–0x1F` 控制字符保证 JSON 合法。
- **进程隔离与凭据防挂**：优先 `setsid` 启动独立会话/进程组，macOS 无 `setsid` 时用 `python3 os.setsid() + os.execvp`（正确搜索 PATH），再兜底 `nohup`。后台子进程强制 `GIT_TERMINAL_PROMPT=0`（未显式设置时）与 `GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15"`，不会因无人值守输入密码而永远卡住。
- **取消与对账安全**：`job cancel` 先校验 PID 对应命令行包含 `__run` 与本任务 ID（PID 复用给其它程序时绝不发信号），对独立进程组发 `SIGTERM`、最多等 2s 再补 `SIGKILL`，不留孤儿 `git`/`sleep` 子进程。每次 `jobs`/`job`/`status`/`cancel` 自动对账：`.pid` 缺失超 5s 宽限期、或进程已死/命令行不匹配 → 标为 `failed`。
- **通知**：结束时尝试桌面通知（macOS `osascript` / Linux `notify-send`，无 `DISPLAY`/`WAYLAND`/`DBUS` 时跳过 Linux 桌面通知，有 `timeout` 时限制 3s）；设 `GH_CN_NO_NOTIFY=1` 完全关闭。

## 配置

配置文件 `~/.config/gh-cn/config`（`key=value` 纯文本，**不允许引号包裹整行**；原子写入、权限 `0600`）：

| 键 | 合法取值 | 默认 | 说明 |
|---|---|---|---|
| `route` | `auto` \| `direct` \| `mirror` | `auto` | 默认通道策略；文件中非法值回退 `auto` |
| `mirror_base` | `http(s)://host/prefix` | `https://gh-proxy.org/https://github.com/` | 任意合法镜像前缀（**不要求以 `https://github.com/` 结尾**，gh-cn 自动补尾 `/`；authority 不允许 `@`、空白、控制或非 ASCII 字符）；文件非法值回退默认 |
| `push_policy` | `allow` \| `deny` | `allow`（脚本出厂默认） | GitHub push 策略；**配置文件中非法/被注入的值 fail-closed 按 `deny` 处理** |

```bash
gh-cn config list
gh-cn config get route
gh-cn config set route direct
gh-cn config set mirror_base https://gh-proxy.org/https://github.com/
gh-cn config set push_policy deny
```

`config set` 对换行、CR、Tab、空格、userinfo 等非法输入一律拒绝并返回 `2`，旧值不变，杜绝通过换行注入额外 `push_policy=allow` 行绕过安全策略。

> 出厂默认 `push_policy=allow` 是为兼容个人交互设备；无人值守服务器（如 ECS）建议显式设 `gh-cn config set push_policy deny`。

内置镜像前缀参考（`gh-cn mirror list` / `mirror test` 查看与实测）：

| 名称 | 前缀 |
|---|---|
| GH-Proxy 主站 | `https://gh-proxy.org/https://github.com/` |
| GH-Proxy 香港 | `https://hk.gh-proxy.org/https://github.com/` |
| GH-Proxy EdgeOne | `https://edgeone.gh-proxy.org/https://github.com/` |
| GH-Proxy Fastly | `https://cdn.gh-proxy.org/https://github.com/` |
| GHFast | `https://ghfast.top/https://github.com/` |
| GitClone（缓存型） | `https://gitclone.com/github.com/` |

公共镜像稳定性与缓存新鲜度差异很大，且不同地区/运营商差异明显，使用前可用 `gh-cn mirror test` 实测。服务器场景的风险与实测数据见 [`docs/ecs-deployment.md`](docs/ecs-deployment.md)。

## push 策略

`push` 按 `--repo` / 位置参数 / `branch.<cur>.pushRemote` / `remote.pushDefault` / `branch.<cur>.remote` / `origin` 解析目标，并读取远端 `pushurl`（无则 `url`）。识别 HTTPS、SCP `git@github.com:...`、SSH URL、指向 `github.com` 的 SSH `Host` 别名（通过 `ssh -G` 解析）及本地 URL 重写后的有效 GitHub 地址。

| `push_policy` | GitHub 远端行为 | 纯非 GitHub 远端行为 |
|---|---|---|
| `allow` | **只走直连**（HTTPS 走活 IP + `curloptResolve` 并剥离全局 `insteadOf`；SSH 单次原生透传），**绝不走镜像**；非网络错误透传原 git rc | 原环境透传 `git push`（保留原 gitconfig 与凭据助手），零额外 curl 探测 |
| `deny`（或非法配置值） | 在 **任何 curl 探测与任何 `git push` 之前** 报错返回 `1`（零网络动作），全局 `insteadOf` 改写无法绕过 | 不受影响，原生透传 `git push` |

`push` 也支持 `--async` 后台推送；后台子进程内同样强制执行上述策略。

## 安全说明

1. **私有凭据不进公共镜像**：镜像前做未认证 pkt 探活；私有/需认证仓库直接跳过镜像；镜像 git 命令禁用 `credential.helper`、过滤 `http.extraHeader`；显式传 `-c http.extraHeader` 时禁用镜像。`push` 永不走镜像。
2. **不持久污染 git 环境**：不改 `remote.*.url`、不写持久 `url.*.insteadOf`、不修改磁盘 gitconfig。所有直连 IP 绑定与镜像映射都是单次命令的 `-c` 或临时环境变量，执行完即失效；`disable` 可清理历史遗留的全局 github `insteadOf`。
3. **安装与文件权限安全**：`install.sh` 复制 root 拥有的实体文件（拒绝软链用户目录脚本，拒绝误覆盖/误删非 gh-cn 文件）；配置/缓存/任务/hosts 备份文件 `0600`、目录 `0700`；`sudo` 运行时修正属主回 `SUDO_USER`。
4. **hosts 安全边界**：首次修改前创建 `~/.config/gh-cn/hosts.backup` 原始基线备份（后续 update 绝不覆盖它，`hosts restore` 才能回到最初状态）；只清理完整闭合的 gh-cn/GitHub520 块，未闭合标记不吞掉后面原有 hosts 行，兼容 CRLF；非 dry-run 必须先验证 root 或 `sudo -n` 可用才发起网络下载。
5. **凭据与进程边界**：gh-cn 不存储、不经手 token；日志与 `.state` 的 `args` 对 URL userinfo 脱敏；job ID 白名单校验杜绝 `../../` 路径穿越，PID 校验杜绝误杀其它进程。用户仍应避免把 token 直接写进命令行 URL。

## 私有仓库凭据准备

`gh-cn` 不读取、不存储 token，凭据由 git 自身凭据体系（SSH agent / 凭据助手）管理。

### 桌面 macOS / 有桌面的 Linux
- macOS：`git config --global credential.helper osxkeychain`（钥匙串）。
- 桌面 Linux：`git config --global credential.helper libsecret` 或 Git Credential Manager。

### 无头 Linux / 服务器 / ECS（**不要照抄桌面 libsecret**）
无 D-Bus / GNOME Keyring 会话的服务器上 `libsecret` 无法解锁钥匙串：
- **SSH Deploy Key（推荐）**：为服务器单独生成 ed25519 密钥对，公钥加到仓库 `Deploy keys`，在 `~/.ssh/config` 配置专用 `Host` + `IdentityFile`，用 `git@...` SSH URL 让 gh-cn 原生透传拉取。
- **Fine-grained PAT + `credential.helper store`**：最小权限（只读 Contents）、限定仓库、≤90 天有效期；写入 `~/.git-credentials` 后确保 `chmod 600 ~/.git-credentials`。切勿把 token 拼进 clone URL。

详细步骤与权限边界见 [`docs/ecs-deployment.md` 第 5 节](docs/ecs-deployment.md)。

## 卸载

```bash
# 1) 可选：清理全局 github insteadOf 与 hosts 管理块（如果没用过这些功能可跳过）
gh-cn disable

# 2) 用安装器卸载实体二进制（按当时的安装模式三选一）
sudo ./install.sh --uninstall --system
# 或 ./install.sh --uninstall --user
# 或 ./install.sh --uninstall --prefix <安装时的目录>

# 3) 若装了 systemd 定时预热模板，先停 timer（见 docs/ecs-deployment.md）

# 4) 可选：删除个人配置、缓存与任务记录（卸载器从不自动删它）
rm -rf ~/.config/gh-cn
```

若你改过 `/etc/hosts`，先 `gh-cn hosts restore` 或 `gh-cn disable` 再删除配置目录（避免把 `hosts.backup` 一起删掉后失去原始备份）。

## 开发与测试

测试 **100% 离线**（在临时沙盒里 mock `curl`、`git`、`ssh`、`sudo`、`setsid`、`id` 等，并做网络访问计数断言，不碰真实 `/etc/hosts`、真实 gitconfig 或外网），覆盖路由、安全策略、配置原子写、hosts 无损处理、JSON 转义、安装器与异步任务生命周期共 **50 个用例**。

```bash
# 语法与默认 bash 回归（macOS 上默认即 /bin/bash 3.2）
bash -n gh-cn.sh install.sh tests/*.sh
bash tests/run-tests.sh

# 显式用 macOS 系统 bash 3.2 跑（CI 独立矩阵项）
BASH_BIN=/bin/bash bash tests/run-tests.sh

# 指定被测脚本 / 过滤子集
GH_CN_SCRIPT=/path/to/gh-cn.sh bash tests/run-tests.sh
bash tests/run-tests.sh t_push

# ShellCheck（warning 级 0 告警门禁）
shellcheck -S warning gh-cn.sh install.sh
```

CI（`.github/workflows/ci.yml`）矩阵：
- `ubuntu-latest`（bash 5.x）全量测试 + ShellCheck + 安装器隔离测试 + 敏感信息扫描；
- `macos-latest` 同时用默认 `bash` 与系统 `/bin/bash`（3.2）跑全量测试与冒烟；
- 版本断言从 `gh-cn.sh` 的 `VERSION=` 动态读取，不硬编码版本号。

发布（`.github/workflows/release.yml`）：
- 仅在推送 `v*` tag 时触发，强校验 `tag == v${VERSION}`（不一致直接失败，杜绝发错包）；
- 拒绝覆盖已存在的同名 Release（**绝不移动已发布 tag 或替换其资产**）；
- 跑完语法、ShellCheck 与离线测试后上传 `gh-cn.sh`、`install.sh` 和 `SHA256SUMS`。

给后续维护代码的 AI 助手：请务必先读 [`AGENTS.md`](AGENTS.md)。

## 故障排查

| 症状 | 原因 | 处理 |
|---|---|---|
| 网页能开 GitHub 但 `probe` 找不到 IP | 网页首页可达与 git smart-HTTP 协议可达是两回事；中间链路可能拦其中一种 | 以 `gh-cn doctor --json` 的 `verdict` 与 `probe` 为准；公开仓库可 `--route=mirror` |
| `doctor --json` 显示 `https_ok=false` 但 `verdict=direct` | `https://github.com` 首页 10s 超时，但直连活 IP 的 git 协议正常 | 正常状态，不影响 `gh-cn clone` 直连 |
| 私有仓 clone 报「无可用直连且私有仓库不走镜像」 | 私有仓库安全策略禁止降级公共镜像 | 恢复直连（等窗口 / 配置代理 `http.proxy` / 桌面 `gh-cn hosts update`）并配好凭据 |
| `push` 提示 `push_policy=deny` | 当前配置禁止 GitHub push（ECS 推荐默认） | 确认需要后 `gh-cn config set push_policy allow` |
| `config set` 返回 2 | 键名未知或值非法（含换行、空格、`@` 镜像 userinfo、非法 `route` 等） | 按 `gh-cn config -h` 与配置表修正取值 |
| 后台任务随终端关闭中断 | 机器同时无 `setsid` 与 `python3`，降级为 `nohup` | 安装 `util-linux`（`setsid`）或 `python3`；服务器上建议直接用系统自带 `setsid` |
| `hosts update` 立即失败且提示需要 sudo | 非 root 且 `sudo -n true` 不通（设计为不弹交互框） | 先在终端 `sudo -v` 缓存凭据，或配置免密 sudo；服务器推荐 `setup --no-hosts` |
| `gh-cn` 报未知命令（如 `gh-cn submodule`） | gh-cn 只包装 `clone/pull/fetch/ls-remote/push` 与管理子命令 | 子模块等其它 git 子命令直接调用原生 `git` |
| clone 报分支不存在 / merge 冲突且 rc=128 / rc=1 | git 非网络错误按原码透传（gh-cn 有意不重试） | 核对分支名、处理本地修改或冲突后重跑原命令 |

## 许可证

本项目基于 [MIT License](LICENSE) 发布，Copyright (c) 2026 will2zhaoyc。
