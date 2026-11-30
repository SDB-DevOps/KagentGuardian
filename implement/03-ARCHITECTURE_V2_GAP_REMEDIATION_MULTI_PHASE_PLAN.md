# Kagent Platform Guardian 架构 v2.0 差距修复与多阶段实施改造计划

> **文档编号**：`DOC-IMP-03`
> **版本**：`v1.0`（计划稿，未执行）
> **依据**：`DOC-DES-02` HLD v2.0、`DOC-DES-03` LLD v2.0、`docs/discussions/15`–`25`（实机只读实证）
> **目标仓库**：`https://github.com/SDB-DevOps/KagentGuardian`
> **适用范围**：`kagent` 命名空间内 Guardian 全链路（Layer 1–5）

> **重要声明**：本文是**改造计划**，不是执行记录。文中所有命令、清单、SQL 均为待执行草案；任何生产变更必须先走 PR + ArgoCD（No Hot-Patching），并在对应阶段的准出门禁通过后才可进入下一阶段。
>
> 与既有文档的关系：
> - `DOC-IMP-01` 解决的是「v1.0 → v2.0 怎么部署」；
> - `DOC-IMP-02` 记录的是「v2.0 部署当时怎么做的」；
> - **`DOC-IMP-03`（本文）解决的是「v2.0 部署之后，图纸与现网之间的差距怎么补」**。

---

## 一、执行摘要

`docs/discussions/25` 的实证结论是：架构 v2.0 的五层拓扑、CRD、CronJob、策略库、审批单全都存在，但**层与层之间没有共享事实**，导致一次真实故障可以走完全程而无人知晓，日终账本依旧写 `100/100 HEALTHY`。

本文把这个结论拆成 **22 条可追踪差距（G-01 ~ G-22）**，并组织为 **6 个阶段（Phase 0 ~ Phase 5）**、**28 个工作包（WP）**：

| 阶段 | 主题 | 目标 | 预估工时 |
| :--- | :--- | :--- | ---: |
| **Phase 0** | 冻结与基线 | 先能"证明现在有多坏"，建立不可回退的度量基线 | 0.5 人日 |
| **Phase 1** | 事实基座（P0） | 让分数、账本、GC、告警、指标全部产出**可验证的真实数据** | 4.0 人日 |
| **Phase 2** | 唤醒与闭环（P1） | 让 `<85` 真正触发 Lease → Agent → PR → HITL → ArgoCD | 3.5 人日 |
| **Phase 3** | 认知与治理（P1/P2） | 事实三态、双模输出、策略收紧、工具一致性 | 2.5 人日 |
| **Phase 4** | 高可用与运营化（P3） | 网关 HA、数据库韧性、备份演练、SLO | 4.5 人日 |
| **Phase 5** | 红蓝验收与移交（P2） | 5 类故障注入全链路验收 + 运行手册移交 | 2.0 人日 |
| | | **合计** | **17.0 人日** |

**唯一不可妥协的排序原则**：

> 没有共享事实源之前，不接自动化自愈；没有通过功能有效性探针之前，不采信任何"全绿"。

---

## 一补、2026-11-30 对 `kagent-guardian-agent` 的实测校准

在执行本计划前，对现网 `kagent/kagent-guardian-agent` 做了一次只读复核。**大部分判断被证实，但有一条关键结论需要修正**：Agent 运行时是健康的，它的问题不是"起不来"，而是"没人叫它"。

| 项 | 计划中的表述 | 2026-11-30 实测 | 判定 |
| :--- | :--- | :--- | :--- |
| Agent 就绪 | G-11：`GoldenSnapshotReady` 不可证 | `Ready=True`，`reason=Ready`，`message="ActorTemplate golden snapshot is ready"`，`lastTransitionTime=2026-11-27T08:11:24Z`；`desiredRevision == latestSuccessfulRevision` | **需修正** |
| 条件类型 | 假设存在 `GoldenSnapshotReady` 条件 | 全集群 `Agent`/`AgentTemplate` 中 `GoldenSnapshotReady` 字符串出现 **0 次**；`AgentTemplate.status` 为空 | **需修正（表述层面）** |
| Actor 状态 | G-11：Actor 长期 `CRASHED`/`RESUMING` | 最近 **60 分钟** controller 日志中 `ACTOR_STATE_CRASHED` **0 次**、`MarkSuspending prerequisite` **0 次**；3 个 guardian session actor（version 6）任务全部 `COMPLETED` | **需修正（历史态，当前不复现）** |
| Agent 运行能力 | 隐含"无法唤醒/无法运行" | Agent `Ready`；历史共 **3 个会话 / 3 个任务，全部 `COMPLETED`**；最后一次 `2026-11-24T06:59:40Z`，此后 **6 天 0 次运行** | **需修正（运行正常，缺触发）** |
| Lease | G-10：`holderIdentity: null` 空置 | 实测 `spec` 中**连 `holderIdentity` 字段都没有**（`last-applied` 为 `null`），`resourceVersion=18643320`，自 2026-11-23 创建后未变更 | **确认，且比预想更彻底** |
| 事实三态 | G-12：部署 Prompt 缺失 | live ConfigMap 3959 字节，`CONFIRMED` / `SUSPECTED` / `UNKNOWN` 计数均为 **0** | **确认** |
| 工具清单 | G-17：12 绑定 vs 11 登记 | live AgentTemplate 绑定 **12 个** `github-ops` 工具，与仓库 YAML 一致 | **确认** |
| Sentinel | G-08：恒 100 分 | `2026-11-30T08:30:01Z` 日志：`Health Baseline Score: 100/100`、`STATUS: GREEN` | **确认** |
| Session GC | G-04：空转 | `2026-11-30T03:00:01Z` 日志：`Cleaned up records: DELETE 0` | **确认** |
| 账本 | G-02/G-03：硬编码 + 写 main | `2026-11-29` 账本 `Status: 201` 直接写入 `main` | **确认** |

### 校准结论

1. **Doc 25 的总体判断不变，而且更强**：Guardian 自 2026-11-24 起 6 天没有任何运行；同期其他 Agent 在 2026-11-30 仍有大量任务执行。也就是说，**运行时没坏，是调度链断了**。
2. **G-11 降级**：从 S1 降为 S2。准确表述应为："Agent 级 `Ready` 已断言黄金快照就绪；但 `AgentTemplate` 没有 status，也不存在独立的 `GoldenSnapshotReady` 条件，快照就绪缺乏模板级可观测性；历史上的 `CRASHED`/`RESUMING` 当前不复现。"
3. **WP-2.2 降级**：从"修复 Actor 卡死"改为"注入 Actor 状态观测探针 + 复发处置手册"，不再作为 Phase 2 的阻塞项。真正阻塞 Phase 2 的是 **WP-2.1（触发通道）**。
4. **Phase 2 的优先级重排**：先证明"能被叫醒"（Lease + 唤醒路径），再谈"叫醒后干得好不好"。Agent 的 3 次历史运行可作为唤醒链路的对照基线。
5. **Phase 0 基线需补三项**：`agent_ready`、`agent_last_task_at`、`agent_task_counts`，用于验收时证明"从 6 天 0 次运行"变为"按需触发"。

---

## 二、差距总账（Gap Register）

> 严重度定义：**S0** = 直接导致"故障隐形/账本造假"；**S1** = 能力缺失或安全强度不足；**S2** = 文档/配置漂移；**S3** = 生产化不足。
> 证据来源指向 `docs/discussions/` 中的实证文档。

| ID | 层 | 差距（As-Is） | 证据 | 严重度 | 归属阶段 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **G-01** | 跨层 | 无共享健康事实源：Sentinel 只写日志，Archiver/Alertmanager/Agent 各读各的 | Doc 25 §5.1 | **S0** | Phase 1 |
| **G-02** | L1 | Archiver 报告内容为硬编码常量（`100/100`、全 PASS），与真实数据无关 | Doc 17 | **S0** | Phase 1 |
| **G-03** | L1 | Archiver 直接 `PUT` 到 `main`，不符合 LLD 的"账本走 PR"要求 | Doc 17 / LLD §4.6 | **S1** | Phase 1 |
| **G-04** | L1 | Session GC 连 `agentstage.session_metadata`（0 行空表），真实数据在 `kagent.session` | Doc 18 | **S0** | Phase 1 |
| **G-05** | L1 | Session GC 无归档、无级联、无 `VACUUM`、无 dry-run | Doc 18 | **S1** | Phase 1 |
| **G-06** | L1 | Alertmanager 只有 `null` receiver，活跃告警（CPUThrottlingHigh 等）被静默丢弃 | Doc 19 | **S0** | Phase 1 |
| **G-07** | L1 | 无 60s watchdog；Sentinel 自身停摆无人发现 | Doc 19 / LLD §2.2 | **S0** | Phase 1 |
| **G-08** | L1 | Sentinel 判定维度过窄：只看 Node Ready、`kagent` 命名空间 Pod phase、PG | Doc 15 / Doc 25 §4 | **S0** | Phase 1 + 3 |
| **G-09** | L1 | Sentinel `<85` 仅 `exit 1`，不抢 Lease、不唤醒 Agent，红色路径实际断路 | Doc 20 / Doc 25 §4 | **S0** | Phase 2 |
| **G-10** | L2 | Lease `holderIdentity: null`，无任何流程真正抢占/续约/释放 | Doc 21 | **S1** | Phase 2 |
| **G-11** | L2 | Agent 级 `Ready` 已断言快照就绪，但 `AgentTemplate` 无 status、无独立 `GoldenSnapshotReady` 条件；历史 `CRASHED`/`RESUMING` 当前不复现（2026-11-30 复核） | Doc 21 / 本文 §1 补 | **S2** | Phase 2 |
| **G-12** | L3 | 事实三态 `CONFIRMED/SUSPECTED/UNKNOWN` 未写入部署 Prompt 与 Skill；事件中 `SUSPECTED` 计数 0 | Doc 22 | **S1** | Phase 3 |
| **G-13** | L3 | 双模结构化输出被硬编码账本替代，无 `guardian.report.v1` 校验 | Doc 22 | **S1** | Phase 3 |
| **G-14** | L5 | `kagent_sandbox_wakeup_duration_seconds` 在 Prometheus 中不存在，CFS 双因子缺第二因子 | Doc 24 | **S0** | Phase 1 |
| **G-15** | L5 | HTTP 5xx 指标命名与设计不符（`http_requests_total` 不存在） | Doc 24 | **S1** | Phase 1 |
| **G-16** | L4 | `RemoteMCPServer/kagent-api` `Accepted=False`（`initialize: Unauthorized`） | Doc 23 / Doc 19 | **S1** | Phase 3 |
| **G-17** | L4 | Guardian 绑定 12 个 `github-ops` 工具，策略库只登记 11 个（清单漂移） | Doc 23 | **S1** | Phase 3 |
| **G-18** | L4 | `MCP_TOOL_ACTION_STRICT=0`、`MCP_COVERAGE_ENFORCE=warn`，零信任强度低于宣称 | Doc 23 | **S1** | Phase 3 |
| **G-19** | L4 | 网关单副本、无 PDB/反亲和，单点故障切断全部工具组 | Doc 23 | **S3** | Phase 4 |
| **G-20** | L4/L5 | `duplicate tool` 消歧、K8sGPT 独立扫描引擎均"设计存在、实现未验证" | Doc 23 / Doc 24 | **S2** | Phase 3 |
| **G-21** | L5 | ArgoCD 10 个应用全部 Synced，但**无一指向 `KagentGuardian` 仓库** | Doc 24 | **S1** | Phase 2 |
| **G-22** | L5 | 单节点 k3s；PostgreSQL 29 次、Prometheus 43 次历史重启；节点内存余量约 4Gi | Doc 24 | **S3** | Phase 4 |

