# 24 - 底座基础设施、被测运行时与 GitOps 唯一真实源 (Infrastructure & GitOps Operations Center) 总体剖析

> **导读与摘要**：
> 本文对应架构图 `kagent-guardian-architecture.drawio` 第 1 页的 **Layer 5：底座基础设施、被测运行时与 GitOps 唯一真实源**，涵盖图中四个模块：
> 1. **Kubernetes 生产集群底座**（Nodes / kagent-controller / atenet-router / kagent-postgresql）
> 2. **Prometheus 生产监控度量时序库**（CFS、沙箱唤醒、节点水位、HTTP 5xx 指标）
> 3. **K8sGPT AI 诊断引擎 Pod**（异常事件扫描与聚类）
> 4. **GitHub 仓库 `SDB-DevOps/KagentGuardian`**（GitOps 单一真实源：Issue / PR / patrol-reports / ArgoCD）
>
> 本文同时作为 `docs/discussions/20`–`24` 五层系列分析的**收束篇**。核心结论：
> - **底座是真实在跑的**（单节点 k3s Ready、核心 Pod Running、Prometheus 有真实 CFS 指标、ArgoCD 10 个应用 Synced & Healthy）；
> - 但**认知链所依赖的关键指标 `kagent_sandbox_wakeup_duration_seconds` 在 Prometheus 中不存在**，HTTP 指标也不是设计中的 `http_requests_total`；
> - GitHub 仓库确实在沉淀账本与自愈 PR，但 **ArgoCD 当前同步的应用并不指向该仓库**，所以"KagentGuardian 仓库 = GitOps 唯一真实源"这一说法需要区分"文档/账本 SSOT"与"集群声明 SSOT"。

---

## 一、Layer 5 在整体架构中的位置

```text
Layer 4 MCP 网关 ──只读探测──> Kubernetes 底座
                 ──PromQL────> Prometheus 时序库
                 ──AI 聚类───> K8sGPT Pod
                 ──提 PR/Issue─> GitHub 仓库 ──ArgoCD──> 集群声明生效
```

Layer 5 既是**被测对象**（Guardian 巡检的是它），也是**证据来源**（所有 L1–L4 判定依赖它导出的指标/日志/事件），还是**自愈落点**（PR 合并后由 ArgoCD 调谐）。

---

## 二、四大模块状态总览

| 模块 | 设计承诺 | 实际证据 | 状态 |
| :--- | :--- | :--- | :--- |
| **Kubernetes 底座** | Node Ready、CRD 调谐状态机、流量网关、持久化连接池 | 单节点 `kagent-devaiops` Ready（k3s v1.36.4）；controller / atenet-router / PG Pod 均 1/1 Running；PG 历史 29 次重启 | ✅ 基本可用（有历史隐患） |
| **Prometheus 时序库** | CFS / 沙箱唤醒 / 节点水位 / HTTP 5xx 四类指标 | API 确认存在 `container_cpu_cfs_throttled_periods_total`、`node_cpu_seconds_total`；**`kagent_sandbox_wakeup_duration_seconds` 不存在**，`http_requests_total` 不存在；Prometheus Pod 43 次历史重启；node-exporter 大量 broken pipe | ⚠️ 部分指标可用 |
| **K8sGPT AI 诊断引擎** | 后台扫描 K8s 异常事件、聚类 OOMKilled/CrashLoop/Evicted、输出语义报告 | 只有 `k8sgpt-mcp-server` Pod（27d，0 重启），策略库登记 10 个工具；没有发现独立的 k8sgpt 扫描引擎 Pod | ⚠️ MCP 包装存在 / 扫描引擎未证实 |
| **GitHub 仓库 / ArgoCD** | GitOps 单一真实源、Issue 幂等、自愈 PR、patrol-reports、ArgoCD 声明式回放 | 仓库有 23+ 篇文档、7 份日终账本、2 个 open PR；ArgoCD 10 个应用 Synced & Healthy，但**没有应用指向 KagentGuardian 仓库** | ⚠️ 文档 SSOT 成立 / 集群 SSOT 存疑 |

---

## 三、模块一：Kubernetes 生产集群底座

### 3.1 节点与核心组件

