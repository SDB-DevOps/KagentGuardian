# 21 - 平台治理与安全门禁层 (Governance & Security Enclosure Layer) 总体剖析：Lease / Golden Snapshot / PEP 三模块实证

> **导读与摘要**：
> 本文对应架构图 `kagent-guardian-architecture.drawio` 第 1 页的 **Layer 2：平台治理与安全门禁层**，涵盖图中三个模块：
> 1. **分布式排他租约锁 (Lease Lock)** —— `coordination.k8s.io/leases/kagent-guardian-lock`，抢占 / 心跳 / TTL 600s 脑裂防线
> 2. **Substrate 预编译黄金快照 (Golden Snapshot)** —— `ActorTemplate GoldenSnapshotReady` 门禁，声称秒级冷启动 ≤3.5s
> 3. **策略决策与拦截点 (PEP / PDP Enclosure)** —— No Hot-Patching 刚性阻断 / Fail-Closed / HITL 审批（5s 轮询、300s 超时）
>
> **核心结论**：与 Layer 1 的"整体空壳"不同，Layer 2 呈现**分化状态**：
> - **PEP/HITL 是真实工作的**：ParamPolicy 有 6 条规则，审批表有 3 条记录（含一条已审批并执行、带 HMAC-SHA256 签名），这是整个 Guardian 体系中最接近设计目标的模块；
> - **Lease 是空置的**：对象存在、TTL 600s 正确，但 `holderIdentity` 为空、无 renewTime，从未被任何巡检/告警流程抢占；
> - **Golden Snapshot 配置存在但门禁不可证**：Harness 配了 GCS 快照桶、Substrate actor_templates 里也有快照 proto，但没有可见的 `GoldenSnapshotReady` 门禁字段；同时 controller 持续报 Actor `CRASHED`/`RESUMING`，冷启动/挂起状态机实际处于异常状态。

---

## 一、Layer 2 在整体架构中的位置

```text
Layer 1 触发与周期调度层 ──> Layer 2 治理与安全门禁层 ──> Layer 3 认知引擎
   Web UI ──────────────────> PEP / PDP ──────────────────> L1-L4 SOP
   Sentinel <85 ────────────> Lease Lock ─────────────────> 深度诊断（设计）
   任意会话唤醒 ─────────────> Golden Snapshot ────────────> 沙箱秒级就绪（设计）
```

Layer 2 的职责是：**在"要不要执行、由谁执行、执行前是否安全"三个问题上做硬约束**。它不产出诊断结论，但决定结论能否被安全地转化为动作。因此它的失效模式不是"漏巡检"，而是"并发脑裂 / 冷启动失控 / 生产热修"。

---

## 二、三大模块状态总览

| 模块 | 设计承诺 | 实际证据 | 状态 |
| :--- | :--- | :--- | :--- |
| **Lease Lock** | `kagent-guardian-lock`，TTL 600s，抢占 / 心跳保持 / 防脑裂 | Lease 对象存在，`leaseDurationSeconds: 600`；`holderIdentity` 为空，无 `renewTime`；RBAC 清单存在但无流程真正调用 | ❌ 空置 |
| **Golden Snapshot** | `GoldenSnapshotReady` 门禁，冷启动 ≤3.5s，沙箱内存预热 | Harness `agentstage-harness` 配 `snapshotPolicy.location: gs://ate-snapshots/kagent/`、`workerPoolRef: kagent-default`；substrate.actor_templates 的 proto 内含快照 URI；但 CRD 中无可见就绪门禁字段，controller 持续报 Actor 状态卡死 | ⚠️ 配置存在 / 功能退化 |
| **PEP / PDP** | No Hot-Patching 拦截、Fail-Closed、HMAC-SHA256 审批签名、ParamPolicy 白名单、5s 轮询 / 300s 超时 | `mcp_policy.mcp_tool_param_rules` 6 条；`proxy_approvals` 3 条（2 EXPIRED、1 APPROVED+EXECUTED，带 HMAC）；Web UI Prompt 明确 No Hot-Patching；`agentstage_approval_result` 工具在 Guardian AgentTemplate 中 | ✅ 基本可用 |

---

## 三、模块一：分布式排他租约锁 (Lease Lock)

### 3.1 设计

`docs/design/04` 与 `deploy/guardian/lease-rbac.yaml` 定义：

- Lease 名称：`coordination.k8s.io/v1 leases/kagent-guardian-lock`，命名空间 `kagent`
- `leaseDurationSeconds: 600`（架构图/Doc04 写 600s；LLD §?曾写 900s，Doc08 写 300s，存在文档漂移）
- 用途：Sentinel 发现 `<85` 分时抢占；抢到者才唤醒 Agent 深度排查；心跳保持；防止多实例并发脑裂

### 3.2 实际对象

```text
NAME                  NAMESPACE   HOLDER   AGE
kagent-guardian-lock  kagent      (空)     7d3h
```

YAML 关键字段：

```yaml
spec:
  leaseDurationSeconds: 600
# 无 holderIdentity、无 acquireTime、无 renewTime
```

