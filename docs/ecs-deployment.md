# 在阿里云 ECS（Debian 13）部署 gh-cn

本文以目标环境 **阿里云北京 ECS（Debian 13 trixie，2C/2GiB，登录用户 `ecs-user`，具备免密 sudo）** 为蓝本，也适用于其它 Debian/Ubuntu 云主机。重点讲清楚：怎样安装才安全、怎样配置不影响机器上已有的 Web 服务、无头服务器怎样管凭据、公共镜像的真实可用性与边界，以及如何回滚。

## 1. 部署前先看这 4 条原则

1. **不碰已有服务**：本机已运行 Portal（Gunicorn `127.0.0.1:8000`，`portal.service`）、nginx（80/443，Let's Encrypt 证书自动续期）、Docker 等。`gh-cn` 不监听端口、不装常驻守护进程、不修改 nginx/防火墙/安全组，只作为命令行包装器运行。
2. **默认不改 `/etc/hosts`**：阿里云北京到 GitHub 的部分 IP 在协议层（git smart-HTTP）是可直连的，而且 `gh-cn` 直连模式通过 `git -c http.curloptResolve=github.com:443:<IP>` 单次绑定 IP，**不依赖 `/etc/hosts`**。ECS 上请使用 `gh-cn setup --no-hosts`（**不要**执行 `sudo gh-cn setup` 或 `sudo gh-cn hosts update`，后者会改 `/etc/hosts`）。
3. **实体文件安装，拒绝用户目录软链提权**：不要把 `/usr/local/bin/gh-cn` 软链到 `/home/ecs-user/...` 下的脚本——那会让 root 去执行一个普通用户可任意改写的文件（本地提权风险）。一律用仓库自带 `install.sh --system` 复制实体文件（`root:root` `0755`）。
4. **不要把 Mac 上的 GitHub token / 私钥整包拷到 ECS**：ECS 若只拉公开仓库，完全不需要 GitHub 凭据；确需拉私有仓库时按最小权限单独签发 deploy key 或 fine-grained PAT（见第 5 节）。

### 实测参考：这台北京 ECS 的网络与镜像表现（2026-12-30 实测）

- 直连：协议级探活（请求 `info/refs?service=git-upload-pack` 校验 `001e# service=git-upload-pack` pkt 头）能找到可用 IP（如 `20.205.243.166`，并行探测约 6s，缓存 5 分钟），随后 `ls-remote` / `clone` 直连成功。注意：`https://github.com` **首页** 10s 超时 ≠ git 协议不可用，`gh-cn` 的探活与路由以协议级结果为准。
- 内置 6 个公共镜像前缀在 ECS 阿里云 DNS/出站下实测：

| 镜像前缀 | ECS 实测 | 备注 |
|---|---|---|
| `https://gh-proxy.org/https://github.com/`（默认） | ✅ HTTP 200 且 pkt 头正常（约 2.0s） | 推荐默认前缀 |
| `https://gitclone.com/github.com/` | ✅ HTTP 200 且 pkt 头正常（约 0.7s） | **缓存型镜像**，最新 push 可能有同步延迟 |
| `https://hk.gh-proxy.org/...` / `https://edgeone.gh-proxy.org/...` | ⚠️ 收到响应头后传输卡住直至超时 | 在此网络不稳定 |
| `https://cdn.gh-proxy.org/...` | ❌ 超时 | 不可用 |
| `https://ghfast.top/...` | ❌ 阿里云 DNS 解析失败 | 当前解析失败 |

公共镜像可用性随时间波动，换网络/时间后请用 `gh-cn mirror test` 现场重测，不要照搬历史表格。

## 2. 从 Mac / 开发机安装到 ECS

假设本地已克隆仓库并包含 `1.1.0` 或更新版本（`gh-cn.sh` 中 `VERSION="1.1.0"`），且 `~/.ssh/config` 配好了 SSH 别名 `ecs`（非标准端口 `49222` 与密钥由 SSH 配置管理）：

