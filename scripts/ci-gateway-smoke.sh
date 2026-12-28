#!/usr/bin/env bash
# =============================================================================
# ci-gateway-smoke.sh - Live PostgREST v18.0 + APISIX 3.21.0 integration smoke
#
# Verifies D21 breaking changes & gateway security contracts against real
# PostgreSQL 19.0, PostgREST v18.0, and APISIX 3.21.0-debian standalone YAML:
#   - Negative 1: v18.0 with PGRST_JWT_ROLE_CLAIM_KEY=".pg_role" panics
#   - Negative 2: v18.0 missing PGRST_DB_COUNT_ALLOWED rejects count=estimated (400 / PGRST130)
#   - Positive 1: $.pg_role + PGRST_DB_COUNT_ALLOWED="exact,estimated" across 3 planes,
#                 --ready healthcheck, and pgrst_schema_cache_last_reload_successful == 1
#   - Positive 2: APISIX 3.21.0 standalone (#END) Prefer count=exact -> count=estimated,
#                 webhook_logto HMAC fail-closed (401/200), rpc_svc_* 403, limit-req 429
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

PG_IMAGE="postgres:19.0@sha256:a3b48114862b375a73475637947e96ac529f8833eb805f85e9b3c7257e5f03e8"
PGRST_IMAGE="postgrest/postgrest:v18.0@sha256:69ce4e101755c94fd8381ba9a1fc69793a1853fb53dc3482a0771da98205dcaa"
APISIX_IMAGE="apache/apisix:3.21.0-debian@sha256:1741a8e1186e5c39ea10e6b4fb3e682534d1705efb8328195de5b41ad0657380"

RUN_ID="omnipg-smoke-$$"
NET_NAME="${RUN_ID}-net"
APISIX_HOST_PORT="${APISIX_SMOKE_PORT:-19080}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/omnipg-smoke.XXXXXX")"
chmod 755 "$WORK_DIR"

CONTAINERS=(
    "${RUN_ID}-pg"
    "${RUN_ID}-pgrst-neg2"
    "${RUN_ID}-pgrst-pub"
    "${RUN_ID}-pgrst-adm"
    "${RUN_ID}-pgrst-svc"
    "${RUN_ID}-apisix"
)

cleanup() {
    for c in "${CONTAINERS[@]}"; do
        docker rm -f "$c" >/dev/null 2>&1 || true
    done
    docker network rm "$NET_NAME" >/dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

for cmd in docker openssl python3 curl; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: missing required CLI: $cmd" >&2; exit 1; }
done

echo "[1/6] Creating isolated Docker network and starting PostgreSQL 19.0..."
USE_FIXED_IPS=1
if ! docker network create --subnet 172.20.0.0/16 "$NET_NAME" >/dev/null 2>&1; then
    echo "  INFO: 172.20.0.0/16 already in use; creating auto-subnet smoke network"
    USE_FIXED_IPS=0
    docker network create "$NET_NAME" >/dev/null
fi

PG_PASS="$(openssl rand -hex 16)"
WEBHOOK_SIGNING_KEY="$(openssl rand -hex 32)"
WEBHOOK_INTERNAL_SECRET="$(openssl rand -hex 24)"

PG_NET_ARGS=(--network "$NET_NAME")
[ "$USE_FIXED_IPS" -eq 1 ] && PG_NET_ARGS+=(--ip 172.20.0.10)
docker run -d --name "${RUN_ID}-pg" \
    "${PG_NET_ARGS[@]}" \
    -e POSTGRES_PASSWORD="$PG_PASS" \
    -e POSTGRES_DB=app_db \
    "$PG_IMAGE" >/dev/null

PG_HOST="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${RUN_ID}-pg")"

for _ in $(seq 1 30); do
    if docker exec -e PGPASSWORD="$PG_PASS" "${RUN_ID}-pg" psql -h 127.0.0.1 -U postgres -d app_db -tAc "SELECT 1" >/dev/null 2>&1; then
        break
    fi
    sleep 1
done
docker exec -e PGPASSWORD="$PG_PASS" "${RUN_ID}-pg" psql -h 127.0.0.1 -U postgres -d app_db -tAc "SELECT 1" >/dev/null