### 3.3 结论

Lease 资源已经创建，TTL 与架构图一致，但**从未被任何进程持有**：

- Sentinel 红色路径只 `exit 1`，代码里没有 `kubectl create`/`patch lease` 的动作
- Alertmanager 告警也没有触发 Lease
- 没有心跳维持逻辑

所以"分布式排他锁"目前只是一个**静态占位对象**，没有任何并发防护效果。若未来多个 Sentinel/Agent 同时被唤醒，仍可能并发诊断、重复提 PR，脑裂防线不成立。

---

## 四、模块二：Substrate 预编译黄金快照 (Golden Snapshot)

### 4.1 设计

LLD §6 与架构图声称：

- `ActorTemplate GoldenSnapshotReady: True` 作为就绪门禁
- 沙箱冷启动从 15s+ 压缩到 `≤3.5s`
- 沙箱内存预热，降低首字延迟

### 4.2 实际配置

Harness `agentstage-harness`（`api.kagent.dev/v1alpha3`）：

```yaml
spec:
  kagent: {}
  substrate:
    snapshotPolicy:
      location: gs://ate-snapshots/kagent/
    workerPoolRef:
      name: kagent-default
  workload:
    image: ghcr.io/kagent-dev/kagent/golang-adk@sha256:5b06741...
  env:
  - name: KAGENT_PROPAGATE_TOKEN
    value: "true"
  - name: OTEL_EXPORTER_OTLP_ENDPOINT
    value: http://otel-collector.monitoring.svc.cluster.local:4318
```

- `snapshotPolicy.location` 指向 GCS 快照桶，说明快照机制是**配置启用**的
- `substrate.actor_templates` 的 proto 中也能看到 `gs://ate-snapshots/kagent/` 与版本/资源字段
- 但 Harness / AgentTemplate / SandboxTemplate 的可见 YAML 中**没有 `GoldenSnapshotReady` 门禁字段**；`kubectl get sandboxtemplate -A` 返回 `No resources found`

### 4.3 运行实证：状态机卡死

controller 日志持续刷屏（每秒一次）：

```text
failed to advance scheduled execution
error: actor cannot perform RUNTIME_OPERATION_SUSPEND from ACTOR_STATE_CRASHED
error: lifecycle operation ... remains pending:
  perform RUNTIME_OPERATION_SUSPEND on Actor kagent/session-01a22162-...:
  MarkSuspending prerequisite not met for Actor: got ACTOR_STATE_RESUMING, want ACTOR_STATE_RUNNING
```

这说明 Substrate Actor 在 `CRASHED` / `RESUMING` 状态之间卡住，无法完成挂起（suspend）——与"秒级冷启动 + 可反复挂起/唤醒"的设计目标相反。结合 Session GC 空操作造成的 90 个 session / 22845 个 event 堆积，快照/生命周期机制实际上处于退化状态。

### 4.4 结论

- **配置层**：快照桶与 worker pool 已配置，机制并非完全不存在
- **门禁层**：`GoldenSnapshotReady` 在可见 CRD 中找不到，无法证明"就绪才放行"
- **运行层**：Actor 状态机异常，冷启动指标（≤3.5s）无法从现有日志得到验证，且有明确反证（持续 suspend 失败）

---

## 五、模块三：策略决策与拦截点 (PEP / PDP Enclosure)

这是 Layer 2 中**唯一被实证确认在工作**的模块。

### 5.1 策略规则：ParamPolicy

`agentstage` 数据库 `mcp_policy.mcp_tool_param_rules` 有 **6 条**规则，例如：

| toolgroup | field | operator | values | 含义 |
| :--- | :--- | :--- | :--- | :--- |
| `github-read` | `owner/repo` | in | `[]`（workspace 维度） | 读操作限制在允许的工作区仓库 |
| `github-ops` | `body` | maxLength | `[8000]` | 限制写操作正文长度 |
| `github-admin` | `owner` | in | `["SDB-DevOps","woodhead66"]` | 管理操作白名单 |
| `github-ops` / `github-admin` | `owner/repo` | in | `[]`（workspace） | 仓库维度约束 |

这与 LLD §7.4 的 "Zero-Trust Hard Boundary" 设计方向一致。

### 5.2 HITL 审批：`proxy_approvals` 有 3 条记录

| approval_id | 状态 | 工具 | 签名 | 备注 |
| :--- | :--- | :--- | :--- | :--- |
| `ap-99272fa365b6` | EXPIRED | `shell`（`echo should-not-run`） | `hmac-sha256:...` | 测试/越权尝试被拦截后过期 |
| `ap-d0d93509c1a4` | EXPIRED | `execute_edge_log_truncation`（dry_run） | `hmac-sha256:...` | 危险操作进入审批流，未执行 |
| `ap-0b77746be6c0` | **APPROVED + EXECUTED** | `github_delete_file` | `hmac-sha256:...` | 由 `zhou` 审批，实际执行并产生 commit |

这证明：

