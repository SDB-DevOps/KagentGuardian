# 22 - 核心智能体认知与决策引擎 (Agent Core Decision Engine) 总体剖析：L1-L4 / 双因子 / 事实三态 / 双模输出

> **导读与摘要**：
> 本文对应架构图 `kagent-guardian-architecture.drawio` 第 1 页的 **Layer 3：核心智能体认知与决策引擎 (`kagent-guardian-agent`)**，涵盖图中四个模块：
> 1. **L1-L4 阶梯巡检 SOP 推理机**
> 2. **CFS 算力与冷启动双因子决策树**
> 3. **证据第一与事实三态分类器**（CONFIRMED / SUSPECTED / UNKNOWN）
> 4. **双模结构化输出格式化器**（极简健康卡片 / 深度根因报告）
>
> **核心结论**：Layer 3 与前两层不同——它的四个模块**主要以 System Prompt + SKILL.md 文本形式存在**，不是独立微服务。实证发现：
> - **L1-L4 SOP 与双因子决策树**：在部署 Prompt 和 Skill 中确实写明了阈值与 PromQL，属于"提示词级实现"；
> - **事实三态分类器**：设计文档反复强调，但**部署 Prompt 与 Skill 中都没有这三个标签**，真实会话里也几乎不出现 `SUSPECTED`，属于未落地；
> - **双模输出**：Prompt/Skill 定义了绿色摘要与红色深度报告两套模板，但当前"绿色输出"实际上被 Archiver 的**硬编码满分模板**替代，Agent 自己的双模渲染链未得到真实数据支撑。

---

## 一、Layer 3 在整体架构中的位置

```text
Layer 1 (触发) ──> Layer 2 (门禁) ──> Layer 3 (认知) ──> Layer 4 (MCP 工具) ──> Layer 5 (底座)
                                       ↑
                          System Prompt (ConfigMap) + SKILL.md
```

Layer 3 的"程序"不是代码，而是：

- **AgentTemplate**：`kagent-guardian-template` 绑定 `modelConfig: default-model-config`、`systemPromptFrom: kagent-guardian-prompts/kagent-guardian-prompt`，并挂载 4 个 MCP proxy 的工具清单
- **System Prompt ConfigMap**：`kagent-guardian-prompts`，17 天未被更新
- **Skill 文件**：仓库 `skills/kagent-guardian/SKILL.md`（LLM 按需加载的知识/规程）

因此这四个模块的有效性 = Prompt/Skill 文本质量 × 工具链可用性 × 输入数据真实性。

---

## 二、四大模块状态总览

| 模块 | 设计承诺 | 实际载体 / 证据 | 状态 |
| :--- | :--- | :--- | :--- |
| **L1-L4 SOP 推理机** | 四层分层体检、加权评分、逐级下钻 | Prompt §三明确 L1–L4 阈值；Skill §2 有分层表格；但 Sentinel 只实现 L1–L3 窄检查，Agent 的 L4 依赖 MCP 与快照（部分不可用） | ⚠️ 提示词级实现 |
| **CFS 双因子决策树** | CFS 节流比 >20% 与冷启动 >3.5s 双因子归因 | Skill §3 给出完整 PromQL 与判定矩阵；Prompt 双模输出要求"双因子根因推导"；真实集群审计服务 CPU 节流 43.32% 且告警 active | ⚠️ 已定义，缺实证输出 |
| **事实三态分类器** | CONFIRMED / SUSPECTED / UNKNOWN 杜绝幻觉 | 设计文档（HLD §2、LLD §5、Doc04 §三）明确三态；**部署 Prompt 无这三个标签，Skill 也无**；会话事件扫描 `SUSPECTED` 计数 0 | ❌ 未落地 |
| **双模输出格式化器** | 极简绿色卡片 / 深度红色报告 | Prompt §四与 Skill §5 定义模板 A/B；但 Archiver 每天写入的是硬编码绿色账本，Agent 自己的渲染未被证实 | ⚠️ 模板存在 / 输出造假 |

---

## 三、模块一：L1-L4 阶梯巡检 SOP 推理机

### 3.1 部署 Prompt 中的定义

`kagent-guardian-prompts` 第 30–35 行：

```text
## 三、阶梯短路巡检 SOP 与基线裁决 (L1-L4 Tiered Pipeline)
1. L1 基础设施层: 节点状态 Ready、CPU/Memory 申请水位 <= 80%
2. L2 运行时与网关: atenet-router 健康、kagent-default WorkerPod、重启计数、CFS 节流率 > 20%
3. L3 控制面与持久化: kagent-controller 调谐未决任务、kagent-postgresql 连接池与事务
4. L4 端到端合成业务探针: 冷启动耗时 <= 3.5s、Golden Snapshot (GoldenSnapshotReady: True)
```