echo "[2/6] Initializing 3-plane roles and smoke schema in PostgreSQL..."
docker exec -i -e WEBHOOK_INTERNAL_SECRET="$WEBHOOK_INTERNAL_SECRET" -e PG_PASS="$PG_PASS" "${RUN_ID}-pg" \
    psql -U postgres -d app_db -v ON_ERROR_STOP=1 -v wh_secret="$WEBHOOK_INTERNAL_SECRET" -v pw="$PG_PASS" <<'SQL'
CREATE ROLE web_anon NOLOGIN;
CREATE ROLE role_member NOLOGIN;
CREATE ROLE role_admin NOLOGIN;
CREATE ROLE role_files_service NOLOGIN;

CREATE USER authenticator_public WITH NOINHERIT LOGIN PASSWORD :'pw';
CREATE USER authenticator_admin WITH NOINHERIT LOGIN PASSWORD :'pw';
CREATE USER authenticator_service WITH NOINHERIT LOGIN PASSWORD :'pw';

GRANT web_anon, role_member TO authenticator_public;
GRANT role_admin TO authenticator_admin;
GRANT role_files_service TO authenticator_service;

CREATE SCHEMA IF NOT EXISTS ext;
CREATE SCHEMA IF NOT EXISTS api_v1_platform;

GRANT USAGE ON SCHEMA api_v1_platform, ext TO web_anon, role_member, role_admin, role_files_service;

SELECT set_config('app.webhook_internal_secret', :'wh_secret', false);
ALTER DATABASE app_db SET app.webhook_internal_secret = :'wh_secret';

CREATE TABLE api_v1_platform.items (
    id int PRIMARY KEY,
    label text NOT NULL
);
INSERT INTO api_v1_platform.items (id, label)
SELECT g, 'item_' || g FROM generate_series(1, 25) AS g;
GRANT SELECT ON api_v1_platform.items TO web_anon, role_member, role_admin, role_files_service;

CREATE OR REPLACE FUNCTION api_v1_platform.whoami()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    SELECT jsonb_build_object(
        'current_user', current_user,
        'sub', current_setting('request.jwt.claims', true)::jsonb ->> 'sub'
    );
$$;
GRANT EXECUTE ON FUNCTION api_v1_platform.whoami() TO web_anon, role_member, role_admin, role_files_service;

