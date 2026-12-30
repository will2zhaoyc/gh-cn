# gh-cn 调用方指南（给 AI Agent、脚本与 CI）

本文约定 **Agent / 自动化脚本调用 `gh-cn` 命令时** 的稳定契约：stdout/stderr 流向、JSON 字段名与类型、退出码、异步任务协议、环境变量和安全边界。字段与行为以 `1.1.0` 实现为准并有离线回归测试锁定。

> 如果你是来修改 gh-cn 代码的 AI 助手，请改看仓库根目录 [`AGENTS.md`](../AGENTS.md)。

## 1. 一句话原则

- 机器解析一律加 `--json`（支持 `probe`、`doctor`、`status`、`mirror test`、`jobs`、`job <id>`）并用 JSON 解析器读 **stdout**，不要用正则解析人类提示。
- 非交互场景显式设 `GH_CN_NONINTERACTIVE=1` 与 `NO_COLOR=1`（gh-cn 在 stdin 非 tty、`GH_CN_NONINTERACTIVE=1` 或后台任务时，若调用者未显式设置 `GIT_TERMINAL_PROMPT`，自动设为 `0` 防止 git 卡住等密码）。
- 永远不要把 token 写进 URL（如 `https://user:token@github.com/...`）传给 gh-cn；即使 gh-cn 会在自己的状态/日志里脱敏 userinfo，git 进程参数与上游 `.git/config` 仍可能留存。凭据交给 git 凭据助手或 SSH key。

## 2. 退出码总表

| 退出码 | 含义 | 典型场景 |
|---|---|---|
| `0` | 成功 | 命令成功；`job <id> --follow` 跟踪的任务最终 `done`；`doctor` 结论为 `direct` 或 `mirror`；`probe`/`mirror test` 至少 1 项可用；所有 `-h`/`--help`；裸 `gh-cn` 打印帮助 |
| `1` | 运行期失败（参数本身合法） | 直连与镜像全部失败；`push_policy=deny` 拒绝 GitHub push；私有仓库直连失败不能走镜像；clone 目标目录已存在且非空；`doctor` 结论 `unavailable`；`probe`/`mirror test` 零可用；`job <id> --follow` 最终状态非 `done`（`failed`/`cancelled`）；`job`/`job cancel` 格式合法但 `.state` 不存在；`hosts update` 无 sudo 权限；`disable` 部分清理失败 |
| `2` | 用法/参数错误（不发生业务副作用） | 未知子命令；缺必填参数（如 `clone` 无 URL、`job` 缺 id）；非法 `--route`；`--ip` 不是合法 IPv4；`config set` 键名/值非法；job id 格式非法（含路径穿越）；未知子命令选项 |
| **git 原始非零码** | **非网络类 git 失败直接透传，不盲重试** | 分支/引用不存在（`git` 常为 `128`，`ls-remote --exit-code` 无匹配为 `2`）、merge 冲突/本地修改将被覆盖（常为 `1`）、未知 git 选项（`129`）、认证失败、non-fast-forward、hook 拒绝等 |

**Agent 决策提示：**
- 收到 `2`：改调用参数，**不要重试同一命令**。
- 收到 git 透传的非网络退出码（例如 `ls-remote` 分支不存在 `2`、本地冲突 `1`）：这是目标仓库的真实状态，不要当成“网络抽风”去换 IP/换镜像死循环；注意 `ls-remote --exit-code` 返回 `2` 表示引用不存在而非参数错误（gh-cn 内部区分，你的脚本若调 `ls-remote --exit-code` 应按 git 语义理解）。
- 收到 `1` 且非上述策略拦截：网络/直连/镜像均不可用，可稍后重试或检查 `gh-cn doctor --json`。

## 3. stdout / stderr 契约