```bash
# 在本地仓库根目录执行：打包必要文件上传到 ECS 临时目录（不上传整个 .git）
ssh -o BatchMode=yes ecs 'rm -rf /tmp/gh-cn-pkg && mkdir -p /tmp/gh-cn-pkg/deploy/systemd'
scp gh-cn.sh install.sh ecs:/tmp/gh-cn-pkg/
scp deploy/systemd/gh-cn-probe@.service deploy/systemd/gh-cn-probe@.timer ecs:/tmp/gh-cn-pkg/deploy/systemd/

# 在 ECS 上用 root 安装到 /usr/local/bin/gh-cn（复制实体文件、原子替换）
ssh ecs '
  set -e
  cd /tmp/gh-cn-pkg
  sudo ./install.sh --system
  ls -la /usr/local/bin/gh-cn
  file /usr/local/bin/gh-cn || true
'
```

`install.sh --system` 的保障：
- 复制实体文件到目标目录临时文件后 `chmod 0755` 并 `mv` 原子替换，**绝不生成 symlink**（即使旧路径是 symlink 也会被实体文件替换）。
- 若 `/usr/local/bin/gh-cn` 已存在但不是 gh-cn 脚本，安装器拒绝覆盖（除非显式加 `--force`）。
- 安装后自动执行 `bash <目标> -v` 自检版本。

> 部署后 ECS 本地也装有完整离线帮助文档（`root:root` `0644`），在服务器上工作的运维或 Agent 无需联网即可查阅：
> - `/usr/local/share/doc/gh-cn/README.md` — 完整使用手册与配置说明
> - `/usr/local/share/doc/gh-cn/agent-guide.md` — Agent / 脚本机器调用契约（JSON 字段类型、退出码、异步协议）
> - `/usr/local/share/doc/gh-cn/ecs-deployment.md` — 本文档
> - `/usr/local/share/doc/gh-cn/development-AGENTS.md` — 二次开发约束（修改 `gh-cn.sh` 代码前阅读）
> - `/usr/local/share/doc/gh-cn/CHANGELOG.md` — 修复清单

### 方式 2：从 GitHub 正式 Release 资产安装（不克隆仓库时）

GitHub Release 页面（如 `v1.1.0`）提供 `gh-cn.sh`、`install.sh`、`SHA256SUMS` 三个文件：

1. 下载后在本地先校验完整性：`shasum -a 256 -c SHA256SUMS`（Linux 上用 `sha256sum -c`）。
2. 上传到 ECS 同一临时目录后执行：`sudo ./install.sh --system`。
3. 装完核对二进制与官方资产哈希一致：`sha256sum /usr/local/bin/gh-cn`，应与 `SHA256SUMS` 中 `gh-cn.sh` 的值完全相同。

> **实测提醒（2026-12-30）**：从阿里云北京 ECS 直接 `curl https://github.com/.../releases/download/...` 会跳转到 `release-assets.githubusercontent.com` 并经常超时（实测 45s 无首字节返回）。推荐在本地电脑用 `gh release download v1.1.0 --repo will2zhaoyc/gh-cn` 下载并先本地校验 `SHA256SUMS`，再 `scp` 上传到 ECS 校验安装；不要把 ECS 未下完或半截下载的文件直接拿去安装。

### 以 `ecs-user` 身份初始化配置（不要全程 sudo）

```bash
ssh ecs '
  set -e
  # 以下全部以普通用户 ecs-user 执行（登录 ssh 默认就是 ecs-user）
  gh-cn config set route auto
  gh-cn config set mirror_base https://gh-proxy.org/https://github.com/
  gh-cn config set push_policy deny     # ECS 默认禁止经 gh-cn 推送到 GitHub，防止无凭据误推/误操作；需要推送见第 5 节

  # 初始化默认配置 + 强刷 IP 缓存 + 运行 doctor；--no-hosts 保证不改 /etc/hosts
  gh-cn setup --no-hosts

  gh-cn doctor --json
  gh-cn status --json
'
```