CREATE OR REPLACE FUNCTION api_v1_platform.webhook_logto(jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    hdr text;
    expected text;
BEGIN
    hdr := coalesce(current_setting('request.headers', true)::jsonb ->> 'x-webhook-verified', '');
    expected := coalesce(current_setting('app.webhook_internal_secret', true), '');
    IF expected = '' OR hdr <> expected THEN
        RAISE EXCEPTION 'forbidden webhook call' USING ERRCODE = '42501';
    END IF;
    RETURN jsonb_build_object('status', 'accepted');
END;
$$;
GRANT EXECUTE ON FUNCTION api_v1_platform.webhook_logto(jsonb) TO web_anon;

CREATE OR REPLACE FUNCTION api_v1_platform.rpc_svc_ping()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    SELECT jsonb_build_object('ok', true);
$$;
GRANT EXECUTE ON FUNCTION api_v1_platform.rpc_svc_ping() TO web_anon, role_files_service;
SQL

echo "[3/6] Generating ephemeral ES384 JWKS and signed 3-plane JWTs..."
openssl ecparam -name secp384r1 -genkey -noout -out "$WORK_DIR/es384.pem" 2>/dev/null
openssl ec -in "$WORK_DIR/es384.pem" -pubout -out "$WORK_DIR/es384.pub.pem" 2>/dev/null

python3 - "$WORK_DIR" <<'PYEOF'
import base64
import json
import os
import subprocess
import sys
import time

work_dir = sys.argv[1]

def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")

def read_der_len(buf: bytes, idx: int):
    b = buf[idx]
    if b < 0x80:
        return b, idx + 1
    n = b & 0x7F
    val = int.from_bytes(buf[idx + 1 : idx + 1 + n], "big")
    return val, idx + 1 + n

def read_tlv(buf: bytes, idx: int):
    tag = buf[idx]
    ln, start = read_der_len(buf, idx + 1)
    return tag, buf[start : start + ln], start + ln

pub_der = subprocess.check_output(
    ["openssl", "ec", "-pubin", "-in", os.path.join(work_dir, "es384.pub.pem"), "-outform", "DER"],
    stderr=subprocess.DEVNULL,
)
_, seq, _ = read_tlv(pub_der, 0)
_, _, next_i = read_tlv(seq, 0)
_, bitstr, _ = read_tlv(seq, next_i)
# bitstr starts with 0x00 unused bits, then 0x04 || X(48) || Y(48)
point = bitstr[1:]
assert point[0] == 0x04 and len(point) == 97, f"unexpected EC point length: {len(point)}"
x_b64 = b64u(point[1:49])
y_b64 = b64u(point[49:97])

jwks = {
    "keys": [
        {
            "kty": "EC",
            "crv": "P-384",
            "use": "sig",
            "alg": "ES384",
            "kid": "smoke-es384-1",
            "x": x_b64,
            "y": y_b64,
        }
    ]
}
with open(os.path.join(work_dir, "jwks.json"), "w", encoding="utf-8") as fh:
    json.dump(jwks, fh)

def sign_jwt(payload: dict) -> str:
    header = {"alg": "ES384", "typ": "JWT", "kid": "smoke-es384-1"}
    signing_input = (
        b64u(json.dumps(header, separators=(",", ":")).encode())
        + "."
        + b64u(json.dumps(payload, separators=(",", ":")).encode())
    ).encode("ascii")
    der_sig = subprocess.check_output(
        ["openssl", "dgst", "-sha384", "-sign", os.path.join(work_dir, "es384.pem")],
        input=signing_input,
    )
    _, sig_seq, _ = read_tlv(der_sig, 0)
    _, r_bytes, i2 = read_tlv(sig_seq, 0)
    _, s_bytes, _ = read_tlv(sig_seq, i2)
    r_fixed = r_bytes.lstrip(b"\x00").rjust(48, b"\x00")
    s_fixed = s_bytes.lstrip(b"\x00").rjust(48, b"\x00")
    assert len(r_fixed) == 48 and len(s_fixed) == 48
    return signing_input.decode("ascii") + "." + b64u(r_fixed + s_fixed)

now = int(time.time())
tokens = {
    "member": sign_jwt({
        "iss": "https://auth.example.com/oidc",
        "aud": "https://api.example.com",
        "sub": "user_member_1",
        "pg_role": "role_member",
        "iat": now,
        "exp": now + 3600,
    }),
    "admin": sign_jwt({
        "iss": "https://auth.example.com/oidc",
        "aud": "https://admin-api.example.com",
        "sub": "user_admin_1",
        "pg_role": "role_admin",
        "iat": now,
        "exp": now + 3600,
    }),
    "service": sign_jwt({
        "iss": "https://auth.example.com/oidc",
        "aud": "https://svc-api.example.com",
        "sub": "svc_worker_1",
        "pg_role": "role_files_service",
        "iat": now,
        "exp": now + 3600,
    }),
}
with open(os.path.join(work_dir, "tokens.json"), "w", encoding="utf-8") as fh:
    json.dump(tokens, fh)
PYEOF

JWKS_JSON="$(cat "$WORK_DIR/jwks.json")"
MEMBER_JWT="$(python3 -c "import json; print(json.load(open('$WORK_DIR/tokens.json'))['member'])")"
ADMIN_JWT="$(python3 -c "import json; print(json.load(open('$WORK_DIR/tokens.json'))['admin'])")"
SERVICE_JWT="$(python3 -c "import json; print(json.load(open('$WORK_DIR/tokens.json'))['service'])")"

echo "[4/6] Running Negative Cases 1 & 2 (PostgREST v18.0 breaking changes)..."
# Negative 1: v18.0 with JSPath .pg_role must fail immediately
set +e
NEG1_OUT="$(docker run --rm --network "$NET_NAME" \
    -e PGRST_DB_URI="postgres://authenticator_public:${PG_PASS}@${PG_HOST}:5432/app_db?sslmode=disable" \
    -e PGRST_DB_SCHEMAS="api_v1_platform" \
    -e PGRST_DB_ANON_ROLE="web_anon" \
    -e PGRST_JWT_SECRET="$JWKS_JSON" \
    -e PGRST_JWT_ROLE_CLAIM_KEY=".pg_role" \
    "$PGRST_IMAGE" 2>&1)"