| 场景 | stdout | stderr |
|---|---|---|
| `ls-remote`（前台） | **只有 git 原生 refs 行**（`<sha>\t<ref>`），不含 `ℹ`/`✔` 提示 | 路由/进度/错误提示与 git stderr |
| `clone` / `pull` / `fetch`（前台） | 原样透传 git 自身写到 stdout 的内容 | gh-cn 的 `ok/info/warn` 与 git 进度/错误 |
| `push` | 透传原生 git（含原生 `--dry-run` 透传） | 策略拒绝/提示/git 输出 |
| 任意 `--json` 模式 | **单行合法 JSON**（`jobs --json` 空列表精确为 `[]`） | 提示/警告（如需干净 stderr 日志可重定向到文件） |
| `--dry-run`（clone/pull/fetch/ls-remote） | 纯路由计划文本（不做探活、不发 git 网络传输、不创建目录/配置目录） | 空或用法错误 |
| `hosts update --dry-run` | **纯 hosts 管理块文本**（`# === gh-cn BEGIN ===` 到 `# === gh-cn END ===`），可直接管道预览 | 校验剔除原因、进度 |
| `probe` / `doctor` / `status` / `mirror test` / `mirror list` / `config get` / `config list`（人类模式） | 结果文本/表格 | 警告（如配置文件值非法时的回退提示） |
| `clone --async` 等 `--async` 启动（前台父进程） | 两行文本：`✔ 已启动后台任务 <jid>（op=<op>）` 和查看/取消提示（stdout 非 tty 时无 ANSI 颜色） | 预检失败错误 |

### 从 `--async` 启动输出提取任务 ID

`--async` 启动消息目前是人类文本而非 JSON（stdout），可靠提取方式：

- 正则匹配 `j[0-9]{4,20}(-[0-9]{1,8})?`（首个匹配即本次任务 ID，因为后续提示里的 id 与它相同）；
- 或在启动后立即查 `gh-cn jobs --json`，取第一条（按启动时间**新到旧**排序）。

注意：`--async` 会在后台派生**前**同步预检参数（`async_precheck`）：非法参数、`clone` 缺 URL、clone 目标目录已存在且非空会**当场同步返回 2 或 1，不生成后台任务**。启动成功返回 `0` 只代表后台任务已派发，不代表 git 已完成——必须轮询 `job <id> --json` 或用 `job <id> --follow` 看最终 `state`/`rc`。

## 4. `--json` 精确字段与类型

以下全部经过 Python `json.load` 解析兼容（控制字符已转义）：

### `gh-cn probe --json`（可选 `--no-cache`）
```json
{"live":["20.205.243.166"],"ttl":300}
```
- `live`：`string[]`，协议级验证通过的 IPv4 列表；无可用时 `[]` 且退出码 `1`。
- `ttl`：`int`，缓存有效期秒数（固定 `300`）。

### `gh-cn doctor --json`
```json
{"https_ok":true,"https_code":"200","direct_ips":["20.205.243.166"],"direct_resolve_supported":true,"mirror_ok":true,"mirror_base":"https://gh-proxy.org/https://github.com/","insteadof_count":0,"hosts_status":"未配置（路由不依赖 hosts，属正常）","git_version":"2.54.0","curl_version":"8.7.1","verdict":"direct"}
```
- `https_ok`：`bool`（`https://github.com` 首页 10s 内 2xx/3xx）；`https_code`：**`string`**（如 `"200"`，失败常为 `"000"`）。
- `direct_ips`：`string[]`，协议级活 IP；`direct_resolve_supported`：`bool`（git ≥ 2.37 支持 `http.curloptResolve`）。
- `mirror_ok`：`bool`（配置镜像对测试仓库 pkt 校验通过）；`mirror_base`：`string`。
- `insteadof_count`：`int`（全局 gitconfig 中 `url.*.insteadof` 条目数）；`hosts_status`：`string`。
- `git_version`、`curl_version`：`string`（纯版本号，如 `"2.47.3"`）；`verdict`：`string`，枚举 `"direct" | "mirror" | "unavailable"`。
- 退出码：`verdict` 为 `direct` 或 `mirror` 时 `0`，`unavailable` 时 `1`。**注意 `https_ok=false` 但 `verdict="direct"` 是正常的**（GitHub 首页超时不代表 git smart-HTTP 协议不通，探活以 `direct_ips`/`verdict` 为准）。

