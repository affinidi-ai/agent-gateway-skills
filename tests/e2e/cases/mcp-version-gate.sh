# The MCP version gate and notification handling, from references/protocols.md "Recipe: check the version
# gate on a surface". Blocks: 1 create the surface, 2 open it (access_point.public), 3 initialize asking for
# the session revision 2025-11-25, 4 initialize asking for the unserved 2025-01-01, 5 notifications/initialized,
# 6 tools/list once with each session revision (2024-11-05, 2025-03-26, 2025-06-18, 2025-11-25), 7 tools/list
# with the unserved 2025-01-01, 8 a complete 2026-07-28 request, forwarded. The test target answers initialize
# with 2024-11-05 and answers everything in the session shape, so block 8 gets the 502.

setup() {
    start_target mcp
    export UPSTREAM_URL="$MCP_URL/mcp"
    SURFACE_NAME="$(unique gate-mcp)"
    export SURFACE_NAME
}

verify() {
    expect_json 1 'doc.get("status") == "active" and bool(doc.get("surface_id"))' "the surface is created active"
    expect_json 2 'doc.get("access_point_status") == "ready"' "the opened surface is ready for callers"
    expect_block 3 '^HTTP 200$'
    expect_block 3 '"protocolVersion": ?"2024-11-05"'
    expect_block 4 '^HTTP 200$'
    expect_block 5 '^HTTP 204$'
    expect_block 6 '^2024-11-05 HTTP 200$'
    expect_block 6 '^2025-03-26 HTTP 200$'
    expect_block 6 '^2025-06-18 HTTP 200$'
    expect_block 6 '^2025-11-25 HTTP 200$'
    expect_block 7 '^HTTP 400$'
    expect_json 7 'doc["error"]["code"] == -32022 and doc["error"]["message"] == "Unsupported protocol version"' \
        "an MCP-Protocol-Version the gateway does not serve gets -32022 Unsupported protocol version"
    expect_json 7 'doc["error"]["data"]["supported"] == ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28"] and doc["error"]["data"]["requested"] == "2025-01-01"' \
        "the -32022 error names the requested version and the five served versions"
    expect_block 8 '^HTTP 502$'
    expect_json 8 'doc.get("status") == 502 and doc.get("detail") == "Invalid modern MCP upstream response"' \
        "a complete 2026-07-28 request is forwarded, and the upstream's session-shaped answer gets 502"

    target_requests MCP_URL > "$E2E_CASE_DIR/requests.json"
    "$PYTHON" - "$E2E_CASE_DIR/requests.json" <<'PY' || fail "the upstream saw the wrong requests" "$E2E_CASE_DIR/requests.json"
import json, sys
reqs = json.load(open(sys.argv[1]))
bodies = [r["body"] for r in reqs if isinstance(r.get("body"), dict)]
methods = [b.get("method") for b in bodies]
asked = [b.get("params", {}).get("protocolVersion") for b in bodies if b.get("method") == "initialize"]
assert asked == ["2025-11-25", "2024-11-05"], asked
assert "notifications/initialized" not in methods, methods
listed = [r["headers"].get("mcp-protocol-version") for r in reqs
          if isinstance(r.get("body"), dict) and r["body"].get("method") == "tools/list" and r["body"].get("id") == 3]
assert listed == ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"], listed
assert not any(r["headers"].get("mcp-protocol-version") == "2025-01-01" for r in reqs), [r["headers"] for r in reqs]
modern = [r for r in reqs if r["headers"].get("mcp-protocol-version") == "2026-07-28"]
assert len(modern) == 1 and modern[0]["body"].get("id") == 5, [r["headers"] for r in reqs]
assert "mcp-session-id" not in modern[0]["headers"], modern[0]["headers"]
PY
    pass "the upstream saw initialize for 2025-11-25 unchanged and for 2024-11-05 in place of 2025-01-01, one tools/list per session revision with its header unchanged, the 2026-07-28 request without a session id, and neither the notification nor the refused 2025-01-01 call"
}

cleanup() {
    local id
    [ -f "$E2E_CASE_DIR/surface.json" ] || return 0
    id=$("$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1])).get("surface_id") or "")' "$E2E_CASE_DIR/surface.json" 2>/dev/null || true)
    [ -n "$id" ] || return 0
    if fab agent-gateway surfaces get "$id" -o json >/dev/null 2>&1; then
        fab agent-gateway surfaces delete "$id" >/dev/null
    fi
}
