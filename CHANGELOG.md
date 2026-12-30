# Changelog

版本遵循语义化版本 2.0.0（https://semver.org/lang/zh/ ）。
格式基于 Keep a Changelog（https://keepachangelog.com/zh-CN/1.1.0/ ）。

> 版本与 tag 纪律：已发布 tag（含 `v1.0.0`）一经发布绝不移动或覆盖 Release 资产；发布新 tag 前必须使 tag 名严格等于 `v${VERSION}`（CI `release.yml` 强制校验）。

## [1.1.0] - 2026-12-30

针对 `1.0.0` 在真实环境（macOS bash 3.2.57、Debian 13 bash 5.2.37 / git 2.47.3、阿里云北京 ECS）审计发现的问题做了系统修复。新增 **50 个 100% 离线 mock 回归测试**（同一套用例对原版跑出 46 项失败对照，新版在 macOS bash 3.2 与 Linux Debian 13 上均 50/50 通过），ShellCheck `-S warning` 0 告警。

### Security（安全修复）

- **push 策略防绕过与 fail-closed**：
  - `push_policy=deny` 不再因全局 `url.*.insteadOf` 改写 `git remote get-url` 结果而放行非 github 域名绕过；改读 `git config --get-all` 原始 `pushurl`/`url` 并结合 SSH `Host` 别名（`ssh -G` 解析 `hostname`）与本地 URL 展开识别真实目标。
  - 配置文件中 `push_policy` 若为损坏或注入后的非法值，fail-closed 按 `deny` 执行；`deny` 在任何 curl 探活或 `git push` 之前直接返回 `1`（零网络动作）。
  - 补全 `--repo` / `--repo=`、`pushurl`、`remote.pushDefault`、`branch.*.pushRemote`、带 `/` 的远端名、`--` 后参数的目标解析。
  - `allow` 下直连 push 同样剥离全局 github `insteadOf` 临时劫持，保证 push 永不流向镜像。
- **镜像路由凭据与供应链隔离**：
  - 镜像可用性不再只看 HTTP 200（HTML 假 200 会被误判）：必须未认证请求（不跟随 `-L` 跳转）返回 HTTP 200 且首 29 字节精确等于 git pkt 头 `001e# service=git-upload-pack`。
  - 镜像 git 调用强制 `-c credential.helper=`、禁用子模块递归（`submodule.recurse=false` / `fetch.recurseSubmodules=false` 并移除 `--recurse-submodules` / `--recursive` 透传参数），通过过滤后的临时 `GIT_CONFIG_GLOBAL` 副本剔除全局 `http.extraHeader` 与 `credential.helper`，同时保留 `http.proxy` 等非 github 配置；用户显式传 `-c http.extraHeader` 时禁用镜像。
  - 用精确到单仓库官方 URL 的 `url.<mirror_base_repo>.insteadOf=<target_url>` 替代宽泛前缀改写，只影响目标仓库；命名远端参数保留，`remote.origin.url` 不被持久改写成镜像地址。
- **`config set` 注入与原子性**：拒绝换行、CR、Tab、空格及镜像 userinfo（`@`）等非法字符，防止通过 `mirror_base=https://x/\npush_policy=allow` 注入绕过 `deny`；同目录 `mktemp` + `chmod 600` + `mv` 原子替换，`mv` 失败返回非零、保留旧值并清理临时文件，不虚报成功。
- **job 安全加固**：
  - 严格白名单校验任务 ID（`^j[0-9]{4,20}(-[0-9]{1,8})?$`），杜绝 `job cancel ../../victim` 路径穿越修改/杀死外部文件与进程；隐藏内部子命令 `__run` 必须带 `GH_CN_INTERNAL_RUN=1` 且 ID 合法，否则返回 `2` 不写任何文件。
  - 取消或处理 `.pid` 前先校验 PID 合法性（数字、`>1`、`kill -0` 存活）且 `ps -o args=` 命令行包含 ` __run ` 与本任务 ID，防止 PID 复用误杀无关进程；确认进程组 `pgid == pid` 时才向整组发信号（否则递归清理子进程），避免无差别 `kill -TERM -pid`。
- **安装安全**：新增 `install.sh`，复制实体文件并原子替换（绝不建指向用户目录的 symlink），识别并拒绝覆盖/删除非 gh-cn 文件（除非 `--force`）；替换 README 中 `sudo ln -sf` 用户目录脚本的提权隐患建议。

### Fixed（Bug 修复）