Skill §2 进一步给出每层的观测手段与判定表（如 L2 的 `mcp-proxy-kagent-tool` pods / CFS throttled ratio）。

### 3.2 与 Sentinel 的分工

设计上 Sentinel 只做 L1–L3 低成本短路，L4 由 Agent 合成探针执行。实际：

- Sentinel 脚本确实只做 node Ready / `kagent` 命名空间 Pod phase / PG 状态三项（详见 Discussion 15/20）
- Agent 的 L4 依赖 Substrate 快照与冷启动指标，但 Layer 2 实证显示 Actor 状态机卡死、`GoldenSnapshotReady` 门禁不可证（详见 Discussion 21）
- AgentTemplate 挂载的 4 个 MCP proxy 中，`kagent-api` `Accepted=False`（Unauthorized），工具链不完整

### 3.3 结论

L1-L4 SOP 在**文本层面完整存在**，但执行链的输入端（Sentinel 数据不传给 Agent）、工具端（MCP 401）、运行时端（Actor 卡死）三处断裂，因此 Agent 无法真正跑完一次可信的 L1-L4。

---

## 四、模块二：CFS 算力与冷启动双因子决策树

### 4.1 Skill 中的实现

`skills/kagent-guardian/SKILL.md` §3 给出完整 PromQL 与矩阵：

```promql
sum(rate(container_cpu_cfs_throttled_periods_total{namespace="kagent"}[5m])) by (pod)
/
sum(rate(container_cpu_cfs_periods_total{namespace="kagent"}[5m])) by (pod) * 100
```

判定示例：

- CFS 节流率 > 20% 且冷启动 > 3.5s → Worker CPU 配额瓶颈
- CFS ≤ 20% 但冷启动 > 5s → 沙箱初始化/快照未命中问题
- Exit Code 1/2 → CrashLoop；137 → OOM/SIGKILL

Prompt 的红色输出模板也明确要求输出"双因子根因推导（CFS 节流率 + 唤醒超时）"。

### 4.2 真实集群是否具备输入数据

有：

- Alertmanager 中存在 active 告警 `CPUThrottlingHigh`：`agentstage-audit-service` 节流 **43.32%**（自 11-18 起，被 `null` 接收器静默）
- 节点 CPU 81%、多个 Pod 重启数百次

缺：

- 没有证据表明 Guardian Agent 的消费这些指标并输出过双因子结论
- 会话事件扫描中未找到可确认的"CFS 双因子判定结果"文本

### 4.3 结论

双因子决策树是**写得最完整的认知模块**，但它依赖的指标虽然存在，却因为告警静默、Lease 空置、Sentinel 不唤醒，没有被自动送到 Agent 面前。

---

## 五、模块三：证据第一与事实三态分类器（未落地）

### 5.1 设计要求

HLD §2、LLD §5、Doc04 §三都明确要求输出分三态：

- `CONFIRMED FACTS`：由工具输出、日志、指标直接佐证
- `SUSPECTED HYPOTHESES`：基于现象的架构推论
- `UNKNOWN / MISSING`：工具无数据时的盲区，严禁脑补

架构图还配有 Fail-Closed 原则："绝对严禁凭空伪造/猜测假指标"。

### 5.2 部署文本中缺失

对 `kagent-guardian-prompts` 的全文关键词检查：

```text
CONFIRMED        : 0
SUSPECTED        : 0
UNKNOWN / MISSING: 0
事实三态          : 0
```

但同一 Prompt 中有：

```text
L1-L4: 1 处
CFS: 3 处
HITL: 2 处
No Hot-Patching: 1 处
```

`skills/kagent-guardian/SKILL.md` 的 §5 双模模板中同样没有三态字段，只有"故障现象 / 佐证指标 / 双因子判定 / GitOps 记录"。

### 5.3 真实会话输出

只读扫描 `kagent.session_task_event`（22,845 行）中编码后的文本：

```text
CONFIRMED : 3
SUSPECTED : 0
UNKNOWN   : 286
100/100   : 3
```

`SUSPECTED` 为 0 表明三态输出规范没有被执行；`UNKNOWN` 的出现更可能来自工具错误文本而非分类器标注。

### 5.4 结论

**事实三态分类器在部署配置层面不存在。** 这是 Layer 3 最严重的认知缺口：没有"事实/假设/未知"的强制标签，LLM 就可能在缺少证据时用通用知识补全结论，而这与架构图宣称的"证据第一、杜绝幻觉"直接矛盾。再叠加 Archiver 的硬编码 `100/100`，形成了"无证据却给满分"的双重失真。