---

## 三、改造原则（六条硬约束）

| # | 原则 | 落地要求 |
| :--- | :--- | :--- |
| **P1** | **Truth before automation** | 任何自愈动作的前置条件，是上游已产出带 `run_id` 与 `evidence` 的事实记录 |
| **P2** | **Fail-Closed** | 采集失败 → `UNKNOWN` + 降分/阻断，**禁止**默认满分、默认成功、静默 `|| true` |
| **P3** | **No Hot-Patching（对 Guardian 自己也适用）** | 所有变更走 PR + ArgoCD；不使用 `kubectl set env` / `kubectl edit` 做生产变更 |
| **P4** | **单一事实源** | 一份主事实存 DB（`guardian.health_snapshot`），一份只读镜像存 ConfigMap；其他模块只读不写 |
| **P5** | **幂等与可回放** | 每次运行有唯一 `run_id`；重复执行不产生重复记录；账本按日期幂等覆盖 |
| **P6** | **可验证性** | 每个修复必须自带一个自动化探针（`test/gates/`），否则视为未完成 |

---

## 四、总体路线图与依赖拓扑

```mermaid
graph TD
    P0["Phase 0<br/>冻结与基线<br/>(0.5d)"]
    P1["Phase 1<br/>事实基座 P0<br/>(4.0d)"]
    P2["Phase 2<br/>唤醒与闭环 P1<br/>(3.5d)"]
    P3["Phase 3<br/>认知与治理 P1/P2<br/>(2.5d)"]
    P4["Phase 4<br/>高可用与运营化 P3<br/>(4.5d)"]
    P5["Phase 5<br/>红蓝验收与移交<br/>(2.0d)"]

    P0 --> P1
    P1 --> P2
    P1 --> P3
    P2 --> P5
    P3 --> P5
    P4 --> P5
    P2 -.-> P4
```

### 4.1 阶段门禁矩阵（Stage Gate Matrix）

| 阶段 | 准入条件 | 准出门禁（必须可机器验证） |
| :--- | :--- | :--- |
| Phase 0 | 拥有集群只读权限；GitHub 仓库可提 PR | 基线 JSON 落盘（含 `05-agent-baseline.sh` 的 Agent 基线）；`test/gates/00`、`05`、`10` 可重复执行且输出稳定 |
| Phase 1 | Phase 0 通过 | `guardian.health_snapshot` 有连续 ≥ 96 条记录（24h×4）；账本内容与 DB 一致；GC 真实删除数 > 0 或明确 0 且原因可解释；Alertmanager 测试告警 5 分钟内到达 Webhook；沙箱唤醒指标 PromQL 非空 |
| Phase 2 | Phase 1 通过；Agent 当前 `Ready=True`（已验证），但尚无程序化触发通道 | 人为把分数压到 <85 后：Lease 被抢占 → Agent 被唤醒 → 产生 Issue/PR；Lease 自动释放；`agent_last_task_at` 从"6 天前"变为"刚刚" |
| Phase 3 | Phase 1 通过 | Prompt/Skill 含三态强制段；报告 JSON 通过 schema 校验；工具绑定与策略库 100% 一致；`kagent-api` 要么恢复 `Accepted=True` 要么从模板中移除并记录决策 |
| Phase 4 | Phase 2 通过 | 网关 2 副本跨节点；杀 1 副本工具调用成功率 ≥ 99%；PG 备份可恢复演练通过 |
| Phase 5 | Phase 1–4 全部通过 | 5 类故障注入全部产生「告警 → 归因 → PR → 审批 → 调谐 → 账本」闭环证据 |

---

## 五、Phase 0：冻结与基线（0.5 人日）

### 5.1 目标

在动手改之前，先把"当前的坏"变成可复现的数字。否则改造完成后无法证明改善，也无法防止"改着改着又回到假绿"。

### 5.2 工作包

#### WP-0.1 建立基线采集器

**新增文件**：`test/gates/00-baseline-capture.sh`

```bash
#!/usr/bin/env bash
# 只读采集，不修改集群。输出 JSON 供后续对比。
set -uo pipefail
OUT="docs/patrol-reports/baseline/$(date -u +%Y-%m-%dT%H%M%SZ)-baseline.json"
mkdir -p "$(dirname "$OUT")"

emit() { printf '%s\n' "$1"; }

{
  emit "{"
  emit "\"captured_at\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
  emit "\"sentinel_last_success\": \"$(kubectl get cronjob kagent-guardian-sentinel -n kagent -o jsonpath='{.status.lastSuccessfulTime}')\","
  emit "\"ledger_last_success\": \"$(kubectl get cronjob kagent-guardian-ledger-archiver -n kagent -o jsonpath='{.status.lastSuccessfulTime}')\","
  emit "\"gc_last_success\": \"$(kubectl get cronjob kagent-guardian-session-gc -n kagent -o jsonpath='{.status.lastSuccessfulTime}')\","
  emit "\"lease_holder\": \"$(kubectl get lease kagent-guardian-lock -n kagent -o jsonpath='{.spec.holderIdentity}')\","
  emit "\"mcp_unaccepted\": $(kubectl get remotemcpserver -n kagent -o json | jq '[.items[] | select(.status.conditions[]?.type=="Accepted" and .status.conditions[]?.status!="True")] | length'),"
  emit "\"session_rows\": $(kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -d kagent -t -A -c 'SELECT count(*) FROM kagent.session'),"
  emit "\"session_event_rows\": $(kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -d kagent -t -A -c 'SELECT count(*) FROM kagent.session_task_event'),"
  emit "\"agentstage_metadata_rows\": $(kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -d agentstage -t -A -c 'SELECT count(*) FROM public.session_metadata'),"
  emit "\"ledger_hardcoded_lines\": $(git grep -c '100 / 100 (HEALTHY)' -- deploy/guardian/ledger-cronjob.yaml || echo 0)"
  emit "}"
} > "$OUT"

echo "[BASELINE] written to $OUT"
```

**验收**：连续执行两次，除时间戳外所有字段一致；`ledger_hardcoded_lines` 必须为 `1`（证明确实存在硬编码）。

#### WP-0.1b Agent 运行基线（2026-11-30 校准新增）

**新增文件**：`test/gates/05-agent-baseline.sh`

```bash
#!/usr/bin/env bash
# 只读：记录 Guardian 的就绪状态与实际运行次数/最后运行时间。
set -uo pipefail
PSQL="sudo k3s kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -t -A"

READY=$(kubectl get agent kagent-guardian-agent -n kagent \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
UIDS=$($PSQL -d substrate -c \
  "SELECT string_agg(quote_literal(uid), ',') FROM substrate.actors
    WHERE encode(proto,'escape') LIKE '%kagent-guardian-agent%'")

echo "agent_ready=$READY"
echo "agent_session_actors=$($PSQL -d substrate -c \
  "SELECT count(1) FROM substrate.actors WHERE encode(proto,'escape') LIKE '%kagent-guardian-agent%'")"
echo "agent_task_stats:"
$PSQL -d kagent -c \
  "SELECT t.state, count(1) AS n, min(t.created_at) AS first, max(t.created_at) AS last
     FROM kagent.session_task t
    WHERE t.history_id IN (
      SELECT history_id FROM kagent.session WHERE actor_uid IN ($UIDS)
    )
    GROUP BY t.state ORDER BY n DESC"
```

**2026-11-30 基线值**（用于改造后对比）：

```text
agent_ready=True
agent_session_actors=3
agent_task_stats: COMPLETED 3, first=2026-11-23T08:40:55Z, last=2026-11-24T06:59:40Z
```

