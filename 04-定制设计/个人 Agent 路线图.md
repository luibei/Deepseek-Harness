---
id: REQ-20260816-2310
type: roadmap
status: active
area: customization
source_kind: local
source_url: ""
observed_at: 2026-08-16
source_sha: ""
source_version: ""
runtime_package: "@deepseek-ai/deepseek-harness"
runtime_version: 0.1.0-rc.6
platform: wsl2-ubuntu
profile: personal-agent
risk: high
review_status: accepted
created: 2026-08-16
updated: 2026-08-16
---

# 个人 Agent 路线图

## 结论

先获得可复现的官方基线，再用零源码改动验证真实任务；插件化增强通过后，才评估 UI 或核心修改。

## 已验证事实

- 权威源码将位于 `/home/dshdev/work/deepseekharness/upstream`。
- 个人仓库将位于 `/home/dshdev/work/deepseekharness/personal-agent`。
- Windows 下载目录不作为 Git 工作树。

## 推断

- 真实任务数据比主观“顺手”更能判断是否需要 Fork。

## 决策

| 阶段 | 交付 | 晋升条件 |
| --- | --- | --- |
| 1 基线 | Build、Web、Headless | 固定 SHA 可复现 |
| 2 个性化 | Patch、Preset、Skill | 5 个真实任务通过 |
| 3 插件 | 最小 Bundle 插件 | Fresh/Resume 一致 |
| 4 UI | Slot 扩展 | 不承载业务逻辑 |
| 5 Core | 必要的 Loop/Session 改动 | ADR + 完整回归矩阵 |
| 6 发布 | 构建、备份、回滚 | 全新环境恢复成功 |

## 验证结果

- 阶段 0：Vault 安全迁移与记录接口已建立。

## 后续行动

- 完成 WSL2 与 `dshdev` 基线。
- 建立第一个个人 Preset 和最小 Bundle 插件。
