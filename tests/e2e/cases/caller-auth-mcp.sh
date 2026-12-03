# Requires an API key on an MCP surface with the recipe in
# skills/affinidi-agent-gateway/references/identity.md ("Require an API key on an MCP surface").
# Blocks: 1 store the key and attach the method, 2 three calls on the closed surface, 3 attach the policy and
# open the surface, 4 the same three calls on the public surface.
# Proves that a closed Access Point refuses a missing and a wrong key with 401 before policy, that a public one
# hands them to the policy as `failed` with distinct reasons, that the right key passes both times, and that
# neither the refused calls nor the X-API-Key header reach the upstream.

# The listen address callers use: the one on the gateway's own origin when it is listed, else the first.
idc_listen_address() {
    "$PYTHON" -c 'import json, sys, urllib.parse as up
doc = json.load(open(sys.argv[1]))
addrs = doc.get("available_listen_addresses") or []
gw = up.urlsplit(sys.argv[2])[:2]
same = [a for a in addrs if up.urlsplit(a)[:2] == gw]
print((same or addrs or [""])[0])' "$1" "$GATEWAY"
}

setup() {
    start_target mcp
    fab agent-gateway runtime show surface-routing -o json > setup-routing.json
    local listen prefix name
    listen=$(idc_listen_address setup-routing.json)
    [ -n "$listen" ] || fail "surface-routing lists no inbound listen address" setup-routing.json
    prefix=$(jq -r '.channel_path_prefix[0].prefix // empty' setup-routing.json)
    [ -n "$prefix" ] || fail "surface-routing lists no channel prefix" setup-routing.json
    name=$(unique idauth-mcp)
    fab agent-gateway surfaces create --name "$name" --protocol mcp --listen-address "$listen" \
        --route "${prefix%/}/$name" --target-endpoint "$MCP_URL/mcp" -o json > setup-surface.json
    SURFACE_ID=$(jq -r '.surface_id // empty' setup-surface.json)
    [ -n "$SURFACE_ID" ] || fail "surfaces create returned no surface_id" setup-surface.json
    KEY_SECRET_ID=$(unique idauth-mcp-key)
    POLICY_ID=$(unique require-api-key-mcp)
    export SURFACE_ID KEY_SECRET_ID POLICY_ID
}

verify() {
    expect_json 1 'doc["public"] is False and doc["access_point_status"] == "ready"' \
        "the new surface is closed, and ready once it has the method"
    "$PYTHON" - "$(e2e_block_file 2)" <<'PY' || fail "the closed surface did not refuse the bad keys with 401" "$(e2e_block_file 2)"
import sys
lines = open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines()
def after(label):
    return lines[lines.index(label) + 1]
for label in ("no key:", "wrong key:"):
    line = after(label)
    assert "Caller credential missing or invalid" in line and line.endswith(" HTTP 401"), line
    assert "API key not found" not in line, "the reason reached the caller: " + line
# The upstream may answer as JSON or as an SSE event over several lines, so read the whole reply.
ok = "\n".join(lines[lines.index("right key:") + 1:]).strip()
assert '"name":"echo"' in ok.replace(" ", ""), ok
assert ok.endswith(" HTTP 200"), ok
PY
    pass "closed: no key and a wrong key get 401 without the reason; the key gets the tool list"
    expect_json 3 'doc["access_point_status"] == "ready"' "the public surface is ready"
    expect_block 4 "not allowed by policy: Missing credential: API key not found in request"
    expect_block 4 "not allowed by policy: Invalid credential: API key not found or inactive"
    expect_block 4 '"name": ?"echo"'
    target_requests MCP_URL > requests.json
    "$PYTHON" - requests.json <<'PY' || fail "the upstream saw a refused call or a credential header" requests.json
import json, sys
reqs = json.load(open(sys.argv[1]))
posts = [r for r in reqs if r.get("method") == "POST" and isinstance(r.get("body"), dict)]
methods = [r["body"].get("method") for r in posts]
assert "tools/call" not in methods, "a refused tools/call was forwarded: %r" % methods
assert methods.count("tools/list") == 2, "expected two forwarded tools/list, got %r" % methods
for r in posts:
    assert "x-api-key" not in r["headers"], "X-API-Key reached the upstream"
    assert "authorization" not in r["headers"], "Authorization reached the upstream"
PY
    pass "only the keyed tools/list calls reached the upstream, without X-API-Key"
}
cleanup() {
    if [ -n "${SURFACE_ID:-}" ] && fab agent-gateway surfaces get "$SURFACE_ID" -o json > /dev/null 2>&1; then
        fab agent-gateway surfaces delete "$SURFACE_ID" > /dev/null
    fi
    if [ -n "${POLICY_ID:-}" ] && fab agent-gateway policies get "$POLICY_ID" -o json > /dev/null 2>&1; then
        fab agent-gateway policies delete "$POLICY_ID" > /dev/null
    fi
    if [ -n "${KEY_SECRET_ID:-}" ] && fab agent-gateway secrets get "$KEY_SECRET_ID" -o json > /dev/null 2>&1; then
        fab agent-gateway secrets delete "$KEY_SECRET_ID" > /dev/null
    fi
}
