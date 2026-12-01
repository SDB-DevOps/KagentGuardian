#!/usr/bin/env bash
# 只读：记录 Guardian Agent 的就绪状态与实际运行次数/最后运行时间。
# 2026-11-30 基线：ready=True，3 会话/3 任务全 COMPLETED，last=2026-11-24T06:59:40Z。
set -uo pipefail

K="${K:-sudo k3s kubectl}"
PSQL="$K exec -n kagent deploy/kagent-postgresql -- psql -U kagent -t -A"

READY=$($K get agent kagent-guardian-agent -n kagent \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
READY_MSG=$($K get agent kagent-guardian-agent -n kagent \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null || true)
UIDS=$($PSQL -d substrate -c \
  "SELECT string_agg(quote_literal(uid), ',') FROM substrate.actors WHERE encode(proto,'escape') LIKE '%kagent-guardian-agent%'" \
  2>/dev/null | tr -d '\r')

echo "agent_ready=${READY:-UNKNOWN}"
echo "agent_ready_message=${READY_MSG:-}"
echo "agent_session_actors=$($PSQL -d substrate -c \
  "SELECT count(1) FROM substrate.actors WHERE encode(proto,'escape') LIKE '%kagent-guardian-agent%'" 2>/dev/null | tr -d '\r')"
echo "agent_task_stats:"
if [ -n "$UIDS" ]; then
  $PSQL -d kagent -c \
    "SELECT t.state, count(1) AS n, min(t.created_at) AS first, max(t.created_at) AS last
       FROM kagent.session_task t
      WHERE t.history_id IN (SELECT history_id FROM kagent.session WHERE actor_uid IN ($UIDS))
      GROUP BY t.state ORDER BY n DESC" 2>/dev/null
else
  echo "  (no guardian actors found)"
fi

echo 'agent_last_task_at:'
if [ -n "$UIDS" ]; then
  $PSQL -d kagent -t -A -c \
    "SELECT coalesce(to_char(max(t.created_at) AT TIME ZONE 'UTC','YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"'),'NEVER')
       FROM kagent.session_task t
      WHERE t.history_id IN (SELECT history_id FROM kagent.session WHERE actor_uid IN ($UIDS))" 2>/dev/null
fi
