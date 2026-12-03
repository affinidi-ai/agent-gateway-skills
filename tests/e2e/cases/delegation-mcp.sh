# priority: P2
# The MCP half of "Recipe: per-user delegation, MCP and A2A", the one-consent step of "Recipe: limit how
# long a consent lasts", then "Recipe: offboard a user or respond to a compromise"
# (skills/affinidi-agent-gateway/references/credentials.md).
# Needs more than the usual rig:
# - E2E_LOOPBACK_TARGETS lists idp, for a gateway configured for testing to accept that exact loopback
#   authorization and token endpoint: the provider check refuses an http authorization endpoint and a
#   loopback address otherwise.
# - E2E_PUBLIC_GATEWAY_URL is an https origin that reaches the same
#   gateway with a certificate curl trusts. It becomes the provider's callback_url. The consent start POST
#   sets a __Host- cookie, which curl keeps only over https, and the callback refuses a sign-in without it.
# setup() starts an MCP upstream and the test IdP, creates a caller API key and a surface that authenticates
# with it. The recipe creates the provider, sets its callback_url, binds it to one tool, walks the consent
# flow with curl standing in for the browser (start page, form POST with Origin, cookie jar), limits the
# consent, then revokes the user. No identity slot is needed, because the vault keys grants on the surface
# ID when the request names no agent DID. One API key stands in for a per-user JWT, because the test IdP
# serves no JWKS.

surface_url() {
    jq -r '.access_point.listen_address + .access_point.route' surface.json
}

call_status() {
    curl -sS -o "$1" -w '%{http_code}' -X POST "$(surface_url)" -H @"$CALLER_AUTH_HEADER_FILE" \
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d @call.json
}

# Walk the consent link in the consent-required body $1 as a browser would; print the callback page.
sign_in() {
    (
        umask 077
        jq -r '"url = \"" + .consent_required[0].authorization_url + "\""' "$1" > again-start.curl
        jq -r '"url = \"" + (.consent_required[0].authorization_url | sub("\\?.*$"; "")) + "\""' "$1" \
            > again-continue.curl
        local origin
        origin=$(jq -r '.consent_required[0].authorization_url | capture("^(?<o>https://[^/]+)").o' "$1")
        rm -f again-cookies.txt
        curl -sS -c again-cookies.txt -K again-start.curl -o again-start.html
        sed -n 's/.*name="state" value="\([^"]*\)".*/\1/p' again-start.html \
            | jq -Rr '"data = \"state=" + @uri + "\""' >> again-continue.curl
        curl -sSL -b again-cookies.txt -c again-cookies.txt -K again-continue.curl -H "Origin: $origin"
    )
}