---

## 六、模块四：双模结构化输出格式化器

### 6.1 模板定义

Prompt §四：

- 绿色：极简【健康快照摘要】，含综合评分、核心耗时指标、哨兵打分，直接落账
- 黄/红色：详尽【深度根因诊断与 GitOps 自愈报告】，含【故障现象】【双因子根因推导】【GitHub PR 链接与差异】【ArgoCD 状态结单】

Skill §5 给出模板 A（绿色，含 `100/100`、`GoldenSnapshotReady: True`）与模板 B（红色，含分层表格、双因子、HITL、ArgoCD 复测）。

### 6.2 实际输出链路

当前"绿色输出"并非 Agent 渲染，而是 `ledger-cronjob.yaml` 里的 `report_lines` 硬编码常量（详见 Discussion 17）：每天 23:55 直接 PUT 到 GitHub，格式与 Skill 模板 A 高度相似，但内容不来自任何推理。

### 6.3 结论

双模**模板本身设计质量很高**，但它现在是一具"空壳格式"：绿色模式被 Archiver 的静态模板占用，红色模式未见真实产出。真正的 Agent 渲染链由于三态缺失、工具不全、自动唤醒断裂，无法被验证。

---

## 七、四大模块的协同关系（设计 vs 现状）

```text
设计：
Sentinel/Alertmanager 触发 → L1-L4 SOP → 双因子树 → 事实三态分类 → 双模输出 → 账本/Issue/PR

现状：
L1-L4 SOP  ── 文本存在，输入断裂，L4 不可证
双因子树   ── 文本完整，指标存在但未被自动消费
事实三态   ── 部署配置中缺失，会话输出中无 SUSPECTED
双模输出   ── 模板存在，绿色被硬编码账本替代，红色未证实
```

一句话：**Layer 3 有一个写得很好的"大脑剧本"，但剧本没有拿到真实证据，也没有被强制按三态标注输出。**

---

## 八、风险与改造建议

| 优先级 | 问题 | 建议 |
| :--- | :--- | :--- |
| **P0** | 事实三态未在 Prompt/Skill 中落地 | 把 CONFIRMED / SUSPECTED / UNKNOWN 三个强制标签写入部署 Prompt 与 Skill 模板，并作为输出校验规则 |
| **P0** | 账本硬编码 100/100 | Archiver 改为消费 Agent/Sentinel 的真实输出；无数据时写 UNKNOWN 并降分（与 Discussion 17 一致） |
| **P1** | L1-L4 输入断裂 | Sentinel 把打分与 evidence 写到共享事实源；Agent 从该事实源开始推理，而非重新空跑 |
| **P1** | 双因子指标未被消费 | 把 Alertmanager 的 `CPUThrottlingHigh` 等告警通过 Webhook 转成 Agent 输入，配合 Lease 自动唤醒 |
| **P1** | MCP 工具不完整 | 修复 `kagent-api` MCP 的 Unauthorized，恢复 4 个工具组 |
| **P2** | L4 冷启动/快照不可证 | 显式声明 `GoldenSnapshotReady` 门禁并采集冷启动耗时指标 |
| **P2** | Prompt/Skill 版本陈旧 | Prompt ConfigMap 已 17 天未更新，应纳入 GitOps 定期校验 |

> **总原则**：认知引擎的可信度 = 输入真实性 × 工具完整性 × 输出纪律。目前三项都打折，因此即使剧本写得很好，产出的报告也不能作为平台健康证据。

---

## 九、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 3）
- HLD：`docs/design/02-OPERATIONS_GUARDIAN_HIGH_LEVEL_DESIGN.md` §2（事实三态）、§4（融合引擎）
- LLD：`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` §2.1、§5、§7.4
- 部署 Prompt：`deploy/00-prompt-configmap.yaml`
- Skill：`skills/kagent-guardian/SKILL.md` §2（L1-L4）、§3（CFS 决策树）、§5（双模模板）
- 相关实证：Discussion 17（账本造假）、19（告警静默）、21（Lease/Snapshot/PEP）、20/21（层总览）
- 实机核查命令（只读）：
  ```bash
  kubectl get configmap -n kagent kagent-guardian-prompts \
    -o jsonpath='{.data.kagent-guardian-prompt}' | grep -iE 'CONFIRMED|SUSPECTED|UNKNOWN|L1|CFS'
  kubectl get agenttemplate -n kagent kagent-guardian-template -o yaml
  kubectl exec -n kagent deployment/kagent-postgresql -- psql -U kagent -d kagent \
    -c "SELECT count(*) FROM kagent.session_task_event WHERE encode(data,'escape') LIKE '%SUSPECTED%'"
  ```
