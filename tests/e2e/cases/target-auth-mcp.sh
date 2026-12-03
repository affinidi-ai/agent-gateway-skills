# Recipe: static target credential, MCP (skills/affinidi-agent-gateway/references/credentials.md).
# setup() creates the surface and opens its Access Point, which a new surface keeps closed. The recipe stores a
# throwaway key and adds target.auth with the header X-Upstream-Key. verify() checks that the upstream received
# exactly that value, that a plain delete of the secret is refused while the surface uses it, then deletes it
# with force=true and expects the documented 500 target_auth_misconfigured.

setup() {
    start_target mcp MCP_URL
    fab agent-gateway runtime show surface-routing -o json > routing.json
    local listen prefix name
    listen=$(jq -r --arg gw "$GATEWAY" \
        '[.available_listen_addresses[] | select(. == $gw)][0] // .available_listen_addresses[0]' routing.json)
    prefix=$(jq -r '.channel_path_prefix[0].prefix' routing.json)
    name=$(unique cred-mcp)
    fab agent-gateway surfaces create --name "$name" --protocol mcp --listen-address "$listen" --route "$prefix/$name" \
        --target-endpoint "$MCP_URL/mcp" -o json > setup-surface.json
    SURFACE_ID=$(jq -r .surface_id setup-surface.json)
    fab agent-gateway surfaces update "$SURFACE_ID" --set access_point.public=true -o json > setup-open.json
    jq -e '.access_point_status == "ready"' setup-open.json > /dev/null \
        || fail "the surface did not become ready once public" setup-open.json
    SECRET_ID=$(unique upstream-key)
    UPSTREAM_KEY_VALUE="e2e-$E2E_RUN_ID-upstream"
    HEADER_NAME=X-Upstream-Key
    HEADER_FORMAT='{value}'
    export SURFACE_ID SECRET_ID UPSTREAM_KEY_VALUE HEADER_NAME HEADER_FORMAT
}

verify() {
    expect_json 1 'doc.get("secret_id") == env["SECRET_ID"]' "the secret exists under the chosen secret_id"
    expect_json 2 'doc["method"]["static_secret"]["header_name"] == "X-Upstream-Key" and doc["fallback"] == "reject"' \
        "target.auth is saved with fallback reject"
    expect_block 3 'HTTP 200'
    expect_block 3 '"tools"'
    target_requests MCP_URL > requests.json
    "$PYTHON" - requests.json <<'PY' || fail "the upstream did not receive x-upstream-key with the stored value"
import json, os, sys
reqs = json.load(open(sys.argv[1]))
want = os.environ["UPSTREAM_KEY_VALUE"]
sys.exit(0 if any(r.get("headers", {}).get("x-upstream-key") == want for r in reqs) else 1)
PY
    pass "the upstream received x-upstream-key with the stored value"

    if fab agent-gateway secrets delete "$SECRET_ID" > delete-in-use.out 2>&1; then
        fail "a secret the surface uses was deleted without force" delete-in-use.out
    fi
    grep -q 'The secret is in use' delete-in-use.out || fail "the refused delete does not say the secret is in use" delete-in-use.out
    pass "secrets delete refuses a secret that target.auth names"

    fab agent-gateway api delete "/v1/secrets/$(fab agent-gateway secrets get "$SECRET_ID" -o json | jq -r .id)?force=true" \
        > /dev/null
    local url code
    url=$(jq -r '.access_point.listen_address + .access_point.route' surface.json)
    code=$(curl -sS -o after-delete.json -w '%{http_code}' -X POST "$url" -H 'Content-Type: application/json' \
        -H 'Accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
    [ "$code" = 500 ] || fail "after the secret was deleted the call returned $code, not 500" after-delete.json
    "$PYTHON" - after-delete.json <<'PY' || fail "the 500 body is not the documented JSON-RPC error" after-delete.json
import json, sys
err = json.load(open(sys.argv[1])).get("error") or {}
ok = err.get("code") == -32603 and err.get("message") == "Target authentication failed" \
    and (err.get("data") or {}).get("reason") == "target_auth_misconfigured"
sys.exit(0 if ok else 1)
PY
    pass "a deleted target.auth secret gives 500 Target authentication failed, reason target_auth_misconfigured"
}

cleanup() {
    if [ -n "${SURFACE_ID:-}" ] && fab agent-gateway surfaces get "$SURFACE_ID" > /dev/null 2>&1; then
        fab agent-gateway surfaces delete "$SURFACE_ID" > /dev/null
    fi
    if [ -n "${SECRET_ID:-}" ] && fab agent-gateway secrets get "$SECRET_ID" > /dev/null 2>&1; then
        fab agent-gateway secrets delete "$SECRET_ID" > /dev/null
    fi
}
