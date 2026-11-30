# 19 - 外部告警协同模块 (Alertmanager) 剖析、Webhook 唤醒链路缺失与告警静默实证

> **导读与摘要**：
> 本文针对架构图 `kagent-guardian-architecture.drawio` 中「触发与周期调度层」的 **外部告警协同 (Alertmanager) / Webhook 告警唤醒 / 故障排查与深度下钻分析** 模块进行专项解读，并结合生产集群只读实证，回答：
> 1. **这个模块设计上做什么？** —— 轻量 watchdog 每 60 秒探活，异常时通过 Prometheus Alertmanager v2 API 投递结构化告警；Alertmanager 负责分组、抑制、静默并转发到 PagerDuty / IM Webhook；Alertmanager 不可达时回退直连 Webhook；告警再唤醒 Guardian Agent 做深度下钻。
> 2. **实际部署了什么？** —— **只有 3 个 CronJob（Sentinel / Archiver / Session GC），没有独立 watchdog；Sentinel 脚本根本不调用 Alertmanager；Alertmanager 只有一个名为 `null` 的接收器，所有告警被静默丢弃。**
> 3. **结果如何？** —— 平台确实有告警在产生（例如 Sentinel Job 失败、`agentstage-audit-service` CPU 节流 43.32%），但全部 routed to `null`，没有任何外部通知，也不会自动唤醒 Agent 深度排查。

---

## 一、模块定位 (Executive Summary)

| 维度 | 结论 |
| :--- | :--- |
| 架构图位置 | **Layer 1 触发与周期调度层**，与 Sentinel、Ledger Archiver、Session GC 并列 |
| 设计目标 | 弥补"每 15 分钟巡检"的盲区：用 60 秒级 watchdog 探活，异常时秒级通知，并联动 Agent 下钻 |
| 载体 | Prometheus Stack 的 Alertmanager（StatefulSet `alertmanager-kube-prom-stack-kube-prome-alertmanager`）+ 设计中的 `sentinel-probe` CronJob |
| 核心能力 | 告警去重（group_by）、抑制（inhibit_rules）、静默（silencing）、多通道通知（PagerDuty / IM Webhook）、故障降级直连 |
| 实际状态 | **未实现**：无 watchdog CronJob、无 Guardian 专属告警规则、无 Webhook 接收器、无自动唤醒链路 |

---

## 二、设计意图 (What the Architecture Promised)

`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` §2.2 与 §6 的设计：

| 组件 | 周期 | 动作 |
| :--- | :--- | :--- |
| **Level 2 外部 watchdog** (`sentinel-probe`) | 每 **60 秒** | Alpine+curl 容器，HTTP GET `/healthz` 探测 Kagent 控制面；失败则 POST 结构化告警到 Alertmanager v2 API `http://alertmanager-operated.monitoring.svc.cluster.local:9093/api/v2/alerts` |
| **降级路径** | 事件触发 | 若 Alertmanager 返回非 2xx，回退到 `EXTERNAL_ALERT_WEBHOOK_URL` 直连 IM/PagerDuty Webhook |
| **Alertmanager 路由** | — | `group_by: ['namespace','alertname']`、`group_wait: 30s`、`repeat_interval: 12h`、关键告警抑制低等级告警 |
| **通知与下钻** | — | PagerDuty / IM（飞书/钉钉）→ SRE 收到告警 → 通过 Web UI 发起深度下钻，或告警自动唤醒 Agent |

`docs/discussions/09` 进一步记录了"当前 Alertmanager 为 `receiver: null`，需要补 Webhook Receiver 才能真正通知"的待办。

---

## 三、实际部署拓扑 (What Is Really Deployed)

### 3.1 只有三个 CronJob，没有 watchdog

```text
kagent   kagent-guardian-ledger-archiver   55 23 * * *
kagent   kagent-guardian-sentinel          */15 * * * *
kagent   kagent-guardian-session-gc        0 3 * * *
```

`grep` 所有 CronJob 后，**没有 `sentinel-probe`、没有 watchdog、没有外部 60 秒探活容器**。

### 3.2 Sentinel 脚本完全不调用 Alertmanager

`deploy/guardian/sentinel-cronjob.yaml` 的实际逻辑只有：

