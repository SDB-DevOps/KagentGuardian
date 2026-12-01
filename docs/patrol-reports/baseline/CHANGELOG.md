# Guardian 生产变更登记

> 原则：任何生产变更先入本仓库并提 PR / 合入 main，再由 ArgoCD 或受控 Job 应用。
> 本文件登记每批变更的提交、集群应用范围、验证方式与回滚点。

| 日期 | 提交 | 变更 | 应用方式 | 验证 | 回滚 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 2026-11-30 | `1ece611` | 按实测校准 G-11 / WP-2.2，新增 Agent 运行基线 | 文档，无集群变更 | `## main...origin/main` | revert commit |
| 2026-12-01 | pending | Phase 0–2 事实基座 + 唤醒链路 + 三态契约 | 见 `implement/04` | `test/gates/10` + 红路径演练 | 逐文件 `kubectl apply -f` 旧版本；见 `implement/04` 回滚节 |

## 一次性前置：服务主体

`scripts/bootstrap-guardian-service-account.sh` 创建 `guardian-service-account` Secret 与
agentstage 服务主体 `u-svc-guardian-sentinel`。Secret 明文**不入 Git**；重跑脚本会用 Secret 中的
明文同步 DB 哈希。吊销：禁用 `service_account_secrets` 行并删除 Secret。
