# 17 - 日终账本归档模块 (Ledger Archiver) 架构剖析、GitHub App 签名链路与数据真实性缺口

> **导读与摘要**：
> 本文针对架构图 `kagent-guardian-architecture.drawio` 中「触发与周期调度层」的 **日终账本归档 (Archiver) / `kagent-guardian-ledger-archiver`** 模块进行专项解读，并结合生产集群实机核查，回答：
> 1. **这个模块做什么？** —— 每天 UTC 23:55 由 CronJob 拉起，用 GitHub App 私钥签名换取短期 Token，把当日巡检健康账本写入 `SDB-DevOps/KagentGuardian` 的 `docs/patrol-reports/`。
> 2. **"自动签名归档"具体怎么实现？** —— RS256 签名 JWT → App Installation Token → GitHub Contents API PUT，全程无人工参与、无长期 PAT。
> 3. **账本里的健康分可信吗？** —— **实证发现：当前脚本没有连接任何遥测数据源，`100 / 100 HEALTHY` 是硬编码常量**。这是本模块最大的架构缺口，必须显式记录，避免把绿色账本误当作真实健康证明。

---

## 一、模块定位 (Executive Summary)

| 维度 | 结论 |
| :--- | :--- |
| 架构图位置 | **Layer 1 触发与周期调度层**，与 Sentinel、Session GC、Alertmanager 并列 |
| 时序图位置 | 主流程一「阶梯短路混合巡检流」的**绿色路径终点**（`docs/patrol-reports/` 日终归档结束） |
| 物理载体 | `CronJob/kagent-guardian-ledger-archiver`，命名空间 `kagent` |
| 声明来源 | `deploy/guardian/ledger-cronjob.yaml`（ConfigMap `kagent-guardian-ledger-script` + CronJob） |
| 核心职责 | 把当日巡检结论以 Markdown 形式归档到 GitHub，形成可追溯、可审计的"永久健康体检历史" |
| 运行成本 | 约 21 秒 / 天，资源 request `50m CPU / 128Mi`，limit `300m CPU / 256Mi`，不消耗 LLM Token |

---

## 二、Kubernetes 声明与运行时参数

| 字段 | 实际值 | 说明 |
| :--- | :--- | :--- |
| `schedule` | `55 23 * * *` | 每天 UTC 23:55 执行（与架构图、Discussion 15 描述一致） |
| `concurrencyPolicy` | `Forbid` | 前一日的归档未结束时不允许并发启动，避免重复写同一文件 |
| `activeDeadlineSeconds` | `300` | 5 分钟硬性超时，防止 hung 住 |
| `successfulJobsHistoryLimit` | `3` | 只保留最近 3 次成功 Job |
| `failedJobsHistoryLimit` | `3` | 只保留最近 3 次失败 Job |
| `image` | `python:3.11-slim` | 轻量容器，启动后 `pip install pyjwt cryptography requests` |
| `restartPolicy` | `OnFailure` | 失败自动重试 |
| `serviceAccountName` | `kagent-guardian-sa` | 绑定最小权限 SA |
| 卷 | ConfigMap `kagent-guardian-ledger-script` 挂载到 `/app` | 脚本以 ConfigMap 形式下发，便于 GitOps 修改 |
| 环境变量 | `GITHUB_APP_ID`、`GITHUB_APP_INSTALLATION_ID`、`GITHUB_APP_PRIVATE_KEY` | 来自 Secret `github-app-credentials`，私钥不落盘明文 |

---

## 三、GitHub App 自动签名与令牌链路

脚本 `deploy/guardian/ledger-cronjob.yaml` 中的 `archiver.py` 实现了"自动签名"的完整四步：

1. **对齐 GitHub 服务器时间**：请求 `https://api.github.com`，读取响应头 `Date`，用 `parsedate_to_datetime` 解析为 Unix 时间戳。这一步避免容器时钟漂移导致 JWT 被拒。
2. **构造短时效 JWT**：
   ```python
   payload = {'iat': now - 60, 'exp': now + 540, 'iss': app_id}
   jwt_token = jwt.encode(payload, priv_key, algorithm='RS256')
   ```
   `iat` 回退 60 秒容忍时钟差，`exp` 仅 10 分钟后过期（600s 窗口，实际 540s），签名算法 RS256，私钥从 Secret 注入。
3. **换取 Installation Token**：
   ```python
   POST https://api.github.com/app/installations/{inst_id}/access_tokens
   Authorization: Bearer <jwt_token>
   ```
   成功返回 `201` 与短期 `token`；失败则打印错误并 `sys.exit(1)`。
4. **使用 Token 调用 Contents API**：后续 GET/PUT 均带 `Authorization: token <token>`。

