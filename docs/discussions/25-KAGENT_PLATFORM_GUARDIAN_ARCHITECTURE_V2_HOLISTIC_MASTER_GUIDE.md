# 25 - Kagent Platform Guardian 生产架构与核心模块拓扑规范图 (Architecture v2.0) 总体解读

> **架构图副标题**：高可用混合巡检、MCP 网关深度防御、No Hot-Patching 刚性门禁与纯 GitHub 闭环运营
>
> **导读与摘要**：
> 本文是 `docs/discussions/15`–`24` 十篇专项/分层实证解读的**最终总览**，对应架构图 `docs/design/kagent-guardian-architecture.drawio` 的**全部五层、全部模块、两页时序**。
> 架构图描绘的是一个理想的生产级 AIOps 守护体系：低成本哨兵守底线、认知引擎做归因、MCP 网关做零信任门禁、GitHub 做唯一真实源与 GitOps 闭环。本文把这张图"从承诺拆到实证"，回答：
> 1. **图上到底画了什么？** —— 五层 + 两大主流程，模块与连线一一梳理；
> 2. **实际落地到什么程度？** —— 哪些模块真在工作、哪些是空壳、哪些是模板造假；
> 3. **如果现在发生真实故障，系统会怎么表现？** —— 用一次端到端故障推演说明链路断点；
> 4. **下一步该怎么改？** —— 按 P0/P1/P2 给出统一改造路线。

---

## 一、架构图总览：五层拓扑

| 层 | 名称 | 图中模块 | 核心职责 |
| :-- | :--- | :--- | :--- |
| **Layer 1** | 触发与周期调度层 | SRE Web UI、外部轻量哨兵 Sentinel、日终账本归档 Archiver、生命周期回收 Session GC、外部告警协同 Alertmanager | 决定"什么时候、由谁、以什么方式"启动运维动作 |
| **Layer 2** | 平台治理与安全门禁层 | 分布式排他租约锁 Lease Lock、Substrate 预编译黄金快照 Golden Snapshot、策略决策与拦截点 PEP/PDP | 决定"要不要执行、由谁执行、执行前是否安全" |
| **Layer 3** | 核心智能体认知与决策引擎 | L1-L4 阶梯巡检 SOP 推理机、CFS 双因子决策树、证据第一与事实三态分类器、双模结构化输出格式化器 | 把证据转化为根因、报告与自愈提案 |
| **Layer 4** | 企业级统一网关与四元组工具组 | `agentstage-mcp-gateway` 网关核心 + `mcp-proxy-k8s-read` / `kagent-tool` / `k8sgpt-read` / `github-ops` | 把工具意图变成有鉴权、有参数约束、有审批、有审计的安全调用 |
| **Layer 5** | 底座基础设施、被测运行时与 GitOps 唯一真实源 | Kubernetes 集群底座、Prometheus 时序库、K8sGPT 诊断引擎、GitHub 仓库 + ArgoCD | 既是被测对象，也是证据来源，也是自愈落点 |

### 架构图中的关键连线（设计意图）

```text
Web UI ──唤醒/交互──> PEP
Sentinel ──<85 分抢占唤醒──> Lease ──放行调谐──> SOP 推理机
Golden Snapshot ──快照预热──> SOP 推理机
SOP ──双因子决策──> CFS 决策树 ──事实输出──> 事实三态 ──> 双模输出
SOP ──受控调用──> MCP 网关核心 ──> 四元组工具组
  ├─ mcp-proxy-k8s-read   ──只读探测──> Kubernetes 底座
  ├─ mcp-proxy-kagent-tool──PromQL───> Prometheus
  ├─ mcp-proxy-k8sgpt-read──AI 聚类──> K8sGPT Pod
  └─ mcp-proxy-github-ops ──提 PR/Issue─> GitHub 仓库 ──ArgoCD──> 集群调谐
```

---

## 二、架构图第二页：两条主流程

### 2.1 主流程一：阶梯短路混合巡检与自愈闭环

```text
1 哨兵每 15 分钟触发 → 2 物理指标采集(0 Token) → 3 健康打分(0-100, 及格线 85)
   ├─ ≥85（绿色路径）：短路落账，直接写 GitHub 日终账本，0 LLM Token
   └─ <85（红色路径）：抢占 Lease → 唤醒 Agent 深度排查 → CFS 双因子归因
        → GitHub Issue 查重(Title Hash) → 生成声明式 Diff 并提 PR(Fixes #Issue)
        → PEP HITL 审批轮询(5s/300s) → ArgoCD 调谐生效 → 复测通过、释放 Lease
```

