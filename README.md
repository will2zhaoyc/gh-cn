# gh-cn

[![CI](https://github.com/will2zhaoyc/gh-cn/actions/workflows/ci.yml/badge.svg)](https://github.com/will2zhaoyc/gh-cn/actions/workflows/ci.yml)
[![GitHub release](https://img.shields.io/github/v/release/will2zhaoyc/gh-cn)](https://github.com/will2zhaoyc/gh-cn/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

`gh-cn` 是一个在中国大陆网络环境下稳定访问 GitHub 的 git 加速命令行工具。它不修改你的 git 环境，而是在每次操作时**智能选择路由**：优先直连真实可用的 GitHub IP，直连全部失败时自动换到公网镜像重试。

- **单文件 Bash 脚本**，无编译、无常驻进程。
- **智能路由**：clone / pull / fetch / ls-remote 自动在「直连活 IP → 公网镜像」之间选路，失败自动换路重试。
- **协议级探活**：只认真实 git 协议响应，中间设备伪造的 HTTP 200 / 假 OK 页面不会误判为可用。
- **凭据安全**：私有仓库凭据绝不经过任何第三方镜像；push 永远只走直连。
- **异步任务**：`--async` 后台执行，脱离父进程组，结束后尽量发桌面通知。
- **校验式 hosts 管理**：GitHub520 列表逐条校验后才写入，写入前备份，可一键还原。
- **非 GitHub 远端透传**：自建 GitLab 等远端自动使用原生 git，行为不受影响。

## 环境要求

| 依赖 | 要求 | 说明 |
|---|---|---|
| 操作系统 | macOS / Linux / WSL | 原生 Windows（Git Bash、MSYS2、Cygwin）不支持 |
| bash | ≥ 3.2 | 兼容 macOS 自带 bash 3.2 |
| git | **≥ 2.37** | `http.curloptResolve` 自 git 2.37 引入；更低版本会静默忽略该配置 |
| curl | **≥ 7.21.3** | 需要 `--resolve` 支持 |

如果 git < 2.37，`gh-cn` 不会中止，但直连路由会降级为依赖系统 DNS / hosts 的方式（建议执行 `gh-cn hosts update` 后使用），并提示升级 git。

运行时只依赖 `bash`、`curl`、`git` 与系统自带的基础工具（`date`、`mktemp`、`tail` 等）。

## 安装

**方式 1：从 GitHub 克隆（推荐，便于升级）**

```bash
git clone https://github.com/will2zhaoyc/gh-cn.git
cd gh-cn
chmod +x gh-cn.sh

# 安装到 PATH（二选一）

# A. 系统级（需要 sudo）
sudo ln -sf "$(pwd)/gh-cn.sh" /usr/local/bin/gh-cn

# B. 免 sudo，安装到用户目录
mkdir -p ~/.local/bin
ln -sf "$(pwd)/gh-cn.sh" ~/.local/bin/gh-cn

# 确认
gh-cn -v
```

**方式 2：直接下载 Release 中的单文件脚本**

```bash
curl -fsSLO https://github.com/will2zhaoyc/gh-cn/releases/latest/download/gh-cn.sh
chmod +x gh-cn.sh

# 之后按方式 1 的第 2 步建软链即可
```

> 若使用 `~/.local/bin`，请确保它已在 `PATH` 中（例如在 `~/.bashrc` / `~/.zshrc` 里 `export PATH="$HOME/.local/bin:$PATH"`）。

## 快速上手

```bash
# 非交互初始化：强刷探测 → 尽力写 hosts → 写默认配置 → 运行诊断
gh-cn setup

# 看一眼当前网络与路由结论
gh-cn doctor

# 克隆公开仓库（自动选路，失败自动换路）
gh-cn clone https://github.com/octocat/Hello-World.git

# 后台克隆 + 跟踪日志
gh-cn clone --async https://github.com/octocat/Hello-World.git /tmp/hello
gh-cn jobs
gh-cn job <任务ID> --follow

# 私有仓库：先按「token 准备」配置好凭据助手，再正常 clone
gh-cn clone https://github.com/<你的组织>/<私有仓库>.git
```

克隆后的 `origin` 保持官方地址（`https://github.com/...`），不会被改写成镜像地址。

## 命令参考

| 命令 | 行为 |
|---|---|
| `gh-cn clone <url> [目录] [git 参数]` | GitHub 远端走智能路由克隆；非 GitHub URL 透传 `git clone`；缺 URL 时用法提示并 exit 2 |
| `gh-cn pull [参数]` | 当前仓库 origin 为 GitHub 时走智能路由，否则透传原生 git |
| `gh-cn fetch [参数]` | 同 pull |
| `gh-cn ls-remote [url] [参数]` | 同 pull，但不输出进度 |
| `gh-cn push [remote] [参数]` | 按 `push_policy` 处理 GitHub 远端；其他远端透传原生 git push |
| `gh-cn probe [--json] [--no-cache]` | 协议级探测候选 IP，输出真实可用直连 IP；结果缓存 300s；无可用 IP 时给出建议并 exit 1 |
| `gh-cn doctor` | 深度诊断：HTTPS 直连、真实可用 IP、镜像可用性、遗留 insteadOf、hosts 状态，最后给出结论 |
| `gh-cn hosts update [--dry-run]` | 拉取 GitHub520 列表，逐条校验后写入 `/etc/hosts`（需 sudo） |
| `gh-cn hosts restore` | 从 `~/.config/gh-cn/hosts.backup` 还原 hosts（需 sudo） |
| `gh-cn setup` | 非交互初始化：强刷探测 → 尽力写 hosts → 写默认配置 → 运行 doctor |
| `gh-cn status [--json]` | 速览路由配置、镜像前缀、缓存活 IP、hosts 状态、后台任务数 |
| `gh-cn disable` | 清理指向 `https://github.com/` 的全局 insteadOf 重写，并移除 hosts 中的 gh-cn / GitHub520 管理块 |
| `gh-cn config get <key>` | 读取配置 |
| `gh-cn config set <key> <value>` | 写入配置 |
| `gh-cn config list` | 列出全部配置键与取值说明 |
| `gh-cn mirror list` | 输出内置镜像站参考表（实际路由使用 `mirror_base`） |
| `gh-cn jobs [--json]` | 后台任务列表 |
| `gh-cn job <id> [--follow]` | 任务状态 + 日志尾部 40 行；`--follow` 跟踪到任务结束 |
| `gh-cn job cancel <id>` | 取消任务（kill 进程并标记 `cancelled`） |
| `gh-cn -v` / `--version` / `version` | 输出 `gh-cn v1.0.0` |
| `gh-cn -h` / `--help` / `help` | 显示帮助；每个子命令都支持 `-h` / `--help` |

未知命令会以 exit 2 退出并提示 `gh-cn --help`。退出码约定：`0` 成功；`1` 失败（网络全挂、拒绝推送、任务不存在、无可用 IP）；`2` 用法错误（未知命令、缺参数、未知子命令）。

## 通用 flags

以下 flags 适用于 `clone` / `pull` / `fetch` / `ls-remote`，可与原生 git 参数混排：

| flag | 说明 |
|---|---|
| `--async` | 后台执行（见「异步任务」），完成后桌面通知 |
| `--route=direct\|mirror` | 本次强制通道；缺省读 config `route`（默认 auto） |
| `--ip <ip>` | 钉死直连 IP；仍先做协议校验，不过则拒绝执行 |
| `--progress` / `--no-progress` | 进度开关（默认开；管道下也保持输出） |
| `--no-cache` | 跳过读取探测缓存（探测结果仍回写） |
| `--dry-run` | 仅打印将走的路由计划，不执行任何 git 网络动作 |
| `--json` | `probe` / `status` / `jobs` 的机器可读输出 |
| `-h` / `--help` | 帮助 |

原生 git 参数（如 `--depth 1`、`--prune`、`--recurse-submodules`）直接跟在命令后面透传。

## 异步任务

`--async` 会把整个 git 操作转入后台：

```bash
gh-cn clone --async --depth 1 https://github.com/octocat/Hello-World.git /tmp/hello
gh-cn jobs                       # 任务ID / 状态 / 耗时 / 内容
gh-cn job j1733456789           # 状态 + 日志尾部 40 行
gh-cn job j1733456789 --follow  # 跟踪到任务结束
gh-cn job cancel j1733456789    # kill 进程并标记 cancelled
```

- 任务 ID 形如 `j<epoch秒>`；日志 `~/.config/gh-cn/jobs/<id>.log`，状态 `~/.config/gh-cn/jobs/<id>.state`（`state` / `op` / `args` / `start`，结束后追加 `end` / `elapsed`），进程号单独记录在 `<id>.pid`。
- 状态机：`running → done | failed`，另有 `cancelled`。
- 后台进程会脱离父进程组（优先 `setsid`，macOS 无 `setsid` 时用 `python3 -c 'os.setsid(); os.execv(...)'`），父会话退出不影响任务执行。
- 若两者都不可用，会降级为 `nohup`：**父会话（终端）退出可能中断任务**，此时请安装 `python3` 或 `setsid` 后重跑。
- 任务结束时尽力发送桌面通知（macOS `osascript` / Linux `notify-send`）；缺少通知工具时静默跳过，不影响任务本身。

## 诊断与网络

### 协议级探活

中间设备会伪造 HTTP 200 或假 OK 页面，`nc` 连通、首页 200 都不能作为判据。`gh-cn` 只认真实的 git 协议响应：

```bash
curl -sS -m 6 --resolve "github.com:443:<ip>" \
  "https://github.com/octocat/Hello-World.git/info/refs?service=git-upload-pack"
```

响应体前 60 字节内包含 `service=git-upload-pack`（git pkt-line 头）才视为该 IP 真实可用。

- 候选池 = `/etc/hosts` 中 `github.com` 的 IP + 内置官方前端 IP：`140.82.112.21` `140.82.113.21` `140.82.114.21` `20.205.243.165` `20.205.243.166`（去重）。
- 候选 IP **并行**探测，最坏耗时约等于单个 IP 超时，而不是串行累加。
- 探测缓存 `~/.config/gh-cn/ipcache`：首行为写入时刻的 epoch 秒，其后每行一个 IP；TTL 300 秒；`--no-cache` 跳过读取但仍回写。

### 路由顺序

1. 目标判定：参数中有 GitHub URL，或当前仓库 origin 为 GitHub → 走路由；否则透传原生 git。
2. 通道决策：`--route` > config `route` > `auto`；`auto` = 先直连后镜像，`direct` 禁用镜像。
3. 直连阶段：依次尝试活 IP，注入 `http.curloptResolve=github.com:443:<ip>` 与低速超时保护，失败换下一条路。
4. 镜像阶段：先请求 `<mirror_base><owner/repo.git>/info/refs?service=git-upload-pack`，**结果恰好为 200**（未认证即可访问 = 公开仓库）才允许走镜像；非 200 时明确提示「凭据不可过公网镜像，已跳过镜像路由」。
5. 全部失败 → exit 1。

`--dry-run` 按上述顺序打印路由计划，不执行任何 git 网络动作。

### doctor 与 probe 的区别

- `doctor` 的 HTTPS 直连检查访问 `https://github.com`（10s 超时，2xx/3xx 视为通），与协议级探活相互独立、结论分开呈现。
- `probe` 只回答「哪些 IP 能跑 git 协议」。
- `doctor` 最终结论为：直连可用 / 走镜像 / 均不可用。

## 配置

配置文件 `~/.config/gh-cn/config`（`key=value`）：

| 键 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `route` | `auto` \| `direct` \| `mirror` | `auto` | 通道偏好；auto = 先直连后镜像 |
| `mirror_base` | 镜像前缀 URL | `https://gh-proxy.org/https://github.com/` | 实际镜像路由使用的前缀 |
| `push_policy` | `allow` \| `deny` | `allow` | GitHub 远端推送策略 |

```bash
gh-cn config list
gh-cn config get route
gh-cn config set route direct
gh-cn config set mirror_base https://ghfast.top/https://github.com/
gh-cn config set push_policy deny
```

镜像前缀需要满足 `url.<前缀>.insteadOf=https://github.com/` 的一次性替换语义，即以 `https://github.com/` 结尾。

`gh-cn mirror list` 输出的内置参考表（仅作展示，实际路由只用 `mirror_base`）：

| 名称 | 类型 | 前缀 | 备注 |
|---|---|---|---|
| GH-Proxy 主站 | File | `https://gh-proxy.org/https://github.com/` | Cloudflare 全球加速 |
| GH-Proxy 香港 | File | `https://hk.gh-proxy.org/https://github.com/` | 国内线路优化 |
| GH-Proxy EdgeOne | File | `https://edgeone.gh-proxy.org/https://github.com/` | EdgeOne 全球加速 |
| GH-Proxy Fastly | File | `https://cdn.gh-proxy.org/https://github.com/` | Fastly CDN |
| GHFast | File | `https://ghfast.top/https://github.com/` | GitHub 文件代理加速 |
| GitClone | Clone | `https://gitclone.com/github.com/` | 专注 git clone 加速 |

## push 策略

`push` 前解析目标远端（参数中的 remote 名或 URL 优先，否则 `origin`），识别这些 GitHub 形态：`https://github.com/*`、`http://github.com/*`、`git@github.com:*`、`ssh://git@github.com/*`。

| `push_policy` | GitHub 远端行为 | 其他远端 |
|---|---|---|
| `allow`（默认） | 走**直连**推送（活 IP + `http.curloptResolve`，失败换路重试），**绝不走镜像** | 透传原生 git push |
| `deny` | **直接报错 exit 1，零网络动作**：不尝试连接、不做 SSH 降级、不重试 | 透传原生 git push，不受影响 |

```bash
# 受管设备 / 公司合规环境
gh-cn config set push_policy deny

# 个人设备恢复推送
gh-cn config set push_policy allow
```

`deny` 模式下拒绝 GitHub 推送是**设计行为**，不是故障。SSH 形式的 GitHub 远端在 `allow` 模式下直接走 SSH 直连（不使用镜像，也不需要活 IP 注入）。

## 安全说明

1. **凭据只发往 github.com 本体**。镜像路由仅在「未认证即可访问」时使用；私有 / 需认证仓库一律跳过镜像，第三方镜像收不到任何认证信息。
2. **push 永远不走镜像**（镜像对 git 协议只读），推送仅走直连。
3. **不持久修改用户 git 环境**：不改 remote URL、不写持久 `url.*.insteadOf`、不动 gitconfig；所有 git 注入均用一次性 `-c` 参数。
4. **hosts 写入先校验、先备份**：只写入逐条校验通过的条目，写前备份至 `~/.config/gh-cn/hosts.backup`。
5. 不在任何日志、状态文件、输出中出现明文凭据。
6. `gh-cn` 本身不存储、不经手 token；凭据由 git 凭据助手管理。

`gh-cn disable` 会移除指向 `https://github.com/` 的全局 insteadOf 重写并清理 hosts 管理块；`sudo rm` 掉软链后即完全卸载。

## token 准备

访问私有仓库前，需要自备 GitHub **fine-grained Personal Access Token（PAT）**，并交给 git 凭据助手保存。`gh-cn` 自身不读取、不存储 token。

1. **生成**：GitHub → Settings → Developer settings → Personal access tokens → **Fine-grained personal access tokens** → Generate new token。
2. **最小权限**：
   - Repository access 选 **All repositories**，或仅勾选需要的仓库；
   - Permissions 中把 **Contents** 设为 **Read-only**（克隆 / 拉取私有仓库即可）；
   - 只有需要用 HTTPS 推送时，才把 Contents 改为 **Read and write**。
3. **有效期**：建议 ≤ 90 天并设置到期提醒；到期前重新生成。过期症状是 401 / 403，重新生成后用凭据助手更新即可。
4. **凭据存储**：交给 git 凭据助手管理——
   - macOS：`git credential-osxkeychain`（`git config --global credential.helper osxkeychain`）；
   - Linux：`libsecret` 助手（`git config --global credential.helper libsecret`）或 Git Credential Manager（`git config --global credential.helper manager`）。
5. **安全红线**：token 不得发到聊天、提示词文件、截图或任何第三方；一旦泄露，立即到 GitHub 撤销并重新生成。

首次访问私有仓库时，git 会通过凭据助手弹窗或提示输入用户名与 token（密码处填 token）。`gh-cn` 检测到镜像返回非 200 时会自动跳过镜像，因此私有仓库只会走直连。

## 卸载

```bash
# 1. 还原 git / hosts 环境（移除 insteadOf 重写与 hosts 管理块，hosts 部分需 sudo）
gh-cn disable

# 2. 删除软链（按你的安装方式二选一）
sudo rm -f /usr/local/bin/gh-cn
rm -f ~/.local/bin/gh-cn

# 3. 可选：删除配置、缓存与任务记录
rm -rf ~/.config/gh-cn
```

## 开发与测试

CI 工作流 [`ci.yml`](.github/workflows/ci.yml) 在 Ubuntu 与 macOS 上运行；macOS 额外用系统自带 `/bin/bash`（3.2）验证兼容性。覆盖：

- `bash -n` 语法检查与可执行位
- `-v` / `--help` / 每个子命令 `-h` / 未知命令与缺参数退出码（2）
- 不依赖网络的离线冒烟：`status --json`、`jobs --json`、`config get/set`、`mirror list`、`clone --dry-run`
- 敏感信息扫描（token / 私钥特征）

本地自检：

```bash
bash -n gh-cn.sh
./gh-cn.sh -v
./gh-cn.sh --help
```

## 故障排查

| 症状 | 原因 | 处理 |
|---|---|---|
| clone/fetch 报 `EBADF` / bad file descriptor（macOS + Homebrew git 特定版本） | brew git 与系统库兼容问题 | `brew unlink git`，改用系统 `/usr/bin/git` |
| 直连路由不生效、`http.curloptResolve` 被无视 | git < 2.37 不支持该配置且静默忽略 | 升级 git ≥ 2.37，或改用 `gh-cn hosts update` 的 hosts 直连方式 |
| 网页能打开 github，但 probe 全部失败 | 中间设备伪造 HTTP 200，网页可达 ≠ git 协议可用 | 以 `gh-cn probe` 结论为准 |
| 一段时间直连全挂，过一阵又恢复 | 直连窗口具有间歇性 | 等窗口；公开仓库可 `--route=mirror` 强制镜像 |
| 私有仓 clone 报「无可用直连 IP」 | 私有仓库不走镜像（凭据安全设计） | 等直连窗口恢复，或 `gh-cn hosts update` 后直连 |
| `hosts update` 提示需要 sudo 密码 | 写 /etc/hosts 需要权限 | 在自己的终端交互执行该命令 |
| 镜像路由 403/超时 | 公共镜像不稳定 | `gh-cn config set mirror_base` 换内置列表中的其他前缀 |
| push 报「当前为 deny 模式」 | push_policy=deny 拒绝 github 推送 | 属预期；个人设备可 `config set push_policy allow` |
| 后台任务随终端关闭中断 | 环境缺 setsid/python3，降级为 nohup | 安装 python3 或 setsid 后重跑 |
| 访问私有仓库报 401 / 403 | token 过期、权限不足或未配置凭据助手 | 按「token 准备」重新生成并更新凭据助手 |

更多线索：

```bash
gh-cn doctor          # 网络与路由整体结论
gh-cn probe --no-cache
gh-cn status
gh-cn jobs
```

## 许可证

本项目基于 [MIT License](LICENSE) 发布，Copyright (c) 2026 will2zhaoyc。
