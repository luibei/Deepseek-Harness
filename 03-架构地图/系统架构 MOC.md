---
id: ARC-20260816-0001
type: architecture
status: active
area: architecture
source_kind: source
source_url: https://github.com/deepseek-ai/deepseek-harness
observed_at: 2026-08-16
source_sha: 47f943859bef60e4160492346772ded9b24f765a
source_version: 0.1.0-rc.5
runtime_package: ""
runtime_version: ""
platform: linux
profile: upstream
risk: medium
review_status: accepted
created: 2026-08-16
updated: 2026-08-16
---

# 系统架构 MOC

## 结论

DeepSeek Harness 是以 Cordis 插件树为核心的组合式 Agent Runtime，不是单体 Agent Loop。

## 已验证事实

```mermaid
flowchart LR
  CLI["apps/cli"] --> Profile["Profile"]
  Profile --> Bundle["Bundle + Patch"]
  Bundle --> Cordis["Cordis 插件树"]
  Cordis --> Agent["Agent Loop"]
  Cordis --> Session["Session Events"]
  Cordis --> Tools["Tools / MCP / Workflow"]
  Cordis --> LLM["LLM Adapters"]
  Cordis --> UI["Web UI Slots"]
```

| 层 | 主要职责 | 改造优先级 |
| --- | --- | --- |
| `apps/cli` | 启动、Profile、插件管理、配置 dump | 中 |
| `packages/bundle/*` | 官方能力组合 | 低 |
| `packages/core/*` | Agent、Loop、Scope、Tools | 最后 |
| `packages/preset|skill|mcp|workflow` | 个性化与组合能力 | 优先 |
| `packages/session|storage|credentials` | 持久化与凭据 | 高风险 |
| `packages/client/*` | Web UI、Slot、设置、会话展示 | 数据证明后 |

## 推断

- 能作为 Cordis Provider / Consumer 实现的能力，不应进入 Core Fork。
- 新的持久模型上下文若不是 Session Event，会破坏 Replay、Fork 与 Resume。

## 决策

- 以服务、事件、配置 ID、测试入口四个维度索引扩展点。
- 修改核心前必须补 Session Replay 与协议回归。

## 验证结果

- 关键模块与生命周期已建立索引。

## 后续行动

- WSL Clone 后补每个能力的源码路径和测试命令。

## 关联

- [[Agent 生命周期]]
- [[能力扩展边界]]
- [[../04-定制设计/个人 Agent 路线图]]
