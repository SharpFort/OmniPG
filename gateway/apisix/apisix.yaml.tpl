# =============================================================================
# APISIX Standalone Route Template (rendered to 0600 tmpfs apisix.yaml)
# Replace placeholders via scripts/render-config.sh production <dir> --openbao.
# MUST end with #END marker.
# =============================================================================
global_rules:
  - id: 1
    plugins:
      real-ip:
        source: http_x_forwarded_for
        trusted_addresses:
          - "127.0.0.1/32"
          - "${OUTER_PROXY_CIDR}"
      prometheus: {}
      # Guard (APISIX 3.17.0): `opentelemetry` is not enabled by default in
      # APISIX's built-in plugin list and causes cold-start failure
      # (`unknown plugin [opentelemetry]`). Before uncommenting below, add
      # `opentelemetry` to `plugins:` in gateway/apisix/config.prod.yaml and
      # point `plugin_attr.opentelemetry.collector.address` at a live collector.
      # opentelemetry:
      #   sampler:
      #     name: always_on
      file-logger:
        path: /dev/stdout
        include_req_body: false
        include_resp_body: false
      limit-req:
        rate: 100
        burst: 200
        key: remote_addr
        rejected_code: 429

routes:
  # ---------------------------------------------------------------------------
  # Webhook: Logto -> APISIX HMAC-SHA256 -> PostgREST-public (web_anon)
  # Contract:
  #   - Clients cannot spoof X-Webhook-Verified (always stripped before verify).
  #   - Fail-closed 503 if signing secret or internal proof is missing/unrendered.
  #   - After constant-time HMAC-SHA256 passes, forwards to postgrest-public
  #     (172.20.0.11:3000) with Accept-Profile/Content-Profile=api_v1_platform
  #     and injects X-Webhook-Verified (fail-closed in-DB: app.webhook_internal_secret is required).
  # ---------------------------------------------------------------------------
  - id: logto_webhook
    hosts: ["${PUBLIC_API_HOST}"]
    uris: ["/rpc/webhook_logto"]
    methods: ["POST"]
    priority: 100
    upstream:
      type: roundrobin
      nodes:
        "172.20.0.11:3000": 1
    plugins:
      limit-req:
        rate: 20
        burst: 40
        key: remote_addr
        rejected_code: 429
      proxy-rewrite:
        headers:
          set:
            Accept-Profile: "api_v1_platform"
            Content-Profile: "api_v1_platform"
          remove:
            - "Authorization"
      serverless-pre-function:
        phase: access
        functions:
          - |
            return function(conf, ctx)
              local core = require("apisix.core")
              local hmac_mod = require("resty.openssl.hmac")
              local str = require("resty.string")
              local bit = require("bit")
              -- Always clear client-supplied internal header to prevent spoofing
              ngx.req.clear_header("X-Webhook-Verified")
              local secret = "${LOGTO_WEBHOOK_SIGNING_KEY}"
              local internal_proof = "${WEBHOOK_INTERNAL_SECRET}"
              if secret == "" or secret:sub(1, 2) == "${"
                 or internal_proof == "" or internal_proof:sub(1, 2) == "${" then
                return 503, { error = "webhook_not_configured" }
              end
              local sig = core.request.header(ctx, "logto-signature-sha-256")
              if not sig or #sig ~= 64 then
                return 401, { error = "invalid_signature" }
              end
              ngx.req.read_body()
              local body = ngx.req.get_body_data() or ""
              local h = hmac_mod.new(secret, "sha256")
              h:update(body)
              local expected = str.to_hex(h:final())
              -- Constant-time byte comparison to prevent timing side-channels
              local diff = 0
              for i = 1, 64 do
                local a = string.byte(sig:lower(), i) or 0
                local b = string.byte(expected:lower(), i) or 0
                diff = bit.bor(diff, bit.bxor(a, b))
              end
              if diff ~= 0 then
                return 401, { error = "invalid_signature" }
              end
              ngx.req.set_header("X-Webhook-Verified", internal_proof)
            end

  # ---------------------------------------------------------------------------
  # Plane 1: Public C-end API (rate-limited, surgical Prefer rewrite, CORS)
  # ---------------------------------------------------------------------------
  - id: public_api
    hosts: ["${PUBLIC_API_HOST}"]
    uris: ["/*"]
    priority: 10
    upstream:
      type: roundrobin
      nodes:
        "172.20.0.11:3000": 1
    plugins:
      cors:
        allow_origins: "${PUBLIC_WEB_ORIGIN}"
        allow_methods: "GET,POST,PUT,PATCH,DELETE,OPTIONS"
        allow_headers: "Authorization,Content-Type,Accept-Profile,Content-Profile,Prefer,Range,Range-Unit,traceparent"
        allow_credential: false
        max_age: 3600
      limit-req:
        rate: 50
        burst: 100
        key: remote_addr
        rejected_code: 429
      serverless-pre-function:
        phase: rewrite
        functions:
          - |
            return function(conf, ctx)
              -- Defense-in-depth: block dev, admin, and service-only prefixes on public plane
              local uri = (ngx.var.uri or ""):lower():gsub("/+", "/")
              if uri:match("^/rpc/rpc_dev_")
                 or uri:match("^/rpc/admin_")
                 or uri:match("^/rpc/rpc_admin_")
                 or uri:match("^/rpc/rpc_svc_")
                 or uri:match("^/v_admin_")
                 or uri:match("_admin$") then
                return 403, { error = "forbidden_endpoint" }
              end
              -- Surgically downgrade ONLY count=exact -> count=estimated inside Prefer,
              -- preserving return=representation, resolution=*, params=*, etc.
              -- Do NOT inject Prefer if the client did not send one.
              local raw = ngx.req.get_headers()["prefer"]
              if not raw then
                return
              end
              local parts = {}
              local list = (type(raw) == "table") and raw or { raw }
              local changed = false
              for _, entry in ipairs(list) do
                for tok in tostring(entry):gmatch("[^,]+") do
                  local trimmed = tok:match("^%s*(.-)%s*$")
                  if trimmed:lower():match("^count%s*=%s*exact$") then
                    parts[#parts + 1] = "count=estimated"
                    changed = true
                  elseif trimmed ~= "" then
                    parts[#parts + 1] = trimmed
                  end
                end
              end
              if changed then
                ngx.req.set_header("Prefer", table.concat(parts, ", "))
              end
            end

  # ---------------------------------------------------------------------------
  # Plane 2: Admin API (OPTIONS bypass + IP allowlist + strict CORS + JWT check)
  # ---------------------------------------------------------------------------
  - id: admin_api
    hosts: ["${ADMIN_API_HOST}"]
    uris: ["/*"]
    priority: 10
    upstream:
      type: roundrobin
      nodes:
        "172.20.0.12:3000": 1
    plugins:
      ip-restriction:
        whitelist:
          - "${ADMIN_ALLOW_CIDR}"
      cors:
        allow_origins: "${ADMIN_WEB_ORIGIN}"
        allow_methods: "GET,POST,PUT,PATCH,DELETE,OPTIONS"
        allow_headers: "Authorization,Content-Type,Accept-Profile,Content-Profile,Prefer,Range,Range-Unit,traceparent"
        allow_credential: false
        max_age: 600
      limit-req:
        rate: 30
        burst: 60
        key: remote_addr
        rejected_code: 429
      serverless-pre-function:
        phase: access
        functions:
          - |
            return function(conf, ctx)
              -- Allow CORS preflight through without requiring Authorization header
              if ngx.req.get_method() == "OPTIONS" then
                return
              end
              local core = require("apisix.core")
              local cjson = require("cjson.safe")
              local auth = core.request.header(ctx, "authorization")
              if not auth or not auth:match("^Bearer%s+") then
                return 401, { error = "missing_bearer_token" }
              end
              local token = auth:gsub("^Bearer%s+", "")
              local parts = {}
              for p in token:gmatch("[^%.]+") do parts[#parts + 1] = p end
              if #parts ~= 3 then return 401, { error = "malformed_jwt" } end
              local b64 = parts[2]:gsub("-", "+"):gsub("_", "/")
              local pad = #b64 % 4
              if pad > 0 then b64 = b64 .. string.rep("=", 4 - pad) end
              local payload = cjson.decode(ngx.decode_base64(b64) or "")
              if not payload then return 401, { error = "invalid_jwt_payload" } end
              if payload.iss ~= "${LOGTO_ENDPOINT}/oidc" then
                return 401, { error = "invalid_issuer" }
              end
              local aud = payload.aud
              local ok_aud = (aud == "${ADMIN_API_RESOURCE}")
              if type(aud) == "table" then
                ok_aud = false
                for _, v in ipairs(aud) do
                  if v == "${ADMIN_API_RESOURCE}" then ok_aud = true break end
                end
              end
              if not ok_aud then return 403, { error = "invalid_audience" } end
              if not payload.exp or payload.exp < ngx.time() then
                return 401, { error = "token_expired" }
              end
              local sub = tostring(payload.sub or "")
              ctx.masked_sub = (#sub > 6) and (sub:sub(1, 3) .. "..." .. sub:sub(-3)) or "***"
            end

  # ---------------------------------------------------------------------------
  # Plane 3: Service M2M API (OPTIONS bypass + internal allowlist + JWT check)
  # ---------------------------------------------------------------------------
  - id: service_api
    hosts: ["${SERVICE_API_HOST}"]
    uris: ["/*"]
    priority: 10
    upstream:
      type: roundrobin
      nodes:
        "172.20.0.13:3000": 1
    plugins:
      ip-restriction:
        whitelist:
          - "${SERVICE_ALLOW_CIDR}"
      limit-req:
        rate: 100
        burst: 200
        key: remote_addr
        rejected_code: 429
      serverless-pre-function:
        phase: access
        functions:
          - |
            return function(conf, ctx)
              -- Allow CORS preflight through without requiring Authorization header
              if ngx.req.get_method() == "OPTIONS" then
                return
              end
              local core = require("apisix.core")
              local cjson = require("cjson.safe")
              local auth = core.request.header(ctx, "authorization")
              if not auth or not auth:match("^Bearer%s+") then
                return 401, { error = "missing_bearer_token" }
              end
              local token = auth:gsub("^Bearer%s+", "")
              local parts = {}
              for p in token:gmatch("[^%.]+") do parts[#parts + 1] = p end
              if #parts ~= 3 then return 401, { error = "malformed_jwt" } end
              local b64 = parts[2]:gsub("-", "+"):gsub("_", "/")
              local pad = #b64 % 4
              if pad > 0 then b64 = b64 .. string.rep("=", 4 - pad) end
              local payload = cjson.decode(ngx.decode_base64(b64) or "")
              if not payload then return 401, { error = "invalid_jwt_payload" } end
              if payload.iss ~= "${LOGTO_ENDPOINT}/oidc" then
                return 401, { error = "invalid_issuer" }
              end
              local aud = payload.aud
              local ok_aud = (aud == "${SERVICE_API_RESOURCE}")
              if type(aud) == "table" then
                ok_aud = false
                for _, v in ipairs(aud) do
                  if v == "${SERVICE_API_RESOURCE}" then ok_aud = true break end
                end
              end
              if not ok_aud then return 403, { error = "invalid_audience" } end
              if not payload.exp or payload.exp < ngx.time() then
                return 401, { error = "token_expired" }
              end
            end
#END
