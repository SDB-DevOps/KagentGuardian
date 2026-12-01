#!/usr/bin/env bash
# 只读采集当前集群基线，输出 JSON 到 docs/patrol-reports/baseline/。
# 不修改任何集群资源；需要 kubectl / sudo k3s kubectl 权限。
set -uo pipefail

K="${K:-sudo k3s kubectl}"
OUT="${OUT:-docs/patrol-reports/baseline/$(date -u +%Y-%m-%dT%H%M%SZ)-baseline.json}"
mkdir -p "$(dirname "$OUT")"

psql_q() {
  $K exec -n kagent deploy/kagent-postgresql -- psql -U kagent -t -A -d "$1" -c "$2" 2>/dev/null | tr -d '\r'
}

lease_holder=$($K get lease kagent-guardian-lock -n kagent -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true)
sentinel_last=$($K get cronjob kagent-guardian-sentinel -n kagent -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null || true)
ledger_last=$($K get cronjob kagent-guardian-ledger-archiver -n kagent -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null || true)
gc_last=$($K get cronjob kagent-guardian-session-gc -n kagent -o jsonpath='{.status.lastSuccessfulTime}' 2>/dev/null || true)
mcp_unaccepted=$($K get remotemcpserver -n kagent -o json 2>/dev/null | jq '[.items[] | select(any(.status.conditions[]?; .type=="Accepted" and .status!="True"))] | length' 2>/dev/null || echo 0)
session_rows=$(psql_q kagent 'SELECT count(1) FROM kagent.session')
session_event_rows=$(psql_q kagent 'SELECT count(1) FROM kagent.session_task_event')
agentstage_metadata_rows=$(psql_q agentstage 'SELECT count(1) FROM public.session_metadata')
ledger_hardcoded_lines=$(grep -c '100 / 100 (HEALTHY)' deploy/guardian/ledger-cronjob.yaml 2>/dev/null || echo 0)

{
  printf '{\n'
  printf '  "captured_at": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '  "sentinel_last_success": "%s",\n' "$sentinel_last"
  printf '  "ledger_last_success": "%s",\n' "$ledger_last"
  printf '  "gc_last_success": "%s",\n' "$gc_last"
  printf '  "lease_holder": "%s",\n' "${lease_holder:-null}"
  printf '  "mcp_unaccepted": %s,\n' "$mcp_unaccepted"
  printf '  "session_rows": %s,\n' "$session_rows"
  printf '  "session_event_rows": %s,\n' "$session_event_rows"
  printf '  "agentstage_metadata_rows": %s,\n' "$agentstage_metadata_rows"
  printf '  "ledger_hardcoded_lines": %s\n' "$ledger_hardcoded_lines"
  printf '}\n'
} > "$OUT"

echo "[BASELINE] written to $OUT"
