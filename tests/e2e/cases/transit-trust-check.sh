# Adds a Trust Check to one Transit Point and takes it off again, following "Transit Point Trust Checks" in
# skills/affinidi-agent-gateway/references/surfaces.md. setup() creates a surface with Transit Points `orders` and
# `billing` and no Trust Check, and a Trust Registry record for the element to name. No registry answers here: the
# record's invitation URL does not resolve, so the create answers 502 and keeps the record as `failed`, which is
# enough for a surface save to reference it. The case checks the lists the gateway stores, not a check's result.
# verify() checks that the Change adds the element to `orders` only, and that the Undo, which sends the marker,
# leaves no list and no stored marker behind.
# Serial: saving a surface with Transit Points runs a full in-process reload of every surface.
E2E_SERIAL=1

setup() {
    local routing="$E2E_CASE_DIR/setup-routing.json" listen prefix outbound name tr_name
    fab agent-gateway runtime show surface-routing -o json > "$routing"
    outbound=$(jq -r '.available_outbound_listen_addresses[0] // empty' "$routing")
    [ -n "$outbound" ] || e2e_refuse "no outbound listen address in the routing view; this case needs an outbound listener"
    listen=$(jq -r --arg g "$GATEWAY" \
        '([.available_listen_addresses[] | select(startswith($g))] + .available_listen_addresses)[0]' "$routing")
    prefix=$(jq -r '.channel_path_prefix[0].prefix' "$routing" | sed 's#/$##')
    start_target a2a

    TR_NAME=$(unique tc-registry)
    export TR_NAME
    tr_name=$TR_NAME
    jq -n --arg name "$tr_name" \
        '{name: $name, description: "", oob_url: "https://trust-registry.invalid/oob?_oob=e30", did_method: "peer"}' \
        > "$E2E_CASE_DIR/setup-tr.json"
    fab agent-gateway trust-registries create --file "$E2E_CASE_DIR/setup-tr.json" -o json \
        > "$E2E_CASE_DIR/setup-tr-create.out" 2>&1 || true
    fab agent-gateway trust-registries list -o json > "$E2E_CASE_DIR/setup-tr-list.json"
    TR_ID=$(jq -r --arg name "$tr_name" '[(.items? // .)[] | select(.name == $name) | .id][0] // empty' \
        "$E2E_CASE_DIR/setup-tr-list.json")
    [ -n "$TR_ID" ] || e2e_refuse "the gateway kept no Trust Registry record for an invitation that does not resolve"
    export TR_ID
    jq -n --arg tr "$TR_ID" '{id: "orders-recognised", name: "Orders agent recognised", trust_registry_id: $tr,
        query_type: "recognition", query: {authority_id: "did:web:authority.example", entity_id: "did:web:orders.example",
        action: "is", resource: "registeredAgent"}, timeout_secs: 3}' > "$E2E_CASE_DIR/trust-check.json"

    name=$(unique tc-transit)
    jq -n --arg name "$name" --arg route "$prefix/$name" --arg listen "$listen" --arg target "$A2A_URL" \
        --arg outbound "$outbound" '{name: $name, target: {endpoint: $target},
          access_point: {listen_address: $listen, route: $route, protocol: "a2a"},
          transit: {outbound_listen_address: $outbound,
            points: [{alias: "orders", name: "Orders agent", target_endpoint: $target, protocol: "a2a"},
                     {alias: "billing", name: "Billing agent", target_endpoint: $target, protocol: "a2a"}]}}' \
        > "$E2E_CASE_DIR/setup-surface.json"
    fab agent-gateway surfaces create --file "$E2E_CASE_DIR/setup-surface.json" -o json > "$E2E_CASE_DIR/setup-created.json"
    SURFACE_ID=$(jq -r '.surface_id // empty' "$E2E_CASE_DIR/setup-created.json")
    [ -n "$SURFACE_ID" ] || fail "the surface create returned no surface_id" "$E2E_CASE_DIR/setup-created.json"
    export SURFACE_ID
}

verify() {
    expect_json 1 'doc["points"] == [{"alias": "orders", "checks": []}, {"alias": "billing", "checks": []}]' \
        "before the change no Transit Point holds a check"
    expect_json 3 'doc["points"] == [{"alias": "orders", "checks": ["orders-recognised"]}, {"alias": "billing", "checks": []}]' \
        "the change adds the element to orders only"
    expect_json 3 'doc["trust_check_split"] == True' "the gateway stores the marker while a list exists"
    expect_json 4 'doc["points"] == [{"alias": "orders", "checks": []}, {"alias": "billing", "checks": []}]' \
        "the undo with the marker removes the check"
    expect_json 4 'doc["trust_check_split"] is None' "no marker is stored once no list is left"
}

cleanup() {
    if [ -n "${SURFACE_ID:-}" ] && fab agent-gateway surfaces get "$SURFACE_ID" -o json > /dev/null 2>&1; then
        fab agent-gateway surfaces delete "$SURFACE_ID" > /dev/null
    fi
    # The create keeps the record even when it answers 502, so find it by name if setup never learned its id.
    if [ -z "${TR_ID:-}" ] && [ -n "${TR_NAME:-}" ]; then
        TR_ID=$(fab agent-gateway trust-registries list -o json \
            | jq -r --arg name "$TR_NAME" '[(.items? // .)[] | select(.name == $name) | .id][0] // empty')
    fi
    if [ -n "${TR_ID:-}" ] && fab agent-gateway trust-registries get "$TR_ID" -o json > /dev/null 2>&1; then
        fab agent-gateway trust-registries delete "$TR_ID" > /dev/null
    fi
}