### 2.2 主流程二：Web UI 交互与生产零热修防御

```text
SRE 在 UI 发指令 → Agent 加载黄金快照与安全围栏 → 判定是否含在线热修/直接写操作
   ├─ 是：No Hot-Patching 铁律 100% 刚性拦截 → 引导生成 YAML Diff + GitOps PR
   └─ 否：通过 MCP 网关合规只读排查 → MCP 可用性校验(Fail-Closed，严禁伪造指标)
        → 双模式结果渲染（极简健康卡片 / 深度根因报告）
```

---

## 三、全架构实证状态总表

| 层 | 实证结论 | 一句话 | 详见 |
| :-- | :--- | :--- | :--- |
| Layer 1 | ❌ 多数空壳 | 时钟在走，但账本硬编码满分、Session GC 删空表、告警静默、Sentinel 红色路径不唤醒 Agent | Doc 20 / 15–19 |
| Layer 2 | ⚠️ 分化 | PEP/HITL 真实有效（6 条 ParamPolicy、3 条审批含 HMAC 执行记录）；Lease 空置、Golden Snapshot 门禁不可证且 Actor 卡死 | Doc 21 |
| Layer 3 | ⚠️ 提示词级 | L1-L4 SOP 与 CFS 双因子写在 Prompt/Skill 里；事实三态在部署配置中缺失（SUSPECTED 计数 0）；双模输出被硬编码账本替代 | Doc 22 |
| Layer 4 | ✅ 最扎实 | 网关真跑（9 上游/16 工具组/270 工具），策略库、审批、审计闭环存在；但端口标错、严格模式关闭、kagent-api 401 | Doc 23 |
| Layer 5 | ⚠️ 底座真实、证据链缺口 | K8s/Prometheus 在跑，CFS 指标可用；`kagent_sandbox_wakeup_duration_seconds` 不存在；ArgoCD 未接管 Guardian 仓库 | Doc 24 |

### 总体判断：底层真、中层软、上层假（倒挂结构）

- **底层真**：Kubernetes、网关、策略库、审批单都是真投入、真运行
- **中层软**：Lease 空置、严格模式关闭、关键指标缺失、事实三态未落地
- **上层假**：账本满分是常量、GC 是空操作、告警静默、日终报告不来自真实数据

---

## 四、端到端故障推演：如果现在真的出事，会发生什么？

以我们实测到的 OpenCost GCP panic（603 次重启）为例：

| 阶段 | 设计预期 | 实际会发生 |
| :--- | :--- | :--- |
| 1. 故障产生 | Pod restart / panic 被检测到 | OpenCost 因 `/var/configs` 权限 + GCE metadata 缺 `cluster-name` 每轮 panic，重启计数飙到 603 |
| 2. Sentinel 发现 | L1-L3 扫描扣分 <85 | Sentinel 只看 Node Ready、`kagent` 命名空间 Pod phase、PG 状态；OpenCost 在 `opencost` 命名空间且状态为 Running → **不扣分** |
| 3. 告警唤醒 | 主动 POST Alertmanager → Webhook → 人 | Sentinel 不 POST Alertmanager；Alertmanager 只有 `null` receiver → **无人收到** |
| 4. 排他诊断 | 抢占 Lease → 唤醒 Agent | Lease `holderIdentity` 为空、无流程抢占；`exit 1` 也不唤醒 Agent → **无深度下钻** |
| 5. Agent 归因 | L1-L4 + 双因子 + 三态 | Agent 依赖的 `kagent_sandbox_wakeup_duration_seconds` 不存在，事实三态未在 Prompt 中启用，`kagent-api` MCP 401 → **无法完成可信归因** |
| 6. 自愈闭环 | Issue + PR + HITL + ArgoCD | PEP/HITL 本身可用，但没有前序告警和归因 → **不会被触发** |
| 7. 日终账本 | 汇总当日真实数据 | Archiver 写入硬编码 `100/100 HEALTHY` → **账本继续全绿** |
| 8. 会话清理 | GC 清理过期会话 | GC 删 `agentstage.session_metadata` 空表 → **90 个 session / 22845 events 继续堆积** |

