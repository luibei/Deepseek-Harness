---
id: HOME-20260816-0000
type: dashboard
status: active
area: control
source_kind: local
source_url: ""
observed_at: 2026-08-16
source_sha: ""
source_version: ""
runtime_package: "@deepseek-ai/deepseek-harness"
runtime_version: 0.1.0-rc.6
platform: windows-wsl2
profile: control
risk: medium
review_status: accepted
created: 2026-08-16
updated: 2026-08-16
cssclasses:
  - dsh-dashboard
---

# DeepSeek Harness

> [!summary] 当前基线
> **源码** `0.1.0-rc.5` @ `47f94385…`<br>
> **隔离 Runtime** npm `0.1.0-rc.6`<br>
> **Obsidian** App/Installer `1.13.7`，Electron `43.3.0`<br>
> **策略** 配置与插件优先，核心 Fork 最后

## 当前重点

- [[04-定制设计/个人 Agent 路线图]]
- [[02-官方基线/源码与运行包双基线]]
- [[08-安全运维/安全基线]]
- [[05-插件生态/Claudian 安全审计]]

## 进行中

![[进行中.base#进行中]]

## 高风险项

![[风险台账.base#高风险]]

## 工作入口

| 工作 | 入口 | 完成定义 |
| --- | --- | --- |
| 需求 | [[01-产品与需求/产品定义]] | 目标、边界、指标明确 |
| 架构 | [[03-架构地图/系统架构 MOC]] | 能定位服务、事件和扩展点 |
| 设计 | [[04-定制设计/个人 Agent 路线图]] | 有 ADR 和回归范围 |
| 实验 | [[06-实验评测/实验索引]] | 有输入、结果和复现条件 |
| 安全 | [[08-安全运维/安全基线]] | 凭据、权限、监听面可验证 |
| 发布 | [[09-版本发布/发布检查单]] | 构建、恢复、回滚均通过 |

## 记录规则

1. 先写结论，再区分已验证事实与推断。
2. AI 创建的 ADR 保持 `review_status: pending`，由人确认后再接受。
3. 已接受 ADR 只能由新的 Superseding ADR 替代。
4. 凭据、Session、原始聊天和完整环境变量不进入 Vault。
