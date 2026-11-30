# 18 - 生命周期回收模块 (Session GC) 剖析、PostgreSQL 清理链路与清理目标错配

> **导读与摘要**：
> 本文针对架构图 `kagent-guardian-architecture.drawio` 中「触发与周期调度层」的 **生命周期回收 (Session GC) / `kagent-guardian-session-gc`** 模块进行专项解读，并结合生产集群与数据库只读实证，回答：
> 1. **这个模块做什么？** —— 每天 UTC 03:00 由 CronJob 拉起 `postgres:18-alpine` 容器，用 psql 执行一条 `DELETE`，清理"超过 7 天的探针会话"，防止历史会话、沙箱挂载与数据库记录堆积。
> 2. **它是怎么实现的？** —— 通过 Secret 注入 PostgreSQL 凭据，直接连 `agentstage` 库的 `session_metadata` 表执行删除，日志打印 `DELETE N`。
> 3. **它真的清理了吗？** —— **实证发现：没有。** 真实会话位于 `kagent` 数据库的 `kagent.session` / `kagent.session_task` 等表，而 GC 删除的是 `agentstage.session_metadata`（空表）；且真实 `session` 表根本没有 `created_at` 列。因此 GC 每天返回 `DELETE 0`，是一个事实上的空操作（no-op）。

---

## 一、模块定位 (Executive Summary)

| 维度 | 结论 |
| :--- | :--- |
| 架构图位置 | **Layer 1 触发与周期调度层**，与 Sentinel、Ledger Archiver、Alertmanager 并列 |
| 时序图相关 | 与「Web UI 交互流」中"会话上下文、沙箱挂载、审计记录"的生命周期配套 |
| 物理载体 | `CronJob/kagent-guardian-session-gc`，命名空间 `kagent` |
| 声明来源 | `deploy/guardian/session-gc-cronjob.yaml` |
| 设计职责 | 清理 7 天前的合成探针会话与沙箱状态，避免磁盘/连接池/Substrate Actor 堆积 |
| 运行成本 | 每次约 5–17 秒，request `50m CPU / 64Mi`，limit `200m CPU / 128Mi` |

---

## 二、Kubernetes 声明与运行时参数

| 字段 | 实际值 | 说明 |
| :--- | :--- | :--- |
| `schedule` | `0 3 * * *` | 每天 UTC 03:00 执行（与架构图、Discussion 15/16 描述一致） |
| `concurrencyPolicy` | `Forbid` | 防止同一天多次执行并发删同一批数据 |
| `activeDeadlineSeconds` | `180` | 3 分钟超时（与 LLD §6 表格一致） |
| `successfulJobsHistoryLimit` / `failedJobsHistoryLimit` | `3 / 3` | 保留最近 3 次成功/失败记录 |
| `image` | `docker.io/library/postgres:18-alpine` | 直接复用 psql 客户端镜像，无需额外脚本文件 |
| `restartPolicy` | `OnFailure` | 失败自动重试 |
| `serviceAccountName` | 未显式设置（使用默认 SA） | GC 只访问数据库，不需要操作 K8s 资源 |
| 环境变量 | `PGHOST=kagent-postgresql.kagent.svc.cluster.local`、`PGPORT=5432`、`PGUSER=kagent`、`PGDATABASE=agentstage`、`PGPASSWORD` 来自 Secret `kagent-postgresql` | 连接信息清晰，密码不落盘明文 |

---

## 三、实际清理逻辑

容器启动后执行的核心脚本：

```sh
set -e
echo "[$(date -u +'%Y-%m-%dT%H:%M:%SZ')] [SESSION-GC] Starting synthetic probe sessions cleanup (retention: 7 days)..."

DELETED=$(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE" -t -A -c "
  DELETE FROM session_metadata
  WHERE (agent_name = 'kagent-guardian-agent' OR title LIKE '%synthetic-probe%')
    AND created_at < NOW() - INTERVAL '7 days';
")
echo "[SESSION-GC] Cleaned up records: ${DELETED:-0}"
echo "[SESSION-GC] Session garbage collection completed successfully."
```

要点：

- 目标库：`agentstage`
- 目标表：`session_metadata`
- 过滤条件：`agent_name = 'kagent-guardian-agent'` 或 `title LIKE '%synthetic-probe%'`
- 时间条件：`created_at < NOW() - INTERVAL '7 days'`
- 幂等性：重复执行不会误删 7 天内数据
- 输出：psql `-t -A` 的 `DELETE N` 被打印到日志，便于审计

---

## 四、设计意图 vs 实际实现

