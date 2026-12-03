# Recipe: deactivate a credential provider (skills/affinidi-agent-gateway/references/credentials.md).
# setup() starts an MCP upstream, creates a caller API key, an oauth2_authorization_code provider whose
# endpoints are on example.com (nothing contacts them, but the provider check resolves them, so the gateway
# needs DNS), and an MCP surface that authenticates callers with the key and binds the provider to the echo
# tool. The recipe deactivates the provider and calls the tool as a user without a grant. verify() expects
# 503 Delegated credentials unavailable, then activates the provider again and expects the consent link back.

setup() {
    start_target mcp MCP_URL
    fab agent-gateway runtime show surface-routing -o json > routing.json
    local listen prefix name caller_value
    listen=$(jq -r --arg gw "$GATEWAY" \
        '[.available_listen_addresses[] | select(. == $gw)][0] // .available_listen_addresses[0]' routing.json)
    prefix=$(jq -r '.channel_path_prefix[0].prefix' routing.json)
    CALLER_SECRET_ID=$(unique caller-key)
    caller_value="e2e-$E2E_RUN_ID-caller"
    printf '%s' "$caller_value" | fab agent-gateway secrets create --name "$CALLER_SECRET_ID" --secret-id "$CALLER_SECRET_ID" \
        --value-stdin -o json > /dev/null
    PROVIDER_SLUG=$(unique e2e-deact | tr '[:upper:]' '[:lower:]')
    printf '%s' e2e-client | fab agent-gateway secrets create --name "$PROVIDER_SLUG-client-id" \
        --secret-id "$PROVIDER_SLUG-client-id" --value-stdin -o json > /dev/null
    printf '%s' "e2e-$E2E_RUN_ID-client-secret" | fab agent-gateway secrets create --name "$PROVIDER_SLUG-client-secret" \
        --secret-id "$PROVIDER_SLUG-client-secret" --value-stdin -o json > /dev/null
    jq -n --arg slug "$PROVIDER_SLUG" '{name: $slug, provider_id: $slug,
        provider_type: "oauth2_authorization_code", authorization_endpoint: "https://example.com/authorize",
        token_endpoint: "https://example.com/token", client_id_secret_ref: ($slug + "-client-id"),
        client_secret_secret_ref: ($slug + "-client-secret"), default_scopes: ["read"]}' > setup-provider-doc.json
    fab agent-gateway credential-providers create --file setup-provider-doc.json -o json > setup-provider.json
    PROVIDER_UUID=$(jq -r .id setup-provider.json)
    TOOL_NAME=echo
    name=$(unique deact-mcp)
    jq -n --arg name "$name" --arg listen "$listen" --arg route "$prefix/$name" --arg endpoint "$MCP_URL/mcp" \
        --arg secret "$CALLER_SECRET_ID" --arg p "$PROVIDER_UUID" --arg tool "$TOOL_NAME" '{name: $name,
        access_point: {listen_address: $listen, route: $route, protocol: "mcp",
            caller_authentication: {methods: [{type: "api_key",
                extraction: {source: "http_header", field: "X-API-Key"}, secret_id: $secret}]}},
        target: {endpoint: $endpoint},
        outbound_credentials: [{credential_provider_id: $p, required_for: {tools: [$tool]}}]}' > setup-surface-doc.json
    fab agent-gateway surfaces create --file setup-surface-doc.json -o json > setup-surface.json
    SURFACE_ID=$(jq -r .surface_id setup-surface.json)
    CALLER_AUTH_HEADER_FILE="$E2E_CASE_DIR/caller.hdr"
    (umask 077; printf 'X-API-Key: %s\n' "$caller_value" > "$CALLER_AUTH_HEADER_FILE")
    export CALLER_SECRET_ID PROVIDER_SLUG PROVIDER_UUID TOOL_NAME SURFACE_ID CALLER_AUTH_HEADER_FILE
}

verify() {
    expect_json 1 'doc.get("id") == env["PROVIDER_UUID"] and doc.get("deactivated_at") is not None' \
        "the provider is deactivated"
    expect_block 2 'HTTP 503'
    expect_block 2 'Delegated credentials unavailable'
    expect_block 2 '-32603'

    fab agent-gateway api post "/v1/credential-providers/$PROVIDER_UUID/activate" > activated.json
    jq -e '.deactivated_at == null' activated.json > /dev/null || fail "activate left deactivated_at set" activated.json
    local url code
    url=$(fab agent-gateway surfaces get "$SURFACE_ID" -o json | jq -r '.access_point.listen_address + .access_point.route')
    code=$(curl -sS -o consent.json -w '%{http_code}' -X POST "$url" -H @"$CALLER_AUTH_HEADER_FILE" \
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
        -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{}}}')
    [ "$code" = 401 ] || fail "after activate the call returned $code, not 401" consent.json
    jq -e '.type == "https://affinidi.com/atg/errors/consent-required"' consent.json > /dev/null \
        || fail "after activate the call did not ask for consent" consent.json
    pass "an active provider asks for consent again"
}

cleanup() {
    if [ -n "${SURFACE_ID:-}" ] && fab agent-gateway surfaces get "$SURFACE_ID" > /dev/null 2>&1; then
        fab agent-gateway surfaces delete "$SURFACE_ID" > /dev/null
    fi
    if [ -n "${PROVIDER_UUID:-}" ] && fab agent-gateway credential-providers get "$PROVIDER_UUID" > /dev/null 2>&1; then
        fab agent-gateway credential-providers delete "$PROVIDER_UUID" > /dev/null
    fi
    local s
    for s in "${CALLER_SECRET_ID:-}" "${PROVIDER_SLUG:+$PROVIDER_SLUG-client-id}" \
        "${PROVIDER_SLUG:+$PROVIDER_SLUG-client-secret}"; do
        if [ -n "$s" ] && fab agent-gateway secrets get "$s" > /dev/null 2>&1; then
            fab agent-gateway secrets delete "$s" > /dev/null
        fi
    done
}