### `gh-cn status --json`
```json
{"route":"auto","mirror_base":"https://gh-proxy.org/https://github.com/","push_policy":"allow","cached_ips":["20.205.243.166"],"jobs":0,"jobs_total":0,"insteadof_count":0,"hosts_status":"...","version":"1.1.0"}
```
- `route`：`"auto"|"direct"|"mirror"`；`push_policy`：`"allow"|"deny"`（非法配置已 fail-closed 成 `"deny"`）。
- `cached_ips`：`string[]`（未过期缓存 IP，不做网络刷新）；`jobs`：`int`（对账后仍在 `running` 的任务数）；`jobs_total`：`int`（`.state` 总数）；`insteadof_count`：`int`；`hosts_status`、`version`：`string`。
- 退出码恒 `0`（除非严重内部错误）。

### `gh-cn mirror test --json`
```json
[{"mirror_base":"https://gh-proxy.org/https://github.com/","ok":true,"http_code":"200","pkt":true,"time_ms":2031}]
```
- 顶层为数组；`mirror_base`：`string`（末尾带 `/`）；`ok`：`bool`（HTTP 200 且 pkt 前缀正确）；`http_code`：**`string`**；`pkt`：`bool`；`time_ms`：`int`（毫秒，失败时可能为估算耗时）。
- 退出码：至少一个 `ok=true` 返回 `0`，全挂返回 `1`；`mirror_base` 排在数组第一个。

### `gh-cn jobs --json` 与 `gh-cn job <id> --json`（注意差异！）

`jobs --json`（数组，每项字段）：
```json
[{"id":"j1798644392","state":"running","op":"ls-remote","args":"https://github.com/octocat/Hello-World.git HEAD","elapsed":"0","start":1798644392,"end":0,"rc":-1}]
```

`job <id> --json`（单个对象）：
```json
{"id":"j1798644392","state":"done","op":"ls-remote","args":"https://github.com/octocat/Hello-World.git HEAD","start":1798644392,"end":1798644394,"elapsed":2,"rc":0}
```

字段对照（**最容易踩坑的是 `elapsed` 类型**）：

| 字段 | `jobs --json` 数组元素 | `job <id> --json` 对象 | 说明 |
|---|---|---|---|
| `id` | `string` | `string` | 任务 ID，形如 `j1798644392` 或同秒冲突时的 `j1798644392-1` |
| `state` | `string` | `string` | `running` / `done` / `failed` / `cancelled` |
| `op` | `string` | `string` | `clone` / `pull` / `fetch` / `ls-remote` / `push` |
| `args` | `string` | `string` | 参数拼接摘要（不含命令名前缀，已脱敏 userinfo、控制字符转空格） |
| `elapsed` | **`string`**（兼容 v1.0） | **`int`** | 运行中 `jobs` 列表给当前已运行秒数字符串，单任务详情给整数秒 |
| `start` | `int` | `int` | 启动 epoch 秒 |
| `end` | `int` | `int` | 未结束为 `0`，结束后为完成 epoch 秒 |
| `rc` | `int` | `int` | 运行中 `-1`；结束为真实退出码（如 `0`、`128`）；取消为 `143`；对账发现异常退出未写 rc 为 `-1` 或 `1`（见状态机） |

读取单个任务状态时，写兼容代码不要依赖固定字段集，用 `d.get(...)` 读取，并把 `elapsed` 用 `int(d.get("elapsed") or 0)` 统一转换即可同时兼容两种接口：

```python
state = job["state"]
elapsed_s = int(job.get("elapsed") or 0)
rc = job.get("rc")
```

## 5. 异步任务协议（`--async` / `jobs` / `job`）

### 支持 `--async` 的子命令
`clone`、`pull`、`fetch`、`ls-remote`、`push`（push 在后台子进程里仍受 `push_policy` 约束，`deny` 下后台任务会以 `failed`、`rc=1` 结束）。

### 合法任务 ID
`^j[0-9]{4,20}(-[0-9]{1,8})?$`。非法格式（含 `../../x`、空格、shell 元字符）在 `job`、`job cancel` 中一律返回 `2` 并拒绝触碰任何文件。