> 改造成功的标志不是"任务变多"，而是"该触发时能触发"：红路径演练后 `last` 应变为演练时间，且 Lease 有持有记录。

#### WP-0.2 建立"假绿"静态门禁

**新增文件**：`test/gates/10-contract-check.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail
fail=0

# 1. 禁止账本脚本出现常量满分
if grep -nE '100 ?/ ?100|HEALTHY\)' deploy/guardian/ledger-cronjob.yaml >/dev/null 2>&1; then
  echo "[FAIL] ledger-cronjob.yaml 仍包含硬编码满分模板"; fail=1
fi

# 2. 禁止在采集失败处使用 || true 掩盖错误
if grep -nE '\|\| true' deploy/guardian/sentinel-cronjob.yaml >/dev/null 2>&1; then
  echo "[FAIL] sentinel-cronjob.yaml 使用 || true 掩盖采集失败"; fail=1
fi

# 3. 禁止 CronJob 直接写 main
if grep -nE "'branch': 'main'|\"branch\": \"main\"" deploy/guardian/ledger-cronjob.yaml >/dev/null 2>&1; then
  echo "[FAIL] ledger 直接写 main，违反 PR 账本要求"; fail=1
fi

# 4. 架构图/文档端口一致性（3000 为实际值）
if grep -rn 'agentstage-mcp-gateway.*:8080' docs/ 2>/dev/null | grep -v discussions/25 >/dev/null; then
  echo "[WARN] 文档中仍存在网关 8080 端口描述"
fi

exit "$fail"
```

> 该脚本在 Phase 0 会**故意失败**，作为"待修复清单"的可执行版本；Phase 1–3 完成后必须转为全绿并接入 CI。

#### WP-0.3 冻结窗口与变更登记

- 建立 `docs/patrol-reports/baseline/CHANGELOG.md`，登记每次生产变更的 PR 号、ArgoCD 应用、回滚提交。
- 约定：Phase 1 期间，除本计划 WP 外冻结其余 Guardian 相关变更。

### 5.3 回滚

Phase 0 全为新增只读脚本，回滚方式为删除文件，无集群影响。

---

## 六、Phase 1：事实基座（P0，4.0 人日）

> 本阶段结束前，**不接任何自动化自愈**。目标只有一个：让"平台现在到底怎么样"有一个唯一、可查询、可审计的答案。

### 6.1 数据模型：共享健康事实源（G-01）

**新增文件**：`deploy/guardian/health-fact/00-schema-job.yaml`

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: guardian-health-schema
  namespace: kagent
  labels:
    app.kubernetes.io/name: guardian-health-schema
    app.kubernetes.io/part-of: kagent-guardian
spec:
  backoffLimit: 3
  ttlSecondsAfterFinished: 86400
  template:
    spec:
      restartPolicy: OnFailure
      containers:
      - name: psql
        image: docker.io/library/postgres:18-alpine
        env:
        - name: PGHOST
          value: kagent-postgresql.kagent.svc.cluster.local
        - name: PGUSER
          value: kagent
        - name: PGDATABASE
          value: agentstage
        - name: PGPASSWORD
          valueFrom:
            secretKeyRef:
              name: kagent-postgresql
              key: POSTGRES_PASSWORD
        command: ["/bin/sh", "-c"]
        args:
        - |
          set -euo pipefail
          psql -v ON_ERROR_STOP=1 <<'SQL'
          CREATE SCHEMA IF NOT EXISTS guardian;

          CREATE TABLE IF NOT EXISTS guardian.health_snapshot (
              id            bigserial PRIMARY KEY,
              run_id        text        NOT NULL UNIQUE,
              observed_at   timestamptz NOT NULL DEFAULT now(),
              source        text        NOT NULL
                            CHECK (source IN ('sentinel','agent','manual','watchdog')),
              score         integer     CHECK (score BETWEEN 0 AND 100),
              verdict       text        NOT NULL
                            CHECK (verdict IN ('GREEN','AMBER','RED','UNKNOWN')),
              dimensions    jsonb       NOT NULL DEFAULT '{}'::jsonb,
              issues        jsonb       NOT NULL DEFAULT '[]'::jsonb,
              evidence      jsonb       NOT NULL DEFAULT '{}'::jsonb,
              collector_ver text        NOT NULL
          );

          CREATE INDEX IF NOT EXISTS health_snapshot_observed_idx
              ON guardian.health_snapshot (observed_at DESC);
          CREATE INDEX IF NOT EXISTS health_snapshot_verdict_idx
              ON guardian.health_snapshot (verdict, observed_at DESC);

          CREATE OR REPLACE VIEW guardian.health_latest AS
          SELECT DISTINCT ON (source) *
          FROM guardian.health_snapshot
          ORDER BY source, observed_at DESC;

          -- 账本/归档/GC 的运行事实，避免再次"只写日志"
          CREATE TABLE IF NOT EXISTS guardian.job_run (
              id           bigserial PRIMARY KEY,
              job          text        NOT NULL,
              run_id       text        NOT NULL UNIQUE,
              started_at   timestamptz NOT NULL DEFAULT now(),
              finished_at  timestamptz,
              outcome      text        NOT NULL DEFAULT 'RUNNING'
                           CHECK (outcome IN ('RUNNING','OK','DEGRADED','FAILED')),
              metrics      jsonb       NOT NULL DEFAULT '{}'::jsonb,
              error        text
          );

          -- 会话归档：GC 删除前必须先落这里，保证可恢复
          CREATE TABLE IF NOT EXISTS guardian.session_archive (
              id          bigserial PRIMARY KEY,
              session_id  uuid        NOT NULL,
              archived_at timestamptz NOT NULL DEFAULT now(),
              payload     jsonb       NOT NULL,
              restored_at timestamptz
          );
          CREATE INDEX IF NOT EXISTS session_archive_session_idx
              ON guardian.session_archive (session_id);
          SQL
          echo "[SCHEMA] guardian schema ready"
```

**关键设计约束**：

| 字段 | 约束 | 原因 |
| :--- | :--- | :--- |
| `run_id` | `UNIQUE` | 幂等重放；同一 `run_id` 重复写入直接冲突而非产生脏数据 |
| `verdict` | 枚举含 `UNKNOWN` | 强制表达"不知道"，禁止用 `GREEN` 兜底 |
| `score` | 可为 `NULL` | `UNKNOWN` 时不允许编造分数 |
| `evidence` | 必须含采集来源 | 账本/审计可回指 PromQL、kubectl 输出摘要、Job 名 |

**验收**：

```bash
kubectl exec -n kagent deploy/kagent-postgresql -- \
  psql -U kagent -d agentstage -c "\d+ guardian.health_snapshot"
```

### 6.2 Sentinel v2：多维度真实打分（G-08 的 Phase 1 部分）

**改造文件**：`deploy/guardian/sentinel-cronjob.yaml`（整体重写）
**新增文件**：`sentinel/collector.py`、`sentinel/Dockerfile`

#### 6.2.1 打分模型（权重可审计）

| 维度 | 权重 | 判定 | 数据来源 |
| :--- | ---: | :--- | :--- |
| `L1_node` | 25 | 任一 Node `NotReady` 扣 25；`Unknown` 扣 25 | `kubectl get nodes` |
| `L1_pressure` | 10 | 节点内存/磁盘 > 90% 扣 10，> 80% 扣 5 | `kubectl top node` 或 `node_filesystem_avail` |
| `L2_core_pods` | 20 | `kagent` 内 CrashLoop/Error/OOMKilled 每个扣 10（上限 20） | `kubectl get pods -n kagent` |
| `L2_restarts` | 15 | 1h 内重启增量 > 0 的容器每个扣 5（上限 15） | `kube_pod_container_status_restarts_total` |
| `L2_cross_ns` | 10 | `opencost`/`monitoring`/`argocd`/`logging` 异常每个扣 5 | 全命名空间 Pod 扫描 |
| `L3_control_plane` | 10 | `kagent-controller` / `kagent-postgresql` 非 Ready 扣 10 | Deployment 状态 |
| `L4_mcp` | 5 | 任一 `RemoteMCPServer` `Accepted!=True` 扣 2（上限 5） | CR 状态 |
| `L5_metrics` | 5 | 关键指标缺失（沙箱唤醒/CFS）扣 5 | Prometheus API |

> 权重总和 100。任何维度**采集失败**不扣分，而是把该维度标记 `UNKNOWN` 并在总分上施加 **-10 惩罚且整体 `verdict=UNKNOWN`**（Fail-Closed）。

#### 6.2.2 采集器骨架

```python
# sentinel/collector.py （节选，完整版随 PR 提交）
import json, os, socket, uuid
from datetime import datetime, timezone

RUN_ID = f"sentinel-{datetime.now(timezone.utc):%Y%m%dT%H%M%SZ}-{uuid.uuid4().hex[:8]}"
DIMENSIONS, ISSUES = {}, []

def check(name, weight, fn):
    """统一包裹：任何异常都必须变成 UNKNOWN，而不是静默跳过。"""
    try:
        passed, detail = fn()
        DIMENSIONS[name] = {"passed": passed, "weight": weight, "detail": detail}
        return weight if passed else 0
    except Exception as exc:                      # noqa: BLE001
        DIMENSIONS[name] = {"passed": None, "weight": weight,
                            "detail": f"COLLECT_ERROR: {exc}"}
        ISSUES.append({"dimension": name, "severity": "UNKNOWN", "detail": str(exc)})
        return None                               # None 表示未知

