# Reads the log redaction settings and counts redaction markers in the log archive, from
# references/operations.md "Turn on log redaction". The change itself edits gateway.json and restarts
# the gateway, so the case runs only the Before and Verify blocks against the gateway as it is.
# Blocks: 1 read logging.redaction from the file on disk, 2 download the log and count markers.
# Redaction is on unless gateway.json sets enabled to false, so a gateway with no redaction block counts
# as on.

verify() {
    expect_json 1 'isinstance(doc["custom_rules"], int) and doc["enabled"] in (True, False)' \
        "the Before block reads whether redaction is on and how many custom rules replace the built-in ones"
    if [ "$(json_get "$(e2e_block_file 1)" 'doc["enabled"]')" = true ]; then
        expect_block 2 '^[1-9][0-9]*$'
    else
        pass "redaction is switched off in this gateway's gateway.json, so no marker count is expected"
    fi
}