### 状态机与对账
- `running`：任务已创建 `.state`。
  - 子进程启动后原子写入 `<id>.pid`（内容为其 PID），并脱离调用方会话/进程组（优先 `setsid`，无 `setsid` 用 `python3 os.setsid()`，都没有才退化 `nohup`）。
  - **启动宽限期**：`.pid` 尚未出现的头 `5` 秒内保持 `running`（避免刚 spawn 还没写 `.pid` 被误判死）；超过 5 秒仍无 `.pid`，或 `.pid` 中的进程已不存在 / 命令行不含 ` __run ` 与本任务 id（PID 已复用给别的程序）→ 查询/对账时自动改为 `failed` 并清理过期 `.pid`，**绝不向无关进程发信号**。
- 终态：
  - `done`：退出码 `rc=0`。
  - `failed`：非 0 退出码（`rc` 为真实 git/脚本退出码），或对账判定异常终止。
  - `cancelled`：通过 `job cancel` 取消（先校验 PID 签名匹配本任务，再向整个独立进程组发 `SIGTERM`、2 秒未退补 `SIGKILL`，因此不会留孤儿 `git`/`sleep` 子进程；`rc` 通常为 `143`）。

### 子命令行为细节
- `gh-cn jobs [--json]`：列出前先对账所有任务；人类模式打印表格，JSON 输出数组（新到旧），无任务时精确输出 `[]`。
- `gh-cn job <id>`：打印任务字段 + 日志最后 40 行，存在即返回 `0`（即使任务 failed——查失败原因用这个很方便）。
- `gh-cn job <id> --json`：输出单个 JSON 对象并返回 `0`（任务不存在返回 `1`）。
- `gh-cn job <id> --follow`（可再加 `--json`）：**从第 0 字节增量读取完整日志**到 stdout（不会丢前 40 行之后的早期日志，也不会在结束时漏掉最后几行），每约 0.3 秒轮询状态并对账；任务离开 `running` 后再补读一次尾部日志，最后打印一行结束摘要（若同时传 `--json` 则输出单个任务 JSON 对象）。**退出码：`done` → `0`，`failed` / `cancelled` → `1`**。因此 Agent 执行后台任务的标准写法就是：

```bash
# 1) 启动并提取 ID
start_out="$(GH_CN_NONINTERACTIVE=1 NO_COLOR=1 gh-cn clone --async --depth 1 https://github.com/owner/repo.git /tmp/repo 2>&1)" || { echo "$start_out" >&2; exit 1; }
jid="$(printf '%s\n' "$start_out" | grep -Eo 'j[0-9]{4,20}(-[0-9]{1,8})?' | head -1)"

# 2) 跟踪到结束：退出码直接反映任务成败（外层调用请自行加超时，如 timeout 600）
GH_CN_NONINTERACTIVE=1 NO_COLOR=1 gh-cn job "$jid" --follow
rc=$?

# 3) 若需机器可读最终状态（注意 --follow --json 的 stdout 混合了日志与末尾 JSON，推荐另起一条 job <id> --json）
GH_CN_NONINTERACTIVE=1 gh-cn job "$jid" --json
```

> **不要用 `job --follow --json` 当纯 JSON 流解析**：`--follow` 的设计是同时输出实时日志（stdout）与末尾摘要，若脚本要纯 JSON 轮询，直接循环 `job <id> --json` 解析 `state` 字段更干净。

### Python 轮询模板（无日志混流、可控超时）

```python
import json, os, subprocess, time

env = dict(os.environ, GH_CN_NONINTERACTIVE="1", NO_COLOR="1", GH_CN_NO_NOTIFY="1")

def run_json(args):
    p = subprocess.run(["gh-cn", *args], capture_output=True, text=True, env=env, timeout=30)
    if p.returncode != 0:
        raise RuntimeError(f"gh-cn {args} rc={p.returncode}: {p.stderr.strip()}")
    return json.loads(p.stdout)

d = run_json(["doctor", "--json"])
if d["verdict"] == "unavailable":
    raise SystemExit("GitHub 直连与镜像当前均不可用")
```

## 6. 参数边界与常用选项语义

### `--` 分隔符
在 `clone` / `pull` / `fetch` / `ls-remote` / `push` 中，`--` 之前的 gh-cn 专有 flags（`--async`、`--route=...`、`--ip`、`--no-cache`、`--dry-run`）被 gh-cn 消费；**`--` 及其后所有 token 原样进 git 参数，不再被 gh-cn 解释**。