NEG1_RC=$?
set -e
if [ "$NEG1_RC" -eq 0 ]; then
    echo "ERROR: Negative Case 1 failed - PostgREST v18.0 unexpectedly started with .pg_role" >&2
    exit 1
fi
echo "$NEG1_OUT" | grep -q 'failed to parse role-claim-key value (.pg_role)' || {
    echo "ERROR: Negative Case 1 expected role-claim-key parse panic, got: $NEG1_OUT" >&2
    exit 1
}
echo "  PASS Negative 1: v18.0 rejected .pg_role (rc=$NEG1_RC, failed to parse role-claim-key)"

# Negative 2: v18.0 without PGRST_DB_COUNT_ALLOWED must reject Prefer: count=estimated with 400 / PGRST130
NEG2_NET_ARGS=(--network "$NET_NAME")
[ "$USE_FIXED_IPS" -eq 1 ] && NEG2_NET_ARGS+=(--ip 172.20.0.19)
docker run -d --name "${RUN_ID}-pgrst-neg2" \
    "${NEG2_NET_ARGS[@]}" \
    -e PGRST_DB_URI="postgres://authenticator_public:${PG_PASS}@${PG_HOST}:5432/app_db?sslmode=disable" \
    -e PGRST_DB_SCHEMAS="api_v1_platform" \
    -e PGRST_DB_ANON_ROLE="web_anon" \
    -e PGRST_JWT_SECRET="$JWKS_JSON" \
    -e PGRST_JWT_ROLE_CLAIM_KEY="$.pg_role" \
    -e PGRST_ADMIN_SERVER_PORT="3001" \
    -e PGRST_SERVER_HOST="0.0.0.0" \
    -e PGRST_SERVER_PORT="3000" \
    "$PGRST_IMAGE" >/dev/null

for _ in $(seq 1 20); do
    if docker exec "${RUN_ID}-pgrst-neg2" /bin/postgrest --ready >/dev/null 2>&1; then
        break
    fi
    sleep 1
done

NEG2_HOST="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${RUN_ID}-pgrst-neg2")"
NEG2_RESP="$(docker run --rm --network "$NET_NAME" "$APISIX_IMAGE" /usr/bin/perl -MIO::Socket::INET -e '
my ($h) = @ARGV;
my $s = IO::Socket::INET->new(PeerAddr=>$h, PeerPort=>3000, Timeout=>5) or die "connect failed";
print $s "GET /items?select=id HTTP/1.1\r\nHost: $h:3000\r\nPrefer: count=estimated\r\nConnection: close\r\n\r\n";
local $/; print <$s>;
' "$NEG2_HOST")"
echo "$NEG2_RESP" | grep -q "400 Bad Request" || { echo "ERROR: Negative 2 expected 400, got: $NEG2_RESP" >&2; exit 1; }
echo "$NEG2_RESP" | grep -q "PGRST130" || { echo "ERROR: Negative 2 expected PGRST130, got: $NEG2_RESP" >&2; exit 1; }
docker rm -f "${RUN_ID}-pgrst-neg2" >/dev/null
echo "  PASS Negative 2: missing PGRST_DB_COUNT_ALLOWED returned HTTP 400 / PGRST130"

echo "[5/6] Starting 3-plane PostgREST v18.0 + APISIX 3.21.0 standalone..."
start_pgrst_plane() {
    local name="$1" ip="$2" user="$3" anon="$4" aud="$5"
    local net_args=(--network "$NET_NAME")
    [ "$USE_FIXED_IPS" -eq 1 ] && net_args+=(--ip "$ip")
    docker run -d --name "$name" \
        "${net_args[@]}" \
        -e PGRST_DB_URI="postgres://${user}:${PG_PASS}@${PG_HOST}:5432/app_db?sslmode=disable" \
        -e PGRST_DB_SCHEMAS="api_v1_platform" \
        -e PGRST_DB_ANON_ROLE="$anon" \
        -e PGRST_DB_EXTRA_SEARCH_PATH="ext" \
        -e PGRST_DB_PREPARED_STATEMENTS="true" \
        -e PGRST_DB_CHANNEL_ENABLED="true" \
        -e PGRST_DB_CHANNEL="pgrst" \
        -e PGRST_DB_TX_END="commit" \
        -e PGRST_JWT_SECRET="$JWKS_JSON" \
        -e PGRST_JWT_AUD="$aud" \
        -e PGRST_JWT_ROLE_CLAIM_KEY="$.pg_role" \
        -e PGRST_DB_COUNT_ALLOWED="exact,estimated" \
        -e PGRST_OPENAPI_MODE="disabled" \
        -e PGRST_ADMIN_SERVER_PORT="3001" \
        -e PGRST_SERVER_HOST="0.0.0.0" \
        -e PGRST_SERVER_PORT="3000" \
        "$PGRST_IMAGE" >/dev/null
}