确认权限与属主（所有配置/缓存/状态文件属主应为 `ecs-user:ecs-user`，目录 `0700`、文件 `0600`）：

```bash
ssh ecs 'ls -ld ~/.config/gh-cn ~/.config/gh-cn/jobs; ls -la ~/.config/gh-cn'
```

> **为什么不建议 `sudo gh-cn setup` / `sudo gh-cn clone`？**
> 虽然 gh-cn 检测到自己以 root 且 `SUDO_USER` 存在时会解析 `SUDO_USER` 家目录并把新建配置/缓存 `chown` 回 `SUDO_USER`，但日常 git 操作以 root 跑还会遇到 git `safe.directory`（dubious ownership）、工作区文件属主变 root 等问题。正确做法是：**普通 git/配置/异步任务全部以 `ecs-user` 运行**；只有写 `/etc/hosts` 的 `gh-cn hosts update` 需要 root 权限（且 gh-cn 内部会自己调 `sudo -n`，不需要你手动加 `sudo`）。

## 3.（可选，推荐）配置 systemd 定时预热直连 IP 缓存

直连活 IP 有间歇性波动，缓存 TTL 为 300 秒。装一个每 5 分钟跑一次的后台 oneshot 预热任务，可以让 `ecs-user` 手动执行 `gh-cn clone` 时大概率直接命中缓存、省去约 6 秒探活等待。它不常驻内存、不监听端口、不碰 `/etc/hosts`。

```bash
ssh ecs '
  set -e
  sudo systemd-analyze verify /tmp/gh-cn-pkg/deploy/systemd/gh-cn-probe@.service /tmp/gh-cn-pkg/deploy/systemd/gh-cn-probe@.timer
  sudo install -m 0644 -o root -g root /tmp/gh-cn-pkg/deploy/systemd/gh-cn-probe@.service /tmp/gh-cn-pkg/deploy/systemd/gh-cn-probe@.timer /etc/systemd/system/
  sudo systemctl daemon-reload
  sudo systemctl enable --now gh-cn-probe@ecs-user.timer

  # 立即手动触发一次并确认缓存文件属主正确
  sudo systemctl start gh-cn-probe@ecs-user.service
  systemctl status gh-cn-probe@ecs-user.service --no-pager -l | head -n 15
  systemctl list-timers gh-cn-probe@ecs-user.timer --no-pager
  stat -c "%U:%G %a %n" ~/.config/gh-cn/ipcache
'
```

模板说明：
- 单元实例名 `gh-cn-probe@<用户名>.timer`，`User=` 交给 systemd 设置正确 `HOME`。
- `SuccessExitStatus=0 1`：因为无可用直连 IP 时 `probe` 返回 `1` 是正常探测结果（gh-cn 会自动回退镜像），不应当被 systemd 记成服务故障。
- `ProtectSystem=full` / `NoNewPrivileges=true` / `PrivateTmp=true`：只放行写用户家目录与私有 `/tmp`，且禁止写 `/etc`（即使被误调 hosts 也写不进系统目录）。

不需要定时预热时卸载定时器（不影响 `gh-cn` 本体）：

```bash
ssh ecs '
  sudo systemctl disable --now gh-cn-probe@ecs-user.timer
  sudo rm -f /etc/systemd/system/gh-cn-probe@.service /etc/systemd/system/gh-cn-probe@.timer
  sudo systemctl daemon-reload
'
```

## 4. 验证安装（公开仓库全链路）