- 例：`gh-cn ls-remote https://github.com/o/r.git -- --async` 不会启动后台任务，而是把 `--async` 作为 `--` 后的参数交给 `git ls-remote`（git 报 unknown option 并返回 `129`，gh-cn 原样透传该退出码，不重试）。
- `--upload-pack <cmd>`、`--exec <cmd>`、`--receive-pack <cmd>`、`-o <opt>`、`--push-option <opt>`、`--repo <r>` 等**取值型选项的值不会被误当成目标 URL**（例如 `git ls-remote --upload-pack 'git-upload-pack' URL` 能正确识别 `URL`）。
- 给 `ls-remote` 传 `--progress` 或 `--no-progress` 时 gh-cn **都不会**把它们注入给 git（因为 `git ls-remote` 不支持 `--progress`，会报 unknown option）；`clone`/`pull`/`fetch` 则原样透传这两个 flag（不传时遵循 git 原生默认：tty 显示进度、管道不显示）。

### `--dry-run` 有两种完全不同的含义
- `clone` / `pull` / `fetch` / `ls-remote` 的 `--dry-run`：gh-cn 专有，打印路由计划，0 网络、0 副作用。
- `push` 的 `--dry-run`：gh-cn **不截获**，原样传给原生 `git push --dry-run`（但 `push_policy=deny` 时仍会先按策略拒绝 GitHub 推送）。若想预检 push 目标，可先看 `push_policy` 配置。

### `clone` 目标目录预检
若目标目录已存在且非空（含已有 `.git`）、是符号链接、或是同名普通文件：gh-cn 在**任何网络探测与 git 调用之前**返回 `1`。每次直连 IP / 镜像失败切换前，gh-cn 只清理**本次自己产生的**半成品（原本不存在的目录或原本为空的目录里的 `.git`/bare 痕迹），绝不删除原本就存在的文件内容。

### 命名远端、跟踪分支与 URL 形式
- `pull` / `fetch` / `ls-remote` 第一个位置参数如果是本仓库已配置远端名（支持名字带 `/`），gh-cn 用 `git config --get-all remote.<name>.url` 读原始 URL 判断是否为 GitHub，并在镜像路由下用精确 `insteadOf` 保留远端名语义（如 `upstream` 不会误查 `origin` 的公开性）。
- 无远端参数时按 `branch.<当前分支>.remote`（非 `.`）→ `origin` 解析；不在 git 仓库内又没有显式 URL 的 `pull`/`fetch`/`ls-remote` 返回 `1`（带显式 URL 的 `ls-remote` 可在任意目录执行）。
- **SSH URL（`git@github.com:...`、`ssh://...`）与非 GitHub URL**：永远单次透传原生 git（保留用户原 `GIT_CONFIG_GLOBAL`），不做 curl 探活、不改镜像、不换 IP 重试。注意：走 SSH 的私有库需要 ECS/本机自己配好 SSH key（见部署文档）。

## 7. push 策略（Agent 最容易误判的地方）

- 目标收集顺序：`--repo` / `--repo=...` → 第一个位置参数（尊重 `--` 与取值选项）→ `branch.<cur>.pushRemote` → `remote.pushDefault` → `branch.<cur>.remote`（非 `.`）→ `origin`。远端名读取全部 `pushurl`（无则 `url`）。
- GitHub 目标识别覆盖 `https://github.com/...`、SCP `git@github.com:...`、`ssh://git@github.com/...`、SSH `Host` 别名（有 `ssh` 时用 `ssh -G <host>` 查真实 `hostname` 是否为 `github.com`）以及本地 URL 重写后的有效地址。
- `push_policy` 为 `deny`（或配置文件被损坏成非 `allow` 值）：只要推送目标包含任一 GitHub 远端 → **在 curl 与任何 `git push` 之前返回 `1`**。纯非 GitHub 目标（如内网 GitLab）不受影响，原环境透传。
- `push_policy=allow`：HTTPS GitHub 走直连活 IP + `curloptResolve`（剥离全局 github `insteadOf`，**绝不走镜像**），非网络失败立即返回原 git rc；SSH GitHub 单次直连。