def main():
    checks = load_checks()                        # 从 checks/ 注册表加载
    total, unknown = 0, False
    for name, weight, fn in checks:
        got = check(name, weight, fn)
        if got is None:
            unknown = True
        else:
            total += got

    if unknown:
        score, verdict = max(total - 10, 0), "UNKNOWN"
    elif total >= 85:
        score, verdict = total, "GREEN"
    elif total >= 60:
        score, verdict = total, "AMBER"
    else:
        score, verdict = total, "RED"

    snapshot = {
        "run_id": RUN_ID,
        "source": "sentinel",
        "score": score,
        "verdict": verdict,
        "dimensions": DIMENSIONS,
        "issues": ISSUES,
        "evidence": collect_evidence_refs(),
        "collector_ver": os.environ.get("COLLECTOR_VERSION", "2.0.0"),
    }
    persist_db(snapshot)          # INSERT ... ON CONFLICT (run_id) DO NOTHING
    mirror_configmap(snapshot)    # kagent-guardian-health-latest
    print(json.dumps(snapshot, ensure_ascii=False))
    return {"GREEN": 0, "AMBER": 2, "RED": 2, "UNKNOWN": 3}[verdict]

if __name__ == "__main__":
    raise SystemExit(main())
```

**容器镜像**：`ghcr.io/sdb-devops/kagent-guardian-sentinel:<git-sha>`，内置 `kubernetes` + `psycopg[binary]`，避免运行时 `pip install`（当前 archiver 每次 `pip install` 是反模式）。

**ConfigMap 镜像（供 kubectl / Agent 只读）**：

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: kagent-guardian-health-latest
  namespace: kagent
data:
  snapshot.json: |
    {"run_id":"...","score":0,"verdict":"UNKNOWN","observed_at":"..."}
```

**RBAC 增量**（`deploy/guardian/lease-rbac.yaml` 修改）：

```yaml
- apiGroups: [""]
  resources: ["configmaps"]
  verbs: ["get", "list", "watch", "create", "update", "patch"]   # 仅用于写 latest 镜像
- apiGroups: [""]
  resources: ["secrets"]
  resourceNames: ["kagent-postgresql"]
  verbs: ["get"]                                                  # 仅读取 DB 口令
```

**验收**：

```bash
# 1. 连续两个周期（30 分钟）后必须有记录
kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -d agentstage -c \
  "SELECT observed_at, verdict, score, run_id FROM guardian.health_snapshot ORDER BY 1 DESC LIMIT 5"

# 2. 人为制造一次采集失败，必须出现 UNKNOWN 而非 100
#    例如临时把 RBAC 收回（在测试环境），确认 verdict=UNKNOWN 且 score < 100
```

### 6.3 Archiver v2：账本来自真实数据（G-02 / G-03）

**改造文件**：`deploy/guardian/ledger-cronjob.yaml`

#### 6.3.1 数据聚合逻辑

```python
rows = query("""
    SELECT run_id, observed_at, score, verdict, dimensions, issues
    FROM guardian.health_snapshot
    WHERE observed_at >= date_trunc('day', now() AT TIME ZONE 'UTC') - interval '1 day'
      AND observed_at <  date_trunc('day', now() AT TIME ZONE 'UTC')
    ORDER BY observed_at
""")

if not rows:
    report = render_no_data_report(today)          # 明确写 UNKNOWN / NO DATA
    open_pr(report, labels=["guardian/ledger", "guardian/no-data"])
    sys.exit(2)                                    # 让 CronJob 失败，触发告警
```

#### 6.3.2 账本结构（真实可核对）

```markdown
# Kagent 平台巡检日终账本 (2026-12-01)

- **数据来源**: guardian.health_snapshot（本日 96 次采样）
- **最低分 / 最高分 / 均值**: 62 / 100 / 93.4
- **判定分布**: GREEN 88 / AMBER 5 / RED 2 / UNKNOWN 1
- **未闭合问题（按维度聚合）**:
  | 维度 | 次数 | 最近一次 | 证据 |
  | :--- | ---: | :--- | :--- |
  | L2_restarts | 3 | 2026-12-01T14:15Z | run_id=sentinel-... |
- **当日自愈动作**: PR #41 (Fixes #37) / HITL 审批 2 次
- **数据缺口**: 2026-12-01T02:15Z 采集失败（DB 连接超时），判定 UNKNOWN
```

#### 6.3.3 改为 PR 账本

```python
branch = f"ledger/{today}"
ensure_branch(branch)
put_file(path=f"docs/patrol-reports/{ym}/patrol-{today}.md", branch=branch, content=report)
pr = open_pr(head=branch, base="main",
             title=f"docs(ledger): {today} daily patrol report",
             body=f"Generated from guardian.health_snapshot.\n\nrun_ids: {run_id_list}",
             labels=["guardian/ledger"])
if os.environ.get("ARCHIVER_AUTO_MERGE") == "1" and worst_verdict == "GREEN":
    merge_pr(pr)          # 仅全绿自动合并；否则等待人工签收
```

**验收**：

```bash
# 取最近一份账本，逐项与 DB 对账
python test/gates/30-ledger-provenance.py --date 2026-12-01
# 断言：账本中的最低分 == DB min(score)；判定分布 == DB group by verdict
```

### 6.4 Session GC v2：打到正确的库表（G-04 / G-05）

**改造文件**：`deploy/guardian/session-gc-cronjob.yaml`

#### 6.4.1 目标库表修正

| 项 | 旧 | 新 |
| :--- | :--- | :--- |
| `PGDATABASE` | `agentstage` | `kagent` |
| 目标表 | `public.session_metadata`（0 行） | `kagent.session` / `kagent.session_task` / `kagent.session_task_event` |
| 关联键 | `session_metadata.created_at` | `session.history_id = session_task.history_id`（**注意：`session_task` 没有 `session_id` 列**） |
| 年龄来源 | `session_metadata.created_at` | `max(session_task.created_at)`，无 task 时用 `max(session_task_event.created_at)` |
| 归档 | 无 | `guardian.session_archive`（JSONB 快照） |
| 清理方式 | 单条 DELETE | 批量 DELETE + `VACUUM (ANALYZE)` |

#### 6.4.2 执行逻辑（先 dry-run）

```sql
-- 0) 部署前先核实真实列（已实测确认：session_task 无 session_id，只有 history_id）
SELECT table_name, column_name
FROM information_schema.columns
WHERE table_schema = 'kagent'
  AND table_name IN ('session','session_task','session_task_event')
ORDER BY table_name, ordinal_position;

-- 1) 候选集：超过 7 天无活动的会话（按 history_id 关联）
WITH activity AS (
  SELECT s.id AS session_id,
         s.history_id,
         COALESCE(max(t.created_at), max(e.created_at)) AS last_active
  FROM kagent.session s
  LEFT JOIN kagent.session_task t       ON t.history_id = s.history_id
  LEFT JOIN kagent.session_task_event e ON e.task_id = t.id
  GROUP BY s.id, s.history_id
)
SELECT count(*)
FROM activity
WHERE last_active < now() - interval '7 days';

-- 2) 归档（同事务）
INSERT INTO guardian.session_archive(session_id, archived_at, payload)
SELECT s.id, now(), to_jsonb(s)
FROM kagent.session s
WHERE s.id = ANY($1::uuid[]);

-- 3) 级联删除（顺序不可颠倒；以 history_id 为纽带）
DELETE FROM kagent.session_task_event
 WHERE task_id IN (
   SELECT t.id FROM kagent.session_task t
   JOIN kagent.session s ON s.history_id = t.history_id
   WHERE s.id = ANY($1::uuid[])
 );
DELETE FROM kagent.session_task t
 USING kagent.session s
 WHERE s.history_id = t.history_id AND s.id = ANY($1::uuid[]);
DELETE FROM kagent.session WHERE id = ANY($1::uuid[]);
```

**安全阀**：

| 阀值 | 规则 |
| :--- | :--- |
| `GC_DRY_RUN` | 默认 `1`，只统计不删除；确认一周后再置 `0` |
| 单次上限 | 单次最多删 500 个 session，超出分片 |
| 保护名单 | `title LIKE '%guardian%'` 或 `agent_name='kagent-guardian-agent'` 的会话保留 30 天 |
| 活跃保护 | 存在 `state NOT IN ('COMPLETED','FAILED')` 的 task 一律跳过 |
| 失败处理 | 任一事务失败 → 写 `guardian.job_run(outcome='FAILED')`，退出码 2 |

**验收**：

```bash
# dry-run 报告的数字必须与独立 SQL 统计一致
kubectl logs -n kagent job/kagent-guardian-session-gc-<ts> | grep "candidates="
# 真实执行后：
#   1) 删除数 > 0（或为 0 且候选集确为 0）
#   2) guardian.session_archive 行数 == 删除数
#   3) 无外键残留
```

### 6.5 告警链路：从静默到送达（G-06 / G-07）

#### WP-1.5.1 AlertmanagerConfig（G-06）

**新增文件**：`deploy/guardian/alerting/10-alertmanagerconfig.yaml`

```yaml
apiVersion: monitoring.coreos.com/v1alpha1
kind: AlertmanagerConfig
metadata:
  name: guardian-webhook
  namespace: monitoring
  labels:
    alertmanagerConfig: guardian
spec:
  route:
    receiver: guardian-webhook
    groupBy: ["alertname", "namespace"]
    groupWait: 30s
    groupInterval: 5m
    repeatInterval: 4h
    matchers:
    - name: guardian
      value: "true"
  receivers:
  - name: guardian-webhook
    webhookConfigs:
    - urlSecret:
        name: guardian-alert-webhook
        key: url
      sendResolved: true
      maxAlerts: 20
```