**结论**：一次真实故障可以在系统里"全程隐形"——故障发生了、Pod 重启了、告警规则产生了 `KubeJobFailed`，但 Sentinel 不认为异常、Alertmanager 不通知、Agent 不介入、账本继续写满分、GC 不清理。这正是"看似在守护、实际静默"的完整闭环失效。

---

## 五、系统性根因（跨层归纳）

| # | 根因 | 跨层表现 |
| :-- | :--- | :--- |
| 1 | **没有共享健康事实源** | Sentinel 打分只写自己的日志；Archiver 不读 Sentinel；Alertmanager 不读 Sentinel；Web UI 每次重新问工具。五个模块各自为政 |
| 2 | **Fail-Closed 被反向实现** | 取不到数据时默认满分/默认成功，而不是默认 UNKNOWN/降分 |
| 3 | **目标错配** | GC 连错库表；Alertmanager 接错接收器；网关端口标注错；工具绑定数大于策略登记数 |
| 4 | **配置与文档漂移** | LLD 要求 PR/VACUUM/watchdog/900s TTL，实现变成 PUT main/无 VACUUM/无 watchdog/600s；架构图与部署不一致 |
| 5 | **文本即程序的脆弱性** | Layer 3 的"认知"完全依赖 Prompt/Skill 文本，一个标签没写（三态）就整块能力缺失 |
| 6 | **单点与软配置** | 网关单副本；`MCP_TOOL_ACTION_STRICT=0`、`MCP_COVERAGE_ENFORCE=warn`；单节点 k3s |

---

## 六、统一改造路线图

### 阶段一：让事实真实起来（P0）

1. 建立**共享健康事实源**：Sentinel 每次巡检写 `{score, issues, evidence, timestamp}` 到统一位置（ConfigMap / `kagent` 库表 / GitHub Issue 评论），Archiver、Alertmanager、Agent 都读它
2. Archiver 改为渲染真实记录；无数据写 `UNKNOWN` 并降分（修复 Doc 17）
3. Session GC 改连 `kagent` 库、按 `session_task.created_at` 推导年龄、级联清理 + VACUUM（修复 Doc 18）
4. Alertmanager 增加 Webhook Receiver；补 Guardian 专属 PrometheusRule（修复 Doc 19）
5. 暴露 `kagent_sandbox_wakeup_duration_seconds` 或等价指标（修复 Doc 24）

### 阶段二：让升级链路闭环（P1）

6. 恢复 60 秒 watchdog，主动 POST `/api/v2/alerts`，保留直连 Webhook 降级
7. Sentinel `<85` 真正抢占 Lease + 唤醒 Agent；修复 Actor `CRASHED`/`RESUMING` 卡死（修复 Doc 21）
8. 把 CONFIRMED/SUSPECTED/UNKNOWN 三个强制标签写入部署 Prompt 与 Skill（修复 Doc 22）
9. 修复 `kagent-api` MCP 401；核对 Guardian 工具绑定与策略库登记的一致性（修复 Doc 23）
10. 明确 ArgoCD 与 Guardian 仓库的关系，建立真正的"声明 SSOT → 集群"通道（修复 Doc 24）

### 阶段三：让判定与治理可信（P2）

11. 扩展 Sentinel 判定维度：重启次数、跨命名空间异常、MCP Accepted、关键组件 panic
12. 收紧 `MCP_TOOL_ACTION_STRICT=1`、`MCP_COVERAGE_ENFORCE=block`
13. 统一文档：架构图 8080→3000、TTL 300/600/900 归一、删除不实的"<85 唤醒 Agent"描述
14. 补功能有效性探针：账本是否来源真实、GC 是否真删除、告警是否真送达、工具去重是否生效
15. 评估网关 HA 与多节点底座

> **第一原则**：先把事实源打通，再谈自动化自愈。在事实链打通之前，任何"全绿健康分"都不应被采信。

---

## 七、系列文档索引