## 8. 环境变量一览

| 变量 | 默认 | 作用 |
|---|---|---|
| `GH_CN_CONFIG_DIR` | `~/.config/gh-cn` | 配置、IP 缓存、任务状态目录（权限 `0700`） |
| `GH_CN_HOSTS_FILE` | `/etc/hosts` | hosts 文件路径（测试/沙盒重定向用） |
| `GH_CN_HOSTS_BACKUP` | `$GH_CN_CONFIG_DIR/hosts.backup` | hosts 首次写入前的原始备份路径（`0600`，已存在不覆盖） |
| `GH_CN_EXTRA_IPS` | 空 | 空格分隔的额外候选 IPv4（排在 hosts 条目后、5 个内置官方前端 IP 前） |
| `GH_CN_NONINTERACTIVE` | 未设 | 设为 `1` 时视同非交互，禁止 git 终端凭据提示（`GIT_TERMINAL_PROMPT=0`） |
| `GH_CN_NO_NOTIFY` | 未设 | 设为 `1` 时后台任务结束不发桌面通知（服务器/cron/Agent 推荐设 `1`） |
| `NO_COLOR` | 未设 | 非空或输出非 tty 时禁用 ANSI 颜色 |
| `GIT_TERMINAL_PROMPT` | git 默认 | 非 tty/后台/`GH_CN_NONINTERACTIVE=1` 时若未设置，gh-cn 设为 `0`；调用者显式设置则尊重 |
| `GIT_CONFIG_GLOBAL` | git 默认 | 直连/镜像路由会生成**过滤后的临时全局 gitconfig 副本**（剔除 github `insteadOf`；镜像再剔除 `extraheader` 和 `credential.helper`），保留 `http.proxy` 等非 github 配置，绝不修改用户原始 gitconfig 文件；`push` 非 GitHub 与 SSH 透传保留原环境 |
| `SUDO_USER` | 系统设置 | 若用 `sudo` 运行 gh-cn，配置/HOME 解析到该真实用户家目录，新建配置/缓存/状态文件 `chown` 回该用户（不建议日常 git 操作用 `sudo` 跑） |

内部变量（**外部 Agent 禁止使用**）：`GH_CN_INTERNAL_RUN=1` 与隐藏子命令 `__run` 仅供异步子进程自身调用；外部直接调用 `__run` 会因缺 `GH_CN_INTERNAL_RUN=1` 或 id 非法返回 `2` 且不写文件。

## 9. 给 Agent 的安全使用清单

1. **公共镜像只用于公开仓库，且要意识到供应链与新鲜度限制**：镜像理论上是中间人（公共代理可缓存旧 commit，也可构造不同 refs）。生产部署拉代码时优先直连，或核对固定 commit hash / 验证签名 tag。gh-cn 已做硬防护：私有仓库（未认证探活非 200/pkt 不符）不进镜像；镜像调用强制 `credential.helper=`、剔除 `http.extraHeader`、不递归拉子模块。
2. **子模块**：镜像路由不会跟随 `--recurse-submodules` 自动拉取（防止子模块来源绕过校验）。若主仓库经镜像拉下，再用 `gh-cn submodule update --init`（或原生 `git submodule update --init`，gh-cn 不包装 `submodule` 子命令，会直接报未知命令 `2`——应调用原生 `git`）按 `.gitmodules` 地址直连拉子模块。
3. **私有仓库直连失败时不要为了成功去关掉安全限制**：gh-cn 设计上私有仓库不会自动降级到公共镜像。正确处理是配置好直连（`hosts update` 或等待直连 IP 窗口 / 配置代理 `http.proxy`）与凭据，而不是把私有 URL 改成公共镜像 URL。
4. **权限与属主**：普通用户直接运行 `gh-cn`，不要用 `sudo gh-cn clone`。配置文件/缓存/任务文件均为 `0600`，目录 `0700`。安装脚本用复制实体文件方式安装（root 安装的 `/usr/local/bin/gh-cn` 属主 `root:root` 0755，普通用户不可篡改），不要用 `sudo ln -s` 指向用户可写目录里的脚本（本地提权风险）。
