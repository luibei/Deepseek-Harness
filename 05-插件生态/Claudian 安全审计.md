---
id: PLG-YishenTu-claudian
type: plugin_audit
status: blocked
area: security
source_kind: local_binary
source_url: ""
observed_at: 2026-08-16
source_sha: 103C711195143754B93A484460B52BAB163E547D89F827CD3674D1C80EF7553F
source_version: 2.1.3
runtime_package: realclaudian
runtime_version: 2.1.3
platform: windows
profile: vault
risk: critical
review_status: pending
created: 2026-08-16
updated: 2026-08-16
---

# Claudian 安全审计

## 结论

Claudian `2.1.3` 保持禁用；源码、权限、配置与文件哈希审计完成前不得重新启用。

## 已验证事实

- `.claudian/claudian-settings.json` 存在非空 Provider 环境变量。
- 插件二进制与配置仍保留，`community-plugins.json` 当前不启用任何社区插件。
- `main.js` SHA-256：`103C711195143754B93A484460B52BAB163E547D89F827CD3674D1C80EF7553F`。
- `.claudian/` 与 `.obsidian/plugins/` 已在首次 Git 操作前整体忽略。

## 推断

- 若配置或 Session 进入 Git 历史，后续删除工作区文件不能消除泄密。
- 文件读写、Shell 与 Provider 环境变量构成高权限组合。

## 决策

- 不在本页复制环境变量名称或值。
- 审计通过后新增 ADR；本页只记录证据与风险。

## 验证结果

- 禁用状态：通过。
- Git 历史：尚未初始化，待首次提交前验证。
- 源码/权限审计：未完成。

## 后续行动

- 对 `main.js` 做静态能力清单与外连、命令执行、文件访问审查。
- 创建脱敏配置快照，只保留键结构与布尔状态。