```bash
ssh ecs '
  set -e
  gh-cn -v

  # ls-remote 的 stdout 必须只有 refs，不含提示符
  gh-cn ls-remote https://github.com/octocat/Hello-World.git HEAD

  # 前台 clone 到临时目录，验证 origin 保留官方地址
  rm -rf /tmp/gh-cn-smoke
  gh-cn clone --depth 1 https://github.com/octocat/Hello-World.git /tmp/gh-cn-smoke
  test "$(git -C /tmp/gh-cn-smoke config --get remote.origin.url)" = "https://github.com/octocat/Hello-World.git"
  rm -rf /tmp/gh-cn-smoke

  # 异步后台 clone + follow（跟踪到结束，done 退出 0）
  out=$(GH_CN_NO_NOTIFY=1 gh-cn clone --async --depth 1 https://github.com/octocat/Hello-World.git /tmp/gh-cn-async-smoke)
  echo "$out"
  jid=$(printf "%s\n" "$out" | grep -Eo "j[0-9]{4,20}(-[0-9]{1,8})?" | head -1)
  GH_CN_NO_NOTIFY=1 gh-cn job "$jid" --follow
  gh-cn job "$jid" --json
  rm -rf /tmp/gh-cn-async-smoke
'
```

> 镜像路由克隆后 `remote.origin.url` 仍是官方 `https://github.com/...`：gh-cn 用单次 `-c url.<镜像>.insteadOf=<本仓库官方URL>` 在传输层临时映射，不把镜像地址持久写进 `.git/config`。后续直连恢复后直接 `gh-cn pull` 或原生 `git pull` 即可。

## 5. 私有仓库凭据与 push 策略（无头服务器）

### 5.1 为什么 ECS 上不用 `libsecret`

桌面 Linux 常推荐 `git config --global credential.helper libsecret`，它依赖 D-Bus / GNOME Keyring 桌面会话解锁。无头 ECS 没有桌面 D-Bus 会话，SSH 登录进来调用 libsecret 会报 `Cannot autolaunch D-Bus without X11 $DISPLAY` 或卡在解锁。ECS 上请选下面两种之一：

**方案 A（推荐）：GitHub Deploy Key（SSH 专用密钥，按仓库授权）**

- 适用：只拉取特定 1~N 个私有仓库、希望权限严格限定在该仓库且天然走 SSH 直连。
- 在 ECS 上以 `ecs-user` 生成**专用新密钥**（绝不复用个人 Mac 私钥）：
  ```bash
  ssh-keygen -t ed25519 -f ~/.ssh/gh_deploy_<repo_name> -N "" -C "ecs-gh-deploy-<repo_name>"
  ```
- 把 `~/.ssh/gh_deploy_<repo_name>.pub` 加到 GitHub 对应仓库 **Settings → Deploy keys**（只读拉取不要勾 `Allow write access`）。
- 在 `~/.ssh/config` 给该仓库指定密钥（权限 `0600`）：
  ```
  Host github-deploy-<repo_name>
      HostName github.com
      User git
      IdentityFile ~/.ssh/gh_deploy_<repo_name>
      IdentitiesOnly yes
  ```
- 使用 SSH URL 克隆（gh-cn 对 SSH URL 单次原生透传、不探测、不走镜像）：
  ```bash
  gh-cn clone git@github-deploy-<repo_name>:OWNER/REPO.git
  ```
- 注意：ECS 出站需能连 `github.com:22` 或 `ssh.github.com:443`（阿里云北京实测均通）；若 22 被网络策略拦，可把 `HostName` 改为 `ssh.github.com`、`Port` 改为 `443`（前提是 URL 的 SSH host 匹配对应配置）。

**方案 B：Fine-grained Personal Access Token（HTTPS）**

- 最小权限：只勾选需要的仓库，`Contents: Read-only`（只在确需 HTTPS push 时给 `Read and write`），有效期 ≤ 90 天。
- 存储方式：无头环境用 git 内置 `store`（明文保存在 `~/.git-credentials`，靠 `0600` 权限保护），或用 `cache`（内存缓存，重登录失效）：
  ```bash
  chmod 700 ~
  git config --global credential.helper store
  # 首次 clone 时输入用户名（如 GitHub 用户名）和 token 作为密码；之后写入 ~/.git-credentials
  chmod 600 ~/.git-credentials 2>/dev/null || true
  gh-cn clone https://github.com/OWNER/PRIVATE_REPO.git
  ```