- 高危工具调用确实会生成审批记录，而非直接执行
- 审批记录带 `params_digest`（SHA256）与 `signature`（HMAC-SHA256），满足设计中的防篡改要求
- 审批通过后才会执行，并写入 `execution_status` / `execution_result` / `executed_at`

### 5.3 Prompt 层防御

`deploy/00-prompt-configmap.yaml` 明确写入：

- Strict No Hot-Patching Gate：严禁 `kubectl edit/patch/apply/delete`、HPA/PDB 等在线变更
- PEP & HITL Polling Protocol：返回 `PENDING_APPROVAL` 与 approval_id，调用 `agentstage_approval_result` 轮询
- 运营红线与升级分级（CRITICAL/WARNING/HIGH）

Guardian AgentTemplate 的工具清单里确实包含 `agentstage_approval_result`，与 Prompt 约定一致。

### 5.4 残余缺口

- `proxy_approval_chat` 与 `audit_write_policy_override` 均为 0 行，审批对话/覆盖策略未有实际数据
- `RemoteMCPServer/kagent-api` 的 `Accepted=False`（initialize `Unauthorized`），PEP 依赖的 MCP 网关工具链并不完整
- 架构图承诺的"5s 轮询 / 300s 超时"未在可读配置中找到对应参数，需查网关代码/配置确认
- Prompt 说"严禁热修"，但其他 Agent（如 `github-ops-agent`）的系统提示词写明写操作 `auto-execute`、只有 merge 需要 HITL——说明"热修拦截"是按 Agent 分工而非全局强制

---

## 六、三模块协同关系（设计 vs 现状）

```text
设计：
Sentinel <85 ─> [Lease 抢占] ─> [Golden Snapshot 秒级唤醒] ─> PEP 校验 ─> Agent 深度诊断
Web UI 人工指令 ──────────────────────────────────────────> PEP 校验 ─> 只读工具

现状：
Sentinel <85 ─> exit 1 ─> (无 Lease) ─> (无自动唤醒)
Web UI ────────────────────────────────> PEP ✅（ParamPolicy + HITL 真实工作）
会话唤醒 ─> Snapshot 已配置，但 Actor 状态机卡死，suspend 持续失败
```

因此 Layer 2 的实际防护是"**前端门禁有效、后端升级链路断裂**"：真正危险的生产写操作被 PEP 拦住了，但异常时该发生的排他诊断与快速快照恢复并没有发生。

---

## 七、风险与改造建议

| 优先级 | 问题 | 建议 |
| :--- | :--- | :--- |
| **P0** | Lease 从未被抢占 | 在 Sentinel `<85` 分支与 Alertmanager Webhook 处理链路中加入 Lease `create/update` + 心跳续约；用 `leaseDurationSeconds: 600` 做 TTL 防线 |
| **P0** | Actor `CRASHED`/`RESUMING` 卡死 | 修复 Substrate 状态机或清理卡死 session（配合 Session GC 改造）；恢复 suspend/resume 闭环 |
| **P1** | `GoldenSnapshotReady` 门禁不可证 | 在 Harness / AgentTemplate / SandboxTemplate 中显式声明就绪条件，并提供快照命中率/冷启动耗时的可观测指标 |
| **P1** | `kagent-api` MCP Unauthorized | 修复鉴权，恢复 Layer 4 工具完整性，否则 PEP 之后的诊断仍缺一条关键工具 |
| **P2** | 文档漂移（TTL 300/600/900、门禁描述） | 统一 LLD / Doc04 / 架构图的数字与实现 |
| **P2** | `proxy_approval_chat` / audit override 为空 | 补齐审批对话记录与审计覆盖策略的落地验证 |

> **一句话总结**：Layer 2 的"安全带"（PEP/HITL）确实系上了，而且有 HMAC 签名佐证；但"方向盘锁"（Lease）和"发动机预热"（Golden Snapshot）还没有真正接上——异常时不会自动排他唤醒，Actor 状态机还在持续报错。

---

## 八、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 2）
- 设计：`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` §7.3–7.4（HITL / ParamPolicy）、§6（Golden Snapshot）
- Lease 清单：`deploy/guardian/lease-rbac.yaml`
- Prompt：`deploy/00-prompt-configmap.yaml`
- HITL 讨论：`docs/discussions/13-INTEGRATING_AGENTSTAGE_MCP_PROXY_GATEWAY_POLICY_AND_HITL_GOVERNANCE.md`
- 相关实证：`docs/discussions/18`（Session GC / Actor 卡死）、`docs/discussions/19`（告警静默）、`docs/discussions/20`（Layer 1 总览）
- 实机核查命令（只读）：
  ```bash
  kubectl get lease -n kagent kagent-guardian-lock -o yaml
  kubectl get harness -n kagent agentstage-harness -o yaml
  kubectl get sandboxtemplate -A
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d agentstage -c "SELECT count(*) FROM mcp_policy.mcp_tool_param_rules"
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d agentstage -c "SELECT approval_id,status,tool,execution_status FROM proxy_approvals"
  kubectl logs -n kagent deployment/kagent-controller --tail=200 | grep -i 'ACTOR_STATE'
  ```