start_pgrst_plane "${RUN_ID}-pgrst-pub" 172.20.0.11 authenticator_public web_anon "https://api.example.com"
start_pgrst_plane "${RUN_ID}-pgrst-adm" 172.20.0.12 authenticator_admin "" "https://admin-api.example.com"
start_pgrst_plane "${RUN_ID}-pgrst-svc" 172.20.0.13 authenticator_service "" "https://svc-api.example.com"

for c in "${RUN_ID}-pgrst-pub" "${RUN_ID}-pgrst-adm" "${RUN_ID}-pgrst-svc"; do
    ready=0
    for _ in $(seq 1 25); do
        if docker exec "$c" /bin/postgrest --ready >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 1
    done
    [ "$ready" -eq 1 ] || { echo "ERROR: $c failed --ready check" >&2; docker logs "$c" >&2; exit 1; }
done

PUB_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${RUN_ID}-pgrst-pub")"
ADM_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${RUN_ID}-pgrst-adm")"
SVC_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${RUN_ID}-pgrst-svc")"
NET_SUBNET="$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$NET_NAME")"

# Render apisix.yaml from gateway/apisix/apisix.yaml.tpl using render-config.sh logic
OUTER_PROXY_CIDR="$NET_SUBNET" \
ADMIN_ALLOW_CIDR="$NET_SUBNET" \
SERVICE_ALLOW_CIDR="$NET_SUBNET" \
PUBLIC_API_HOST="api.example.com" \
ADMIN_API_HOST="admin-api.example.com" \
SERVICE_API_HOST="svc-api.example.com" \
PUBLIC_WEB_ORIGIN="https://app.example.com" \
ADMIN_WEB_ORIGIN="https://admin.example.com" \
LOGTO_ENDPOINT="https://auth.example.com" \
ADMIN_API_RESOURCE="https://admin-api.example.com" \
SERVICE_API_RESOURCE="https://svc-api.example.com" \
LOGTO_WEBHOOK_SIGNING_KEY="$WEBHOOK_SIGNING_KEY" \
WEBHOOK_INTERNAL_SECRET="$WEBHOOK_INTERNAL_SECRET" \
PUB_IP="$PUB_IP" \
ADM_IP="$ADM_IP" \
SVC_IP="$SVC_IP" \
python3 - "$PROJECT_DIR/gateway/apisix/apisix.yaml.tpl" "$WORK_DIR/apisix.yaml" <<'PYEOF'
import os, re, sys
src, dst = sys.argv[1], sys.argv[2]
pat = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")
text = open(src, encoding="utf-8").read()
out = pat.sub(lambda m: os.environ[m.group(1)], text)
out = out.replace("172.20.0.11", os.environ["PUB_IP"])
out = out.replace("172.20.0.12", os.environ["ADM_IP"])
out = out.replace("172.20.0.13", os.environ["SVC_IP"])
open(dst, "w", encoding="utf-8", newline="\n").write(out)
PYEOF
chmod 644 "$WORK_DIR/apisix.yaml"

APISIX_NET_ARGS=(--network "$NET_NAME")
[ "$USE_FIXED_IPS" -eq 1 ] && APISIX_NET_ARGS+=(--ip 172.20.0.3)
docker run -d --name "${RUN_ID}-apisix" \
    "${APISIX_NET_ARGS[@]}" \
    -p "127.0.0.1:${APISIX_HOST_PORT}:9080" \
    -v "$PROJECT_DIR/gateway/apisix/config.prod.yaml:/usr/local/apisix/conf/config.yaml:ro" \
    -v "$WORK_DIR/apisix.yaml:/usr/local/apisix/conf/apisix.yaml:ro" \
    "$APISIX_IMAGE" >/dev/null