| 对象 | 状态 |
| :--- | :--- |
| Node `kagent-devaiops` | `Ready`，k3s `v1.36.4+k3s1`，Ubuntu 24.04.4，内核 7.0.0-1013-gcp，单节点 75 天 |
| `kagent-controller` | 1/1 Running，当前 Pod 2d22h，0 重启（历史曾出现 12 次重启记录） |
| `atenet-router` | 1/1 Running，18d，0 重启，ClusterIP `10.43.47.77`（80/443/8081/8444/15020） |
| `kagent-postgresql` | 1/1 Running，27d，**29 次历史重启**（16d 前） |
| `prometheus-0` | 2/2 Running，70d，**43 次历史重启**（16d 前） |

节点水位（2026-11-30）：CPU 3270m / **81%**，内存 11.5Gi / 15Gi（**72%**），load 5.72/6.25/7.02，磁盘 `/` 49%。

### 3.2 实证观察

- 底座**没有 NotReady/磁盘满等致命问题**，Node 层 Sentinel 判定 PASS 是合理的
- 但 controller 持续报 Substrate Actor `CRASHED` / `RESUMING`（详见 Discussion 21），PostgreSQL 与 Prometheus 有大量历史重启，说明"底座 Running"不等于"控制面健康"
- 单节点架构意味着任何节点级故障都会同时击穿控制面、可观测性与被测运行时

---

## 四、模块二：Prometheus 生产监控度量时序库

### 4.1 指标实际存在性（通过 Prometheus API 只读查询）

| 架构图/设计中的指标 | 实际存在 | 说明 |
| :--- | :--- | :--- |
| `container_cpu_cfs_throttled_periods_total` | ✅ | 查询 `count(...)` 返回 67 条序列，CFS 分析有真实数据基础 |
| `node_cpu_seconds_total` | ✅ | 节点 CPU 水位可用 |
| `kagent_sandbox_wakeup_duration_seconds` | ❌ **不存在** | 这是 L4 冷启动耗时/双因子决策树的**核心指标**，缺失直接导致"≤3.5s"无法度量 |
| `http_requests_total` | ❌ 不存在（名称不匹配） | 5xx 监控需依赖其他指标名（如 `http_requests_total` 未登记） |
| `container_memory_working_set_bytes` 等 | 由 kube-state-metrics / cAdvisor 提供 | 节点/容器内存可见，但 node-exporter 曾大量 broken pipe |

### 4.2 告警侧

- PrometheusRule 有 27+ 条，全部是 kube-prometheus-stack 通用规则；没有 Guardian/Kagent 专属规则（详见 Discussion 19）
- 当前 active 告警包含 `CPUThrottlingHigh`（agentstage-audit-service 43.32%）与多个 `KubeJobFailed`，全部 routed to Alertmanager `null`

### 4.3 结论

Prometheus **确实在采集真实数据**，CFS 指标可用；但架构图里写得最关键的"沙箱唤醒耗时"指标根本不存在。这解释了 Discussion 22 的发现：双因子决策树虽然写得很完整，却拿不到第二个因子。

---

## 五、模块三：K8sGPT AI 诊断引擎 Pod

- 实际 Pod 只有 `k8sgpt-mcp-server-694c6f4845-wlccs`（1/1 Running，27 天，0 重启）
- MCP 策略库登记 `k8sgpt-read` 组 **10 个工具**（`analyze`、`cluster-info`、`get-logs`、`get-resource`、`list-events` 等）；Guardian 绑定其中 9 个
- 全集群 Pod 扫描中**没有发现独立的 k8sgpt 扫描引擎/分析器 Pod**

因此架构图里"K8sGPT AI 诊断引擎 Pod：后台扫描 K8s 异常事件、聚类 OOMKilled/CrashLoopBackOff/Evicted"的描述，目前更接近**MCP 包装层**，后台扫描器的部署形态未在集群中直接证实。这可能是：
- 扫描能力内置在 mcp-server 镜像里（需查镜像/源码确认），或
- 设计中的独立引擎尚未部署

---

## 六、模块四：GitHub 仓库与 GitOps 单一真实源

### 6.1 仓库实证

- 仓库 `SDB-DevOps/KagentGuardian` 当前 `main` 已推进到本系列文档（第 24 篇提交后）
- 已归档日终账本：`docs/patrol-reports/2026-11/patrol-2026-11-{23..29}.md`（内容硬编码，见 Discussion 17）
- 2 个 open PR：
  - #3 `docs: 制定 Kagent 应对突发高并发防御性调优规范与演练指南`
  - #2 `[GitOps Verification] 智能体全链路 PR 创建权限联调`