| 文档来源 | 设计描述 | 实际实现 | 差异 |
| :--- | :--- | :--- | :--- |
| LLD §6（第 686 行） | `probe-session-cleanup`，清理 PostgreSQL `session` 表中标签 `guardian-probe` 且超过 7 天的记录，**执行 VACUUM** | 删 `agentstage.session_metadata`，无 VACUUM | 表名、标签字段、VACUUM 全部不一致 |
| Discussion 08 §3.1（第 96 行） | `DELETE FROM kagent.session WHERE source = 'kagent-guardian-probe' AND created_at < NOW() - INTERVAL '7 days';` | `DELETE FROM session_metadata WHERE agent_name=... OR title LIKE ...`（库为 `agentstage`） | 库、表、过滤列全变 |
| Discussion 08 测试计划 TC-V2-09 | 要求预置 7 天前探针记录，验证 `DELETE N` | 实际无数据可删，长期 `DELETE 0` | 测试条件在真实库中不成立 |
| 架构图 / Discussion 16 | "定时清理超过 7 天历史会话数据，防止磁盘与数据库连接堆积" | 清理目标为空表，无法达成目的 | 功能事实失效 |

---

## 五、生产集群实证

**CronJob 状态（2026-11-30 只读查询）**

```text
schedule: 0 3 * * *
lastScheduleTime:   2026-11-30T03:00:00Z
lastSuccessfulTime: 2026-11-30T03:00:05Z
suspend: false
```

**最近 3 次 Job**

```text
kagent-guardian-session-gc-29930580   Complete  1/1  6s
kagent-guardian-session-gc-29932020   Complete  1/1  17s
kagent-guardian-session-gc-29933460   Complete  1/1  5s
```

**最近一次日志**

```text
[2026-11-30T03:00:01Z] [SESSION-GC] Starting synthetic probe sessions cleanup (retention: 7 days)...
[SESSION-GC] Cleaned up records: DELETE 0
[SESSION-GC] Session garbage collection completed successfully.
```

结论：CronJob 每天都按时运行、鉴权成功、退出码为 0，但**删除记录数始终为 0**。

---

## 六、关键发现：清理目标错库错表

### 6.1 PostgreSQL 中的真实拓扑

只读查询 `pg_database` 得到 7 个库：

```text
agentstage
agentstage-audit
kagent
postgres
substrate
template0
template1
```

进一步查询各库中包含 session/task/actor 的表：

| 数据库 | schema | 表 |
| :--- | :--- | :--- |
| `agentstage` | public | `session_metadata`（**唯一相关表，且 0 行**） |
| `kagent` | kagent | `session`、`session_checkpoint`、`session_push_registration`、`session_share`、`session_task`、`session_task_event` |
| `substrate` | substrate | `actors`、`actor_templates`、`actor_egress_policies` |
| `agentstage-audit` | — | 无相关表 |

也就是说，**真实的 Kagent 会话数据（`kagent.session` / `kagent.session_task` / `kagent.session_task_event`）在 `kagent` 库里；Substrate Actor 状态在 `substrate` 库里**；而 GC 连的是 `agentstage` 库，删的是 `session_metadata`，那张表当前是空的。GC 每天执行的是对空表的 DELETE，必然返回 `DELETE 0`。

### 6.2 真实数据量（只读统计）

```text
kagent.session              : 90 行
kagent.session_task         : 388 行
kagent.session_task_event   : 22,845 行
kagent.session_checkpoint   : 0 行
```

这些记录会持续累积，且没有被任何定时任务回收。

### 6.3 连字段都对不上

`kagent.session` 的实际列：

```text
id, data(bytea), context_id, source_checkpoint_id, pinned_checkpoint_id,
actor_uid, deletion_reason, dispatch_id, dispatch_expires_at, history_id
```

**没有 `created_at` 列**。因此即便把 GC 的 `PGDATABASE` 改成 `kagent`、把表名改成 `kagent.session`，原 SQL 中的 `created_at < NOW() - INTERVAL '7 days'` 依然会直接报错。

时间信息实际存在于关联表：

- `kagent.session_task`：`id`、`state`、`status_timestamp`、`created_at`、`history_id`、`snapshot_uri` 等
- `kagent.session_task_event`：`sequence`、`history_id`、`task_id`、`created_at`、`message_id` 等

因此正确的"7 天"判定应通过 `session_task.history_id = session.history_id` 关联 `session_task.created_at`（或 `session_task_event.created_at`）来推导会话最后活跃时间，而不能照搬设计文档里 `session.created_at` 的写法。