**安全设计价值**：不存放长期 Personal Access Token；每次归档使用一次性、9 分钟有效的 Installation Token；写入身份是 GitHub App（`sdb-devops-agent[bot]`），可在 GitHub Audit Log 中精确追溯。

---

## 四、账本写入 GitHub 的流程

1. 以 UTC 生成 `today_str = YYYY-MM-DD` 与 `ym_str = YYYY-MM`
2. 目标路径：`docs/patrol-reports/{ym_str}/patrol-{today_str}.md`
3. **幂等更新**：先 `GET /repos/{repo}/contents/{path}` 取回已有文件的 `sha`，存在则带入 PUT 请求，保证同一天重复执行是"更新"而非"冲突"
4. **提交内容**：Base64 编码正文，PUT 参数：
   ```python
   {
     'message': f'docs(ledger): archive daily patrol report for {today_str}',
     'content': base64.b64encode(report_content.encode('utf-8')).decode('utf-8'),
     'branch': 'main',
     'sha': sha,  # 仅当文件已存在
   }
   ```
5. 返回 `200/201` 视为成功并打印日志；其他状态码打印错误并退出

⚠️ **与设计文档的偏差**：`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` 第 4.6 节描述的是"生成 Daily Ledger PR，等待 SRE 人工 Merge 后生效"；但当前实现是**直接 PUT 到 `main`**，没有 PR、没有 HITL 审批门禁。架构图与 Discussion 15 描述的是"写入账本"，这一点与实现一致，但与 LLD 的 PR 流程不一致，属于需要澄清的治理漂移。

---

## 五、账本文档结构

实际写入的 Markdown 固定为 12 行模板（仅归档时间与日期动态变化）：

```markdown
# 🟢 Kagent 平台巡检健康日终账本 (YYYY-MM-DD)

- **归档时间**: YYYY-MM-DD HH:MM:SS UTC
- **巡检模式**: L1-L4 阶梯巡检 (Sentinel Zero-Token Baselining & Guardian v2.0)
- **基线综合得分**: 100 / 100 (HEALTHY)
- **核心组件状态**:
  - Node 节点状态: PASS (0 NotReady)
  - 流量网关 (atenet-router): PASS (1/1 Running, 0 5xx)
  - 计算工作池 (kagent-default WorkerPool): PASS (CFS 节流率 < 5%, 0 Restarts)
  - 控制面与持久化 (kagent-controller / kagent-postgresql): PASS (调谐正常, DB 无慢查积压)
  - Substrate 黄金快照 (Golden Snapshot): READY (v2.0.0 预编译快照就绪)
- **GitOps 账本**: 本日巡检无黄色/红色报警，平台基线平稳，未触发自愈 PR。
```

---

## 六、生产集群实证

以下来自 2026-11-30 对集群的只读核查：

**CronJob 状态**

```text
schedule: 55 23 * * *
lastScheduleTime:   2026-11-29T23:55:00Z
lastSuccessfulTime: 2026-11-29T23:55:21Z
suspend: false
```

**最近 3 次 Job**

```text
kagent-guardian-ledger-archiver-29930395   Complete  1/1  21s
kagent-guardian-ledger-archiver-29931835   Complete  1/1  21s
kagent-guardian-ledger-archiver-29933275   Complete  1/1  21s
```

**最近一次 Job 日志**

```text
[LEDGER] Authenticating via GitHub App...
[LEDGER] Successfully archived daily ledger report to
         docs/patrol-reports/2026-11/patrol-2026-11-29.md (Status: 201)
```

结论：调度、鉴权、写库链路**工作正常**，账本文件确实每天被写入 GitHub。

---

## 七、关键发现：健康分数是硬编码，缺乏数据源

这是本模块当前最严重的问题。逐行审阅 `archiver.py` 第 46–60 行可见：

```python
report_lines = [
    f"# 🟢 Kagent 平台巡检健康日终账本 ({today_str})",
    ...
    "- **基线综合得分**: 100 / 100 (HEALTHY)",
    "  - Node 节点状态: PASS (0 NotReady)",
    "  - 计算工作池 ...: PASS (CFS 节流率 < 5%, 0 Restarts)",
    ...
]
report_content = "\n".join(report_lines)
```

**脚本没有执行任何下列动作**：

- 没有查询 Prometheus / CFS 节流指标
- 没有调用 `kubectl` 或 Kubernetes API 读取 Node / Pod / Restart 状态
- 没有读取 Sentinel Job 的打分日志或退出码
- 没有调用任何 MCP 工具或 Agent
- 没有读取当天 GitHub Issue / PR 状态

也就是说，`100/100 HEALTHY`、`0 Restarts`、`CFS < 5%` 全部是**字面量常量**；归档时间之外的所有"健康结论"都是模板，与真实平台状态无关。

