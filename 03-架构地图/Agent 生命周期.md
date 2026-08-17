---
id: ARC-20260816-0002
type: architecture
status: active
area: agent-loop
source_kind: source
source_url: https://github.com/deepseek-ai/deepseek-harness
observed_at: 2026-08-16
source_sha: 47f943859bef60e4160492346772ded9b24f765a
source_version: 0.1.0-rc.5
runtime_package: ""
runtime_version: ""
platform: linux
profile: upstream
risk: high
review_status: accepted
created: 2026-08-16
updated: 2026-08-16
---

# Agent 生命周期

## 结论

插件和策略应挂在明确事件上，不能绕过 Session 记录直接修改模型可见上下文。

## 已验证事实

```text
turn/start
→ agent/pre-step
→ step/start
→ agent/request
→ llm/stream
→ assistant/message
→ tools/pre-execute
→ tools/execute
→ tools/post-execute
→ tool/result
→ step/end
→ turn/end
```

- `emit`、`waterfall`、`parallel`、`serial` 具有不同的传播语义。
- 工具、Prompt、Adapter 与 Policy 通过可撤销 effect 注册。

## 推断

- 生命周期钩子选错会造成重复执行、结果顺序变化或恢复后状态漂移。

## 决策

- 每个新插件记录：监听事件、依赖服务、持久化事件、撤销行为、失败策略。

## 验证结果

- 待最小 Bundle 插件测试验证事件顺序。

## 后续行动

- 增加 Fresh 与 Resume 两条事件追踪实验。
