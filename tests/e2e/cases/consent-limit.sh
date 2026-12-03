# The provider half of "Recipe: limit how long a consent lasts"
# (skills/affinidi-agent-gateway/references/credentials.md). The one-consent half needs a stored consent and
# runs in delegation-mcp.
# setup() stores a client ID and secret and creates an oauth2_authorization_code provider whose endpoints are
# on example.com: nothing contacts them, but the provider check resolves them, so the gateway needs DNS. The
# recipe counts the consents a 30-day limit would end, then sets it. verify() also checks that a limit outside
# one minute to 365 days is refused and that 0 removes it.

setup() {
    PROVIDER_SLUG=$(unique e2e-limit | tr '[:upper:]' '[:lower:]')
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
    MAX_CONSENT_AGE_SECS=2592000
    export PROVIDER_SLUG PROVIDER_UUID MAX_CONSENT_AGE_SECS
}

verify() {
    expect_json 1 'doc.get("active_consents") == 0 and doc.get("ending_consents") == 0' \
        "consent-impact counts no consents on a new provider"
    expect_json 2 'doc.get("id") == env["PROVIDER_UUID"] and doc.get("max_consent_age_secs") == 2592000' \
        "the provider stores the 30-day limit"

    jq -n '{max_consent_age_secs: 30}' > too-short.json
    if fab agent-gateway credential-providers update "$PROVIDER_UUID" --file too-short.json -o json > too-short.out 2>&1; then
        fail "a 30-second limit was accepted" too-short.out
    fi
    grep -q 'max_consent_age_secs must be from 60' too-short.out || fail "the refusal does not name the range" too-short.out
    pass "a limit under one minute is refused"

    jq -n '{max_consent_age_secs: 31536001}' > too-long.json
    if fab agent-gateway credential-providers update "$PROVIDER_UUID" --file too-long.json -o json > too-long.out 2>&1; then
        fail "a limit one second over 365 days was accepted" too-long.out
    fi
    grep -q 'max_consent_age_secs must be from 60 to 31536000' too-long.out \
        || fail "the refusal does not name the range" too-long.out
    pass "a limit over 365 days is refused"

    jq -n '{max_consent_age_secs: 0}' > remove-limit.json
    fab agent-gateway credential-providers update "$PROVIDER_UUID" --file remove-limit.json -o json > removed.json
    jq -e '.max_consent_age_secs == null' removed.json > /dev/null || fail "0 did not remove the limit" removed.json
    pass "max_consent_age_secs 0 removes the limit"
}

cleanup() {
    if [ -n "${PROVIDER_UUID:-}" ] && fab agent-gateway credential-providers get "$PROVIDER_UUID" > /dev/null 2>&1; then
        fab agent-gateway credential-providers delete "$PROVIDER_UUID" > /dev/null
    fi
    local s
    for s in "${PROVIDER_SLUG:+$PROVIDER_SLUG-client-id}" "${PROVIDER_SLUG:+$PROVIDER_SLUG-client-secret}"; do
        if [ -n "$s" ] && fab agent-gateway secrets get "$s" > /dev/null 2>&1; then
            fab agent-gateway secrets delete "$s" > /dev/null
        fi
    done
}