### 与实测事实的冲突

2026-11-30 对同一集群的只读巡检结果：

| 账本声称 | 实测 |
| :--- | :--- |
| 基线 100/100 HEALTHY | 节点 CPU 81%、内存 72%、load 5.7–7.0 |
| 0 Restarts | `opencost` 603 次重启、argocd 95 次、logstash 58 次（exit 137）等 |
| 控制面 PASS、无慢查积压 | controller 持续报 Substrate Actor `CRASHED` / `RESUMING` 生命周期错误 |
| 网关与工具链正常 | `RemoteMCPServer/kagent-api` `Accepted=False`（initialize `Unauthorized`） |
| 无黄色/红色报警 | Logstash 因 `elasticsearch` 无法解析持续失败；OpenCost GCP provider panic |

### 与设计原则的冲突

架构图主流程二明确写着：

> **Fail-Closed 降级，绝对严禁凭空伪造/猜测假指标**

而 Archiver 当前行为是 **取不到数据也默认满分绿色**，方向恰好相反。

---

## 八、与 Sentinel / Web UI 的协同关系（设计意图 vs 现状）

设计意图：

```text
Sentinel (每15分钟, 0 Token, L1-L3 打分)
    └─ ≥85 分绿色路径 ──> Archiver (23:55) 汇总当日真实数据 ──> GitHub 日终账本
                      └─ <85 分红色路径 ──> Agent 深度诊断 ──> Issue/PR ──> ArgoCD
Web UI (随时) ──> 交互式下钻 / 审批
```

现状缺口：

- Sentinel 与 Archiver 之间**没有任何数据交接**（无 ConfigMap 状态写入、无 GitHub Issue/评论汇总、无共享存储）
- Archiver 不消费 Sentinel 的打分结果，也不查询任何遥测源
- 因此"日终账本"目前只是**每天生成一个格式正确的空壳文件**，无法作为审计证据或健康证明

---

## 九、结论与改造建议

1. **明确定性**：Archiver 是"GitHub 写入器 + 签名令牌工具链"，**不是"健康数据采集器"**；它的自动化能力是真，账本内容的真实性是假。
2. **优先补数据源**（按改造成本从低到高）：
   - 让 Sentinel 每次巡检把打分与 evidence 写入一个固定 ConfigMap / Secret / SQLite 或 GitHub Issue 评论，Archiver 在 23:55 汇总当日记录生成真实账本
   - 或让 Archiver 直接查询 Prometheus + K8s API，按 L1–L4 规则重新计算分数
   - 或复用 Guardian Agent 的 MCP 工具链，由 Agent 生成结构化 JSON，Archiver 只负责渲染与提交
3. **恢复 Fail-Closed**：当数据源不可用或数据缺失时，账本应写 `UNKNOWN / MISSING` 并降低分数，而不是默认 `100/100`。
4. **决定是否需要 HITL**：若遵循 LLD 的 Daily Ledger PR 设计，应把直接 PUT `main` 改为"提交分支 + PR，SRE 审批后合并"；若接受 bot 直写，则应更新 LLD 与 Discussion 15 的描述以消除文档漂移。
5. **扩大 Sentinel 判定维度**：当前 Sentinel 只看 Node Ready、`kagent` 命名空间当前 Pod phase、`kagent-postgresql`；无法发现跨命名空间的高重启次数、MCP `Accepted=False` 等问题，导致所有天都判定绿色。

> **一句话总结**：Archiver 的"自动签名 + GitHub 归档"工程实现是可靠且可审计的；但它归档的是一份**硬编码的绿色模板**，而不是平台真实健康数据。在补齐数据源之前，不应把 `docs/patrol-reports/` 当作巡检结论的可信证据。

---

## 十、参考文献与实证路径

- 架构图：`docs/design/kagent-guardian-architecture.drawio`（第 1 页 Layer 1 / 第 2 页 Green Path）
- 部署清单：`deploy/guardian/ledger-cronjob.yaml`
- 相关讨论：`docs/discussions/15-SENTINEL_PATROL_EXECUTION_AND_RESULT_VISIBILITY.md`
- 设计文档：`docs/design/03-OPERATIONS_GUARDIAN_LOW_LEVEL_DESIGN.md` §4.6
- 线上账本样例：`docs/patrol-reports/2026-11/patrol-2026-11-{23..29}.md`
- 实机核查命令：
  ```bash
  kubectl get cronjob -n kagent kagent-guardian-ledger-archiver -o yaml
  kubectl get jobs -n kagent -l app.kubernetes.io/name=kagent-guardian-ledger-archiver
  kubectl logs -n kagent job/kagent-guardian-ledger-archiver-<id>
  ```
