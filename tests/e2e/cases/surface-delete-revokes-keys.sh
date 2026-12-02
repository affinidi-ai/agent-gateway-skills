# Deletes a surface that has a per-client API key with the recipe in
# skills/affinidi-agent-gateway/references/identity.md ("Delete a surface and its keys").
# Blocks: 1 list the surface's keys, 2 delete the surface, 3 list every key and keep the deleted surface's.
# Proves that the delete answers success with no api_keys_left_active warning and that the key it leaves
# behind is revoked, not active. The key record stays, so cleanup deletes it.

setup() {
    fab agent-gateway runtime show surface-routing -o json > setup-routing.json
    local listen prefix name
    listen=$(json_get setup-routing.json '(doc.get("available_listen_addresses") or [""])[0]')
    [ -n "$listen" ] || fail "surface-routing lists no inbound listen address" setup-routing.json
    prefix=$(json_get setup-routing.json '((doc.get("channel_path_prefix") or [{}])[0]).get("prefix") or ""')
    [ -n "$prefix" ] || fail "surface-routing lists no channel prefix" setup-routing.json
    name=$(unique keydel)
    fab agent-gateway surfaces create --name "$name" --protocol mcp --listen-address "$listen" \
        --route "${prefix%/}/$name" --target-endpoint "http://127.0.0.1:9/mcp" -o json > setup-surface.json
    SURFACE_ID=$(json_get setup-surface.json 'doc.get("surface_id") or ""')
    [ -n "$SURFACE_ID" ] || fail "surfaces create returned no surface_id" setup-surface.json
    export SURFACE_ID
    # The secret is printed once; keep only the key id.
    (umask 077; fab agent-gateway api-keys create "$SURFACE_ID" --client-id "$(unique e2e-client)" -o json > setup-key.json)
    KEY_ID=$(json_get setup-key.json 'doc.get("key_id") or ""')
    rm -f setup-key.json
    [ -n "$KEY_ID" ] || fail "api-keys create returned no key_id"
    export KEY_ID
}

verify() {
    expect_json 1 'len(doc) == 1 and doc[0]["key_id"] == env["KEY_ID"] and doc[0]["status"] == "active"' \
        "before the delete the surface has one active key"
    expect_json 2 'doc["success"] is True and not doc.get("warnings")' \
        "the delete succeeds with no api_keys_left_active warning"
    expect_json 3 'len(doc) == 1 and doc[0]["key_id"] == env["KEY_ID"] and doc[0]["status"] == "revoked"' \
        "the deleted surface's key is kept and revoked"
}

cleanup() {
    if [ -n "${SURFACE_ID:-}" ] && fab agent-gateway surfaces get "$SURFACE_ID" -o json > /dev/null 2>&1; then
        fab agent-gateway surfaces delete "$SURFACE_ID" > /dev/null
    fi
    # Once the surface is gone only an unrestricted caller may delete its key; anyone else gets 404, which
    # the runner reports as a key left behind.
    if [ -n "${KEY_ID:-}" ] && [ -n "${SURFACE_ID:-}" ]; then
        fab agent-gateway api-keys delete "$KEY_ID" --agent-id "$SURFACE_ID" --yes > /dev/null
    fi
}