```sh
NOT_READY_NODES=$(kubectl get nodes --no-headers | grep -v ' Ready' | wc -l || true)
CRASH_PODS=$(kubectl get pods -n kagent --no-headers | grep -E 'CrashLoopBackOff|Error|OOMKilled' | wc -l || true)
PG_READY=$(kubectl get pods -n kagent -l app=kagent-postgresql --no-headers | grep -E '1/1|Running' | wc -l || true)
# 打分：L1 -30 / L2 -25 / L3 -35
if [ "$SCORE" -ge 85 ]; then exit 0; else exit 1; fi
```

没有 `curl`、没有 `POST /api/v2/alerts`、没有 `EXTERNAL_ALERT_WEBHOOK_URL`、没有 fallback。绿色路径只打印日志，红色路径只 `exit 1`。

### 3.3 Alertmanager 只有一个 `null` 接收器

从 Secret `alertmanager-kube-prom-stack-kube-prome-alertmanager` 解出的实际配置：

```yaml
global:
  resolve_timeout: 5m
receivers:
- name: "null"
route:
  group_by: ['namespace']
  group_interval: 5m
  group_wait: 30s
  receiver: "null"
  repeat_interval: 12h
  routes:
  - matchers: ['alertname = "Watchdog"']
    receiver: "null"
```

API 只读验证：

```text
GET /api/v2/receivers
[{"labels":{"name":"null"},"name":"null"}]
```

**没有任何 webhook_configs、PagerDuty 或 IM 接收器。** 所有告警都被路由到 `null`，即被静默丢弃。

### 3.4 没有 Guardian 专属告警规则

`kubectl get prometheusrule -A` 只看到 kube-prometheus-stack 内置的通用规则（KubeJobFailed、CPUThrottlingHigh、node-exporter 等），`grep guardian|kagent` 无结果。也就是说没有 `KagentControlPlaneDown`、`GuardianHealthScoreLow` 之类的自定义规则。

---

## 四、生产实证：告警确实在产生，但无人收到

Alertmanager 当前 active alerts（2026-11-30 只读查询，节选）：

| 告警 | 对象 | 起始时间 | 接收器 | 状态 |
| :--- | :--- | :--- | :--- | :--- |
| `KubeJobFailed` | `kagent-guardian-sentinel-29923770` | 2026-11-23 | `null` | active |
| `KubeJobFailed` | `kagent-guardian-sentinel-29923785` | 2026-11-23 | `null` | active |
| `CPUThrottlingHigh` | `agentstage-audit-service`（43.32% 节流） | 2026-11-18 | `null` | active |
| 其他 kube-prometheus 通用告警 | — | — | `null` | active |

关键观察：

- Sentinel 曾在 11-23 失败并产生 `KubeJobFailed`，说明"巡检失败"确实被 Prometheus 捕获了
- 但这些告警全部 `receivers: [{"name":"null"}]`，不会发到任何人类或系统
- 节流告警从 11-18 起持续 active，同样无人知晓
- 因此"Webhook 告警唤醒 + 故障排查与深度下钻分析"这条链路**从告警产生到人工感知之间完全断开**

---

## 五、告警实际是怎么"产生"的（意外路径）

设计中的路径：

```text
watchdog 探活失败 → 主动 POST /api/v2/alerts → Alertmanager 分组/抑制 → Webhook/PagerDuty → 人/SRE
```

实际发生的路径：

```text
Sentinel 打分 < 85 → exit 1 → Job 失败
   → kube-state-metrics 暴露 kube_job_failed > 0
   → kube-prometheus 通用规则触发 KubeJobFailed
   → Alertmanager receiver: null → 静默丢弃
```

这是一个**副作用告警**，不是设计中的主动通知；而且因为接收器是 `null`，它连"通知"这一步都没有完成。

另外，`exit 1` 只是让 Job 失败，**没有任何代码去抢占 Lease、唤醒 Guardian Agent 做深度下钻**（架构图和 Discussion 15 声称的"<85 分唤醒 Agent"在当前脚本里也不存在）。所以"故障排查与深度下钻分析"只能靠 SRE 手动去 Web UI 提问，无法被告警自动触发。

---

## 六、关键发现汇总

| # | 发现 | 影响 |
| :-- | :--- | :--- |
| 1 | 无 60 秒 watchdog CronJob | 控制面异常最快也要等 15 分钟才被 Sentinel 发现 |
| 2 | Sentinel 不 POST Alertmanager，也无 Webhook fallback | 主动告警通道完全缺失 |
| 3 | Alertmanager 只有 `null` receiver | 所有告警（含 Job 失败、43% CPU 节流）静默丢弃 |
| 4 | 无 Guardian 专属 PrometheusRule | 健康分、CFS、MCP 连通性等平台 SLO 没有告警规则 |
| 5 | Sentinel `exit 1` 不触发 Lease/Agent | "自动唤醒深度排查"未实现，只能人工介入 |
| 6 | 告警路由到 `null` 但 Discussion 09 已记录该问题 | 问题被识别但未修复，属于已知技术债 |

