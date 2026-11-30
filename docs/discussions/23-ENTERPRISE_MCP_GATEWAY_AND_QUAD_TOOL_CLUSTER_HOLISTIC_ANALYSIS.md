# 23 - 企业级统一网关与四元组工具组 (Enterprise MCP Gateway & Quad-Tool Cluster) 总体剖析

> **导读与摘要**：
> 本文对应架构图 `kagent-guardian-architecture.drawio` 第 1 页的 **Layer 4：企业级统一网关与四元组工具组**，包括：
> - **网关核心**：`agentstage-mcp-gateway` —— 统一反向代理 / Bearer Session 鉴权 / 白名单硬隔离 / 消除 duplicate tool 冲突
> - **四元组工具组**：`mcp-proxy-k8s-read`、`mcp-proxy-kagent-tool`、`mcp-proxy-k8sgpt-read`、`mcp-proxy-github-ops`
>
> **核心结论**：Layer 4 是目前四层里**工程化程度最高、最接近设计目标**的一层：
> - 网关 Deployment 真实运行，带 Session Token 公钥校验、策略数据库、HMAC 审批签名、审计投递；
> - MCP 策略库里有 **9 个上游 / 16 个工具组 / 270 个已发现工具 / 126 条 kagent-tool 工具**；
> - PEP/HITL 有真实审批单与执行记录（详见 Discussion 21）；
> - 但也存在**端口漂移（图 8080 vs 实际 3000）**、`MCP_TOOL_ACTION_STRICT=0` 与 `MCP_COVERAGE_ENFORCE=warn` 导致策略偏软、`kagent-api` 组 `Accepted=False`、GitHub 工具组 Pod 24 次重启等问题。

---

## 一、Layer 4 在整体架构中的位置

```text
Layer 3 认知引擎 ──(受控调用)──> Layer 4 MCP 网关 ──> Layer 5 底座
                                  ├─ mcp-proxy-k8s-read      -> Kubernetes API
                                  ├─ mcp-proxy-kagent-tool   -> Prometheus / Argo Rollouts / kagent-tools
                                  ├─ mcp-proxy-k8sgpt-read   -> K8sGPT Pod
                                  └─ mcp-proxy-github-ops    -> GitHub + HITL 审批
```

Layer 4 的职责是：**把 LLM 的工具意图，在协议层转换成有鉴权、有参数约束、有审批、有审计的安全调用**。它是 Layer 2 PEP 的具体执行载体。

---

## 二、网关核心实证

### 2.1 部署参数

| 项 | 实际值 | 说明 |
| :--- | :--- | :--- |
| Deployment | `kagent/agentstage-mcp-gateway` | 由 ArgoCD 管理（tracking-id `agentstage-mcp-gateway-dev`） |
| 镜像 | `ghcr.io/sdb-devops/agentstage-mcp-gateway:sha-104dc7c` | 与 Discussion 13 探查过的 `sha-73027fd` 不同，已迭代 |
| 副本 | 1 | 单副本；无 HA |
| 容器端口 | **3000**（name: http） | ⚠️ 架构图/架构文档写的是 8080，实际 Service/URL 均为 `...:3000/mcp/...` |
| 健康检查 | `/healthz`，readiness 5s / liveness 20s 初始延迟，60s 周期 | Pod `1/1 Running`，已运行 4d22h，0 重启 |
| 资源 | request `100m/256Mi`，limit `500m/512Mi` | — |
| 管理入口 | `http://34.69.136.108:30083/governance/mcp-policy`（Discussion 13 记录） | 与 Web UI 共用 NodePort |

### 2.2 关键环境变量与安全开关

| 变量 | 值 | 含义 |
| :--- | :--- | :--- |
| `SESSION_TOKEN_PUBLIC_KEY_PATH` | `/etc/agentstage-session/public-key.pem` | 用 Session Token 公钥验签，实现 Bearer Session 鉴权 |
| `SESSION_TOKEN_ISSUER` / `AUDIENCE` / `GATEWAY_AUDIENCE` | `agentstage` / `api` / `gateway` | 令牌语义约束 |
| `MCP_ADMIN_REQUIRE_SIGNED_IDENTITY` | `1` | 管理操作要求签名身份 |
| `MCP_INTERNAL_REQUIRE_COMPONENT_JWT` | `0` | 内部组件调用不强制 JWT |
| `MCP_POLICY_DB_DSN` / `APPROVAL_DB_DSN` | Secret `agentstage-mcp-gateway-secret` | 策略与审批库连接 |
| `APPROVAL_SIGNING_KEY` | Secret | HITL 审批单 HMAC-SHA256 签名 |
| `MCP_POLICY_AUTO_SEED` / `SEED_PATH` | `1` / `/app/config/policy.seed.yaml` | 策略自动播种 |
| `MCP_CONFIG_CACHE_PATH` / `SYNC_INTERVAL` | `/var/cache/mcp-proxy/last-good.yaml` / `30` | 配置缓存与 30 秒同步，last-good 回退 |
| `MCP_COVERAGE_ENFORCE` | **`warn`** | 参数覆盖不足只告警、不阻断（设计文档考虑过 `block`） |
| `MCP_TOOL_ACTION_STRICT` | **`0`** | 写工具动作严格模式关闭 |
| `MCP_CREDENTIAL_WORKSPACE_STRICT` | `1` | 凭据工作区隔离开启 |
| `AUDIT_INGEST_TOKEN` / `AUDIT_OVERRIDE_URL` | Secret / `agentstage-backend:8080/internal/audit/write-policy` | 审计投递 |