### 6.4 与当前集群症状的关联

此前 controller 日志持续出现：

```text
actor cannot perform RUNTIME_OPERATION_SUSPEND from ACTOR_STATE_CRASHED
lifecycle operation ... remains pending ... (got: ACTOR_STATE_RESUMING, want ACTOR_STATE_RUNNING)
failed to advance scheduled execution
```

结合 90 个 session、388 个 task、22845 个 event 且没有任何回收，可以合理推测：**会话与 Substrate Actor 生命周期状态长期滞留，是控制器反复尝试挂起失败、后台任务卡住的重要诱因之一**。GC 失效不是孤立的"少清理了几行"，而是直接影响控制面稳定性。

---

## 七、与 Sentinel / Archiver / Web UI 的协同关系（设计意图 vs 现状）

```text
设计意图：
Sentinel 每15分钟巡检 ──┐
Web UI 按需交互 ───────┼──> 产生 session / task / event / 沙箱挂载
L4 合成探针每小时 ─────┘
        └─> Session GC 每天03:00 清理 7 天前探针会话 ──> 释放 DB 与沙箱资源
```

现状：

- 会话确实在产生（90 个 session、22845 个 event）
- Sentinel / Web UI 的探针会话没有可靠的"标签"可用于精确识别（设计文档用 `source='kagent-guardian-probe'`，实际表无此列）
- GC 每天对空表执行 DELETE，形成"看起来在运维、实际什么都没清理"的假象
- 结果与 Archiver 的"硬编码绿色账本"类似：**定时任务健康 ≠ 功能有效**

---

## 八、结论与改造建议

1. **明确定性**：Session GC 目前是**空操作**。它的调度、鉴权、日志链路是真的，但清理功能完全失效。
2. **优先修正连接目标**：把 `PGDATABASE` 从 `agentstage` 改为 `kagent`，目标表改为 `kagent.session`（及关联的 `session_task`、`session_task_event`）。
3. **重新定义"7 天前探针会话"的识别方式**：
   - 方案 A：在 Agent/Session 创建时写入可查询的标签字段（例如 `source` / `title`），GC 按标签删除；
   - 方案 B：从 `session_task` / `session_task_event` 的时间列推导会话最后活跃时间；
   - 方案 C：解析 `session.data`(bytea) 中的元数据，成本最高，不推荐。
4. **补齐级联清理与 VACUUM**：删除 session 时必须同步清理 `session_task`、`session_task_event`、`session_share`、`session_push_registration` 等关联表，并按 LLD 设计周期性 `VACUUM`，否则 WAL 与磁盘仍会膨胀。
5. **增加可观测性**：把 `DELETE N` 写入日志后，应由 Sentinel 或 Ledger Archiver 读取；当某天 `N=0` 但 session 总数持续增长时，应触发黄色告警，而不是像现在这样连续多日静默 `DELETE 0`。
6. **恢复 HITL/审计边界**：GC 属于破坏性操作，建议纳入 GitOps 变更与审批，避免直接对生产库执行无审核 DELETE。

> **一句话总结**：Session GC 每天准时运行、日志漂亮，但它删的是另一张数据库里的空表；真实会话、任务与事件持续堆积，很可能是当前 Substrate Actor 卡死与控制面报错的背景技术债。

---

## 九、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 1）
- LLD：`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` §6 定时任务表（第 686 行）
- 实施方案：`docs/discussions/08-GUARDIAN_PRODUCTION_IMPLEMENTATION_PLAN_AND_GAP_ANALYSIS.md` §3.1 / §7.3
- 部署清单：`deploy/guardian/session-gc-cronjob.yaml`
- 相关讨论：`docs/discussions/15-SENTINEL_PATROL_EXECUTION_AND_RESULT_VISIBILITY.md`、`docs/discussions/16-SRE_WEB_UI_COCKPIT_CAPABILITIES_AND_HITL_GOVERNANCE.md`、`docs/discussions/17-LEDGER_ARCHIVER_DAILY_LEDGER_ARCHITECTURE_AND_DATA_AUTHENTICITY.md`
- 实机核查命令（只读）：
  ```bash
  kubectl get cronjob -n kagent kagent-guardian-session-gc -o yaml
  kubectl get jobs -n kagent -l app.kubernetes.io/name=kagent-guardian-session-gc
  kubectl logs -n kagent job/kagent-guardian-session-gc-<id>
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d agentstage -c "SELECT count(*) FROM session_metadata"
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d kagent -c "SELECT count(*) FROM kagent.session"
  ```