- 自愈链路已验证可创建分支/文件/PR（Discussion 文献与仓库提交历史一致）

### 6.2 ArgoCD 实证

```text
agentstage-audit-service-dev     Synced  Healthy
agentstage-backend-dev           Synced  Healthy
agentstage-mcp-gateway-dev       Synced  Healthy
agentstage-platform              Synced  Healthy
agentstage-root                  Synced  Healthy
... 共 10 个应用，全部 Synced & Healthy
```

关键观察：**当前 ArgoCD 应用列表中没有指向 `SDB-DevOps/KagentGuardian` 仓库的应用**。这些应用同步的是 AgentStage 体系（revision `d3b3a45...` 等）。因此：

- `KagentGuardian` 仓库确实承担了**文档、账本、自愈提案**的单一真实源角色
- 但"Guardian 仓库里的声明式变更被 ArgoCD 直接调谐到集群"这一闭环，在当前 ArgoCD 配置中没有直接证据；它更可能是通过向 `AgentStage-GitOps` 等仓库提 PR 间接生效

这一区分对排查"自愈是否真的落地"非常重要。

---

## 七、五层系列收束（20–24）

| 层 | 名称 | 实证状态 | 一句话 |
| :-- | :--- | :--- | :--- |
| **Layer 1** | 触发与周期调度层（Doc 20） | ❌ 多数空壳 | 时钟在走，但账本造假、GC 空转、告警静默 |
| **Layer 2** | 治理与安全门禁层（Doc 21） | ⚠️ 分化 | PEP/HITL 真有效，Lease 空置、Snapshot 失控 |
| **Layer 3** | 认知与决策引擎（Doc 22） | ⚠️ 提示词级 | 剧本写得好，但事实三态缺失、输入造假 |
| **Layer 4** | MCP 网关与四元组工具（Doc 23） | ✅ 最扎实 | 网关/策略/审批/审计都在跑，但严格模式关闭 |
| **Layer 5** | 底座与 GitOps（本文） | ⚠️ 底座真实、证据链缺口 | 集群在跑，但关键指标缺失、ArgoCD 未接管 Guardian 仓库 |

**总体判断**：整个 Guardian 体系呈现"**底层真、中层软、上层假**"的倒挂结构——

- 底层基础设施与网关是真投入、真运行；
- 中层治理与认知有文本、有对象，但关键开关/指标/三态纪律没落地；
- 上层调度与账本大量是模板与空操作，制造了"平台全绿"的假象。

因此，继续 Guardian 工作的第一原则应是：**先把事实源打通，再谈自动化自愈**。

---

## 八、风险与改造建议

| 优先级 | 问题 | 建议 |
| :--- | :--- | :--- |
| **P0** | `kagent_sandbox_wakeup_duration_seconds` 缺失 | 暴露冷启动耗时指标（或改用可观测替代指标），否则 L4 与双因子决策树永远无法验证 |
| **P0** | PostgreSQL / Prometheus 历史高重启 | 结合节点内存水位（仅剩约 4Gi 可用）排查 OOM/探针问题 |
| **P1** | K8sGPT 独立扫描引擎未证实 | 确认 mcp-server 是否内置扫描；若否，部署独立 k8sgpt |
| **P1** | ArgoCD 未接管 Guardian 仓库 | 明确"文档 SSOT"与"集群声明 SSOT"边界；若需自愈落地，建立指向 Guardian/对应 GitOps 仓库的 Application |
| **P1** | 单节点架构 | 至少评估多节点或托管控制面，避免单点击穿 |
| **P2** | HTTP 指标命名不符 | 统一 5xx 监控指标名并在架构图中更正 |

---

## 九、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 5）
- 系列总览：`docs/discussions/20`（Layer 1）、`21`（Layer 2）、`22`（Layer 3）、`23`（Layer 4）
- 相关专项：`17`（账本造假）、`18`（GC 空转）、`19`（告警静默）、`21`（PEP 实证）
- 实机核查命令（只读）：
  ```bash
  kubectl get nodes -o wide
  kubectl get pods -A -o wide | grep -E 'kagent-controller|kagent-postgresql|atenet-router|k8sgpt'
  curl -s http://<prom-cluster-ip>:9090/api/v1/label/__name__/values | grep sandbox_wakeup
  kubectl get applications.argoproj.io -n argocd -o wide
  ```
