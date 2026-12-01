# 04 — Guardian Agent 改造执行日志（2026-12-01）

## 1. 本批落地的范围

对应 `03-ARCHITECTURE_V2_GAP_REMEDIATION_MULTI_PHASE_PLAN.md` 的 Phase 0 / Phase 1 / Phase 2 主链路，
并顺带修正 Phase 3 的三态契约与 Phase 1 的哨兵 watchdog。

| 差距 | 落地文件 | 状态 |
| :--- | :--- | :--- |
| G-01 共享事实源 | `deploy/guardian/health-fact/00-schema-job.yaml` | 已实现 |
| G-02 / G-03 账本硬编码、直写 main | `deploy/guardian/ledger-script-configmap.yaml`、`ledger-cronjob.yaml` | 已实现 |
| G-04 / G-05 GC 空表、无归档 | `deploy/guardian/session-gc-cronjob.yaml` | 已实现（归档在 kagent.guardian，同库事务） |
| G-06 告警静默 | `deploy/guardian/alerting.yaml`（PrometheusRule） | 部分：规则已建，Webhook receiver 需运维提供 |
| G-07 watchdog | `deploy/guardian/alerting.yaml`（每分钟 CronJob） | 已实现 |
| G-08 Sentinel 维度过窄 | `deploy/guardian/sentinel-script-configmap.yaml` | 已实现（8 维度 + Fail-Closed） |
| G-09 红色路径断路 | 同上（Lease + A2A `SendMessage` + 服务主体） | 已实现 |
| G-10 Lease 无持有者 | `deploy/guardian/lease-rbac.yaml` + 哨兵脚本 | 已实现（抢占/释放） |
| G-12 三态缺失 | `skills/kagent-guardian/SKILL.md`（Prompt 部署暂缓） | Skill 已实现 / Prompt 暂缓 |
| G-13 双模输出 | 同上（`guardian.report.v1`） | 已实现 |
| G-14 / G-15 指标缺失 | 哨兵 L5 维度 + 告警 | 已实现（缺失判 UNKNOWN，不伪造） |

## 2. 关键技术发现（2026-11-30 → 12-01 实测）

1. **A2A 触发通道**：controller 暴露 `POST /agents/kagent/kagent-guardian-agent`，A2A 1.0 的 JSON-RPC 方法名是
   **`SendMessage`**（不是 `message/send`）。`GET .../.well-known/agent-card.json` 可只读探测。
2. **程序化身份是真正的拦路虎**：直接用 k8s SA Token 调用时，MCP 网关返回
   `AUTH_INVALID: invalid or expired token`，Agent 运行失败在 `failed to init MCP session`。
   controller 的 `trusted-proxy` 只解析 JWT 不验签，所以 **A2A 调用能成功，但 Agent 的工具初始化会失败**。
3. **正确做法**：agentstage 已内置服务主体换 token 接口 `POST /api/authn/service-token`
   （Basic `client_id:secret`）。签发出的会话 token 与人工登录同构，网关与 backend 都认。
   本批为此建立 `u-svc-guardian-sentinel` 服务主体，密钥只放集群 Secret。
4. **验证结果**：用服务主体 token 调用 `SendMessage`，Agent 返回 `PONG`，任务状态
   `TASK_STATE_COMPLETED`，说明唤醒链路与 MCP 工具链均可用。
5. **Lease 仍是空壳**（无 `holderIdentity` 字段），哨兵会在非 GREEN 时抢占并在结束后释放。

## 3. 应用顺序

```bash
# 0) 一次性服务主体（密钥不入 Git）
bash scripts/bootstrap-guardian-service-account.sh

# 1) schema（两个容器分别在 kagent / agentstage 库建表）
kubectl apply -f deploy/guardian/health-fact/00-schema-job.yaml
kubectl -n kagent wait --for=condition=complete job/guardian-health-schema --timeout=180s

# 2) RBAC + 脚本 ConfigMap + Prompt
kubectl apply -f deploy/guardian/lease-rbac.yaml
kubectl apply -f deploy/guardian/sentinel-script-configmap.yaml
kubectl apply -f deploy/guardian/ledger-script-configmap.yaml
kubectl apply -f deploy/00-prompt-configmap.yaml

# 3) 工作负载
kubectl apply -f deploy/guardian/sentinel-cronjob.yaml
kubectl apply -f deploy/guardian/ledger-cronjob.yaml
kubectl apply -f deploy/guardian/session-gc-cronjob.yaml
kubectl apply -f deploy/guardian/alerting.yaml

# 4) 门禁
bash test/gates/10-contract-check.sh
bash test/gates/05-agent-baseline.sh
```

