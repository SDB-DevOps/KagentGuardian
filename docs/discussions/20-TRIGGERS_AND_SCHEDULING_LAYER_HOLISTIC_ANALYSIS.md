# 20 - 触发与周期调度层 (Triggers & Scheduling Layer) 总体剖析：五大模块的架构承诺与实施现实

> **导读与摘要**：
> 本文是 `docs/discussions/15`–`19` 五篇专项解读的**总览与收束**，对应架构图 `kagent-guardian-architecture.drawio` 第 1 页的 **Layer 1：触发与周期调度层**。该层包含五个模块：
> 1. **SRE Web UI 控制台**（`:30083/agents/chat`，交互式入口）
> 2. **外部轻量哨兵 Sentinel**（每 15 分钟，0 Token 基线巡检）
> 3. **日终账本归档 Archiver**（每天 23:55，GitHub 账本）
> 4. **生命周期回收 Session GC**（每天 03:00，清理过期会话）
> 5. **外部告警协同 Alertmanager**（Webhook 告警唤醒与深度下钻）
>
> **核心结论**：这五个模块的**调度与运维外壳全部正常**（CronJob 按时触发、Job `Complete`、日志打印成功、签名/鉴权链路可用），但除 Web UI 的交互式入口外，**四个后台模块的功能链路存在实质性缺陷**：账本硬编码满分、GC 清理空表、告警静默丢弃、Sentinel 红色路径不触发 Agent。整个 Layer 1 目前更像一套"按时尚未接上传感器的执行框架"，而不是可信的自动化运维控制系统。

---

## 一、Layer 1 在整体架构中的位置

```text
Layer 1  触发与周期调度层  ← 本文范围
   ├── SRE Web UI (:30083)            [人工触发 / 按需下钻 / HITL 审批]
   ├── Sentinel (CronJob */15)        [0 Token 基线打分 / 阶梯短路]
   ├── Ledger Archiver (CronJob 23:55)[GitHub 日终账本]
   ├── Session GC (CronJob 03:00)     [会话与沙箱生命周期回收]
   └── Alertmanager                   [告警分组/抑制/Webhook 唤醒]
              │
              ▼ 向下连接
Layer 2  治理与安全门禁层：Lease 排他锁、Golden Snapshot、PEP/HITL
Layer 3  核心认知引擎：L1–L4 SOP、CFS 双因子决策树、事实三态、双模输出
Layer 4  MCP 网关与四元组工具：k8s-read / kagent-tool / k8sgpt-read / github-ops
Layer 5  底座与 GitOps 单一真实源：K8s / Prometheus / K8sGPT / GitHub+ArgoCD
```

Layer 1 的职责是"决定什么时候、由谁、以什么方式启动一次运维动作"；它本身不产出诊断结论，结论由 Layer 3 认知引擎产生，证据来自 Layer 4/5，治理约束来自 Layer 2。因此 Layer 1 最大的风险不是"跑不起来"，而是**跑起来了却把错误/伪造的输入传下去，或该传的告警根本没传**。

---

## 二、五大模块总览对照表

| 模块 | 调度/入口 | 设计承诺 | 实际实现 | 实证结论 | 状态 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **SRE Web UI**（ Discussion 16） | 人工访问 `:30083/agents/chat` | 即时体检、事实三态 RCA、零热修拦截、HITL 审批 | 交互式入口可用；依赖 Substrate 快照与 MCP 网关 | 唯一仍能真正触发完整推理链的入口；但 `kagent-api` MCP `Accepted=False` 削弱工具完整性 | ⚠️ 部分可用 |
| **Sentinel**（15） | CronJob `*/15 * * * *` | L1–L3 打分，≥85 短路，**<85 抢占 Lease 唤醒 Agent** | 只做 Node/Pod/PG 当前状态检查，绿色打印日志，红色仅 `exit 1` | 每 15 分钟稳定运行约 6 秒；但不调用 Alertmanager、不抢占 Lease、不唤醒 Agent；判定维度过窄（不看重启次数/跨命名空间/MCP） | ⚠️ 半实现 |
| **Ledger Archiver**（17） | CronJob `55 23 * * *` | 汇总当日真实巡检数据，写入 GitHub 日终账本（LLD 还要求提 PR 等 SRE 合并） | GitHub App RS256 签名 → Installation Token → Contents API PUT；正文为**硬编码模板** | 调度/鉴权/写入全部成功（Job 21s，Status 201）；但 `100/100 HEALTHY` 是字面量，无数据源；且直接写 `main` 而非 PR | ❌ 数据造假 |
| **Session GC**（18） | CronJob `0 3 * * *` | 清理 7 天前的探针会话，执行 VACUUM，防止会话/沙箱堆积 | 连 `agentstage` 库，删 `session_metadata` 表（0 行） | 每天准时运行、日志 `DELETE 0`；真实会话在 `kagent.session`（90 行）/ `session_task`（388）/ `session_task_event`（22845），从未被清理；且 `session` 表无 `created_at` 字段 | ❌ 空操作 |
| **Alertmanager**（19） | 事件驱动 + 设计中的 watchdog `*/1` | 60 秒探活、主动 POST `/api/v2/alerts`、分组抑制、Webhook/PagerDuty、故障回退 | 无 watchdog；Sentinel 不 POST；Alertmanager 仅 `null` 接收器 | Active 告警（Sentinel Job 失败、43% CPU 节流）全部 routed to `null`，静默丢弃；无 Guardian 专属规则；无自动深度下钻 | ❌ 完全静默 |