- **异步任务系统全面修复**：
  - 修复 macOS 下 `--async` 静默挂死/退出的根因：`python3` 回退使用 `os.execvp`（搜索 PATH）替代 `os.execv("bash", ...)`；`setsid` → `python3 os.setsid()` → `nohup` 三级回退。
  - 任务 ID 改为原子 `noclobber` 抢占 `.state`，同秒并发冲突自动追加 `-1`、`-2`（修复 10 个并发任务互相覆盖只剩 3 个状态文件的问题）。
  - 后台子进程强制非交互：`GIT_TERMINAL_PROMPT=0`（调用者未显式设置时）与 `GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15"`，避免后台任务卡在账号密码输入；无 `DISPLAY`/`WAYLAND`/`DBUS` 的 Linux 不调用 `notify-send`，有 `timeout` 限制通知 3 秒。
  - 自动对账死进程状态：`status`/`jobs`/`job`/`cancel` 会核对 `.pid` 与命令行签名，进程已退出或 PID 被复用时标为 `failed` 并清理 `.pid`；`.pid` 尚未生成设 5 秒启动宽限期避免误杀刚派生的任务。
  - `job cancel` 取消整个进程组并等待最多 2s 后补 `SIGKILL`，修复子进程（git/sleep）残留成孤儿的问题；对已非 `running` 的任务幂等返回且不发信号。
  - `job <id> --follow` 改为从第 0 字节增量读取完整日志并在结束后补读尾日志（修复只看尾部 40 行丢日志、以及把日志混进偏移变量报 `integer expression expected` 的问题）；结束打印摘要，`done` 返回 `0`，`failed`/`cancelled` 返回 `1`。
  - `.state` 记录真实的 `end`/`elapsed`/`rc`；`args` 不再重复 `clone` 命令名前缀；`redact_userinfo` 按 authority 最后一个 `@` 脱敏（密码含 `@` 不漏后半段，路径含 `@` 原样保留），并正确转义全部 `0x00–0x1F` 控制字符使 `jobs --json`/`status --json` 恒为合法 JSON。
- **路由与 git 参数解析修复**：
  - SSH URL 与非 GitHub URL 改为**单次原生 `git` 透传**：修复把 `git@github.com:...` 当 HTTPS 循环 curl 探活、`--route=mirror` 把 SSH 改成 HTTPS 镜像、SSH 失败被重试多次且退出码从 128 被改成 1 的问题。
  - 非网络错误不再盲重试：merge 冲突、本地修改将被覆盖、远端分支不存在、认证失败、non-fast-forward、protected branch、hook 拒绝、未知选项（129）、`ls-remote --exit-code` 无匹配（2）等立即返回 git 原始退出码；其它未识别的 stderr 也保守返回原 rc 而不瞎换路。
  - `http.curloptResolve` 版本判断剥离 `-rc1` 等预发布后缀再比较；`--ip` 严格校验 IPv4（拒绝 `1.2.3.4,evil` 等非法输入，返回 `2` 且零探测）。
  - `ls-remote` stdout 不再混入 `ℹ`/`✔` 提示信息（统一走 stderr）；不再给 `ls-remote` 注入它不支持的 `--progress`，同时原生透传 `--no-progress`；`--progress` 仅对 `clone/pull/fetch` 透传。
  - 尊重 `--` 分隔符（`--` 后的 `--async` 不再触发异步任务）；按各 git 子命令真实的布尔/取值选项表解析位置参数（`--upload-pack` 等取值选项的值不再误当 URL，`ls-remote -b` 正确视为布尔 `--branches`）。
  - `pull`/`fetch`/`ls-remote` 无远端参数时读取 `branch.<cur>.remote`（非 `.`）再回退 `origin`；显式指定远端名（含带 `/` 的名字、`upstream` 等）时检查**该远端**原始 URL 而不是错查 `origin` 的镜像公开性。
  - 修复直连函数 `OP` 未赋值导致给 git 传空子命令参数的问题；修复 `direct_attempt`/`mirror_attempt` 局部变量赋值顺序覆盖与命令替换子 shell 丢副作用问题。
  - 缓存 IP 全部网络失败且本次用了缓存时，自动 fresh 重新探活并对新出现的 IP 重试，不再死抱旧缓存直接回退镜像。
  - `clone` 目标目录已存在非空/是符号链接/同名普通文件时在探活前直接拒绝（rc=1）；每次换路前安全清理本次产生的部分 clone 残留（含 bare 特征，路径与符号链接严格防护），避免下一次尝试报「目录非空」。