## 4. 红路径演练

一次性 Job 注入 `FORCE_RED=1`（生产 CronJob 不含该变量），复现
`UNKNOWN/RED → Lease 抢占 → 服务主体 token → A2A SendMessage → Lease 释放` 全链路。
验收看：

```bash
kubectl -n kagent get lease kagent-guardian-lock -o jsonpath='{.spec.holderIdentity}'
# 演练中应为 sentinel-<run_id>，结束后为空

kubectl -n kagent logs job/<drill-job> | grep 'A2A task state='
# 期望 TASK_STATE_COMPLETED

bash test/gates/05-agent-baseline.sh
# agent_last_task_at 应从 2026-11-24 变为演练当天
```

## 5. 回滚

| 变更 | 回滚动作 |
| :--- | :--- |
| Sentinel / Ledger / GC CronJob | `kubectl -n kagent apply -f` 回到 `1ece611` 版本的同名文件 |
| schema | 表为新增且幂等；如需移除：`DROP SCHEMA guardian CASCADE`（**先确认无账本引用**） |
| Prompt | `kubectl -n kagent apply -f` 回到 `1ece611` 版本 |
| 服务主体 | `UPDATE service_account_secrets SET enabled=false WHERE client_id='sa-guardian-sentinel'`；删除 Secret |
| Lease | `kubectl -n kagent patch lease kagent-guardian-lock --type=merge -p '{"spec":{"holderIdentity":null}}'` |

## 6. 仍未解决（不在本批）

- **G-16** `RemoteMCPServer/kagent-api` 仍 `Accepted=False`（`initialize: Unauthorized`）。
   Guardian 模板未绑定它，不影响本链路；决策待 Phase 3 评审。
- **G-17** 工具清单漂移：live 模板绑定 4 个 MCP server / 34 个工具，其中 github-ops 12 个；
   策略库登记 11 个。本批未改网关策略（属于 L4 安全面）。
- **G-18 / G-19** 网关零信任强度与单副本：属于 Phase 3/4。
- **G-06** Webhook receiver 未提供；PrometheusRule 已建但 Alertmanager 尚无可用接收端。

## 7. 2026-12-01 最终实测结果

### 7.1 红路径演练通过

一次性 Job 注入 `FORCE_RED=1`（生产 CronJob 不含该变量），run_id
`sentinel-20261201T052858Z-91d246c6`：

```text
[05:29:04] Score 50/100 verdict=RED
[05:29:06] Acquiring lease kagent-guardian-lock
[05:29:07] Sending A2A wakeup to /agents/kagent/kagent-guardian-agent
[05:29:49] A2A final state=TASK_STATE_COMPLETED
```

演练后 `agent_last_task_at` 从 `2026-11-24T06:59:40Z` 变为 `2026-12-01T05:29:10Z`；
Lease `holderIdentity` 已释放；事实记录写入 `guardian.health_snapshot`；
下一个周期（05:30:20）自动恢复 `95 / GREEN`。这证明"从 6 天零运行变为按需触发"。

### 7.2 Prompt 三态部署失败并回退（重要）

把三态写入部署 Prompt 会改变 `desiredRevision`，触发新 `ActorTemplate` 的 golden snapshot 构建。
`ate-api-server` 连续报：

```text
Failed to reconcile actor template ... err="while resuming golden actor:
workflow failed at step AssignWorker: no worker has room for the actor"
```

Agent 随即变为 `Ready=False / ActorTemplatePending`，A2A 返回 `-32004 KAGENT_SEND_NOT_ACCEPTED`。
两次尝试均失败，故**回退部署 Prompt**，保留 `Ready=True`；三态契约已写入 `skills/kagent-guardian/SKILL.md`，
静态门禁以显式 WARN 登记该例外。待 Phase 4 扩容 WorkerPool 后重新部署 Prompt。

> 这条经验已写入 Prompt 修正说明：修改 Prompt = 修改 Agent revision = 必须重建 golden snapshot；
> 单节点 WorkerPool 无空位时不可发布，且需有 Ready 门禁。

### 7.3 最终门禁

```text
test/gates/10-contract-check.sh   PASS（含 3 条 WARN：Prompt 三态暂缓）
test/gates/05-agent-baseline.sh   ready=True, last_task=2026-12-01T05:29:10Z
GC dry-run                        archived=0, ROLLBACK, 无误删
PrometheusRule                    3 条告警规则已加载
watchdog ConfigMap                每分钟更新
```

集群现存提交的 `main` 与本地强一致；所有生产清单先入 Git 后应用。