apisix_ready=0
for _ in $(seq 1 30); do
    if docker exec "${RUN_ID}-apisix" /usr/bin/perl -MIO::Socket::INET -e \
        'my $s=IO::Socket::INET->new(PeerAddr=>"127.0.0.1",PeerPort=>7085,Timeout=>2)||exit 1; print $s "GET /status/ready HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n"; my $r=<$s>; exit(($r && $r=~m{^HTTP/\S+\s+200})?0:1)' >/dev/null 2>&1; then
        apisix_ready=1
        break
    fi
    sleep 1
done
[ "$apisix_ready" -eq 1 ] || { echo "ERROR: APISIX 3.21.0 failed readiness" >&2; docker logs "${RUN_ID}-apisix" >&2; exit 1; }

echo "[6/6] Running Positive Cases 1 & 2..."
# Positive 1a: 3-plane role switching & metrics
http_in_net() {
    local host="$1" port="$2" method="$3" path="$4" auth="${5:-}"
    docker run --rm --network "$NET_NAME" "$APISIX_IMAGE" /usr/bin/perl -MIO::Socket::INET -e '
my ($h,$p,$m,$u,$a) = @ARGV;
my $s = IO::Socket::INET->new(PeerAddr=>$h, PeerPort=>$p, Timeout=>5) or die "connect failed";
my $hdr = "$m $u HTTP/1.1\r\nHost: $h:$p\r\nContent-Type: application/json\r\nConnection: close\r\n";
$hdr .= "Authorization: Bearer $a\r\n" if $a;
$hdr .= "Content-Length: 2\r\n" if $m eq "POST";
print $s "$hdr\r\n" . ($m eq "POST" ? "{}" : "");
local $/; print <$s>;
' "$host" "$port" "$method" "$path" "$auth"
}

PUB_ANON="$(http_in_net "$PUB_IP" 3000 POST /rpc/whoami)"
echo "$PUB_ANON" | grep -q '"web_anon"' || { echo "ERROR: expected web_anon, got: $PUB_ANON" >&2; exit 1; }
PUB_MEM="$(http_in_net "$PUB_IP" 3000 POST /rpc/whoami "$MEMBER_JWT")"
echo "$PUB_MEM" | grep -q '"role_member"' || { echo "ERROR: expected role_member, got: $PUB_MEM" >&2; exit 1; }
ADM_RES="$(http_in_net "$ADM_IP" 3000 POST /rpc/whoami "$ADMIN_JWT")"
echo "$ADM_RES" | grep -q '"role_admin"' || { echo "ERROR: expected role_admin, got: $ADM_RES" >&2; exit 1; }
SVC_RES="$(http_in_net "$SVC_IP" 3000 POST /rpc/whoami "$SERVICE_JWT")"
echo "$SVC_RES" | grep -q '"role_files_service"' || { echo "ERROR: expected role_files_service, got: $SVC_RES" >&2; exit 1; }

METRICS="$(http_in_net "$PUB_IP" 3001 GET /metrics)"
echo "$METRICS" | grep -qE '^pgrst_schema_cache_last_reload_successful(\{[^}]*\})?\s+1(\.0)?$' || {
    echo "ERROR: expected pgrst_schema_cache_last_reload_successful == 1 in metrics" >&2
    exit 1
}
echo "  PASS Positive 1: 3-plane role switching (web_anon/role_member/role_admin/role_files_service), --ready, schema cache metric == 1"

# Positive 2a: Prefer: count=exact rewritten to count=estimated through APISIX 3.21.0
APISIX_URL="http://127.0.0.1:${APISIX_HOST_PORT}"
COUNT_HDRS="$WORK_DIR/count_hdrs.txt"
COUNT_CODE="$(curl -sS -D "$COUNT_HDRS" -o /dev/null -w '%{http_code}' \
    -H "Host: api.example.com" \
    -H "Prefer: count=exact" \
    "${APISIX_URL}/items?select=id&limit=1")"
[ "$COUNT_CODE" = "200" ] || [ "$COUNT_CODE" = "206" ] || {
    echo "ERROR: expected 200/206 on Prefer count=exact, got $COUNT_CODE" >&2
    cat "$COUNT_HDRS" >&2
    exit 1
}
grep -qi '^Preference-Applied:.*count=estimated' "$COUNT_HDRS" || {
    echo "ERROR: expected Preference-Applied: count=estimated, got:" >&2
    cat "$COUNT_HDRS" >&2
    exit 1
}