### 2.3 治理数据库规模（只读查询 `agentstage` 库 `mcp_policy` schema）

```text
upstreams（物理上游）      : 9
toolgroups（虚拟工具组）   : 16
discovered tools          : 270
param policy rules        : 6   （详见 Discussion 21）
```

各工具组已登记工具数（Top）：

| 工具组 | 工具数 | 备注 |
| :--- | ---: | :--- |
| `kagent-tool` | 126 | 最大工具集，Prometheus/Argo/K8s 等 |
| `github-all` | 90 | 全量 GitHub 工具 |
| `github-read` | 20 | 只读 GitHub |
| `k8s-ops` | 11 | K8s 运维 |
| `github-ops` | 11 | GitHub 写操作（HITL） |
| `security-scan` | 10 | 安全扫描 |
| `k8sgpt-read` | 10 | AI 诊断 |
| `k8s-read` | 9 | K8s 只读 |
| `finops` | 9 | 成本 |
| `tempo-read` | 7 | 链路追踪 |
| `log-governor` / `registry-read` | 6 | 日志治理 / 镜像仓库 |
| `github-admin` | 5 | 高危管理 |
| `opencost-read` | 4 | 成本只读 |
| `k8s-admin` | 1 | K8s 管理 |

### 2.4 "消除 duplicate tool 冲突"的验证状态

架构图声称网关会"消除 duplicate tool 冲突"，Discussion 13 也提到 ToolRouter 前缀最长匹配与去重。实证侧只能确认：

- 有 16 个虚拟工具组映射到 9 个物理上游，确实存在"多组共享上游"的场景（如 github-read/ops/admin/all）
- 有配置缓存与 last-good 回退机制
- **没有直接证据**证明运行时真的做了重名工具消歧（例如 `tools/list` 去重结果未抓取）

因此这条能力标记为"设计存在、实现未验证"。

---

## 三、四元组工具组实证

`RemoteMCPServer` CR 状态（2026-11-30）：

| 工具组 | ACCEPTED | URL | 说明 |
| :--- | :--- | :--- | :--- |
| `mcp-proxy-k8s-read` | ✅ True | `agentstage-mcp-gateway:3000/mcp/k8s-read` | 只读 K8s 拓扑/日志/事件 |
| `mcp-proxy-kagent-tool` | ✅ True | `.../mcp/kagent-tool` | 监控指标与灰度发布 |
| `mcp-proxy-k8sgpt-read` | ✅ True | `.../mcp/k8sgpt-read` | AI 异常聚类 |
| `mcp-proxy-github-ops` | ✅ True | `.../mcp/github-ops` | GitOps 与审批 |
| `kagent-api`（图外但关键） | ❌ **False** | `kagent-controller:8083/mcp` | `initialize: Unauthorized`，DiscoveryFailed |

相关 Pod 状态：

```text
agentstage-mcp-gateway-6d6b8ddb9c-6l56d   1/1  Running  0 restarts   4d22h
k8sgpt-mcp-server-694c6f4845-wlccs        1/1  Running  0 restarts   27d
github-mcp-server-77b9996555-tjh26        1/1  Running  24 restarts  27d（16d 前）
finops-mcp-server-7b558cf8d9-9fr6d        1/1  Running  0 restarts   25d
opencost-mcp-server-65d6f5d8cf-xd8nw      1/1  Running  0 restarts   26d
```

### 3.1 `mcp-proxy-k8s-read`

- 策略库登记 9 个工具；Guardian AgentTemplate 绑定其中 8 个：`k8s_get_resources`、`k8s_describe_resource`、`k8s_get_resource_yaml`、`k8s_get_pod_logs`、`k8s_get_events`、`k8s_check_service_connectivity`、`k8s_get_cluster_configuration`、`k8s_get_available_api_resources`
- 架构图只画了 5 个，实际更全
- ACCEPTED=True，工具链可用

### 3.2 `mcp-proxy-kagent-tool`

- 策略库登记 **126** 个工具；Guardian 只绑定 5 个：`prometheus_promql_tool`、`prometheus_query_tool`、`prometheus_query_range_tool`、`argo_rollouts_list`、`argo_check_plugin_logs`
- 这是"大工具集按 Agent 切片"的典型实践，符合 Discussion 13 的 Tool Group 模型
- ACCEPTED=True

### 3.3 `mcp-proxy-k8sgpt-read`

- 策略库登记 10 个工具；Guardian 绑定 9 个：`analyze`、`cluster-info`、`get-logs`、`get-resource`、`list-events`、`list-filters`、`list-integrations`、`list-namespaces`、`list-resources`
- 下游 Pod `k8sgpt-mcp-server` 27 天 0 重启，稳定
- ACCEPTED=True