> 状态标记：⚠️ 部分可用/半实现；❌ 功能链路失效。

---

## 三、设计中的数据流 vs 实际数据流

### 3.1 设计意图（架构图 + LLD  promises）

```text
[人工] SRE Web UI ───────────────┐
[自动] Sentinel */15 ──┐          │
[自动] watchdog */1 ───┤          │
                       ▼          ▼
              Alertmanager ──> IM / PagerDuty ──> SRE 响应
                       │
Sentinel <85 ─> Lease 锁 ─> Guardian Agent 深度诊断 ─> Issue/PR ─> ArgoCD
                       │
                       └──> Archiver 23:55 ─> GitHub 日终账本（真实数据）
                       └──> Session GC 03:00 ─> 清理过期 session ─> 释放 DB/沙箱
```

### 3.2 实际发生的链路

```text
SRE Web UI ──(人工提问)──> Substrate 快照 ──> PEP ──> MCP 网关 ──> 工具/底座   ✅ 部分可用

Sentinel */15 ──> 打分 ──> 日志 ──> exit 0 / exit 1
                              │              └──> Job Failed ─> KubeJobFailed ─> Alertmanager(null) ─> 静默 ❌
                              └──> 无任何数据传给 Archiver / Agent / Lease ❌

Archiver 23:55 ──> GitHub App 签名 ──> PUT main ──> 硬编码 100/100 模板 ❌

Session GC 03:00 ──> DELETE FROM agentstage.session_metadata (0 行) ──> 日志 DELETE 0 ❌

Alertmanager ──> receiver: null ──> 所有告警静默丢弃 ❌
```

**核心断点**：五个模块之间**没有共享的健康事实源（Single Source of Truth）**。Sentinel 的打分只写进自己的日志；Archiver 不读 Sentinel；Alertmanager 不读 Sentinel；GC 不读任何状态；Web UI 每次都重新问工具。于是出现"账本全绿 / 告警静默 / 实际故障"三者并存的荒诞局面。

---

## 四、五个模块的共同根因

| 根因 | 表现 |
| :--- | :--- |
| **1. 硬编码替代真实数据** | Archiver 的 `100/100` 是字面量；Sentinel 判定只看当前 Pod phase，不看重启次数和跨命名空间异常 |
| **2. 目标错配（连错库/表/接收器）** | Session GC 删 `agentstage.session_metadata` 而非 `kagent.session`；Alertmanager 只有 `null` receiver |
| **3. 流程空转（exit code 不等于动作）** | Sentinel `exit 1` 不触发 Lease/Agent；CronJob `Complete` 不代表功能完成 |
| **4. 设计文档与实现漂移** | LLD 要求 Daily Ledger PR + VACUUM + watchdog + `source='kagent-guardian-probe'`，实现全都变形；文档 15/16 声称的"<85 唤醒 Agent"未落地 |
| **5. 缺乏 Fail-Closed** | 取不到数据时默认满分/默认成功，与架构图"严禁伪造指标"原则相反 |
| **6. 缺少可观测的交付证据** | `DELETE 0`、`receivers: null`、`Status 201` 都被当作成功日志，没有"功能有效性"层面的校验或告警 |

---

## 五、整体风险评估