setup() {
    e2e_loopback_listed idp \
        || e2e_refuse "E2E_LOOPBACK_TARGETS must list idp for a gateway configured for testing to accept its exact loopback endpoints"
    case "${E2E_PUBLIC_GATEWAY_URL:-}" in
        https://*) ;;
        *) e2e_refuse "E2E_PUBLIC_GATEWAY_URL must be an https origin that reaches this gateway with a certificate curl trusts" ;;
    esac
    start_target mcp MCP_URL
    start_target idp IDP_URL --lan
    fab agent-gateway runtime show surface-routing -o json > routing.json
    local listen prefix name caller_value
    listen=$(jq -r --arg gw "$GATEWAY" \
        '[.available_listen_addresses[] | select(. == $gw)][0] // .available_listen_addresses[0]' routing.json)
    prefix=$(jq -r '.channel_path_prefix[0].prefix' routing.json)
    name=$(unique deleg-mcp)
    CALLER_SECRET_ID=$(unique caller-key)
    caller_value="e2e-$E2E_RUN_ID-caller"
    printf '%s' "$caller_value" | fab agent-gateway secrets create --name "$CALLER_SECRET_ID" --secret-id "$CALLER_SECRET_ID" \
        --value-stdin -o json > /dev/null
    jq -n --arg name "$name" --arg listen "$listen" --arg route "$prefix/$name" --arg endpoint "$MCP_URL/mcp" \
        --arg secret "$CALLER_SECRET_ID" '{name: $name,
        access_point: {listen_address: $listen, route: $route, protocol: "mcp",
            caller_authentication: {methods: [{type: "api_key",
                extraction: {source: "http_header", field: "X-API-Key"}, secret_id: $secret}]}},
        target: {endpoint: $endpoint}}' > setup-surface-doc.json
    fab agent-gateway surfaces create --file setup-surface-doc.json -o json > setup-surface.json
    SURFACE_ID=$(jq -r .surface_id setup-surface.json)
    CALLER_AUTH_HEADER_FILE="$E2E_CASE_DIR/caller.hdr"
    (umask 077; printf 'X-API-Key: %s\n' "$caller_value" > "$CALLER_AUTH_HEADER_FILE")
    TOOL_NAME=echo
    PROVIDER_SLUG=$(unique e2e-idp | tr '[:upper:]' '[:lower:]')
    IDP_CLIENT_ID=e2e-client
    IDP_CLIENT_SECRET="e2e-$E2E_RUN_ID-client-secret"
    AUTHORIZE_URL="$IDP_URL/authorize"
    TOKEN_URL="$IDP_URL/token"
    PUBLIC_GATEWAY_URL=${E2E_PUBLIC_GATEWAY_URL%/}
    # The caller identity hash of an api_key caller on a surface with no tenant.
    USER_HASH=$("$PYTHON" -c 'import hashlib, json, sys
doc = json.dumps(["api_key", "", None, sys.argv[1]], separators=(",", ":"))
print(hashlib.sha256(doc.encode()).hexdigest())' "$CALLER_SECRET_ID")
    export SURFACE_ID CALLER_SECRET_ID CALLER_AUTH_HEADER_FILE TOOL_NAME PROVIDER_SLUG IDP_CLIENT_ID \
        IDP_CLIENT_SECRET AUTHORIZE_URL TOKEN_URL PUBLIC_GATEWAY_URL USER_HASH
}

