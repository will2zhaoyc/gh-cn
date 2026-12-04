# Changelog

版本遵循语义化版本 2.0.0（https://semver.org/lang/zh/ ）。
格式基于 Keep a Changelog（https://keepachangelog.com/zh-CN/1.1.0/ ）。

## [1.0.0] - 2026-12-04

### Added
- 首个正式版发布：clone/pull/fetch/ls-remote 智能路由（直连活 IP → 公开仓库镜像，失败自动换路重试）
- 协议级探活（info/refs git pkt-line 校验，防伪造响应）+ 5 分钟探测缓存 + 并行探测
- --async 异步任务系统：jobs / job [--follow] / job cancel，脱离进程组，桌面通知
- hosts 校验式管理：GitHub520 列表逐条校验后写入，备份/恢复/遗留块清理
- 全生命周期命令：probe / doctor / hosts / setup / status / disable / config / mirror
- push 策略 push_policy（默认 allow 直连推送；deny 合规模式零网络动作拒绝 github 推送）
- probe/status/jobs --json 机器可读输出；每个子命令 -h/--help；退出码 0/1/2