### 3.4 `mcp-proxy-github-ops`

- 策略库登记 11 个工具；Guardian AgentTemplate 绑定 12 个（含 `github_delete_file`、`github_issue_write`、`github_merge_pull_request`、`agentstage_approval_result` 等）——**绑定数大于策略库登记数，存在清单漂移**
- 高危工具走 HITL：`proxy_approvals` 中有 `github_delete_file` 的 APPROVED+EXECUTED 记录（Discussion 21）
- 下游 `github-mcp-server` 有 24 次重启（16 天前），需关注

### 3.5 缺口：`kagent-api`

虽然不在架构图的"四元组"里，但 `RemoteMCPServer/kagent-api` 的 `Accepted=False`（`initialize: Unauthorized`）意味着 Guardian 少了一条直接查询 Kagent 控制面的通道；Discussion 19/22 中提到的"kagent-api MCP 401"即指这里。

---

## 四、Layer 4 与 PEP/HITL 的关系

```text
Agent 工具意图
   └─> gateway:3000/mcp/{group}
         ├─ Session Token 验签
         ├─ ToolRouter 前缀匹配 -> ServerConfig
         ├─ PolicyEngine: 工具白名单 + ParamPolicy(owner/repo/ns)
         ├─ 审批档位判定 (none/self/cross) -> proxy_approvals + HMAC
         ├─ CredentialManager 注入 PAT/App Token（Agent 不可见）
         └─ AuditLogger -> audit-service
```

实证确认：ParamPolicy 6 条规则、审批单 3 条（含已执行）、HMAC 签名、审计投递 URL 均存在。因此 Layer 4 是 Layer 2 PEP 的**真实执行层**，也是四层中唯一有完整"请求→策略→审批→执行→审计"闭环证据的一层。

---

## 五、关键发现与风险

| # | 发现 | 影响 |
| :-- | :--- | :--- |
| 1 | 网关端口实际 3000，架构图标 8080 | 文档与实现漂移，排障时易连错端口 |
| 2 | `MCP_TOOL_ACTION_STRICT=0`、`MCP_COVERAGE_ENFORCE=warn` | 写工具严格模式和参数覆盖不足都只告警不阻断，零信任强度低于设计宣称 |
| 3 | `kagent-api` MCP `Accepted=False`（Unauthorized） | 控制面直查通道缺失 |
| 4 | `github-mcp-server` 24 次重启 | GitOps 写入通道稳定性存疑 |
| 5 | Guardian 绑定 12 个 github-ops 工具，策略库只有 11 个 | 清单漂移，可能存在无法执行或被拒的调用 |
| 6 | duplicate tool 消歧未直接验证 | 架构图能力声明缺少实证 |
| 7 | 网关单副本 | 无 HA，网关故障会同时切断所有工具组 |

---

## 六、改造建议

1. **统一端口描述**：把架构图/文档中的 `8080` 改为实际的 `3000`，或把 Service 改为 8080 以对齐设计。
2. **收紧策略**：评估将 `MCP_TOOL_ACTION_STRICT` 设为 `1`、`MCP_COVERAGE_ENFORCE` 设为 `block`，并对 Guardian 这类只读 Agent 强制生效。
3. **修复 `kagent-api` 鉴权**：恢复 Accepted=True，补齐控制面直查能力。
4. **核对工具清单**：以策略库为准，修正 Guardian AgentTemplate 中多出的 github-ops 工具绑定。
5. **补 HA**：至少 2 副本 + PDB，避免单点网关故障。
6. **补去重验证**：抓取 `tools/list` 结果，确认 16 组之间重名工具确实被消歧。
7. **关注 GitHub MCP 稳定性**：查明 24 次重启原因（16d 前），避免自愈 PR 链路中断。

> **一句话总结**：Layer 4 是四层中唯一"真干活"的一层——网关、策略库、审批、审计都在运行；但它的严格模式是关的、端口标错了、还缺一条 `kagent-api` 通道，所以"企业级零信任"目前是**强能力 + 软配置**的组合。

---

## 七、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 4）
- 深度讨论：`docs/discussions/13-INTEGRATING_AGENTSTAGE_MCP_PROXY_GATEWAY_POLICY_AND_HITL_GOVERNANCE.md`
- 治理门禁实证：`docs/discussions/21-GOVERNANCE_AND_SECURITY_ENCLOSURE_LAYER_HOLISTIC_ANALYSIS.md`
- 认知引擎实证：`docs/discussions/22-AGENT_CORE_DECISION_ENGINE_HOLISTIC_ANALYSIS.md`
- 实机核查命令（只读）：
  ```bash
  kubectl get deployment -n kagent agentstage-mcp-gateway -o yaml
  kubectl get remotemcpserver -A
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d agentstage \
    -c "SELECT toolgroup_name, count(*) FROM mcp_policy.mcp_tools GROUP BY 1 ORDER BY 2 DESC"
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d agentstage \
    -c "SELECT count(*) FROM mcp_policy.mcp_upstreams"
  ```