> Secret `guardian-alert-webhook` 由 SRE 手工创建（**不入库**），指向值班 IM 机器人或事件平台。
>
> 实测确认：当前 `Alertmanager/kube-prom-stack-kube-prome-alertmanager` 的 `spec.alertmanagerConfigSelector` 为 `{}`（匹配本命名空间全部 `AlertmanagerConfig`），因此该清单放在 `monitoring` 命名空间即可被接管；`Prometheus` 的 `ruleSelector` 为 `release: kube-prom-stack`，故 `PrometheusRule` 必须带该标签（上文清单已包含）。

#### WP-1.5.2 Guardian 专属 PrometheusRule（G-06）

**新增文件**：`deploy/guardian/alerting/20-prometheusrule.yaml`

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: guardian-rules
  namespace: monitoring
  labels:
    guardian: "true"
    release: kube-prom-stack
spec:
  groups:
  - name: guardian.availability
    rules:
    - alert: GuardianSentinelStale
      expr: |
        time() - max(kube_cronjob_status_last_successful_time{namespace="kagent",cronjob="kagent-guardian-sentinel"}) > 1800
      for: 5m
      labels: {guardian: "true", severity: critical}
      annotations:
        summary: "Sentinel 超过 30 分钟未成功运行"
        runbook: "docs/knowledge-base/03-TROUBLESHOOTING_RUNBOOKS_AND_DECISION_TREES.md"

    - alert: GuardianLedgerMissing
      expr: |
        time() - max(kube_cronjob_status_last_successful_time{namespace="kagent",cronjob="kagent-guardian-ledger-archiver"}) > 93600
      for: 10m
      labels: {guardian: "true", severity: warning}

    - alert: GuardianScoreRed
      expr: |
        max_over_time(kube_cronjob_status_last_successful_time{namespace="kagent",cronjob="kagent-guardian-sentinel"}[1h]) > 0
        and on() (time() - max(kube_cronjob_status_last_successful_time{namespace="kagent",cronjob="kagent-guardian-sentinel"}) < 1800)
      # 真实分数告警由 sentinel 写 DB 后经 exporter 暴露，见 WP-1.5.4
      labels: {guardian: "true", severity: info}

    - alert: KagentActorStuck
      expr: |
        increase(kube_pod_container_status_restarts_total{namespace="kagent",container="kagent-controller"}[1h]) > 2
      for: 10m
      labels: {guardian: "true", severity: warning}

    - alert: KagentPostgresRestarting
      expr: |
        increase(kube_pod_container_status_restarts_total{namespace="kagent",pod=~"kagent-postgresql-.*"}[1h]) > 0
      for: 5m
      labels: {guardian: "true", severity: critical}
```

#### WP-1.5.3 60 秒 Watchdog（G-07）

**新增文件**：`deploy/guardian/watchdog-cronjob.yaml`

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: kagent-guardian-watchdog
  namespace: kagent
spec:
  schedule: "* * * * *"          # 每分钟
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: 30
  jobTemplate:
    spec:
      activeDeadlineSeconds: 45
      template:
        spec:
          serviceAccountName: kagent-guardian-sa
          restartPolicy: Never
          containers:
          - name: watchdog
            image: ghcr.io/sdb-devops/kagent-guardian-sentinel:<git-sha>
            command: ["python", "-m", "sentinel.watchdog"]
            env:
            - name: WATCHDOG_MAX_AGE_SECONDS
              value: "1800"
            - name: ALERTMANAGER_URL
              value: "http://kube-prom-stack-kube-prome-alertmanager.monitoring.svc:9093"
```

`watchdog.py` 逻辑：

1. 查 `guardian.health_snapshot` 最新 `observed_at`；
2. 若超过 `WATCHDOG_MAX_AGE_SECONDS`，直接 `POST /api/v2/alerts` 到 Alertmanager（**不依赖** Alertmanager 规则评估）；
3. 同时写一条 `source='watchdog', verdict='UNKNOWN'` 的快照，保留证据链；
4. 发送失败时退出码 2，由 CronJob 的 `failedJobsHistoryLimit` + 外层告警兜底。

> 这与 Doc 19 的建议一致：保留"直连 Webhook"与"经 Alertmanager"两条路径，任一成功即视为送达。

**验收**：

```bash
# 1. 人工触发一条测试告警
kubectl exec -n monitoring alertmanager-kube-prom-stack-kube-prome-alertmanager-0 -c alertmanager -- \
  amtool alert add GuardianTest severity=critical --alertmanager.url=http://localhost:9093
# 2. 5 分钟内确认 Webhook 端收到；3. Alertmanager UI 中该告警状态为 active 而非 dropped
```

#### WP-1.5.4 沙箱唤醒指标（G-14）与 HTTP 指标（G-15）

**问题本质**：`kagent_sandbox_wakeup_duration_seconds` 不在 Prometheus 中，Layer 3 的 CFS 双因子永远缺一半。

**方案 A（首选，需改 kagent 上游）**：在 `kagent-main` 的沙箱唤醒路径埋点：

```go
// 伪代码：sandbox wakeup 完成处
sandboxWakeupDuration.WithLabelValues(namespace, actorTemplate).Observe(time.Since(start).Seconds())
```

指标定义：

```go
var sandboxWakeupDuration = prometheus.NewHistogramVec(
    prometheus.HistogramOpts{
        Name:    "kagent_sandbox_wakeup_duration_seconds",
        Help:    "Time from sandbox request to Ready.",
        Buckets: []float64{0.5, 1, 1.5, 2, 2.5, 3, 3.5, 5, 8, 13, 21},
    },
    []string{"namespace", "actor_template"},
)
```

**方案 B（过渡，不改上游）**：用现有指标构造 recording rule，明确标注"推导值"：

```yaml
- record: guardian:sandbox_wakeup_p95_seconds
  expr: |
    histogram_quantile(0.95,
      sum by (le) (rate(kagent_sandbox_wakeup_duration_seconds_bucket[5m]))
    )
```

若上游确实没有任何可用指标，则**不允许**在 Prompt 中继续引用该指标；Prompt 必须降级为 `UNKNOWN` 并说明缺口（见 Phase 3 WP-3.1）。

**HTTP 指标（G-15）**：统一为 `http_server_requests_seconds_count{status=~"5.."}` 或补充 recording rule：

```yaml
- record: guardian:http_5xx:rate5m
  expr: |
    sum by (service) (rate(http_server_requests_seconds_count{status=~"5.."}[5m]))
```

**验收**：

```bash
curl -s --get --data-urlencode 'query=count(kagent_sandbox_wakeup_duration_seconds_bucket)' \
  http://<prom-ip>:9090/api/v1/query    # 必须返回非空 result
```

### 6.6 Phase 1 退出检查清单

- [ ] `guardian.health_snapshot` 连续 24h 有 ≥ 96 条记录
- [ ] `verdict` 分布中至少出现过一次 `AMBER`/`RED`/`UNKNOWN`（证明不是常量）
- [ ] 日终账本由 PR 生成，内容与 DB 对账通过（`test/gates/30`）
- [ ] GC dry-run 数字与独立 SQL 一致；`guardian.session_archive` 可查
- [ ] Alertmanager 测试告警送达；`GuardianSentinelStale` 在停跑 30m 后可触发
- [ ] `kagent_sandbox_wakeup_duration_seconds` 或替代指标 PromQL 非空
- [ ] `test/gates/10-contract-check.sh` 从"故意失败"转为全绿

---

## 七、Phase 2：唤醒与闭环（P1，3.5 人日）

> 前置：Phase 1 全部门禁通过。本阶段才允许把"分数"接到"动作"上。

### 7.1 WP-2.1 Sentinel 抢占 Lease（G-09 / G-10）

**改造文件**：`sentinel/escalation.py`、`deploy/guardian/sentinel-cronjob.yaml`

#### 7.1.1 租约状态机

```text
IDLE ──score<85──> ACQUIRING ──成功──> HOLDING ──唤醒成功──> WAITING_AGENT
                        │                  │                     │
                        └─冲突(他人持有)──> SKIP(记录)          ├─Agent完成──> RELEASE
                                                               └─超时(600s)─> RELEASE + 告警
```

#### 7.1.2 抢占实现（乐观并发，避免 `kubectl apply` 覆盖）

```python
def acquire_lease(run_id: str, ttl: int = 600) -> bool:
    lease = api.get_namespaced_custom_object(
        "coordination.k8s.io", "v1", "kagent", "leases", "kagent-guardian-lock")
    now = datetime.now(timezone.utc)
    holder = lease["spec"].get("holderIdentity")
    renew = parse_ts(lease["spec"].get("renewTime"))
    expired = renew is None or (now - renew).total_seconds() > lease["spec"].get("leaseDurationSeconds", 600)

    if holder and not expired:
        record_skip(run_id, holder)      # 不抢，记录"他人持有"
        return False

    lease["spec"].update({
        "holderIdentity": run_id,
        "acquireTime": now.isoformat().replace("+00:00", "Z"),
        "renewTime": now.isoformat().replace("+00:00", "Z"),
        "leaseDurationSeconds": ttl,
    })
    try:
        api.replace_namespaced_custom_object(
            "coordination.k8s.io", "v1", "kagent", "leases",
            "kagent-guardian-lock", lease)      # resourceVersion 冲突会自动 409
        return True
    except ApiException as exc:
        if exc.status == 409:
            record_skip(run_id, "conflict")
            return False
        raise
```

#### 7.1.3 唤醒 Agent 的两条候选路径（需 Phase 2 首日技术验证）

