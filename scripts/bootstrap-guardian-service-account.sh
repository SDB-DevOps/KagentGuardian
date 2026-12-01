#!/usr/bin/env bash
# 幂等引导：为 Guardian Sentinel 建立 agentstage 服务主体。
# 密钥只存在于集群 Secret 中，不写入 Git。任何时候重跑都会用 Secret 中的明文同步 DB 哈希。
# 依赖：kubectl/sudo k3s kubectl、openssl、集群内 agentstage-backend 与 postgresql。
set -euo pipefail

K="${K:-sudo k3s kubectl}"
SA_USER='u-svc-guardian-sentinel'
SA_CLIENT='sa-guardian-sentinel'
SECRET_NAME='guardian-service-account'

if ! $K get secret "$SECRET_NAME" -n kagent >/dev/null 2>&1; then
  SECRET=$(openssl rand -hex 32)
  $K create secret generic "$SECRET_NAME" -n kagent \
    --from-literal=client_id="$SA_CLIENT" \
    --from-literal=client_secret="$SECRET"
  echo "[SA] secret created"
else
  echo "[SA] secret already exists; synchronizing hash"
fi

SEC=$($K get secret "$SECRET_NAME" -n kagent -o jsonpath='{.data.client_secret}' | base64 -d)
HASH=$($K exec -n kagent deploy/agentstage-backend -i -- \
  sh -c 'python3 -c "import sys; sys.path.insert(0, \"/app\"); from app.core.passwords import hash_password; print(hash_password(sys.argv[1]))" "$1"' \
  sh "$SEC")

$K exec -n kagent deployment/kagent-postgresql -i -- \
  psql -U kagent -d agentstage -v ON_ERROR_STOP=1 -v hash="$HASH" <<'SQL'
INSERT INTO public.users (id, username, display_name, password_hash, source, status, type, default_project_id, created_at, updated_at)
VALUES ('u-svc-guardian-sentinel', 'svc-guardian-sentinel', 'Guardian Sentinel', :'hash', 'SERVICE', 'active', 'service', 'proj-agentstage-poc', now(), now())
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.service_account_secrets
  (client_id, user_id, secret_hash, ttl_seconds, enabled, description, created_by, created_at, updated_at)
VALUES ('sa-guardian-sentinel', 'u-svc-guardian-sentinel', :'hash', 900, true,
        'guardian programmatic wakeup', 'guardian-bootstrap', now(), now())
ON CONFLICT (client_id) DO UPDATE
SET secret_hash = EXCLUDED.secret_hash, updated_at = now();

INSERT INTO public.user_role_bindings
  (user_id, role_id, request_id, granted_by, grant_reason, status, revoked_by, revoke_reason, created_at, updated_at)
SELECT 'u-svc-guardian-sentinel', r.id, 'guardian-bootstrap', 'guardian-bootstrap',
       'programmatic wakeup', 'active', '', '', now(), now()
FROM public.roles r
WHERE r.id IN ('agentstage.reader', 'agentstage-poc.engineer')
AND NOT EXISTS (
  SELECT 1 FROM public.user_role_bindings b
  WHERE b.user_id = 'u-svc-guardian-sentinel' AND b.role_id = r.id AND b.status = 'active'
);
SQL

unset SEC HASH SECRET
echo '[SA] bootstrap complete'
