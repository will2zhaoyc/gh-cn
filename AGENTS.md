# AGENTS.md — 给维护 gh-cn 的 AI 编程助手

本文件只记录改代码时必须知道的约束、命令与架构不变量。调用方契约见 [docs/agent-guide.md](docs/agent-guide.md)，部署运维见 [docs/ecs-deployment.md](docs/ecs-deployment.md)。

## 项目形态与目录

- `gh-cn.sh`：**唯一核心交付物**，单文件 Bash（兼容 bash 3.2+），`main` 入口在文件末尾，直接改这个文件，不存在构建/拼接步骤。
- `install.sh`：安装/卸载器，复制实体文件（绝不创建指向用户目录的 symlink）。靠 `grep -Eq "PROG=[\"']gh-cn[\"']"` 识别目标是否为 gh-cn 脚本——**`PROG="gh-cn"` 这一字面量行必须保留**。
- `tests/`：100% 离线 mock 测试（mock `curl`/`git`/`ssh`/`sudo`/`setsid` 等，不访问外网）。`helpers.sh` 提供沙盒基建，`test-*.sh` 每文件一组用例，`run-tests.sh` 汇总并以退出码 0/1 报告成败。
- `deploy/systemd/`：`gh-cn-probe@.service` / `.timer` 模板实例（按用户预热 IP 缓存）。
- `.github/workflows/ci.yml` / `release.yml`：CI 与 tag 校验发布。

## 常用命令

```bash
# 语法检查（Mac 自带 bash 3.2 与默认 bash 都要过）
bash -n gh-cn.sh install.sh tests/*.sh
/bin/bash -n gh-cn.sh

# 离线回归（默认测 PATH 里的 bash；Mac 上默认即 /bin/bash 3.2）
bash tests/run-tests.sh
BASH_BIN=/bin/bash bash tests/run-tests.sh

# 按函数名子串过滤部分用例
bash tests/run-tests.sh t_push

# 指定被测脚本（例如用旧版跑红灯对照）
GH_CN_SCRIPT=/path/to/old-gh-cn.sh bash tests/run-tests.sh

# ShellCheck（CI 以 -S warning 零容忍门禁；优先用项目容器运行时跑，不装野生二进制）
docker run --rm -v "$PWD:/mnt:ro" koalaman/shellcheck:stable -S warning gh-cn.sh install.sh
# 或直接系统包安装的 shellcheck：shellcheck -S warning gh-cn.sh install.sh
```

提交前必须通过：`bash -n`、`/bin/bash -n`、ShellCheck `-S warning`（0 warning）、默认 bash 与 `/bin/bash` 双跑全量测试全绿。改 Linux 专属路径（`setsid`、`/proc`、`ps -o pgid=`）时，建议再用 Linux 容器（如 `debian:13` 装 `git curl python3 procps`）跑一遍 `tests/run-tests.sh`。

## Bash 3.2 / macOS 硬约束（踩过的坑，别再踩）

1. **禁用 bash 4+ 特性**：不写 `declare -A`、`mapfile`/`readarray`、`wait -n`、`${var,,}`/`${var^^}`、关联数组；数组用 `arr=()` / `"${arr[@]+"${arr[@]}"}"`（兼容 `set -u` 空数组展开）。
2. **所有变量引用一律写 `${var}`，不要写裸 `$var`**：bash 3.2 在 UTF-8 locale 下遇到 `"$var（"`、`"$var）"` 等紧跟全角中文标点会把多字节字符字节吞进变量名，`set -u` 下直接报 `unbound variable`。
3. **不写 `set -e`**：脚本只 `set -uo pipefail`（`install.sh` 可 `set -eu`，`gh-cn.sh` 必须显式处理每个返回码，因为大量网络/git 失败需要捕获 rc 分类）。
4. **`case` 模式字符类**：拒绝空白/控制/非 ASCII 用 `local LC_ALL=C` 后 `*[![:graph:]]*`；不要写 `*[! -~]*`（bash 语法错误）或重叠模式（CI 的 ShellCheck SC2221/SC2222 会报错）。局部变量名不要在一个函数当数组、另一个函数当字符串同名混用（SC2178）。
5. **编码安全**：测试脚本顶部 `export LC_ALL=C`（避免 BSD sed 遇到截断半个 UTF-8 字符时报 `illegal byte sequence`）；任何往 `.state` / 配置写的用户输入先把换行/CR/Tab 换成空格并脱敏 userinfo。
6. **Python 后台启动**：macOS 无 `setsid` 时用 `python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' ...`——必须 `execvp`（搜 PATH），`execv("bash", ...)` 找不到 bash 会静默退出。