- 安全边界（gh-cn 已强制）：
  - 私有仓库未认证探活返回 401/404 → gh-cn **拒绝走公共镜像**，只走直连。
  - 即便公开仓库走镜像，gh-cn 也强制 `credential.helper=`（不让 git 向镜像域名发送已存的 github.com 凭据，且若全局配置了通配凭据助手也不会下发给镜像 URL），并过滤全局/环境 `http.extraHeader`；若你显式传了 `-c http.extraHeader=...`，gh-cn 直接禁用镜像。
  - **不要把 token 拼进 URL**（`https://x-access-token:ghp_...@github.com/...`），那会留存在 `.git/config` 和进程参数里。

### 5.2 在 ECS 上启用 push（谨慎）

默认部署我们设置了 `push_policy=deny`：ECS 上无交互终端、且防止 Agent/脚本误把本地实验提交推到远端仓库。若确认需要在这台机器推送，并已在上方配好 HTTPS 写权限 token 或写权限 deploy key：

```bash
gh-cn config set push_policy allow
```

`allow` 下 gh-cn 仍然保证：**push 永不走公共镜像**，HTTPS 只走直连活 IP（剥离全局 `insteadOf` 劫持），SSH 直接透传；要恢复禁止随时 `gh-cn config set push_policy deny`。

## 6. cron / Agent / CI 非交互调用注意

- 必须设置 `GH_CN_NONINTERACTIVE=1` 与 `GH_CN_NO_NOTIFY=1`（cron 没有终端，gh-cn 在 stdin 非 tty 时也会自动 `GIT_TERMINAL_PROMPT=0`，但显式设置更稳妥；后台异步任务同样默认禁用终端提示并给 SSH 加 `-o BatchMode=yes`）。
- cron 默认 `PATH` 极简（`/usr/bin:/bin`）。用 `install.sh --system` 装在 `/usr/local/bin/gh-cn` 时要在 crontab 或脚本里把 `/usr/local/bin` 加进 `PATH`。
- 用 `flock` 防止上一次拉取没结束又启动第二次改同一个工作区（git 自身会报 `index.lock` 冲突，gh-cn 不会替你合并锁冲突）：

```cron
*/15 * * * * PATH=/usr/local/bin:/usr/bin:/bin GH_CN_NONINTERACTIVE=1 GH_CN_NO_NOTIFY=1 flock -n /tmp/myrepo-sync.lock -c 'cd /srv/myrepo && gh-cn pull --ff-only >> /tmp/myrepo-sync.log 2>&1'
```

- 调用 `ls-remote` 时直接取 stdout 解析 refs 即可（stdout 不会被提示符污染）；脚本/Agent 详细契约见 [`agent-guide.md`](agent-guide.md)。

## 7. 公共镜像的供应链与缓存滞后风险（必读）

公共镜像本质是第三方 HTTP 代理，理解它的能力边界：

1. **缓存滞后**：如 `gitclone.com` 属于缓存型镜像，刚 push 的 commit 可能还没同步（表现为 clone 成功但 HEAD 是旧 commit，或某个新 commit 拉不到）。`gh-proxy.org` 更接近实时转发，但仍取决于其回源与缓存策略。**生产部署拉固定版本时，最稳妥的是核对期望的完整 commit SHA 或校验 GPG/SSH 签名 tag**，不要盲信分支名最新位置。
2. **理论上的篡改风险**：镜像运营方技术上可以给公开仓库返回伪造的 refs 和对象（Git SHA-1 内容寻址能防对象内容被改而哈希不变，但**防不了 refs 指向另一个由攻击者构造、哈希自洽的仓库历史**）。因此 gh-cn 只把镜像当作“直连全部失败时的公开仓库兜底”，并要求镜像也必须返回正确的 git pkt 协议头（挡住只返回 HTML 假 200 的假镜像/ captive portal）。**涉及资金、核心生产、私钥敏感的仓库，优先直连或私有代理，不依赖公共镜像。**
3. **子模块与 LFS**：镜像路由只映射主仓库 URL 且关闭了递归子模块（防止 `.gitmodules` 里的地址绕过镜像公开性校验与凭据保护）。子模块请在主仓库拉下后用原生 `git submodule update --init`（SSH 或直连）拉取；Git LFS 对象下载不保证经过公共 git 镜像，重要 LFS 仓库建议在直连可用时拉取。
4. **URL 格式限制**：`mirror_base` 是任意合法 `http(s)://host/prefix` 前缀（无需以 `https://github.com/` 结尾），gh-cn 会把本仓库官方 URL（`https://github.com/owner/repo.git`）通过精确 `insteadOf` 映射到 `<mirror_base>owner/repo.git`（自动补尾 `/`）。镜像前缀不允许带 `@` userinfo（防止把凭据写进镜像配置）、空格或控制字符。