| 优先级 | 问题 | 风险 |
| :--- | :--- | :--- |
| **P0** | Alertmanager 无 Webhook 接收器 + 无 watchdog | 平台故障无法通知任何人，SRE 只能被动发现 |
| **P0** | Archiver 归档伪造健康分 | 审计证据失真，管理层/合规误判平台健康 |
| **P0** | Session GC 空操作 + 90 session/22845 event 堆积 | 与 controller 持续报 Actor `CRASHED`/`RESUMING` 相关，威胁控制面稳定性 |
| **P1** | Sentinel 红色路径不唤醒 Agent | 阶梯短路只剩"短路"，没有"自愈升级" |
| **P1** | `kagent-api` MCP `Accepted=False`（Unauthorized） | Web UI 4 个 MCP 工具之一不可用，削弱下钻能力 |
| **P2** | Sentinel 判定维度过窄 | 高重启、跨命名空间异常、MCP 不可用均被发现不了 |
| **P2** | 文档与实现漂移 | 后续维护者依据错误文档做决策 |

---

## 六、整合改造路线图（建议）

### 阶段一：让"事实"先真实起来（P0）

1. **建立共享健康事实源**：让 Sentinel 每次巡检把 `{score, issues, evidence, timestamp}` 写入一个固定位置（ConfigMap / `kagent` 库表 / GitHub Issue 评论），作为 Archiver、Alertmanager、Web UI 的共同输入
2. **Archiver 改为渲染真实记录**：读取上述事实源生成账本；无数据时写 `UNKNOWN` 并降低分数，不再默认满分
3. **Session GC 修正目标**：改连 `kagent` 库、按 `session_task.created_at` 推导会话年龄、级联清理关联表并 VACUUM；对连续多日 `DELETE 0` 但 session 总数增长发出告警
4. **Alertmanager 增加 Webhook Receiver**：先恢复通知能力，再补 Guardian 专属 PrometheusRule

### 阶段二：让"升级链路"真正闭环（P1）

5. 恢复 60 秒 watchdog，主动 POST `/api/v2/alerts`，保留直连 Webhook 降级
6. Sentinel `<85` 时真正抢占 Lease 并唤醒 Agent；Agent 输出写入 GitHub Issue/PR，经 HITL 审批后由 ArgoCD 调谐
7. 修复 `kagent-api` MCP 的 `Unauthorized`，恢复 Web UI 的完整工具链

### 阶段三：让"判定标准"可信（P2）

8. 扩展 Sentinel L1–L3：加入 Pod 重启次数、跨命名空间异常、MCP Accepted 状态、OpenCost/Logstash 等关键组件健康
9. 统一文档：更新架构图、LLD、Discussion 15/16 中的不实描述，标注真实实现状态
10. 增加"功能有效性"探针：定期检查账本内容是否来源于真实数据、GC 是否真的删除了行、告警是否真的送达接收器

> **总原则**：先把"数据是真的"做好，再谈"自动化有多智能"。目前的 Layer 1 是在错误数据上构建了一套漂亮的调度外壳。

---

## 七、结论

触发与周期调度层在架构图中是"平台守门的五官与时钟"：Web UI 是人机入口，Sentinel 是低成本哨兵，Archiver 是记忆，Session GC 是代谢，Alertmanager 是神经系统。实证表明：

- **时钟在走**（CronJob 全部按时 `Complete`）
- **记忆是假的**（账本硬编码）
- **代谢停止**（GC 删空表）
- **神经断了**（告警静默）
- **只有人机入口还能用**（Web UI 交互式下钻）

因此，继续开展 Guardian 工作时，**不应把"定时任务运行正常"等同于"平台已被守护"**。建议以本文的风险排序为基线，逐项把五个模块从"调度外壳"补齐为"有真实输入输出的功能闭环"。

---

## 八、参考文献（本层五篇专项解读）

- `docs/discussions/15-SENTINEL_PATROL_EXECUTION_AND_RESULT_VISIBILITY.md` — Sentinel 自动巡检与结果可视
- `docs/discussions/16-SRE_WEB_UI_COCKPIT_CAPABILITIES_AND_HITL_GOVERNANCE.md` — SRE Web UI 驾驶舱与 HITL
- `docs/discussions/17-LEDGER_ARCHIVER_DAILY_LEDGER_ARCHITECTURE_AND_DATA_AUTHENTICITY.md` — 日终账本归档与数据真实性
- `docs/discussions/18-SESSION_GC_LIFECYCLE_RECLAIM_AND_DATABASE_TARGET_MISMATCH.md` — Session GC 与清理目标错配
- `docs/discussions/19-EXTERNAL_ALERT_COORDINATION_ALERTMANAGER_WEBHOOK_AND_ESCALATION_GAP.md` — Alertmanager Webhook 与告警静默
- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 1 / 第 2 页双主流程）