## Git 路由与全局配置规则（血泪经验）

- 覆盖单个 URL 用精确 `-c "url.<mirror_base_repo>.insteadOf=<target_url>"`，**不能**靠 `-c remote.<n>.url=...` 覆盖命名远端（多值 git config 会追加而不是替换）。
- 读远端原始地址用 `git config --get-all remote.<n>.url` / `pushurl`，**不要用** `git remote get-url`（它会应用 `insteadOf`，导致 `push_policy=deny` 被全局重写绕过，或把远端名误判为非 GitHub）。
- `direct_attempt` / `mirror_attempt` 依赖全局 `OP`（`clone`/`pull`/`fetch`/`ls-remote`）已赋值（在 `cmd_clone` / `cmd_relay` 里设置），漏设会往 git 传空子命令参数。
- 只改远端 URL 里 authority 最后一个 `@` 之前的 userinfo；脱敏输出用 `scheme://***@host/path`。
- 命令替换 `x="$(fn)"` 在子 shell 执行，**函数内对全局变量的赋值不会传回父 shell**——需要副作用（如 `cached_used`、日志偏移量 `DRAIN_OFFSET`）就内联或用全局回传变量，同时注意 stdout 别混进日志与返回值。

## 安全不变量（改动后必须有回归测试）

1. **push 永不走第三方镜像**；`push_policy` 只要不是严格 `allow`（包括配置文件里损坏/注入的值）一律 fail-closed 按 `deny`；`deny` 必须在任何 curl 探测或 `git push` 之前返回非零。
2. **私有/需认证仓库绝不送镜像**：镜像前必须未认证请求 `${mirror_base}${repo}.git/info/refs?service=git-upload-pack` 同时满足 HTTP 200（不跟随 `-L` 跳转到登录页）与首 29 字节 pkt 头 `001e# service=git-upload-pack`。
3. **镜像调用必须隔离凭据与全局改写**：`credential.helper=`、过滤全局/环境 `http.extraHeader`（用户显式传 `-c http.extraHeader` 时禁用镜像）、`submodule.recurse=false`/`fetch.recurseSubmodules=false` 并从透传参数剔除 `--recurse-submodules`/`--recursive`、过滤 github 全局 `insteadOf`，用精确到本仓库 `MIRROR_BVAL` 的 `url.<mirror>.insteadOf`。
4. **SSH URL 与非 GitHub URL 单次原生透传**：不做 HTTPS 探活循环、不改镜像、不污染退出码。
5. **非网络错误不重试**：冲突、本地修改覆盖、远端分支不存在、认证失败、权限拒绝、non-fast-forward、hook 拒绝、未知选项、`ls-remote --exit-code` 无匹配（rc=2）等直接返回 git 原始 rc。
6. **job 安全**：`jid` 必须匹配 `^j[0-9]{4,20}(-[0-9]{1,8})?$`（防 `../../` 路径穿越）；`__run` 内部入口必须同时校验 `GH_CN_INTERNAL_RUN=1` 与合法 `jid`；取消任务前必须校验 PID 命令行含 `__run` 与对应 `jid`（防 PID 复用误杀无辜进程），优先对整个独立进程组发信号，杀后清理子进程。后台子进程必须 `GIT_TERMINAL_PROMPT=0`、SSH `BatchMode=yes`。
7. **hosts 与配置写安全**：配置原子写（同目录 `mktemp` + `chmod 600` + `mv`）且 `mv` 失败返回非零；`hosts update` 非 dry-run 必须先验 `sudo -n`/root 权限再做任何网络请求；hosts 只替换完整闭合管理块，未闭合标记不吞后续行，首次原始备份绝不覆盖。

## 版本与发布纪律

- `VERSION` 在 `gh-cn.sh` 顶部定义，CI 从文件读取并与 `gh-cn.sh -v` 对比，**不要在 CI 或脚本里硬编码版本字符串断言**。
- 已发布 tag（如 `v1.0.0`）**绝不移动、绝不重打、绝不覆盖其 Release 资产**（仓库历史教训：移动 tag 会导致已下载用户拿到不同内容或缓存不一致）。
- 正式发布时：先把 `VERSION` 定稿（如 `1.1.0`），更新 `CHANGELOG.md`，打同名 tag `v<VERSION>`；`release.yml` 会校验 tag 名 == `v${VERSION}` 且 Release 不存在后才构建上传 `gh-cn.sh`、`install.sh`、`SHA256SUMS`。没有用户明确指令不要 push 或打 tag。