- **hosts / disable / JSON 修复**：
  - `hosts update` 非 dry-run 在任何网络请求前先检查 root 或 `sudo -n` 可用，无权限立即报错返回 `1`；root 运行不再要求系统必须存在 `sudo` 二进制。
  - 兼容 CRLF 行尾；只清理完整闭合的管理块，遇到未闭合 `# === gh-cn BEGIN ===` 保留其后所有原有 hosts 行；`hosts.backup` 只在不存在时创建原始基线备份（`0600`），多次 update 不再覆盖原始备份导致 `hosts restore` 回不去最初状态。
  - `disable` 完整清理指向 github 的多值 `insteadOf` 并保留同 key 下非 github 的 value；清理 hosts 时若无权限如实返回非零，不虚报成功。

### Added（新增能力）

- `install.sh` 安装/卸载脚本：支持 `--user`（`~/.local/bin`）、`--system`（`/usr/local/bin`）、`--prefix`/`--bindir <dir>`（含空格路径）、`--uninstall`、`--force`，三种安装模式互斥校验，幂等卸载，装后自检 `bash <目标> -v`。
- 子命令增强与新增：
  - `doctor --json` 与 `--use-cache`：输出 `https_ok`（bool）、`https_code`（string）、`direct_ips`、`direct_resolve_supported`、`mirror_ok`、`mirror_base`、`insteadof_count`、`hosts_status`、`git_version`、`curl_version`、`verdict`（`direct`/`mirror`/`unavailable`），网络全挂返回 `1`。
  - `mirror test [--json]`：并发实测当前配置镜像与内置 6 个镜像前缀的 pkt 头与 HTTP 状态、耗时（毫秒）。
  - `setup --no-hosts`（别名 `--skip-hosts`）：服务器不改 `/etc/hosts` 的非交互初始化。
  - `hosts status`、所有子命令（含 `hosts update -h`、`job cancel -h`、`version -h` 等）统一的 `-h` 帮助返回 `0`。
  - `status --json` 增加 `jobs`（运行中数量）、`jobs_total`；`jobs --json` 保留 `elapsed` 字符串兼容字段并补充数值 `start`/`end`/`rc`；`job <id> --json` 输出单任务对象。
- 环境变量支持：`GH_CN_CONFIG_DIR`、`GH_CN_HOSTS_FILE`、`GH_CN_HOSTS_BACKUP`、`GH_CN_EXTRA_IPS`、`GH_CN_NONINTERACTIVE`、`GH_CN_NO_NOTIFY`、`NO_COLOR`；`sudo`（`SUDO_USER`）运行时家目录与新建文件属主自动归属真实用户。
- `deploy/systemd/gh-cn-probe@.service` 与 `.timer` 模板：按用户定时预热直连 IP 探活缓存（含沙盒硬化与 `SuccessExitStatus=0 1`）。
- 文档体系：根目录 `AGENTS.md`（面向开发 Agent）、`docs/agent-guide.md`（面向调用 CLI 的 Agent/脚本，含精确 JSON 字段/类型/退出码契约）、`docs/ecs-deployment.md`（面向 ECS 部署与运维）；`README.md` 全面勘误与扩充。
- CI / Release 工作流升级：
  - `ci.yml` 版本号从 `gh-cn.sh` 动态读取，不再硬编码 `v1.0.0`；覆盖 `ubuntu-latest`、macOS 默认 bash、macOS 系统 `/bin/bash`（3.2）三个矩阵全量跑 50 个离线测试；增加 ShellCheck `-S warning` 零告警门禁与安装器隔离测试，保留敏感信息扫描。
  - 新增 `release.yml`：推送 `v*` tag 时强校验 `tag == v${VERSION}` 且 Release 不存在，通过测试后上传 `gh-cn.sh`、`install.sh` 与 `SHA256SUMS`；绝不移动已有 tag。

## [1.0.0] - 2026-12-04

### Added
- 首个正式版发布：clone/pull/fetch/ls-remote 智能路由（直连活 IP → 公开仓库镜像，失败自动换路重试）
- 协议级探活（info/refs git pkt-line 校验，防伪造响应）+ 5 分钟探测缓存 + 并行探测
- --async 异步任务系统：jobs / job [--follow] / job cancel，脱离进程组，桌面通知
- hosts 校验式管理：GitHub520 列表逐条校验后写入，备份/恢复/遗留块清理
- 全生命周期命令：probe / doctor / hosts / setup / status / disable / config / mirror
- push 策略 push_policy（默认 allow 直连推送；deny 合规模式零网络动作拒绝 github 推送）
- probe/status/jobs --json 机器可读输出；每个子命令 -h/--help；退出码 0/1/2
