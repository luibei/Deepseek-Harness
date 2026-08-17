---
id: OPS-WSL2-PREFLIGHT-20260816
type: runbook
status: blocked
area: runtime
source_kind: local
source_url: ""
observed_at: 2026-08-16
source_sha: ""
source_version: ""
runtime_package: "@deepseek-ai/deepseek-harness"
runtime_version: 0.1.0-rc.6
platform: windows-wsl2
profile: preflight
risk: high
review_status: accepted
created: 2026-08-16
updated: 2026-08-16
---

# WSL2 部署前检查

## 结论

硬件虚拟化与 `VirtualMachinePlatform` 已就绪，但 WSL 功能和 Ubuntu 尚未安装；下一步会修改 Windows Optional Feature，必须先保存状态并取得确认。

## 已验证事实

- Windows 注册表报告 `DisplayVersion: 24H2`、`CurrentBuild: 26100`、`UBR: 4349`、64 位 Client。
- `HypervisorPresent: True`。
- `VirtualMachinePlatform: Enabled`。
- `Microsoft-Windows-Subsystem-Linux` 已由 DISM 启用；DISM 返回 `3010`，表示需要重启完成组件切换。
- `wsl --status` 提示 WSL 尚未安装，当前没有可用发行版。
- `wsl --install -d Ubuntu --no-launch` 在重启前返回失败，Ubuntu 尚未安装。
- Component Based Servicing、Windows Update 与 Pending File Rename 均未报告待重启状态。
- 构建产物目标 `C:\Users\Administrator\Downloads\deepseekharness` 已存在，目前包含 `installers` 目录。

## 推断

- 启用 WSL 功能后可能要求重启；重启前不能继续 Ubuntu、`dshdev`、Node 或 pnpm 配置。
- Windows 产品名称字符串与 Build/DisplayVersion 的组合不宜作为安装判断条件，应以 Feature 状态和 WSL 命令结果为准。

## 决策

- 不以 Administrator 身份运行 DSH Runtime。
- Windows 下载目录只保存 Export、审核报告与构建产物，不作为 Git 工作树。
- 修改前导出 Optional Feature、WSL 与重启状态；系统要求时由用户决定重启时机。

## 验证结果

- WSL2 前置硬件与 VMP：通过。
- WSL 功能：已启用，等待重启。
- Ubuntu、非 root 用户与 Runtime：未执行。

## 后续行动

- 重启 Windows 后重新运行 `wsl --status`，再安装 Ubuntu。
- 创建非 root 用户 `dshdev`，再建立三个权威源码目录。
- 固定 Node `24.19.0` 与 Corepack pnpm `11.7.0` 后开始源码和 npm Runtime 双基线测试。
