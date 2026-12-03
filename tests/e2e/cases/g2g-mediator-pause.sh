# priority: P2
# The inviter's half of "Pair through a mediator that admits only listed DIDs" in
# skills/affinidi-agent-gateway/references/g2g.md: create a connection point paused for mediator access,
# continue it, and delete it. Blocks: 1 create the paused connection point and list its DIDs, 2 continue,
# 3 delete it and the work files.
# Needs what the default run cannot give it, so it runs only when named or with E2E_PRIORITY=all:
# - E2E_MEDIATOR_ID: the ID of a mediator record on the gateway under test whose trust-ping answers and that
#   admits the new DIDs (one in explicit_deny mode, or an explicit_allow one whose administrator adds them);
# - a gateway reachable from that mediator over HTTPS for its did:web connection point document.
# The acceptor's half needs a second gateway and is not in the case.

setup() {
    [ -n "${E2E_MEDIATOR_ID:-}" ] \
        || e2e_refuse "E2E_MEDIATOR_ID must name a mediator record on the gateway under test"
    MEDIATOR_ID=$E2E_MEDIATOR_ID
    SELF_ID=$(fab agent-gateway connections list -o json | jq -r '.[] | select(.gateway_type == "self") | .id')
    [ -n "$SELF_ID" ] || fail "setup: the gateway has no self record"
    SECRET=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
    export MEDIATOR_ID SELF_ID SECRET
}

verify() {
    expect_json 1 'bool(doc.get("id")) and {d["role"] for d in doc["dids"]} == {"connection_point", "permanent"}' \
        "the paused connection point lists its connection point DID and the permanent DID the pairing will use"
    expect_block 2 '"oob_url": ?"[^"]+'
    pass "continuing opened the invitation"
    if [ -e "$E2E_CASE_DIR/cp-pause.json" ] || [ -e "$E2E_CASE_DIR/cp-out.json" ]; then
        fail "a work file is still on disk after the last block"
    fi
    pass "the last block removes the connection point's files"
}

cleanup() {
    local id
    [ -f "$E2E_CASE_DIR/cp-pause.json" ] || return 0
    id=$(jq -r '.id // empty' "$E2E_CASE_DIR/cp-pause.json" 2>/dev/null || true)
    [ -n "$id" ] || return 0
    if fab agent-gateway connection-points get "$id" -o json >/dev/null 2>&1; then
        fab agent-gateway connection-points delete "$id" >/dev/null
    fi
}
