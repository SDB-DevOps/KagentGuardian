#!/usr/bin/env bash
# "假绿"静态门禁：Phase 0 故意失败；Phase 1–3 完成后必须全绿。
set -uo pipefail
fail=0

check_fail() {
  echo "[FAIL] $1"
  fail=1
}

# 1. 禁止账本脚本出现常量满分
if grep -nE '100 ?/ ?100|HEALTHY\)' deploy/guardian/ledger-cronjob.yaml >/dev/null 2>&1; then
  check_fail 'ledger-cronjob.yaml 仍包含硬编码满分模板'
fi

# 2. 禁止在采集失败处使用 || true 掩盖错误
if grep -nE '\|\| true' deploy/guardian/sentinel-cronjob.yaml >/dev/null 2>&1; then
  check_fail 'sentinel-cronjob.yaml 使用 || true 掩盖采集失败'
fi

# 3. 禁止 CronJob 直接写 main
if grep -nE "'branch': 'main'|\"branch\": \"main\"|base.*main.*force" deploy/guardian/ledger-cronjob.yaml >/dev/null 2>&1; then
  check_fail 'ledger 直接写 main，违反 PR 账本要求'
fi

# 4. 真实事实源必须存在
if ! grep -q 'guardian.health_snapshot' deploy/guardian/health-fact/00-schema-job.yaml 2>/dev/null; then
  check_fail '缺少 guardian.health_snapshot 事实源定义'
fi

# 5. 三态契约：优先校验部署 Prompt；若因 golden snapshot worker 容量受限暂缓部署，
#    则校验 Skill 并输出显式 WARN（例外登记在 implement/04）。
for state in CONFIRMED SUSPECTED UNKNOWN; do
  if grep -q "$state" deploy/00-prompt-configmap.yaml 2>/dev/null; then
    continue
  fi
  if grep -q "$state" skills/kagent-guardian/SKILL.md 2>/dev/null; then
    echo "[WARN] 部署 Prompt 缺少事实三态 $state；Skill 已包含，例外见 implement/04"
  else
    check_fail "Prompt 与 Skill 均缺少事实三态 $state"
  fi
done

# 6. 唤醒链路必须存在（Lease + A2A + 服务主体）
grep -q 'SendMessage' deploy/guardian/sentinel-script-configmap.yaml 2>/dev/null || check_fail 'Sentinel 缺少 A2A SendMessage 唤醒'
grep -q 'holderIdentity' deploy/guardian/lease-rbac.yaml 2>/dev/null || check_fail 'Lease 缺少 holderIdentity 管理'

# 7. 文档端口一致性（3000 为实测值）
if grep -rn 'agentstage-mcp-gateway.*:8080' docs/ 2>/dev/null | grep -v 'discussions/25' >/dev/null; then
  echo '[WARN] 文档中仍存在网关 8080 端口描述'
fi

if [ "$fail" -eq 0 ]; then
  echo '[PASS] 所有静态契约通过'
fi
exit "$fail"