| 编号 | 文档 | 主题 |
| :-- | :--- | :--- |
| 15 | SENTINEL_PATROL_EXECUTION_AND_RESULT_VISIBILITY | 哨兵巡检与结果可视 |
| 16 | SRE_WEB_UI_COCKPIT_CAPABILITIES_AND_HITL_GOVERNANCE | Web UI 驾驶舱与 HITL |
| 17 | LEDGER_ARCHIVER_DAILY_LEDGER_ARCHITECTURE_AND_DATA_AUTHENTICITY | 日终账本与数据造假 |
| 18 | SESSION_GC_LIFECYCLE_RECLAIM_AND_DATABASE_TARGET_MISMATCH | Session GC 空操作 |
| 19 | EXTERNAL_ALERT_COORDINATION_ALERTMANAGER_WEBHOOK_AND_ESCALATION_GAP | 告警静默 |
| 20 | TRIGGERS_AND_SCHEDULING_LAYER_HOLISTIC_ANALYSIS | Layer 1 总览 |
| 21 | GOVERNANCE_AND_SECURITY_ENCLOSURE_LAYER_HOLISTIC_ANALYSIS | Layer 2 总览 |
| 22 | AGENT_CORE_DECISION_ENGINE_HOLISTIC_ANALYSIS | Layer 3 总览 |
| 23 | ENTERPRISE_MCP_GATEWAY_AND_QUAD_TOOL_CLUSTER_HOLISTIC_ANALYSIS | Layer 4 总览 |
| 24 | INFRASTRUCTURE_AND_GITOPS_OPERATIONS_CENTER_HOLISTIC_ANALYSIS | Layer 5 总览 |
| **25** | **KAGENT_PLATFORM_GUARDIAN_ARCHITECTURE_V2_HOLISTIC_MASTER_GUIDE** | **整图总览（本文）** |

---

## 八、最终结论

架构图描绘的是一个成熟、可信、可审计的 AIOps 守护平台；实证得到的是一个**模块齐全但链路断裂**的系统：

- 五层都在，模块都在，CRD 都在，CronJob 都在，策略库里甚至有真实的审批签名；
- 但层与层之间没有共享事实，关键指标缺失，安全开关偏软，账本与 GC 是空壳，告警静默；
- 结果就是一次真实故障可以走完全程而无人知晓，日终账本依然写着 `100/100 HEALTHY`。

**架构 v2.0 的图纸是对的，实施还没有把图纸变成现实。** 下一步所有工作都应围绕"让每一层输出可验证的真实数据"展开，而不是继续增加新的模板或定时任务。

---

## 九、参考

- 架构图源：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Architecture & Modules，第 2 页 Workflow & Self-Healing）
- 设计文档：`docs/design/01`–`04`
- 本系列实证：`docs/discussions/15`–`24`
- 实机核查入口：见各分层文档末尾的只读命令清单

---

## 十、附：2026-11-30 对 `kagent-guardian-agent` 的复核修正

本文 §3 Layer 2 与 §4 阶段 4 引用了"Golden Snapshot 门禁不可证 + Actor 卡死 `CRASHED`/`RESUMING`"。在改造计划编写前做了一次只读复核，结论需要按以下口径修正：

1. **Agent 本身是 Ready 的**：`kagent-guardian-agent` 的 `Ready=True`，`reason=Ready`，`message="ActorTemplate golden snapshot is ready"`，`lastTransitionTime=2026-11-27T08:11:24Z`，且 `desiredRevision == latestSuccessfulRevision`。
2. **但模板级不可观测**：`AgentTemplate/kagent-guardian-template` 的 `status` 为空；全集群 `Agent`/`AgentTemplate` 中不存在 `GoldenSnapshotReady` 这一条件类型。因此准确表述是"Agent 级已断言快照就绪，模板级缺少独立可观测条件"。
3. **Actor 卡死当前不复现**：最近 60 分钟 controller 日志中 `ACTOR_STATE_CRASHED` 与 `MarkSuspending prerequisite` 均为 0 次；3 个 guardian session actor 的任务全部 `COMPLETED`。该现象属历史态。
4. **真正的问题更严重也更简单**：Guardian 历史仅 3 个会话 / 3 个任务，最后一次运行是 `2026-11-24T06:59:40Z`，此后 **6 天 0 次运行**；同期其他 Agent 仍在正常执行任务。即：**运行时没坏，是调度链没接上**。
5. 其余结论（Lease 从未被持有、账本硬编码、GC `DELETE 0`、Prompt 三态缺失、工具清单 12 vs 11）在复核中全部被证实。

> 该修正已同步到 `implement/03-ARCHITECTURE_V2_GAP_REMEDIATION_MULTI_PHASE_PLAN.md` 的"§1 补、实测校准"，并将 G-11 由 S1 降为 S2、WP-2.2 由"修复"改为"观测 + 复发处置"。