# Positive 2b: webhook_logto HMAC fail-closed (missing -> 401, valid -> 200)
WH_BODY='{"event":"PostSignIn","data":{"userId":"u1"}}'
WH_UNAUTH="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H "Host: api.example.com" -H "Content-Type: application/json" \
    -d "$WH_BODY" "${APISIX_URL}/rpc/webhook_logto")"
[ "$WH_UNAUTH" = "401" ] || { echo "ERROR: webhook without signature expected 401, got $WH_UNAUTH" >&2; exit 1; }

WH_SIG="$(printf '%s' "$WH_BODY" | openssl dgst -sha256 -hmac "$WEBHOOK_SIGNING_KEY" -hex | awk '{print $NF}')"
WH_OK="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H "Host: api.example.com" -H "Content-Type: application/json" \
    -H "logto-signature-sha-256: ${WH_SIG}" \
    -d "$WH_BODY" "${APISIX_URL}/rpc/webhook_logto")"
[ "$WH_OK" = "200" ] || { echo "ERROR: valid HMAC webhook expected 200, got $WH_OK" >&2; exit 1; }

# Positive 2c: rpc_svc_* blocked 403 on public_api
SVC_BLOCK="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H "Host: api.example.com" -H "Content-Type: application/json" \
    -d '{}' "${APISIX_URL}/rpc/rpc_svc_ping")"
[ "$SVC_BLOCK" = "403" ] || { echo "ERROR: public_api /rpc/rpc_svc_ping expected 403, got $SVC_BLOCK" >&2; exit 1; }

# Positive 2d: admin_api & service_api through APISIX 3.21.0
ADM_GW="$(curl -sf -X POST -H "Host: admin-api.example.com" -H "Authorization: Bearer ${ADMIN_JWT}" -H "Content-Type: application/json" -d '{}' "${APISIX_URL}/rpc/whoami")"
echo "$ADM_GW" | grep -q '"role_admin"' || { echo "ERROR: admin_api gateway check failed: $ADM_GW" >&2; exit 1; }
SVC_GW="$(curl -sf -X POST -H "Host: svc-api.example.com" -H "Authorization: Bearer ${SERVICE_JWT}" -H "Content-Type: application/json" -d '{}' "${APISIX_URL}/rpc/whoami")"
echo "$SVC_GW" | grep -q '"role_files_service"' || { echo "ERROR: service_api gateway check failed: $SVC_GW" >&2; exit 1; }

# Positive 2e: limit-req (public_api rate=50, burst=100 -> >150 simultaneous in-flight requests trigger 429)
RL_CODES="$WORK_DIR/rl_codes.txt"
python3 - "127.0.0.1" "${APISIX_HOST_PORT}" "$RL_CODES" <<'PYEOF'
import asyncio, sys
host, port, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
req_bytes = b"GET /items?select=id&limit=1 HTTP/1.1\r\nHost: api.example.com\r\nConnection: close\r\n\r\n"

async def hit(sem):
    async with sem:
        try:
            reader, writer = await asyncio.open_connection(host, port)
            writer.write(req_bytes)
            await writer.drain()
            line = await reader.readline()
            writer.close()
            await writer.wait_closed()
            parts = line.split()
            return int(parts[1]) if len(parts) >= 2 else 0
        except Exception:
            return 0

async def main():
    sem = asyncio.Semaphore(220)
    codes = await asyncio.gather(*(hit(sem) for _ in range(220)))
    with open(out, "w", encoding="utf-8") as fh:
        for c in codes:
            fh.write(f"{c}\n")

asyncio.run(main())
PYEOF
grep -q '^429$' "$RL_CODES" || {
    echo "ERROR: limit-req expected at least one 429 in burst, saw: $(sort "$RL_CODES" | uniq -c | tr '\n' ' ')" >&2
    exit 1
}

echo "  PASS Positive 2: APISIX 3.21.0 Prefer count=exact->estimated, webhook HMAC 401/200, rpc_svc_* 403, admin/service planes, limit-req 429"
echo "ALL_GATEWAY_SMOKE_PASSED"