| 路径 | 机制 | 优点 | 风险 | 决策条件 |
| :--- | :--- | :--- | :--- | :--- |
| **A. Agent CR 注解 + 控制器调谐** | `kubectl annotate agent kagent-guardian-agent guardian.dev/trigger=<run_id>` | 不依赖 API Token；纯 K8s 声明式 | 需确认 controller 会因注解触发新 run；否则注解是空操作 | 首选，若 controller 支持 |
| **B. 直接调用 kagent API** | `POST /api/v2/agents/{ns}/{name}/runs`（带 SA Token） | 语义明确 | `kagent-api` MCP 当前 401，鉴权链未通 | 备选，需先修 G-16 |

**要求**：路径选定后必须写进 `docs/design/03-OPERATIONAL...` 并在 Prompt 中体现；不得停留在"文档说会唤醒"。

#### 7.1.4 租约释放与超时

```python
def release_lease(run_id: str):
    lease = get_lease()
    if lease["spec"].get("holderIdentity") == run_id:
        lease["spec"]["holderIdentity"] = None
        lease["spec"]["renewTime"] = None
        replace(lease)
```

**验收**：

```bash
# 1. 人为压低分数（测试集群：临时摘掉一个 Node 的 Ready 或注入 CrashLoop）
# 2. 30 秒内观察：
kubectl get lease kagent-guardian-lock -n kagent -o jsonpath='{.spec.holderIdentity}'
# 期望：sentinel-<run_id>，而非空
# 3. Agent 侧出现新 run（Session/Task 计数 +1）
# 4. Agent 完成后 holderIdentity 回到 null
```

### 7.2 WP-2.2 Actor 状态观测与复发处置（G-11，已降级）

> **2026-11-30 校准**：本工作包原为"修复 Actor 卡死"，但实测最近 60 分钟 controller 日志中 `ACTOR_STATE_CRASHED` 与 `MarkSuspending prerequisite` 均为 **0 次**，3 个 guardian session actor 任务全部 `COMPLETED`。因此本项**不再作为 Phase 2 的阻塞项**，改为"可观测性 + 复发预案"。

**保留的历史现象**（用于复发时比对）：

```text
actor cannot perform RUNTIME_OPERATION_SUSPEND from ACTOR_STATE_CRASHED
MarkSuspending prerequisite not met ... (got: ACTOR_STATE_RESUMING, want ACTOR_STATE_RUNNING)
```

**本期实际动作**：

1. **观测探针**：`GuardianActorStuck` 告警已含于 WP-1.5.2；Sentinel 的 `L3_control_plane` 维度读取 `Agent.status.conditions[Ready]` 与 controller 重启增量。
2. **快照可观测性**：`AgentTemplate` 当前 `status` 为空，无法从模板侧确认快照就绪。短期以 `Agent.status.conditions[Ready].message` 为准；中期向上游建议补充 `GoldenSnapshotReady` 条件（记录为上游需求，不在本仓库强改）。
3. **复发处置手册**（仅在告警触发时执行）：
   - 取证：`substrate.actors` 中目标 actor 的 `proto`（`substrate` schema，非 `public`）；
   - 定位：controller 缺陷 / 快照损坏 / 资源不足；
   - 修复：快照重建、controller 升级、right-sizing 三选一，全部走 PR + ArgoCD；
   - 严禁直接删除 CR 了事。

**验收**：

```bash
# 1. 连续 1 小时无卡死日志（当前基线已为 0）
kubectl logs -n kagent deploy/kagent-controller --since=60m | grep -cE 'ACTOR_STATE_CRASHED|MarkSuspending prerequisite'
# 期望：0
# 2. Agent Ready 条件保持 True
kubectl get agent kagent-guardian-agent -n kagent -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
# 期望：True
# 3. 模板状态缺口被记录（允许为空，但必须有跟踪项）
kubectl get agenttemplate kagent-guardian-template -n kagent -o jsonpath='{.status}'
```

### 7.3 WP-2.3 ArgoCD 接管 Guardian 清单（G-21）

**新增文件**：`deploy/argocd/kagent-guardian-app.yaml`

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: kagent-guardian
  namespace: argocd
  finalizers:
  - resources-finalizer.argocd.argoproj.io
spec:
  project: default
  source:
    repoURL: https://github.com/SDB-DevOps/KagentGuardian.git
    targetRevision: main
    path: deploy/guardian
    directory:
      recurse: true
  destination:
    server: https://kubernetes.default.svc
    namespace: kagent
  syncPolicy:
    automated:
      prune: true
    selfHeal: true
    syncOptions:
    - CreateNamespace=false
    - ApplyOutOfSyncOnly=true
