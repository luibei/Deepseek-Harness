# DeepSeek Harness Vault

这是 DeepSeek Harness 的产品设计账本、架构索引、实验台账与上游同步手册。

入口：[[00-控制台/DeepSeek Harness 控制台]]

## 使用边界

- 不保存 API Key、完整环境变量、原始聊天或 Session。
- 已接受 ADR 不直接改写；使用新的 Superseding ADR 替代。
- 官方源码与 npm Runtime 分开记录、分开测试。
- 外部插件必须固定版本、Release 资产与 SHA-256，审计后再启用。

## 恢复入口

- [[08-安全运维/备份与恢复]]
- `obsidian-plugins.lock.json`
- `obsidian-theme.lock.json`
- `99-系统与附件/scripts/bootstrap-obsidian.ps1`