这与前面几篇的结论一致：**Guardian 的定时任务"按时运行、日志正常"，但功能链路是空壳**——Archiver 归档硬编码模板，Session GC 删空表，告警协同静默丢弃。

---

## 七、与 Sentinel / Web UI / GitOps 的协同关系（设计 vs 现状）

```text
设计意图：
watchdog(60s) ──> Alertmanager ──> IM/PagerDuty ──> SRE 响应
        └──────────────┐
Sentinel(15m) <85 分 ──┴──> Lease 锁 ──> Agent 深度诊断 ──> Issue/PR ──> ArgoCD
Web UI ──> 人工下钻与审批
```

现状：

```text
Sentinel(15m) ──> exit 1 ──> Job Failed ──> Alertmanager(null) ──> 静默
Web UI ──> 唯一还能工作的交互入口（但必须人主动发起）
Lease/Agent 自愈路径 ──> 未被告警触发，且 Session GC 失效导致 Actor 卡死
```

---

## 八、结论与改造建议

1. **先接接收器**：在 Alertmanager 配置中增加 `webhook_configs`（飞书/钉钉/PagerDuty），并验证 `/api/v2/receivers` 返回非 null 接收器；这是最低成本、最高收益的一步。
2. **补 watchdog**：按 LLD §2.2 恢复 `*/1 * * * *` 的 `sentinel-probe`，主动 POST `/api/v2/alerts`，并保留 `EXTERNAL_ALERT_WEBHOOK_URL` 直连降级。
3. **补 Guardian 专属规则**：至少定义 `KagentControlPlaneDown`、`GuardianHealthScoreLow`、`GuardianMcpUnavailable`（针对 `kagent-api` Accepted=False）、`GuardianSessionLeak`（session 数持续增长）等 PrometheusRule。
4. **把告警接到 Agent**：Alertmanager Webhook 应指向一个能把告警转为 Guardian "深度下钻请求"的服务，并结合 Lease 排他锁，避免重复唤醒；同时保留 HITL 审批，不允许自动热修。
5. **消除静默假象**：Sentinel 的 `exit 1` 除了让 Job 失败，还应写入可查询的状态（如 ConfigMap / GitHub Issue），让 Sentinel、Archiver、Alertmanager 三方共享同一份健康事实，避免"账本全绿、告警静默、实际故障"三者并存。
6. **统一文档**：更新架构图/文档 15 中"<85 分唤醒 Agent"和"Webhook 告警唤醒"的描述，明确标注当前为待实现状态，直到链路真正打通。

> **一句话总结**：Alertmanager 模块在架构图里画得很完整，但生产环境只有一个 `null` 接收器；告警在产生、在 active，却没有任何人收到，也没有任何自动深度下钻发生。它是 Guardian "看似在守护、实际静默"的又一例证。

---

## 九、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 1；第 2 页 Green/Red Path）
- LLD：`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` §2.2、§6（第 682 行 watchdog）、告警投递脚本（第 427–436 行）
- Discussion 09：`docs/discussions/09-SCHEDULED_INSPECTION_TRIGGER_AND_NOTIFICATION_ARCHITECTURE.md`（已记录 `receiver: "null"`）
- Sentinel 清单：`deploy/guardian/sentinel-cronjob.yaml`
- 实机核查命令（只读）：
  ```bash
  kubectl get cronjob -A | grep -i guardian
  kubectl get secret -n monitoring alertmanager-kube-prom-stack-kube-prome-alertmanager \
    -o jsonpath='{.data.alertmanager\.yaml}' | base64 -d
  kubectl exec -n monitoring alertmanager-kube-prom-stack-kube-prome-alertmanager-0 \
    -c alertmanager -- wget -qO- http://localhost:9093/api/v2/receivers
  kubectl exec -n monitoring alertmanager-kube-prom-stack-kube-prome-alertmanager-0 \
    -c alertmanager -- wget -qO- http://localhost:9093/api/v2/alerts
  kubectl get prometheusrule -A
  ```
