# Reads the log redaction settings and counts redaction markers in the log archive, from
# references/operations.md "Turn on log redaction". The change itself edits gateway.json and restarts
# the gateway, so the case runs only the Before and Verify blocks against the gateway as it is.
# Blocks: 1 read logging.redaction from the file on disk, 2 download the log and count markers.
# Redaction is on unless gateway.json sets enabled to false, so a gateway with no redaction block counts
# as on. A `rules` key replaces the built-in rules, and an empty list turns redaction off.

setup() {
    # Make the gateway write one line that a built-in rule redacts, as the recipe's Verify says. A refused
    # JWKS URI is logged whole, and its access_token query value matches the built-in rule
    # "Access and refresh tokens". A loopback URI is refused before anything is fetched.
    if fab agent-gateway jwt-verification-strategies validate-jwks-uri \
        'http://127.0.0.1:9/jwks.json?access_token=redaction-check' > setup-probe.out 2>&1; then
        fail "the loopback JWKS URI was accepted, so no refusal was logged" setup-probe.out
    fi
}

verify() {
    expect_json 1 'isinstance(doc["custom_rules"], int) and doc["enabled"] in (True, False) and doc["rules_key"] in (True, False)' \
        "the Before block reads whether redaction is on, whether rules replace the built-in ones, and how many"
    local enabled rules_key custom
    enabled=$(json_get "$(e2e_block_file 1)" 'doc["enabled"]')
    rules_key=$(json_get "$(e2e_block_file 1)" 'doc["rules_key"]')
    custom=$(json_get "$(e2e_block_file 1)" 'doc["custom_rules"]')
    if [ "$enabled" != true ]; then
        pass "redaction is switched off in this gateway's gateway.json, so no marker count is expected"
    elif [ "$rules_key" != true ]; then
        expect_block 2 '^[1-9][0-9]*$'
    elif [ "$custom" = 0 ]; then
        pass "gateway.json sets an empty rules list, which turns redaction off, so no marker count is expected"
    else
        expect_block 2 '^[0-9]+$'
        pass "gateway.json sets its own rules, so the probe line may match none of them"
    fi
}