## 8. 回滚与卸载

### 回滚到指定旧版本脚本

gh-cn 是单文件脚本，回滚只需拿旧版本 `gh-cn.sh` 重新执行安装（配置向后兼容）：

```bash
# 在存有旧版 gh-cn.sh 的目录
sudo ./install.sh --system   # 若覆盖的是 gh-cn 文件会直接原子替换；非 gh-cn 文件需显式 --force
gh-cn -v
```

### 完整卸载

```bash
ssh ecs '
  # 1) 停掉可选的定时预热（如果装过）
  sudo systemctl disable --now gh-cn-probe@ecs-user.timer 2>/dev/null || true
  sudo rm -f /etc/systemd/system/gh-cn-probe@.service /etc/systemd/system/gh-cn-probe@.timer
  sudo systemctl daemon-reload

  # 2) 清理全局 insteadOf（如果有）与 hosts 管理块（如果没写过 hosts 不会有块，不动其它行）
  gh-cn disable || true

  # 3) 卸载二进制（只删确认为 gh-cn 的文件，绝不碰配置目录）
  sudo ./install.sh --uninstall --system
  # 若装的是用户级：./install.sh --uninstall --user

  # 4) 可选：删除用户配置/缓存/任务历史（卸载器不会自动删，避免误删用户数据）
  rm -rf ~/.config/gh-cn
'
```

清理临时安装包目录：

```bash
ssh ecs 'rm -rf /tmp/gh-cn-pkg'
```

## 9. 故障排查速查

| 现象 | 原因 | 处理 |
|---|---|---|
| `doctor --json` 里 `https_ok=false` 但 `verdict=direct` | `github.com` 首页被中间链路丢弃/超时，但 git smart-HTTP 直连 IP 正常 | **正常**，以 `verdict` / `direct_ips` 为准 |
| `probe --json` 返回空数组且 rc=1 | 当前时段直连 IP 全被阻断（直连窗口间歇性） | 等窗口恢复，或公开仓库用 `--route=mirror` / `route=auto` 走镜像；`mirror test --json` 查可用镜像 |
| `clone` 私有仓库报「直连失败且不可走镜像」 | 私有仓库安全策略：凭据不能送第三方公共镜像 | 配置直连可用窗口（或 `hosts update` / 代理）并配好 SSH deploy key / PAT；不要为了图快改镜像直连私有库 |
| `push` 返回 1 提示 `push_policy=deny` | ECS 默认安全配置，属设计行为 | 确认凭据与权限后 `gh-cn config set push_policy allow` |
| `hosts update` 非 dry-run 立刻报错 rc=1 且无网络请求 | 无 `sudo -n` 免密权限且非 root | 先 `sudo -v` 缓存 sudo 凭据（脚本调 `sudo -n` 不会弹交互密码框）或配置免密 sudo；ECS 推荐直接不用 hosts |
| 后台任务查不到 `running` 但机器重启过 | 机器重启后旧 PID 不存在 | `gh-cn jobs` / `job <id>` 会自动对账成 `failed`（`rc=-1`），重新发起任务即可 |
| `git clone` 报 `remote: Invalid username or token` 或 401/403 | token 过期/权限不足，或 credential.helper 缓存了旧凭据 | 更新 `~/.git-credentials` 对应行或 `git credential reject`，检查 PAT 有效期与仓库勾选范围 |