verify() {
    local route
    route=$(jq -r .oauth_callback_route routing.json)
    expect_block 1 '"callback_path"'
    "$PYTHON" - provider-callback.json "$route" <<'PY' || fail "callback_path is not <oauth_callback_route>/<id>, or callback_url is not the public URL plus it" provider-callback.json
import json, os, sys
doc = json.load(open(sys.argv[1]))
path = sys.argv[2] + "/" + doc["id"]
ok = doc["provider_id"] == os.environ["PROVIDER_SLUG"] and doc["callback_path"] == path \
    and doc["callback_url"] == os.environ["PUBLIC_GATEWAY_URL"] + path
sys.exit(0 if ok else 1)
PY
    pass "the callback path ends in the provider's id, and callback_url is set from it by an update"

    expect_json 2 'doc[-1]["consent_mode"] == "on_demand" and doc[-1]["required_for"] == {"tools": [env["TOOL_NAME"]]}' \
        "the binding is saved with the tool filter"
    expect_block 3 'HTTP 401'
    expect_json 3 'doc.get("type") == "https://affinidi.com/atg/errors/consent-required" and doc.get("authorization_url", "").startswith(env["PUBLIC_GATEWAY_URL"]) and "/start?" in doc.get("authorization_url", "")' \
        "the first call asks for consent with the gateway's start page"
    jq -e 'has("_debug_user_hash") | not' consent.json > /dev/null \
        || fail "the consent-required body still carries _debug_user_hash" consent.json
    pass "the consent-required body carries no debug identity fields"

    target_requests IDP_URL > idp-requests.json
    "$PYTHON" - idp-requests.json provider-callback.json <<'PY' || fail "the IdP did not get redirect_uri equal to callback_url"
import json, sys, urllib.parse as u
reqs = json.load(open(sys.argv[1]))
want = json.load(open(sys.argv[2]))["callback_url"]
seen = [dict(u.parse_qsl(u.urlsplit(r["path"]).query)).get("redirect_uri")
        for r in reqs if r["method"] == "GET" and r["path"].startswith("/authorize")]
sys.exit(0 if seen and all(s == want for s in seen) else 1)
PY
    pass "redirect_uri sent to the IdP is the provider's callback_url"

    expect_block 4 'Authorization Successful'
    expect_block 4 'upstream saw Authorization: Bearer'
    expect_block 4 'HTTP 200'
    expect_block 4 "\"user_identity_hash\": \"$USER_HASH\""

    expect_json 5 'doc.get("consent_expires_at") is not None' "the limited consent has an end"

    expect_json 6 'isinstance(doc, list) and len(doc) >= 1' "the user holds a grant before revoke-user"
    expect_block 6 '"revoked": [1-9]'
    expect_block 6 '^0$'
    expect_block 7 'HTTP 401'
    expect_block 7 'consent-required'

    curl -sS -D headers.txt -o /dev/null -X POST "$(surface_url)" -H @"$CALLER_AUTH_HEADER_FILE" \
        -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d @call.json
    if grep -qi '^www-authenticate:' headers.txt; then
        fail "the consent-required 401 carries a WWW-Authenticate header" headers.txt
    fi
    pass "the consent-required 401 has no WWW-Authenticate header"

    # A start POST with another origin's Origin and a valid state is refused with 403 and the fixed page.
    # The page is the same for a bad or reused state (400), so the status and a real state are required.
    local code
    code=$(call_status consent-forged.json)
    [ "$code" = 401 ] || fail "consent was not asked again (HTTP $code)" consent-forged.json
    (
        umask 077
        jq -r '"url = \"" + .consent_required[0].authorization_url + "\""' consent-forged.json > forged-start.curl
        jq -r '"url = \"" + (.consent_required[0].authorization_url | sub("\\?.*$"; "")) + "\""' consent-forged.json \
            > forged.curl
        curl -sS -K forged-start.curl -o forged-start.html
        sed -n 's/.*name="state" value="\([^"]*\)".*/\1/p' forged-start.html \
            | jq -Rr '"data = \"state=" + @uri + "\""' >> forged.curl
    )
    grep -q '^data = "state=[^"]' forged.curl || fail "the start page held no state to send" forged-start.html
    code=$(curl -sS -K forged.curl -H 'Origin: https://attacker.example.com' -o forged.html -w '%{http_code}') || true
    [ "$code" = 403 ] || fail "a start POST from another origin answered HTTP $code, not 403" forged.html
    grep -q 'Authorization Failed' forged.html || fail "the cross-origin refusal is not the Authorization Failed page" forged.html
    pass "a start POST from another origin is refused with 403 and the fixed Authorization Failed page"

    # KI-18: the CLI help says (sha256:...), but the direct-path hash has no prefix.
    code=$(call_status consent-again.json)
    [ "$code" = 401 ] || fail "consent was not asked again (HTTP $code)" consent-again.json
    sign_in consent-again.json > callback-again.html
    grep -q 'Authorization Successful' callback-again.html || fail "the second sign-in did not complete" callback-again.html
    fab agent-gateway delegation-vault revoke-user "sha256:$USER_HASH" -o json > revoke-prefixed.json
    jq -e '.revoked == 0' revoke-prefixed.json > /dev/null || fail "a sha256: prefixed hash revoked grants" revoke-prefixed.json
    fab agent-gateway delegation-vault revoke-user "$USER_HASH" -o json > revoke-bare.json
    jq -e '.revoked >= 1' revoke-bare.json > /dev/null || fail "the bare hash revoked nothing" revoke-bare.json
    pass "revoke-user matches the bare hash only"
}

cleanup() {
    if [ -n "${USER_HASH:-}" ]; then
        fab agent-gateway delegation-vault revoke-user "$USER_HASH" -o json > /dev/null 2>&1 || true
    fi
    if [ -n "${SURFACE_ID:-}" ] && fab agent-gateway surfaces get "$SURFACE_ID" > /dev/null 2>&1; then
        fab agent-gateway surfaces delete "$SURFACE_ID" > /dev/null
    fi
    # provider.json holds the create's answer; the callback update writes provider-callback.json.
    local provider_uuid s
    provider_uuid=$(jq -r '.id // empty' provider.json 2>/dev/null || true)
    if [ -n "$provider_uuid" ] && fab agent-gateway credential-providers get "$provider_uuid" > /dev/null 2>&1; then
        fab agent-gateway credential-providers delete "$provider_uuid" > /dev/null
    fi
    for s in "${CALLER_SECRET_ID:-}" "${PROVIDER_SLUG:+$PROVIDER_SLUG-client-id}" \
        "${PROVIDER_SLUG:+$PROVIDER_SLUG-client-secret}"; do
        if [ -n "$s" ] && fab agent-gateway secrets get "$s" > /dev/null 2>&1; then
            fab agent-gateway secrets delete "$s" > /dev/null
        fi
    done
}