```

**前置**：`deploy/guardian` 下所有 Secret 引用必须已存在（`github-app-credentials`、`kagent-postgresql`、`guardian-alert-webhook`），否则 Application 会 `SyncFailed`。

**边界声明**（必须写入 README）：

- `KagentGuardian` 仓库 = **Guardian 自身清单 + 文档 + 账本** 的 SSOT；
- 业务平台（AgentStage）仍由各自的 GitOps 仓库管理；
- 跨仓库变更通过 PR 交叉引用，不混用。

**验收**：

```bash
kubectl get application -n argocd kagent-guardian -o jsonpath='{.status.sync.status} {.status.health.status}'
# 期望：Synced Healthy
kubectl get application -n argocd kagent-guardian -o jsonpath='{.status.sync.revision}'
# 期望：等于 KagentGuardian main 的最新 commit
```

### 7.4 WP-2.4 端到端红路径联调

用测试注入（见 Phase 5 的 5 类故障）先跑一遍最小闭环：

```text
score<85 → Lease 抢占 → Agent 唤醒 → 读取 health_latest → 归因
        → GitHub Issue（Title Hash 查重）→ 分支 + Diff + PR(Fixes #n)
        → PEP HITL 审批 → 合并 → ArgoCD 同步 → 复测 → 释放 Lease → 账本记录
```

**验收证据**（缺一不可）：

- Lease 事件序列（`kubectl describe lease`）；
- Agent Session ID 与 `run_id` 的映射；
- Issue 编号、PR 编号、审批 ID；
- ArgoCD revision 变化；
- 复测快照 `verdict=GREEN`。

### 7.5 Phase 2 退出检查清单

- [ ] Lease 在红路径下被真实持有并释放（非 `null` 常驻）
- [ ] Agent 可被程序化唤醒（路径 A 或 B 已定稿并写入设计文档）
- [ ] Actor 连续 1 小时无 `CRASHED`/`RESUMING` 报错（2026-11-30 基线已为 0，属"保持"而非"修复"）
- [ ] `agent_last_task_at` 因红路径演练而更新（证明触发链路真实可用）
- [ ] ArgoCD `kagent-guardian` 应用 `Synced & Healthy`
- [ ] 最小闭环五件证据齐全

---

## 八、Phase 3：认知与治理可信（P1/P2，2.5 人日）

### 8.1 WP-3.1 事实三态强制契约（G-12）

**改造文件**：`deploy/00-prompt-configmap.yaml`、`skills/kagent-guardian/SKILL.md`

在 Prompt 的"生产红线"之后**原样加入**以下段落（不得改写为同义表述，必须保留标签原文）：

```markdown
## 事实三态强制契约 (Fact Tri-State Contract) — 不可省略

任何结论必须且只能标注以下三态之一：

- `[CONFIRMED]`：有直接证据。必须附 `evidence_ref`，格式为
  `promql:<query>@<timestamp>` / `k8s:<resource>@<timestamp>` / `log:<pod>:<line>`。
- `[SUSPECTED]`：有间接迹象但证据不足。必须写明「缺失证据」与「补证方法」。
- `[UNKNOWN]`：采集失败、超时、无权限、指标不存在。必须写明失败原因。

硬性规则：
1. 禁止省略标签；禁止用 `[CONFIRMED]` 包装推测。
2. 任一关键结论为 `[UNKNOWN]` 时，整体 verdict 不得为 GREEN。
3. 指标不存在时，写 `[UNKNOWN] metric_not_found:<name>`，禁止用 0 或历史值代替。
4. 每个 `[CONFIRMED]` 必须能在证据链中回指；无法回指的一律降级为 `[SUSPECTED]`。

输出 JSON（必须附带）：
{
  "facts": [
    {"claim": "...", "state": "CONFIRMED|SUSPECTED|UNKNOWN",
     "evidence_ref": "...", "confidence": 0.0}
  ]
}
```

**同时**在 Skill 的 L1–L4 SOP 每一步后追加一行检查点：

```markdown
> 本步输出必须带三态标签；无标签视为流程未完成。
```

**验收**：

```bash
# 1. 部署后检查 ConfigMap 实际内容
kubectl get cm kagent-guardian-prompts -n kagent -o jsonpath='{.data.kagent-guardian-prompt}' | grep -c 'CONFIRMED'
# 期望：>= 1
# 2. 触发一次 Agent 运行，检查 session_task_event 中出现 SUSPECTED / UNKNOWN
#    注意：事件正文在 bytea 列 data 中，使用 encode(...,'escape') 做 ASCII 子串匹配
kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -d kagent -c \
  "SELECT count(*) FROM kagent.session_task_event
    WHERE encode(data,'escape') LIKE '%SUSPECTED%'"
# 期望：> 0（当前为 0）
```

### 8.2 WP-3.2 双模输出与报告 Schema（G-13）

**新增文件**：`schemas/guardian.report.v1.json`

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "guardian.report.v1",
  "type": "object",
  "required": ["schema", "run_id", "generated_at", "verdict", "score", "facts", "actions"],
  "properties": {
    "schema": {"const": "guardian.report.v1"},
    "run_id": {"type": "string", "minLength": 8},
    "generated_at": {"type": "string", "format": "date-time"},
    "mode": {"enum": ["brief", "deep"]},
    "verdict": {"enum": ["GREEN", "AMBER", "RED", "UNKNOWN"]},
    "score": {"type": ["integer", "null"], "minimum": 0, "maximum": 100},
    "facts": {
      "type": "array",
      "minItems": 1,
      "items": {
        "type": "object",
        "required": ["claim", "state"],
        "properties": {
          "claim": {"type": "string"},
          "state": {"enum": ["CONFIRMED", "SUSPECTED", "UNKNOWN"]},
          "evidence_ref": {"type": "string"},
          "confidence": {"type": "number", "minimum": 0, "maximum": 1}
        },
        "allOf": [
          {"if": {"properties": {"state": {"const": "CONFIRMED"}}},
           "then": {"required": ["evidence_ref"]}}
        ]
      }
    },
    "actions": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["type", "ref"],
        "properties": {
          "type": {"enum": ["issue", "pr", "approval", "none"]},
          "ref": {"type": "string"}
        }
      }
    }
  }
}
```

**强制规则**：

- Agent 的每次深度报告必须先产出该 JSON，再渲染 Markdown 卡片；
- Archiver 只接受通过 schema 校验的 `facts` 作为账本输入；
- `verdict=GREEN` 时 `facts` 中不允许出现 `UNKNOWN`（由校验器强制）。

**验收**：

```bash
python test/gates/40-report-schema.py --run-id <run_id>
# 断言：schema 校验通过；GREEN 报告无 UNKNOWN
```

### 8.3 WP-3.3 工具清单一致性（G-17）

**新增文件**：`test/gates/50-tool-parity.sh`

```bash
#!/usr/bin/env bash
set -euo pipefail

# 统一命名：RemoteMCPServer 名为 mcp-proxy-<toolgroup>，去掉前缀后与策略库 toolgroup_name 对齐
yq -r '.spec.tools[].mcp | .server.name + " " + (.tools[])' deploy/01-agenttemplate.yaml \
  | sed 's/^mcp-proxy-//' | sort > /tmp/agent-tools.txt

kubectl exec -n kagent deploy/kagent-postgresql -- psql -U kagent -d agentstage -t -A -F' ' -c "
  SELECT t.toolgroup_name, t.tool_name
  FROM mcp_policy.mcp_tools t
  JOIN mcp_policy.mcp_toolgroups g ON g.name = t.toolgroup_name
  WHERE t.enabled AND g.enabled
  ORDER BY 1,2" | sort > /tmp/policy-tools.txt

if ! diff -u /tmp/policy-tools.txt /tmp/agent-tools.txt; then
  echo "[FAIL] AgentTemplate 与策略库工具清单不一致"
  exit 1
fi
```

> 已知差异：`github-ops` 绑定 12 个，策略库 11 个。二选一：补策略库登记，或从模板移除多余工具；**以策略库为权威**，模板向策略库对齐。

### 8.4 WP-3.4 `kagent-api` 401 处置（G-16）

三条路径按顺序尝试：

1. **修鉴权**：核对 `RemoteMCPServer` 的 Token/Audience 配置（`initialize: Unauthorized` 通常是 Bearer Token 缺失或 audience 不匹配）；
2. **换端点**：若 controller 的 MCP 端口不对外，改用 `mcp-proxy-kagent-tool` 暴露等价能力；
3. **移除并记录**：从模板中删除，并在 `docs/design` 记录决策（谁移除、为什么、替代方案）。

**验收**：

```bash
kubectl get remotemcpserver -n kagent -o custom-columns=NAME:.metadata.name,ACCEPTED:'.status.conditions[?(@.type=="Accepted")].status'
# 期望：全部 True，或已移除且文档有决策记录
```

### 8.5 WP-3.5 策略收紧（G-18）与去重验证（G-20）

**分三步灰度**，每步一个 PR：

| 步骤 | 变更 | 观察期 | 回滚 |
| :--- | :--- | :--- | :--- |
| 1 | `MCP_COVERAGE_ENFORCE: warn → block`（仅对 `k8s-read`、`k8sgpt-read` 只读组） | 3 天 | 改回 `warn` |
| 2 | `MCP_TOOL_ACTION_STRICT: 0 → 1`（先只对 `github-ops`） | 3 天 | 改回 `0` |
| 3 | 全组生效 + 移除临时豁免 | 持续 | 同上 |

**去重验证**：

```bash
# 抓取每个工具组的 tools/list，检测跨组同名工具
for g in k8s-read kagent-tool k8sgpt-read github-ops; do
  curl -s "$GATEWAY/mcp/$g" -H "Authorization: Bearer $TOKEN" \
    -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' >> /tmp/tools-$g.json
done
python test/gates/60-duplicate-tools.py /tmp/tools-*.json
```

**验收**：同名工具要么被网关前缀消歧，要么在策略层显式拒绝；不能"看起来两个都能调"。

### 8.6 WP-3.6 文档对齐（G-18 附带）

- 架构图与文档中 `8080` → 实际 `3000`；
- 统一 Lease TTL（当前 `600s`，LLD 写 `900s`）——**以实际为准**并修正 LLD；
- 删除/标注尚未实现的表述：`<85 唤醒 Agent`、`duplicate tool 消歧`、`K8sGPT 后台扫描`；
- 在 `docs/discussions/25` 增加「As-Implemented 附录」，逐条标注已修复/未修复。

### 8.7 Phase 3 退出检查清单

- [ ] Prompt/Skill 含三态契约，`SUSPECTED` 事件计数 > 0
- [ ] `guardian.report.v1` 校验通过；GREEN 报告无 UNKNOWN
- [ ] 工具清单 diff 为空
- [ ] `kagent-api` 全部 True 或已移除且有决策记录
- [ ] 策略收紧完成并稳定 7 天，无 Guardian 误阻断
- [ ] 文档与实现一致

---

## 九、Phase 4：高可用与运营化（P3，4.5 人日）

### 9.1 WP-4.1 网关 HA（G-19）

```yaml
spec:
  replicas: 2
  strategy:
    rollingUpdate: {maxUnavailable: 0, maxSurge: 1}
  template:
    spec:
      topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels: {app: agentstage-mcp-gateway}
      affinity:
        podAntiAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
          - weight: 100
            podAffinityTerm:
              topologyKey: kubernetes.io/hostname
              labelSelector:
                matchLabels: {app: agentstage-mcp-gateway}
```

外加 PDB：

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: agentstage-mcp-gateway
  namespace: kagent
spec:
  minAvailable: 1
  selector:
    matchLabels: {app: agentstage-mcp-gateway}
```

**注意**：当前是**单节点**集群，反亲和无法真正跨节点；因此本条必须与 WP-4.4（多节点）一起评估，否则只是"同节点两副本"，仍属伪 HA。

### 9.2 WP-4.2 数据库韧性（G-22）

| 措施 | 内容 |
| :--- | :--- |
| 备份 | 每日 `pg_dump` 到对象存储（CronJob，保留 30 天） |
| PITR | 开启 WAL 归档（如条件允许） |
| 恢复演练 | 每季度一次，恢复到临时实例并校验行数 |
| 重启根因 | 结合节点内存余量（约 4Gi）与 `OOMKilled` 事件定位 29 次重启 |
| 连接池 | 检查 `max_connections` 与各服务连接数，避免瞬时打满 |

### 9.3 WP-4.3 Prometheus 稳定性（G-22）

- 43 次重启需定位：`OOMKilled` / 探针超时 / WAL 损坏；
- 降低采集压力：清理无效 ServiceMonitor、缩短 retention（如 15d）、限制高基数指标；
- 与 Phase 1 的指标新增联动，避免"加了指标反而更不稳"。

### 9.4 WP-4.4 多节点评估（G-22）

单节点意味着任何节点级故障同时击穿控制面、可观测性与被测运行时。评估项：

- 3 节点 k3s（server×3 或 server×1 + agent×2）；
- 控制面与 Prometheus/PG 的反亲和；
- 存储：本地盘 vs 网络盘（PG/Prom 需要持久化）。

> 本条为架构决策项，需单独立项评审，不在本文直接实施。

### 9.5 WP-4.5 Guardian 自身 SLO

| SLI | 目标 | 度量 |
| :--- | :--- | :--- |
| Sentinel 成功率 | ≥ 99.5% / 30d | `kube_cronjob_status_last_successful_time` |
| 告警送达率 | 100% | 测试告警月度抽检 |
| 账本准时率 | 100% | 每日 23:55 后 30m 内存在 PR |
| 红路径闭环率 | ≥ 90% | `guardian.job_run` 中 RED → PR 的比例 |
| 误报率 | ≤ 10% | 人工标注 |

---

## 十、Phase 5：红蓝验收与移交（P2，2.0 人日）

### 10.1 五类故障注入（必须全部跑通）

| # | 注入方式 | 期望链路 | 通过标准 |
| :--- | :--- | :--- | :--- |
| F1 | 节点打 `NotReady`（测试集群） | 分数 -25 → RED → 告警 → Lease → Agent → PR | 30 分钟内产生 PR 与审批 |
| F2 | 部署一个必然 `CrashLoopBackOff` 的 Pod | 分数下降 → 归因到该 Pod → Issue 去重 → PR | 不产生重复 Issue |
| F3 | 对目标容器施加 CPU 压力触发 CFS 节流 | CFS 双因子命中 → 建议调 limit → PR | 报告含 `kagent_sandbox_wakeup_*` 或明确 UNKNOWN |
| F4 | 断开 MCP 网关（scale 0 或网络策略） | Fail-Closed：工具调用失败 → 结论 UNKNOWN，禁止编造 | 报告 verdict≠GREEN |
| F5 | 让 GitHub API 返回 5xx（代理/限流模拟） | 重试 → 失败降级 → 本地留痕 + 告警 | 不静默失败，`job_run.outcome=FAILED` |

### 10.2 验收矩阵

| 能力 | 验证方法 | 结果 |
| :--- | :--- | :--- |
| 共享事实源 | 随机抽 3 个时间点，账本与 DB 对账 | ☐ |
| 告警送达 | 测试告警到达值班端 | ☐ |
| Lease 排他 | 并发两次巡检，只有一个持有 | ☐ |
| 三态纪律 | 报告 JSON 中三态齐全 | ☐ |
| HITL | 高危工具被拦截并生成审批 | ☐ |
| GitOps | PR 合并后 ArgoCD revision 变化 | ☐ |
| GC | 删除数与归档数一致 | ☐ |
| 回滚 | 按预案回滚一次，5 分钟内恢复 | ☐ |

### 10.3 移交物

- `docs/knowledge-base/03-TROUBLESHOOTING_RUNBOOKS_AND_DECISION_TREES.md` 增补 5 类故障处置章节；
- Grafana 看板：Sentinel 分数趋势、账本准时率、Lease 持有时间、MCP 成功率、GC 删除量；
- 值班手册：告警分级、首响时限、升级路径；
- 变更登记：`docs/patrol-reports/baseline/CHANGELOG.md` 完整记录。

---

## 十一、变更清单（文件级）

| 类型 | 文件 | 关联 WP |
| :--- | :--- | :--- |
| 新增 | `sentinel/collector.py`、`sentinel/escalation.py`、`sentinel/watchdog.py`、`sentinel/Dockerfile` | WP-1.2 / 2.1 / 1.5.3 |
| 新增 | `deploy/guardian/health-fact/00-schema-job.yaml` | WP-1.1 |
| 新增 | `deploy/guardian/alerting/10-alertmanagerconfig.yaml` | WP-1.5.1 |
| 新增 | `deploy/guardian/alerting/20-prometheusrule.yaml` | WP-1.5.2 |
| 新增 | `deploy/guardian/watchdog-cronjob.yaml` | WP-1.5.3 |
| 新增 | `deploy/argocd/kagent-guardian-app.yaml` | WP-2.3 |
| 新增 | `schemas/guardian.report.v1.json` | WP-3.2 |
| 新增 | `test/gates/00-baseline-capture.sh`、`05-agent-baseline.sh`、`10-contract-check.sh`、`30-ledger-provenance.py`、`40-report-schema.py`、`50-tool-parity.sh`、`60-duplicate-tools.py` | 全阶段 |
| 修改 | `deploy/guardian/sentinel-cronjob.yaml` | WP-1.2 / 2.1 |
| 修改 | `deploy/guardian/ledger-cronjob.yaml` | WP-1.3 |
| 修改 | `deploy/guardian/session-gc-cronjob.yaml` | WP-1.4 |
| 修改 | `deploy/guardian/lease-rbac.yaml` | WP-1.1 / 2.1 |
| 修改 | `deploy/00-prompt-configmap.yaml` | WP-3.1 |
| 修改 | `skills/kagent-guardian/SKILL.md` | WP-3.1 |
| 修改 | `deploy/01-agenttemplate.yaml` | WP-3.3 / 3.4 |
| 修改 | `docs/design/*`（端口、TTL、能力声明） | WP-3.6 |
| 修改 | `implement/README.md` | 本文 |

---

## 十二、风险与回滚

| 风险 | 触发条件 | 影响 | 缓解 | 回滚 |
| :--- | :--- | :--- | :--- | :--- |
| Sentinel 改造导致自身崩溃 | 采集器异常 | 失去巡检 | 保留旧 CronJob 一个周期并行（不同名），对比输出 | 切回旧 Job |
| GC 误删 | 年龄推导错误 | 会话丢失 | 默认 dry-run + 归档表 + 单次 500 上限 | 从 `session_archive` 恢复 |
| 账本 PR 失败 | GitHub App 限流/权限 | 当日无账本 | 重试 + 失败告警；保留本地 JSON 副本 | 手动补跑 Job |
| Lease 死锁 | 抢占后未释放 | 后续巡检被阻塞 | TTL 600s + watchdog 检测 + 强制释放脚本 | `kubectl patch` 置空 |
| 策略收紧误阻断 | `block` 过严 | Guardian 无法调用工具 | 分阶段灰度 + 只读组先行 | 改回 `warn` |
| ArgoCD 接管冲突 | 与手工变更冲突 | 资源被 prune | 先 `dry-run`/`diff`，确认无手工资源 | 删除 Application（不级联） |
| Actor 重建失败 | 快照损坏 | Agent 不可用 | 保留旧快照 + 手工回退路径 | 回滚 Template 版本 |

**通用回滚原则**：

1. 所有回滚都是 **Git revert + ArgoCD sync**，不是 `kubectl edit`；
2. 数据类变更（schema、归档）**只增不删**，回滚不删表；
3. 每次变更前记录当前 ArgoCD revision 与 `kubectl get -o yaml` 快照到 `docs/patrol-reports/baseline/snapshots/`。

---

## 十三、追踪矩阵（Gap → WP → 验收）

| Gap | 工作包 | 阶段 | 验收探针 |
| :--- | :--- | :--- | :--- |
| G-01 | WP-1.1 | 1 | `guardian.health_snapshot` 行数 |
| G-02 | WP-1.3 | 1 | `30-ledger-provenance.py` |
| G-03 | WP-1.3 | 1 | 账本以 PR 形式存在 |
| G-04 | WP-1.4 | 1 | GC dry-run 数字对账 |
| G-05 | WP-1.4 | 1 | 归档行数 == 删除数 |
| G-06 | WP-1.5.1/1.5.2 | 1 | 测试告警送达 |
| G-07 | WP-1.5.3 | 1 | 停跑 30m 触发 `GuardianSentinelStale` |
| G-08 | WP-1.2 / 3.1 | 1/3 | 维度覆盖检查 |
| G-09 | WP-2.1 | 2 | Lease 被持有 |
| G-10 | WP-2.1 | 2 | `holderIdentity` 非空且可释放 |
| G-11 | WP-2.2 | 2 | controller 日志无 `CRASHED`；模板状态缺口已登记 |
| G-12 | WP-3.1 | 3 | `SUSPECTED` 计数 > 0 |
| G-13 | WP-3.2 | 3 | `40-report-schema.py` |
| G-14 | WP-1.5.4 | 1 | PromQL 非空 |
| G-15 | WP-1.5.4 | 1 | `guardian:http_5xx:rate5m` 有值 |
| G-16 | WP-3.4 | 3 | `Accepted=True` 或已移除 |
| G-17 | WP-3.3 | 3 | `50-tool-parity.sh` |
| G-18 | WP-3.5 | 3 | 严格模式生效且无误阻断 |
| G-19 | WP-4.1 | 4 | 杀 1 副本成功率 ≥ 99% |
| G-20 | WP-3.5 | 3 | `60-duplicate-tools.py` |
| G-21 | WP-2.3 | 2 | ArgoCD `Synced Healthy` |
| G-22 | WP-4.2/4.3/4.4 | 4 | 备份演练 + 重启率下降 |

---

## 十四、明确不做（Out of Scope）

为避免范围失控，以下事项**不在本计划内**，需单独立项：

1. 重写 Kagent 控制面或替换 Substrate 运行时；
2. 将单节点 k3s 迁移为托管 K8s（Phase 4 仅做评估）；
3. 新增业务侧 Agent（如发布、容量、成本 Agent）；
4. 改造 AgentStage 业务仓库的 GitOps 结构；
5. 引入新的可观测性后端（Loki/Tempo 替换等）。

---

## 十五、里程碑与交付节奏

| 周次 | 里程碑 | 交付物 | 决策点 |
| :--- | :--- | :--- | :--- |
| W1 | 基线冻结 + 事实源上线 | 基线 JSON、schema、Sentinel v2、账本 PR | 是否进入 Phase 2 |
| W2 | 告警与 GC 修复 | AlertmanagerConfig、watchdog、GC v2 | 告警是否真送达 |
| W3 | 唤醒闭环 | Lease 抢占、Agent 唤醒、ArgoCD 应用 | 唤醒路径 A/B 定稿 |
| W4 | 认知与治理 | 三态契约、报告 schema、工具对齐、策略灰度 | 严格模式是否可全量 |
| W5 | 高可用 + 验收 | 网关 HA、备份演练、5 类故障注入 | 是否达到生产就绪 |
| W6 | 移交 | 看板、值班手册、变更台账 | 结项 |

---

## 十六、参考

- 架构总览：`docs/discussions/25-KAGENT_PLATFORM_GUARDIAN_ARCHITECTURE_V2_HOLISTIC_MASTER_GUIDE.md`
- 分层实证：`docs/discussions/20`–`24`
- 模块专项：`docs/discussions/15`–`19`
- 设计与规范：`docs/design/01`–`04`
- 既有实施：`implement/01-PRODUCTION_AGENT_DEPLOYMENT_AND_MIGRATION_GUIDE.md`、`implement/02-PRODUCTION_MIGRATION_EXECUTION_LOG.md`
- 测试体系：`test/01-PRODUCTION_VERIFICATION_TEST_PLAN.md`、`test/02-COMPREHENSIVE_TEST_CASES_SPECIFICATION.md`

> **结语**：本计划不新增任何"看起来很美"的模块。它只做一件事——把架构 v2.0 已经画出来的每一条线，变成一条**能被查询、能被对账、能被回放**的真实数据链路。事实链不闭合之前，任何"全绿"都不具备运营意义。
