# Credentials: secrets, target credentials and delegated OAuth

Load this file when an upstream needs a credential, a call returns 500 or 503 `Target authentication failed`,
401 `consent-required`, 503 `Delegated credentials unavailable` or an MCP `input_required` consent link, a user
leaves, a consent should end, or a credential may be compromised.

## Contents

[Before you change anything](#before-you-change-anything) ·
[Three things called credentials](#three-things-called-credentials) · [Secrets](#secrets) ·
[Certificates](#certificates) ·
[Recipe: static target credential](#recipe-static-target-credential) ·
[Recipe: rotate a secret with no downtime](#recipe-rotate-a-secret-with-no-downtime) ·
[Credential providers and the callback URL](#credential-providers-and-the-callback-url) ·
[Recipe: per-user delegation, MCP and A2A](#recipe-per-user-delegation-mcp-and-a2a) ·
[Consent modes and the clients that can use them](#consent-modes-and-the-clients-that-can-use-them) ·
[External consent and the connect API](#external-consent-and-the-connect-api) ·
[The delegation vault](#the-delegation-vault) ·
[Recipe: limit how long a consent lasts](#recipe-limit-how-long-a-consent-lasts) ·
[Recipe: deactivate a credential provider](#recipe-deactivate-a-credential-provider) ·
[Recipe: offboard a user or respond to a compromise](#recipe-offboard-a-user-or-respond-to-a-compromise) ·
[When it fails](#when-it-fails) · [Known issues here](#known-issues-here)

## Before you change anything

None of these commands prints a secret value or a token.

```bash
fabric agent-gateway secrets list -o json              # metadata only; no secrets call returns a value
fabric agent-gateway credential-providers list -o json # no secret refs and no callback_path; use get <uuid> for those
fabric agent-gateway delegation-vault list -o json     # grants: metadata only, never tokens
fabric agent-gateway runtime show surface-routing -o json | jq .oauth_callback_route
fabric agent-gateway surfaces get <surface-id> -o json | jq '{auth: .target.auth, outbound_credentials}'
```

By default the `secrets`, `credential-providers` and `delegation-vault` commands need the `administrator` role,
`surfaces` reads need only `user`, and `runtime show surface-routing` needs no role for a session. An access
token with explicit scopes needs `settings.view` for `runtime show surface-routing` and gets 403 without it
(`ROUTE_SCOPES` in `src/auth_manager/route_scopes.rs`), so add `--scope settings.view` when you create one for
these reads. A tenant's access token lists only its own tenant's grants. `delegation-vault revoke`,
`revoke-user` and a consent limit answer 403 to anything but a dashboard session or an appliance-wide access
token.

## Three things called credentials

| What | Who holds it | Where it is configured | Read |
| --- | --- | --- | --- |
| The caller's credential (API key, JWT, DID, mTLS, or a gateway-issued MCP token) | the agent calling the surface | `access_point.caller_authentication`, or on an MCP surface `mcp_http.authorization` instead | [identity.md](identity.md) |
| A target credential: one key or service token the gateway sends to the upstream for every caller | the gateway's secret store, or a credential provider | `target.auth` | [Recipe: static target credential](#recipe-static-target-credential) |
| A per-user delegated OAuth token: the upstream sees each user's own token | the delegation vault | `outbound_credentials[]` plus a credential provider | [Recipe: per-user delegation, MCP and A2A](#recipe-per-user-delegation-mcp-and-a2a) |

Two OAuth legs exist: an MCP client obtaining a gateway-issued token for a surface that sets
`mcp_http.authorization` (a token-exchange or JWT-bearer grant at the `sts.mcp_issuer` profile, never a browser
sign-in, [KI-27](known-issues.md); see [identity.md](identity.md#mcp-client-sign-in)), and the gateway
obtaining a user's token from a provider, which is this file.

## Secrets

A secret is a named value in the gateway's store. Create takes `name`, `secret_id` and `value`; the
server does not derive `secret_id` from the name (only the dashboard does), refuses a duplicate with 400,
refuses a `secret_id` that starts with `atgk_`, which API key IDs use,
and never lets `secret_id` change afterwards. Pass the value on standard input
so it stays out of shell history and process lists: `--value-stdin` removes one trailing line ending (`\n` or `\r\n`),
while `--value` stores its argument exactly as given.

- No secrets call returns the value: `create`, `get`, `update` and `list` answer with the secret's metadata only,
  so `--reveal` shows nothing more for a secret. To show a user that a secret exists, use
  `fabric agent-gateway secrets list -o json`.
- A field refers to a secret in one of two forms, and each field accepts only its own:

| Form | Fields |
| --- | --- |
| Bare `<secret_id>` | `target.auth`, a Transit Point's `target_auth`, source-auth `api_key`, the A2A proxy's Direct Line `backend.secret_id`, OTLP `opentelemetry.auth.secret_id`, the STS `client_secret_ref`, every credential-provider `*_secret_ref` |
| `"$SECRET:<secret_id>"` | string values in `custom_metadata.payload`. Only a whole string is resolved: `"Bearer $SECRET:x"` is sent literally |

- A surface save checks that the secrets named by `target.auth`, a transit `target_auth` and source-auth
  `api_key` exist, and refuses with 400 `Secret reference is not accessible`. On a surface without a tenant
  it does not check `$SECRET:` references, so a typo there saves and fails only on a request.
- `fabric agent-gateway secrets delete` refuses a secret that a surface, credential provider, A2A proxy or STS
  client still uses, with 409 `The secret is in use; remove its references first, or delete it with force=true`,
  and the body names the records you may view. Remove the references first. To delete it anyway, which breaks
  every record that uses it on its next request, send
  `fabric agent-gateway api delete "/v1/secrets/<id>?force=true"` with the secret's UUID `id`.
- An appliance-wide secret that an integration endpoint uses is refused first, with 409
  `The secret is used by these integration endpoints: <names>`, and `force=true` does not skip it
  (`delete_secret` in `src/secrets/handlers.rs`). Change those endpoints to another secret first.
- Secrets live where `secrets_backend` in `config.toml` says ([operations.md](operations.md#configuration-files)). `filesystem`, the default, is the only working
  one: `aws` starts, but every secret call then fails with
  `AWS Secrets Manager backend not yet implemented. Please use filesystem backend.`, and any other value logs
  a warning and uses `filesystem`. Whether the files are encrypted is [KI-03](known-issues.md).

## Certificates

Certificates are a separate store for mTLS, `fabric agent-gateway certificates`; reading and writing need
`administrator` by default. A certificate has `name`, `certificate_pem`, an optional `private_key_pem` and a
`kind`:

- `ca`, a trust anchor. When the gateway checks client certificates on its listeners (see
  `fabric agent-gateway runtime show networking`), it loads every active one at startup, and an `mtls`
  caller-auth method names them in `"trust": {"type": "ca", "ca_certificate_ids": [...]}`.
- `client_leaf`, one client's certificate, for `"trust": {"type": "pinned", "certificate_ids": [...]}` and for
  a `from_mtls` identity ([identity.md](identity.md)), which refuses any other kind.
- `server_leaf`, the default when `kind` is left out. The startup check skips it, so set `kind` on every
  certificate you add for mTLS.

fabric shows `private_key_pem` as the mask unless you pass `--reveal`; the API returns the key itself to anyone
with `certificates.view`. `certificates update` changes only the fields you send, so leave `private_key_pem` out
to keep the stored key. The `mtls` method and the listener settings: [identity.md](identity.md).

## Recipe: static target credential

Use it when the upstream needs one key or token from the gateway, whoever the caller is. This is also
the shared-secret way of closing the direct path to the upstream ([identity.md](identity.md)).

**Confirm with the user:** from the update on, the gateway sends the header on every request except a public
discovery read (a `GET` or `HEAD` that skips caller authentication) and a request whose caller credential failed;
if the secret is missing, the requests that would carry it get 500 instead of reaching the upstream, and if its
value is wrong, the upstream's own 401 or 403.

**Before.** `fabric agent-gateway surfaces get <surface-id> -o json | jq .target.auth` must be `null`, and the upstream
must already accept the key. The gateway sends the credential only to the Target's scheme, host and port, at
the Target's path or below it; a request whose path leaves it, such as `/route/%2e%2e/admin`, gets 400 and is
not forwarded.

**Change.** Store the key, then add `target.auth` to the surface. The shape is
`{"method":{"static_secret":{"secret_id","header_name","header_format"}},"fallback":"reject"}`, where
`header_format` defaults to `{value}` and `fallback` to `reject`. To send a token that a client-credentials,
JWT bearer or API-key credential provider issues instead, use
`{"method":{"credential_provider":{"provider_id":"<provider UUID>"}}}`, sent as `Authorization: Bearer <token>`
by default; a provider that needs a user's consent is refused. `"method": "credential_lookup"` is refused with
400. A save is also refused with 400 when the header name is invalid or one the gateway sets itself, another
credential on the same leg sends it, or `header_format` does not hold exactly one `{value}`. A credential for a
Target that is not `https`, or on an Access Point that authenticates no caller, is saved with a `Warning`
header, and refused while `[credential_policy]` `target_https` or `target_source_auth` in `config.toml` is
`enforce`. Check key spelling inside `auth` yourself: the gateway rejects an unknown key directly under `target`
but ignores a misspelled one inside `auth`, so `header_fomat` silently falls back to `{value}`.

<!-- e2e: target-auth-mcp -->
```bash
SECRET_ID="${SECRET_ID:?set SECRET_ID to a new secret id, for example orders-upstream-key}"
UPSTREAM_KEY_VALUE="${UPSTREAM_KEY_VALUE:?export the upstream key in UPSTREAM_KEY_VALUE}"
printf '%s' "$UPSTREAM_KEY_VALUE" | fabric agent-gateway secrets create --name "$SECRET_ID" \
  --secret-id "$SECRET_ID" --value-stdin -o json | jq '{id, secret_id, updated_at}'
```

<!-- e2e: target-auth-mcp -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the surface in front of the upstream}"
SECRET_ID="${SECRET_ID:?set SECRET_ID}"
HEADER_NAME="${HEADER_NAME:-Authorization}"
[ -n "${HEADER_FORMAT:-}" ] || HEADER_FORMAT='Bearer {value}'
fabric agent-gateway surfaces get "$SURFACE_ID" -o json > surface.json
jq --arg s "$SECRET_ID" --arg h "$HEADER_NAME" --arg f "$HEADER_FORMAT" '.target.auth = {
    method: {static_secret: {secret_id: $s, header_name: $h, header_format: $f}},
    fallback: "reject"}' surface.json > surface-new.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file surface-new.json -o json > /dev/null
fabric agent-gateway surfaces get "$SURFACE_ID" -o json | tee surface.json | jq .target.auth
```

**Verify.** One request through the surface must succeed. The gateway reads the secret on every
request and sends it as one value, so the first call after the update already
carries it.

<!-- e2e: target-auth-mcp -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' -X POST "$URL" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

For an A2A agent the change is the same and only the call differs:

<!-- e2e: target-auth-a2a -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the A2A surface}"
SECRET_ID="${SECRET_ID:?set SECRET_ID to an existing secret}"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json | jq --arg s "$SECRET_ID" '.target.auth = {method: {static_secret:
  {secret_id: $s, header_name: "Authorization", header_format: "Bearer {value}"}}, fallback: "reject"}' > surface-new.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file surface-new.json -o json > /dev/null
URL="$(fabric agent-gateway surfaces get "$SURFACE_ID" -o json | jq -r '.access_point.listen_address + .access_point.route')"
curl -sS -w '\nHTTP %{http_code}\n' -X POST "$URL" -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0",
  "id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m1",
  "parts":[{"kind":"text","text":"ping"}]}}}'
```

**Undo.** **Confirm with the user:** the upstream stops receiving the key on the next request. Remove `.target.auth` with `jq 'del(.target.auth)'` and `fabric agent-gateway surfaces update`, and only then
`fabric agent-gateway secrets delete <secret-id>`, which refuses with 409 while a surface still names the secret.

**If it fails.** A 500 `Target authentication failed` with `reason` `target_auth_misconfigured` (on MCP, a
JSON-RPC `-32603` error with `error.data.reason`) is a missing secret, see [When it fails](#when-it-fails). An upstream 401 or 403 means a wrong header name, format or value.

## Recipe: rotate a secret with no downtime

**Confirm with the user:** which system holds the other side of the key, and that it can accept the old
and the new value at the same time. Only source-auth API keys overlap on the gateway side.

**Before.** Find every consumer of the secret, because each picks up a new value differently:
`fabric agent-gateway surfaces list -o json | jq --arg s <secret-id> '[.[] | select(tostring | contains($s)) | .surface_id]'`.
The match is on a substring, so check each hit.

| Consumer | When the new value applies | Order of the rotation |
| --- | --- | --- |
| `target.auth`, transit `target_auth`, `proxy://` | next request | upstream accepts both, update the secret, upstream drops the old one |
| Source-auth API key (callers present it) | up to 60 seconds; a comma-separated value holds several keys at once | set `old,new`, move the callers, set `new` |
| Credential provider client ID, client secret, API key | next use; a cached service token is requested again | rotate at the IdP with both valid, then update |
| OTLP collector auth | only after `fabric agent-gateway metrics config set` or a restart | update the secret, then re-save the metrics config unchanged and read its `message` |
| STS client secret | at once, with no overlap | coordinate with the client |
| Direct Line secret (A2A proxy) | next request | new secret in Copilot Studio, update, revoke the old one there |

**Change.** An update changes the value only when the document says `"update_value": true`, and the
CLI refuses a document with `value` but no `update_value`. An update also clears `description` when the
document leaves it out, so carry it over.

<!-- e2e: secret-rotate-a2a -->
```bash
SECRET_ID="${SECRET_ID:?set SECRET_ID to the secret to rotate}"
export NEW_KEY_VALUE="${NEW_KEY_VALUE:?export the new value; the other side must already accept it}"
fabric agent-gateway secrets get "$SECRET_ID" -o json > before.json
umask 077
jq '{update_value: true, value: env.NEW_KEY_VALUE}
  + (if .description == null then {} else {description} end)' before.json > rotate.json
fabric agent-gateway secrets update "$SECRET_ID" --file rotate.json -o json | jq '{secret_id, description, updated_at}'
rm -f rotate.json
```

**Verify.** `updated_at` moves only when something changed, and only `-o json` shows it.
Then send one request through a surface that uses the secret.

<!-- e2e: secret-rotate-a2a -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to a surface that uses the secret}"
fabric agent-gateway secrets get "$SECRET_ID" -o json | jq --arg before "$(jq -r .updated_at before.json)" \
  '{secret_id, updated_at, moved: (.updated_at != $before)}'
URL="$(fabric agent-gateway surfaces get "$SURFACE_ID" -o json | jq -r '.access_point.listen_address + .access_point.route')"
curl -sS -w '\nHTTP %{http_code}\n' -X POST "$URL" -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0",
  "id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m2",
  "parts":[{"kind":"text","text":"after rotation"}]}}}'
```

**Undo.** The same update with the old value, while the other side still accepts it.

**If it fails.** An upstream 401 right after the update: the other side does not accept the new value
yet, so roll back. Never delete the OTLP secret while `auth` names it: the next boot fails.

## Credential providers and the callback URL

A provider tells the gateway how to get a token for the upstream. `provider_type` is
`oauth2_authorization_code` (the default, one token per user), `oauth2_client_credentials` (one token
for the whole surface), `oauth2_jwt_bearer` (a signed JWT is the grant, as Google service accounts use),
`oauth2_client_credentials_jwt_auth` (client credentials with `private_key_jwt`, as Entra certificate
credentials use) or `api_key` (a stored key, no OAuth). Only `oauth2_authorization_code` needs a user's
consent; the others can also serve `target.auth`.

- Create requires `name`, `provider_id`, `token_endpoint` and both `*_secret_ref` for the client-secret OAuth
  types, and `api_key_secret_ref` for `api_key`. An `oauth2_jwt_bearer` provider also needs `jwt_subject` (400
  otherwise) and may set `client_authentication` to `none`, `client_secret_basic` or `client_secret_post` for
  token endpoints, such as Ory Hydra, that refuse a grant naming no client.
- Each `*_secret_ref` is a secret's `secret_id`, not its UUID or name; otherwise the answer is 400
  `Secret reference is not accessible`.
- `token_endpoint` must be `https`, otherwise 400 `token_endpoint must be an https URL`, unless the exact URL
  is listed in `[credential_policy]` `insecure_token_endpoints` in `config.toml` (read at startup).
  `authorization_endpoint` and `callback_url` must be `https` with a host. All of them must resolve in DNS and
  not be loopback or a cloud metadata address; private addresses are allowed.
- `resource` and `consent_identity_strategy_id` are for MCP `2026-07-28` consent
  ([MCP `2026-07-28` requests](#mcp-2026-07-28-requests)). `resource` must be a canonical HTTPS URI, otherwise 400
  `resource must be a canonical HTTPS URI`. `consent_identity_strategy_id` names a JWT verification strategy with
  an HTTPS `expected_issuer`, which checks the IdP's `id_token`; it is accepted only on an
  `oauth2_authorization_code` provider that sets `resource`, otherwise 400
  `Consent identity strategy is invalid or not accessible`.
- `provider_id` is trimmed and lowercased before the duplicate check, so `GitHub` and `github` conflict; it is
  unique per tenant.
- `max_consent_age_secs` ends every consent to an `oauth2_authorization_code` provider after that many seconds
  ([Recipe: limit how long a consent lasts](#recipe-limit-how-long-a-consent-lasts)).
  `authorization_response_issuer`, an `https` URL, makes the callback require exactly that `iss` from the
  authorisation server. `consent_confirmation` names a login client and JWT verification strategy at the
  callers' own IdP, and the gateway then signs a JWT caller in there before consent and refuses another person.
- `fabric agent-gateway api post /v1/credential-providers/validate --data '{"token_endpoint":"<url>"}'` sends one
  unauthenticated GET and answers 200 once the URL passes its check, with `reachable: false` when the GET fails.
  `reachable: true` with a 400 or 405 status is a pass. A missing or refused `token_endpoint`, an `http` one
  included, gets 400 without being contacted.
- The authorisation-code flow uses PKCE S256. The client authenticates with
  `client_secret_post` only, never HTTP Basic; an IdP that insists on `client_secret_basic` fails the
  token exchange.
- `fabric agent-gateway credential-providers delete` refuses with 409 `provider_in_use` while any surface binds
  the provider or uses it for `target.auth`; remove the bindings first, or
  [deactivate it](#recipe-deactivate-a-credential-provider).

### The callback URL, settled

The docs show the callback at `/v1/identity/oauth/callback/<provider>`, and a gateway built from the shipped
example configuration serves `/oauth/callback/<provider>`. Both are real, and configuration picks one.

1. The gateway serves the callback at `<oauth_callback_route>/<segment>`, at the root of the
   gateway (not under `/api`), without authentication. `oauth_callback_route` is a `gateway.json`
   setting: the code default is `/v1/identity/oauth/callback`, and the shipped example configuration
   sets `/oauth/callback`. Read it from `fabric agent-gateway runtime show surface-routing -o json`.
2. At create, each provider stores `callback_path` = `<oauth_callback_route>/<id>`, where `<id>` is the UUID the
   gateway gives it; a provider stored before keeps `<oauth_callback_route>/<provider_id>`. Neither `provider_id`
   nor `callback_path` can change afterwards. Creating an `oauth2_authorization_code` provider with
   `callback_url` is refused with 400, because the path is known only once it is created: create it, then set
   `callback_url` with an update. It must be `https` with no query or fragment, end in the stored
   `callback_path`, and be used by no other provider in any tenant. Update merges, except that
   `default_scopes` and `additional_params` are replaced, so `[]` or `{}` clears them, and
   `max_consent_age_secs: 0` removes the limit.
3. The `redirect_uri` sent to the IdP is the provider's `callback_url` when set, otherwise
   `https://<did.domain><callback_path>`. A loopback `did.domain` fails every token exchange, so set
   `callback_url` to the public URL and register exactly that URL at the IdP.
4. The `authorization_url` a caller receives is the gateway's start page, `<redirect_uri>/start?state=...`, not
   the IdP's. It shows the agent, surface, provider and scopes, and only the person's click on it continues to
   the IdP: the POST must be a same-origin navigation the person started, and it sets a `__Host-ag_consent_<id>`
   cookie that the callback requires, so the link works only in the browser that opened it and only over
   `https`. A reverse proxy in front of the gateway must forward `<callback_path>/start` as well.
5. The callback refuses, before any token request, a path that names a different provider than its `state`, a
   state this gateway did not seal, one older than 10 minutes, one that already completed a sign-in or failed a
   token exchange, and a missing or different `iss` when the provider sets `authorization_response_issuer`.
6. `fabric agent-gateway runtime show surface-routing` re-reads `gateway.json` on every call, while the mounted route
   and each `callback_path` are fixed at startup and at create. After an edit to `oauth_callback_route`
   they can disagree until a restart (inference). `fabric agent-gateway api` cannot reach the callback, because it
   prefixes `/api`; probe it with `curl`.
7. An MCP `2026-07-28` request uses its own callback, and `oauth_callback_route`, `callback_path` and
   `callback_url` play no part in it: the `redirect_uri` is `/mcp-consent/callback/<id>` on the origin of the
   `sts.mcp_issuer` issuer, where `<id>` is the provider's UUID `id`. Register that URL at the IdP as well
   ([MCP `2026-07-28` requests](#mcp-2026-07-28-requests)).

To move a provider to another route, update its `callback_url` or recreate it; recreating changes its
UUID, so every binding must change and every grant is orphaned.

## Recipe: per-user delegation, MCP and A2A

Use it when the upstream must act as each user (their GitHub, their calendar), not as one account.

**Confirm with the user:** callers of the bound tools get a 401 with a sign-in link until each user
consents once, and every user's tokens are then stored on the gateway.

**Before.**
- The surface must authenticate callers. An anonymous caller on a delegating surface gets 403
  `identity-required`; an identity slot is optional, and without one the vault keys grants on the
  surface ID.
- **Use JWT bearer caller auth with one token per user.** The vault keys a grant on the caller's identity hash:
  the lowercase hex SHA-256 of the JSON array `[method, issuer, tenant, subject]` without spaces, where `tenant`
  is the surface's `tenant_id` or `null`. For a JWT it is `["jwt_bearer", iss, tenant, sub]` (the verification
  strategy's `principal_claim` in place of `sub`, with the claim's name appended); for an API key
  `["api_key", "", tenant, secret_id]`; for a per-client key from an API Key Provider
  `["api_key_provider", agent_id, tenant, key_name]`. So every caller of one `api_key` method is one user,
  whichever key in the secret it sends ([KI-14](known-issues.md)), and a JWT without the claim or without `iss`
  gets 403 `identity-required` (`principal_hash` in `src/source_auth/models.rs`).
- Turn on encryption at rest first ([KI-03](known-issues.md)).
- Users must reach the gateway over `https` at a public host name, which becomes the `callback_url`; the cookie
  the consent start POST sets works only there.
- The target must not be `proxy://`. An MCP proxy answers a `2024-11-05` request before delegation runs, so
  its surface's `outbound_credentials` are never resolved: no consent prompt and no delegated token
  ([proxies.md](proxies.md)).

**Change.** **Confirm with the user:** this stores the IdP client's ID and secret on the gateway. Store them,
create the provider, then set its `callback_url` from the `callback_path` the create returns. The last line
fails when the stored `callback_url` is not that URL. The update writes to its own file, so `provider.json` keeps
the provider's `id` when it fails: fix the cause and run the update again, never the create. Register the
printed `callback_url` at the IdP as the client's redirect URI.

<!-- e2e: delegation-mcp -->
```bash
PROVIDER_SLUG="${PROVIDER_SLUG:?set PROVIDER_SLUG, lowercase, for example github}"
AUTHORIZE_URL="${AUTHORIZE_URL:?set AUTHORIZE_URL to the IdP authorization endpoint}"
TOKEN_URL="${TOKEN_URL:?set TOKEN_URL to the IdP token endpoint}"
PUBLIC_GATEWAY_URL="${PUBLIC_GATEWAY_URL:?set PUBLIC_GATEWAY_URL to the https gateway URL users reach}"
printf '%s' "${IDP_CLIENT_ID:?export IDP_CLIENT_ID}" | fabric agent-gateway secrets create --name "$PROVIDER_SLUG client id" \
  --secret-id "$PROVIDER_SLUG-client-id" --value-stdin -o json > /dev/null
printf '%s' "${IDP_CLIENT_SECRET:?export IDP_CLIENT_SECRET}" | fabric agent-gateway secrets create --name "$PROVIDER_SLUG client secret" \
  --secret-id "$PROVIDER_SLUG-client-secret" --value-stdin -o json > /dev/null
fabric agent-gateway api post /v1/credential-providers/validate --data "$(jq -nc --arg t "$TOKEN_URL" '{token_endpoint: $t}')"
jq -n --arg slug "$PROVIDER_SLUG" --arg a "$AUTHORIZE_URL" --arg t "$TOKEN_URL" '{name: $slug, provider_id: $slug,
  provider_type: "oauth2_authorization_code", authorization_endpoint: $a, token_endpoint: $t,
  client_id_secret_ref: ($slug + "-client-id"), client_secret_secret_ref: ($slug + "-client-secret"),
  default_scopes: ["read"]}' > provider-doc.json
fabric agent-gateway credential-providers create --file provider-doc.json -o json > provider.json
jq --arg base "$PUBLIC_GATEWAY_URL" '{callback_url: ($base + .callback_path)}' provider.json > callback-doc.json
fabric agent-gateway credential-providers update "$(jq -r .id provider.json)" --file callback-doc.json \
  -o json > provider-callback.json
jq '{id, provider_id, callback_path, callback_url}' provider-callback.json
test "$(jq -r .callback_url provider-callback.json)" = "$PUBLIC_GATEWAY_URL$(jq -r .callback_path provider-callback.json)"
```

Bind the provider by its UUID `id`, never the slug. A binding defaults to
`required_for` `"all"`, `consent_mode` `on_demand` and `inject_as` `{"type":"bearer_header"}`; a
`custom_header` injection needs both `name` and `format`. On MCP, bind only the
tools that need the token: `{"tools":[...]}` matches any MCP request whose `params.name` is listed, not only
`tools/call`, and a request with no name, `tools/list` included, goes upstream without it.

<!-- e2e: delegation-mcp -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the surface whose upstream needs the user token}"
TOOL_NAME="${TOOL_NAME:?set TOOL_NAME to the MCP tool that needs the user token}"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json > surface.json
jq -e '.access_point.caller_authentication.methods[0].type' surface.json
jq --arg p "$(jq -r .id provider.json)" --arg tool "$TOOL_NAME" '.outbound_credentials =
  ((.outbound_credentials // []) + [{credential_provider_id: $p, required_for: {tools: [$tool]},
  consent_mode: "on_demand"}])' surface.json > surface-new.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file surface-new.json -o json | jq .outbound_credentials
```

**Verify.** The user's first call gets 401 `application/problem+json` of type `consent-required`, with
`consent_required[].authorization_url` and no `WWW-Authenticate` header.
Keep the user's credential and the sign-in link off the command line, where the process list shows
them: curl reads the header from a file only you can read (`-H @file`), and the link from a curl
config file (`-K`).

<!-- e2e: delegation-mcp -->
```bash
CALLER_AUTH_HEADER_FILE="${CALLER_AUTH_HEADER_FILE:?set to a mode-600 file holding the header that identifies the user, e.g. 'Authorization: Bearer <JWT>'}"
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
jq -nc --arg t "$TOOL_NAME" '{jsonrpc: "2.0", id: 1, method: "tools/call",
  params: {name: $t, arguments: {text: "hello"}}}' > call.json
curl -sS -o consent.json -w 'HTTP %{http_code}\n' -X POST "$URL" -H @"$CALLER_AUTH_HEADER_FILE" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d @call.json
jq '{type, authorization_url: .consent_required[0].authorization_url}' consent.json
```

The user opens `authorization_url` in a browser, checks the agent, surface and scopes the page shows, clicks
the button and signs in, and the callback page says `Authorization Successful`. Against a test IdP that
approves every request, curl can stand in for the browser: it fetches the start page, posts its form with the
page's own `Origin`, and keeps the consent cookie in a jar. The retry then reaches the upstream with the
user's token, and the grant is in the vault:

<!-- e2e: delegation-mcp -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
umask 077
jq -r '"url = \"" + .consent_required[0].authorization_url + "\""' consent.json > start.curl
jq -r '"url = \"" + (.consent_required[0].authorization_url | sub("\\?.*$"; "")) + "\""' consent.json > continue.curl
ORIGIN="$(jq -r '.consent_required[0].authorization_url | capture("^(?<o>https://[^/]+)").o' consent.json)"
curl -sS -c cookies.txt -K start.curl -o start.html
sed -n 's/.*name="state" value="\([^"]*\)".*/\1/p' start.html | jq -Rr '"data = \"state=" + @uri + "\""' >> continue.curl
curl -sSL -b cookies.txt -c cookies.txt -K continue.curl -H "Origin: $ORIGIN" | grep -o 'Authorization Successful'
curl -sS -w '\nHTTP %{http_code}\n' -X POST "$URL" -H @"$CALLER_AUTH_HEADER_FILE" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d @call.json
fabric agent-gateway delegation-vault list -o json | jq --arg p "$(jq -r .id provider.json)" \
  '[.[] | select(.credential_provider_id == $p) | {id, user_identity_hash, agent_did, consent_granted_at, consent_expires_at}]'
```

With audit on and `consent_granted` selected ([operations.md](operations.md)), this shows the consent:

```bash
fabric agent-gateway audit list --category consent_granted -o json \
  | jq '[.events[] | {timestamp, surface_id, trace_id, category: (.event | if type == "object" then keys[0] else . end)}]'
```

Each injection, refresh and consent request is an INFO line of the gateway log, `Delegation event event=<name>`
(`token_injected`, `token_refreshed`, `refresh_failed`, `consent_required`, `token_not_found` and the
`elicitation_*` events), with no token in it: read it with `fabric agent-gateway logs download`.
`[logging] delegation_events = false` in `config.toml` turns these lines off.

On A2A, bind with `required_for: "all"`, because a tool list never matches an A2A request and the
request then goes upstream without the token ([KI-16](known-issues.md)). An A2A client sees the 401 as
a transport failure, not as a task in `auth-required` state (inference), so the calling agent's code
must read the body and show the link.

<!-- e2e: delegation-a2a -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the A2A surface}"
PROVIDER_UUID="${PROVIDER_UUID:?set PROVIDER_UUID to the id from fabric agent-gateway credential-providers list}"
CALLER_AUTH_HEADER_FILE="${CALLER_AUTH_HEADER_FILE:?set to a mode-600 file holding the header that identifies the user}"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json | jq --arg p "$PROVIDER_UUID" '.outbound_credentials =
  ((.outbound_credentials // []) + [{credential_provider_id: $p, required_for: "all"}])' > surface-new.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file surface-new.json -o json > surface.json
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
BODY='{"jsonrpc":"2.0","id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m1","parts":[{"kind":"text","text":"ping"}]}}}'
curl -sS -o consent.json -w 'HTTP %{http_code}\n' -X POST "$URL" -H @"$CALLER_AUTH_HEADER_FILE" -H 'Content-Type: application/json' -d "$BODY"
umask 077
jq -r '"url = \"" + .consent_required[0].authorization_url + "\""' consent.json > start.curl
jq -r '"url = \"" + (.consent_required[0].authorization_url | sub("\\?.*$"; "")) + "\""' consent.json > continue.curl
ORIGIN="$(jq -r '.consent_required[0].authorization_url | capture("^(?<o>https://[^/]+)").o' consent.json)"
curl -sS -c cookies.txt -K start.curl -o start.html
sed -n 's/.*name="state" value="\([^"]*\)".*/\1/p' start.html | jq -Rr '"data = \"state=" + @uri + "\""' >> continue.curl
curl -sSL -b cookies.txt -c cookies.txt -K continue.curl -H "Origin: $ORIGIN" | grep -o 'Authorization Successful'
curl -sS -w '\nHTTP %{http_code}\n' -X POST "$URL" -H @"$CALLER_AUTH_HEADER_FILE" -H 'Content-Type: application/json' -d "$BODY"
```

**Undo.** **Confirm with the user:** bound tools stop working until bound again, and the users' grants are revoked.
Remove the binding and update the surface, revoke the grants
([Recipe: offboard a user or respond to a compromise](#recipe-offboard-a-user-or-respond-to-a-compromise)),
then delete the provider and its two secrets, in that order: the provider delete answers 409 `provider_in_use`
while a surface binds it, and the secret delete 409 while the provider names them. To stop new consents but
keep the ones given, [deactivate the provider](#recipe-deactivate-a-credential-provider) instead.

**If it fails.** A missing grant, a failed refresh, an ended consent and an expired grant without a refresh token
all answer the 401. When the credential cannot be resolved (a deleted, unreadable or deactivated provider, an
unreadable API key secret, a failed client-credentials request, a vault read error, or consent that cannot be
asked), the request is refused without calling the upstream: 503 `Delegated credentials unavailable`, as
`application/problem+json` or, on MCP, a JSON-RPC `-32603` error with the request's `id`. The gateway log says
which. See [When it fails](#when-it-fails).

## Consent modes and the clients that can use them

| `consent_mode` | What the gateway does | What the client must do | Clients |
| --- | --- | --- | --- |
| `on_demand` (default) | 401 problem+json `consent-required` with `authorization_url`, no `WWW-Authenticate` | read the body of a 401, show the link to the user, retry after sign-in | can: `curl`, scripts, custom agents. Cannot render the link (inference from client source, not verified live): Claude Code, MCP Inspector, `mcp-remote` (they fail with the body inside an error string, or start their own OAuth flow against the gateway), VS Code (shows the status and body as a server error) |
| `elicit` | pushes an MCP `elicitation/create` onto the session's GET stream, waits up to `elicit_timeout_secs` (default 300) for the answer and, after Accept, up to as long again for the sign-in | advertise `elicitation` at `initialize`, keep an MCP session and an open GET SSE stream | may receive it: VS Code, the only inspected client that opens the GET stream after a 204 (inference). Cannot: Claude Code, MCP Inspector, `mcp-remote` (they open the stream only after a 202, and the gateway answers `notifications/initialized` with 204); every A2A client; transit and gateway-to-gateway calls. Even when delivered, the wake-up fails ([KI-17](known-issues.md)) |
| `pre_authorize` | behaves exactly as `on_demand` ([KI-02](known-issues.md)) | as `on_demand` | as `on_demand` |
| `external` | another system obtains the grant through the connect API; the gateway never builds a link | see [External consent and the connect API](#external-consent-and-the-connect-api) | not for a person's own client |

- `elicit` also needs `required_for: {"tools":[...]}`. With `"all"`, `initialize` itself needs the token,
  has no session yet, and gets the 401.
- The gateway records a client's capabilities only for a session it minted, which happens only when the
  client accepts SSE and the upstream answered `initialize` with JSON.
- `elicit_fallback` is `on_demand` (the 401) or `fail`. A decline, cancel or timeout, and `fail` for a client
  that cannot be asked, refuse the tool call with 503 and a JSON-RPC `-32603` error; the call is never forwarded
  without the token.
- Choose `on_demand` unless you control the client and tested `elicit` end to end; client details are in
  [protocols.md](protocols.md).

### MCP `2026-07-28` requests

`consent_mode`, `elicit` and the 401 apply to A2A and to MCP `2024-11-05`. A `2026-07-28` request to a surface
with `outbound_credentials` takes a separate consent flow, with no fallback to the 401:

- Every such request needs `[mcp.continuations]` in `config.toml` and `sts.mcp_issuer` in `gateway.json`, or it
  gets 503, JSON-RPC `-32603` `MCP credential service unavailable`. It also needs the surface's
  `mcp_http.authorization` and an identity slot, and a call that a binding applies to needs a caller token issued
  by `sts.mcp_issuer`; otherwise it gets 403, `-32001` `MCP credential authorization denied`.
- Every bound provider except `api_key` needs an HTTPS `resource` (403 otherwise), and an
  `oauth2_authorization_code` provider needs `consent_identity_strategy_id`, the JWT verification strategy that
  checks the provider's ID token (400 `-32602` `Invalid MCP continuation` otherwise).
- `{"tools":[...]}` matches only a `tools/call` whose `name` is listed.
- With no usable grant, a `tools/call`, `prompts/get` or `resources/read` gets a JSON-RPC result whose
  `resultType` is `input_required`, holding an `elicitation/create` request in `url` mode. Its link is
  `/mcp-consent/connect/<provider UUID>` on the origin of the `sts.mcp_issuer` issuer. The client must declare
  the `elicitation.url` capability, or the answer is 400, `-32021` `Missing required client capability`. Any
  other method without a grant gets 403 `-32001`.
- The IdP redirects to the callback in [The callback URL, settled](#the-callback-url-settled), item 7. The
  provider's `authorization_endpoint` must be `https`; the gateway sends the provider's `resource`, adds the
  `openid` scope, needs an `id_token` in the token response, and its page then says `Authorization completed`.
- The grant it stores records who consented. A `2026-07-28` request uses only such a grant, and refreshes it
  only while the provider's `token_refresh_enabled` is true. Through the 401 flow it is released only to the
  same caller; anyone else, a Transit Point and fabric receive get 503 `Delegated credentials unavailable` for it.
- On a `fabric://` route the user's delegated access token travels to the peer gateway only when the route sets
  `fabric_delegated_credentials: true`, on the Target or on the Transit Point; it is off by default. Then the
  calling gateway resolves the bindings before the send and puts the token in the header or `_meta` field the
  binding names, never the refresh token (`ContinuationRoute::FabricSend` in `src/proxy/handler.rs`). Turn it on
  only when the peer may hold that token ([g2g.md](g2g.md#policies-across-gateways)).

## External consent and the connect API

For a vendor account that another system, such as a product's own web app, connects on the user's behalf, a
binding sets `consent_mode: external` with `subject` `owner` (one grant every caller uses) or `caller` (one per
caller identity hash). It goes on a Transit Point's `transit_credentials`, or as the only entry of
`outbound_credentials` on a surface without Transit Points. Its provider sets `issuer`, so the gateway checks
the provider against the issuer's metadata, and it belongs to the surface's tenant. The gateway never builds a
sign-in link for it, and refuses a call that has no live grant.

- `gateway.json` can limit the issuers to `external_consent_issuers` and `external_consent_issuer_patterns`
  (such as `https://login.microsoftonline.com/{tenant}/v2.0`), and permit extra resource origins with
  `external_consent_resource_origins`.
- The other system starts a connect with `POST /v1/delegation-vault/connects` and completes it with
  `POST /v1/delegation-vault/connects/<id>/complete`, passing the caller's identity hash as `principal`. A
  completion whose token answer brings an expiring access token but no refresh token fails with
  `no_refresh_token` while the provider's `token_refresh_enabled` is true: ask the vendor for offline access, or
  set `token_refresh_enabled` to false.
- `GET /v1/delegation-vault/grants` reports a surface's grants by binding as metadata; `DELETE
  /v1/delegation-vault/grants/<id>` and `DELETE /v1/delegation-vault/grants` remove one or a binding's, and revoke
  each at the vendor. Removing a binding from a surface, deleting its provider, or a consent time limit also
  revokes them, and a daily sweep removes what no binding uses.
- The vault stores and releases these grants only while encryption at rest uses a real key source and
  `AG_IDENTITY_HASH_PEPPER` is set ([KI-15](known-issues.md)).
- `send_resource: false`, fixed at create, leaves `resource` out of the token requests, for token endpoints such
  as the Microsoft identity platform v2.0 that refuse it.

## The delegation vault

**What is stored.** Each grant holds the provider's raw `access_token` and `refresh_token`, plus scopes,
expiry, timestamps and, under a time limit, the consent's end, `consent_expires_at`. The management API never
returns the tokens. A token issued without `expires_in` never expires at the gateway. An expired token with a
refresh token from the 401 sign-in is refreshed, whatever `token_refresh_enabled` says, until its consent ends;
one from the `2026-07-28` flow is refreshed only while it is true.
Client-credentials tokens are cached under the fixed user hash `__client_credentials__` per agent DID and
provider, so every caller with the same agent DID shares one; `api_key` providers bypass the vault.

**Keyed by what.** On the direct path (`agent_did`, `user_identity_hash`, provider UUID), where the user hash
is the caller identity hash above: plain lowercase hex SHA-256 with no prefix and no pepper. Surfaces that
share an agent DID share grants.
A Fabric caller gets a grant only when the Target sets `delegated_credentials_for_fabric_callers: true`; the
grant is then keyed on the surface ID in place of `agent_did` and on the caller the receiving surface verified,
and a caller with no grant gets 403 `consent_not_available_for_partners`, because consent is never started
through a partner ([g2g.md](g2g.md)).
A change to any part orphans the grant and the user is asked again: a new provider UUID, a changed agent
DID (an ephemeral pepper changes derived DIDs on restart, [KI-15](known-issues.md)), adding or
removing an identity slot, or a caller identified by another method, issuer or tenant. A new consent for the
same key replaces the old grant. A grant from the `2026-07-28` flow also records who consented
([MCP `2026-07-28` requests](#mcp-2026-07-28-requests)).

**Key custody.**
- Encryption at rest is **off** by default, although the docs say secrets are encrypted. It is set under
  `[encryption]` in the bootstrap `config.toml`, needs a restart, and the boot log says
  `Encryption at rest is DISABLED` while it is off ([KI-03](known-issues.md)).
- `key_source` is `environment` (the variable `key_env_var` names, `AG_MASTER_KEY` by default, not trimmed,
  so a trailing newline breaks it), `file` (trimmed) or `aws_kms`; `local` does not encrypt. The key is 32
  bytes, as 64 hex characters or base64; any other length is read as base64.
- Records become `<id>.json.enc`. The gateway refuses to boot when stored envelopes do not match the
  active key source, and there is no command to rotate the master key.
- The OAuth `state` holds the vault key and the PKCE verifier, travels in the authorisation URL and is never
  stored. It is sealed under the at-rest key while encryption is on, and otherwise with AES-256-GCM under a key
  derived from the identity-hash pepper (`AG_IDENTITY_HASH_PEPPER`); the cookie the start POST sets binds it to
  one browser. The callback refuses a state this gateway did not seal, one older than 10 minutes, and one already
  used; the gateway process remembers used states for 15 minutes. With encryption off and an ephemeral pepper, a
  restart invalidates every open sign-in link ([KI-15](known-issues.md)).

**Revocation.** `fabric agent-gateway delegation-vault revoke <grant-id>` removes one grant.
`fabric agent-gateway delegation-vault revoke-user <user-hash>` removes a user's grants for every agent and provider
and answers `{"revoked": n}`, with `n = 0` and status 200 when nothing matched; fabric prints that answer with
`-o json` and `Revoked n grants for user '<hash>'` without it. The match is exact, so
pass the hash exactly as `fabric agent-gateway delegation-vault list -o json` shows it: bare hex on the direct path, not
the `sha256:<hex>` the CLI help shows ([KI-18](known-issues.md)). Revocation of these grants is **local only**:
the gateway stops injecting the token at once but never calls the provider, so a copied token stays valid there
until it expires ([KI-13](known-issues.md)). Grants by binding of external consent are revoked at the vendor.

**Blast radius.**

| Event | What the attacker holds | What you do |
| --- | --- | --- |
| Vault files leaked, encryption off (disk, volume snapshot, or a debug export decrypted with its recipient's key, which keeps `refresh_token` but not `access_token`) | every user's access and refresh token for every provider, in plain JSON | revoke at every provider, rotate each provider's client secret at the IdP, then `revoke-user` per user |
| Vault files leaked, encryption on, key not leaked | ciphertext only (inference) | rotate nothing yet; find how the files left |
| Portable backup leaked with its backup key | every secret, grant and private key, decrypted | as for a host compromise |
| Host compromised | the master key (`environment` or `file`) or the node's KMS role, so every record; every stored client secret, so refresh tokens can be redeemed (inference) | revoke at every provider, rotate every secret in the store and every client secret at its IdP, move to a new key source on a clean host |
| One API key leaked | the grants of every caller of every key in that secret, which share one hash ([KI-14](known-issues.md)) | rotate the key, then `revoke-user` the secret's hash: a new value keeps the same hash, so the grants would pass to it |

A single file that does not decrypt (wrong key, corruption) breaks every vault lookup: A2A and `2024-11-05`
MCP requests that need a delegated token then get 503 `Delegated credentials unavailable`, and `2026-07-28`
requests get 503 `-32603` `MCP credential service unavailable`.

## Recipe: limit how long a consent lasts

Use it to make users consent again after a set time, or to end one user's access sooner without revoking it
now. A limit is from 60 to 31536000 seconds (365 days), and it applies to `oauth2_authorization_code` providers.

- `max_consent_age_secs` on the provider limits every consent given to it. The same field on a binding
  (`outbound_credentials[]`, a Transit Point's `transit_credentials`) limits the consents used through that
  binding: an older one is asked again with `reason` `consent_too_old` and kept for other bindings.
  `[credential_policy]` in `config.toml` takes `default_max_consent_age_secs`, for providers that set none, and
  `max_consent_age_ceiling_secs`, which no limit passes; both need a restart.
- The end is fixed when the person consents. A shorter provider limit also ends older consents; a longer one
  never extends a consent already given.
- From its end, the token is never injected or refreshed: the gateway removes it, records `consent_expired`
  in the audit, and answers the next call with the `consent-required` 401, whose entry carries `reason`
  `consent_expired`. An hourly sweep also removes ended consents that no call needs.

**Confirm with the user:** every consent to this provider older than the new limit ends at once, and those
users must sign in again on their next call.

**Before.** Count the consents the limit would end:

<!-- e2e: consent-limit -->
```bash
PROVIDER_UUID="${PROVIDER_UUID:?set PROVIDER_UUID to the id of the provider}"
MAX_CONSENT_AGE_SECS="${MAX_CONSENT_AGE_SECS:?set MAX_CONSENT_AGE_SECS, for example 2592000 for 30 days}"
fabric agent-gateway api get "/v1/credential-providers/$PROVIDER_UUID/consent-impact?max_consent_age_secs=$MAX_CONSENT_AGE_SECS"
```

The answer is `{"active_consents": n, "ending_consents": m}`.

**Change and verify.** Set the limit on the provider, then read it back:

<!-- e2e: consent-limit -->
```bash
jq -n --argjson s "$MAX_CONSENT_AGE_SECS" '{max_consent_age_secs: $s}' > limit-doc.json
fabric agent-gateway credential-providers update "$PROVIDER_UUID" --file limit-doc.json -o json \
  | jq '{id, provider_id, max_consent_age_secs}'
```

To end one stored consent sooner, without changing the provider, bring its end forward. **Confirm with the
user:** this user's access through this grant ends at the new time.

<!-- e2e: delegation-mcp -->
```bash
GRANT_ID="${GRANT_ID:-$(fabric agent-gateway delegation-vault list -o json | jq -r --arg p "$(jq -r .id provider.json)" \
  '[.[] | select(.credential_provider_id == $p)][0].id')}"
fabric agent-gateway api put "/v1/delegation-vault/$GRANT_ID/consent-limit" --data '{"max_consent_age_secs": 86400}' \
  | jq '{id, consent_granted_at, consent_expires_at}'
```

`consent_expires_at` is then a day after `consent_granted_at`. The change is audited as `consent_limited`.

**Undo.** A provider limit: `{"max_consent_age_secs": 0}` removes it, but consents already ended stay ended. A
limit on one consent only shortens and cannot be undone; the user consents again.

**If it fails.** 400 with `code` `limit_not_sooner` (the consent already ends sooner), `consent_older_than_limit`
(it is already older: revoke it instead), `invalid_limit` (out of range) or `not_a_consent` (not a person's
consent); 409 `consent_changed` (the user consented again meanwhile: read the list again). On the provider, 400
`max_consent_age_secs is set only on an oauth2_authorization_code provider, ...`.

## Recipe: deactivate a credential provider

Use it to stop new consents to a provider while the consents already given keep working, for example before
retiring it. Only an `oauth2_authorization_code` provider can be deactivated.

**Confirm with the user:** from now on a caller without a stored grant is refused instead of being asked to
consent, and sign-in links already issued stop working. Users who consented keep their access until it ends or
is revoked.

**Before.** `fabric agent-gateway credential-providers get <provider-id> -o json | jq '{provider_type, deactivated_at}'`
shows the type and `null`.

**Change and verify.**

<!-- e2e: provider-deactivate -->
```bash
PROVIDER_UUID="${PROVIDER_UUID:?set PROVIDER_UUID to the id of the provider}"
fabric agent-gateway api post "/v1/credential-providers/$PROVIDER_UUID/deactivate" | jq '{id, provider_id, deactivated_at}'
```

`deactivated_at` is set. A call that would need a new consent now gets 503 `Delegated credentials unavailable`
(JSON-RPC `-32603` on MCP), and the gateway log names `provider_deactivated`:

<!-- e2e: provider-deactivate -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to a surface that binds the provider}"
CALLER_AUTH_HEADER_FILE="${CALLER_AUTH_HEADER_FILE:?set to a mode-600 file holding the header of a user without a grant}"
TOOL_NAME="${TOOL_NAME:?set TOOL_NAME to a bound MCP tool}"
URL="$(fabric agent-gateway surfaces get "$SURFACE_ID" -o json | jq -r '.access_point.listen_address + .access_point.route')"
curl -sS -w '\nHTTP %{http_code}\n' -X POST "$URL" -H @"$CALLER_AUTH_HEADER_FILE" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d "$(jq -nc --arg t "$TOOL_NAME" '{jsonrpc: "2.0", id: 1, method: "tools/call", params: {name: $t, arguments: {}}}')"
```

**Undo.** `fabric agent-gateway api post "/v1/credential-providers/$PROVIDER_UUID/activate"`: `deactivated_at`
is `null` again, and callers without a grant get the consent link again.

**If it fails.** 400 `provider_takes_no_consent`: the provider is another type; remove its bindings instead.

## Recipe: offboard a user or respond to a compromise

**Confirm with the user:** the user's next call through every delegating surface asks for consent again.

**Before.** The user's hash is the caller identity hash
([Recipe: per-user delegation](#recipe-per-user-delegation-mcp-and-a2a)). For a JWT user with no tenant:
`printf '%s' '["jwt_bearer","<iss>",null,"<sub>"]' | shasum -a 256 | cut -d' ' -f1` (or `sha256sum`), with the
issuer and subject quoted as JSON strings. An API-key secret's hash is shared by every caller of that secret.
Pass it exactly as `fabric agent-gateway delegation-vault list -o json` shows it, which on the direct
path is bare hex: `revoke-user sha256:<hex>`, the form the CLI help gives, revokes nothing and still answers
200 `{"revoked":0}` ([KI-18](known-issues.md)). This needs a dashboard session or an appliance-wide access
token. **Change and verify.**

<!-- e2e: delegation-mcp -->
```bash
USER_HASH="${USER_HASH:?set USER_HASH to the bare hex user_identity_hash}"
fabric agent-gateway delegation-vault list -o json | jq --arg h "$USER_HASH" '[.[] | select(.user_identity_hash == $h) | {id, provider_id, agent_did}]'
fabric agent-gateway delegation-vault revoke-user "$USER_HASH" -o json
fabric agent-gateway delegation-vault list -o json | jq --arg h "$USER_HASH" '[.[] | select(.user_identity_hash == $h)] | length'
```

Expect `{"revoked": n}` with `n` at least 1, then a count of 0. The user's next call gets the 401 again:

<!-- e2e: delegation-mcp -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -o consent-after.json -w 'HTTP %{http_code}\n' -X POST "$URL" -H @"$CALLER_AUTH_HEADER_FILE" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' -d @call.json
jq -r .type consent-after.json
```

Then revoke the user's tokens at each provider, because the gateway does not.
For a compromise, follow the blast-radius table above. **Undo.** None; the user consents again.

**If it fails.** `{"revoked":0}` means the hash matched no grant. Compare it with the list: a hash computed with
another method, issuer or tenant than the caller used is another caller. A grant released to Fabric callers has
the surface ID as its `agent_did`: find it by `agent_did` and pass its hash as listed ([KI-18](known-issues.md)).

## When it fails

A refused Target credential answers `application/problem+json` with the detail `Target authentication failed`
and a top-level `reason`; on an MCP surface it is a JSON-RPC `-32603` error with the same message and
`error.data.reason`.

| Exact text | Cause | Fix |
| --- | --- | --- |
| 500 `Target authentication failed`, `reason` `target_auth_misconfigured` | the `target.auth` secret or provider is missing, a header rule or an enforced `[credential_policy]` rule withholds it, or the token endpoint refused the request | re-create the secret under the same `secret_id`, or fix the provider; the gateway log names the cause |
| 503 `Target authentication failed`, `reason` `target_auth_unavailable` | the store cannot be read, or the provider's token endpoint is unreachable, timed out or answered 5xx or 429 | retry; check the token endpoint |
| 400 `Target authentication failed`, `reason` `target_path_refused` | the request path leaves the Target's base path | call a path at or below the Target endpoint |
| 400 `Secret reference is not accessible` | a `secret_id` that does not exist or is out of scope, or a UUID where a `secret_id` belongs | use `secret_id` from `fabric agent-gateway secrets list -o json` |
| 400 `Target authentication method credential_lookup is not supported; use static_secret or credential_provider` | `target.auth` method `credential_lookup` | use `static_secret` or `credential_provider` |
| 400 `secret_id cannot start with atgk_, which is reserved for API key ids` | a new secret's `secret_id` | choose another `secret_id` |
| 409 `The secret is in use; remove its references first, or delete it with force=true` | `secrets delete` of a secret a record uses | remove the references first |
| 409 `The secret is used by these integration endpoints: <names>` | `secrets delete` of an appliance-wide secret the named integration endpoints use; `force=true` does not skip it | change those endpoints to another secret, then delete |
| 403 on `runtime show surface-routing` | an access token with explicit scopes but not `settings.view` | create the token with `--scope settings.view` as well |
| 409 `provider_in_use` | provider delete while a surface binds it or uses it for `target.auth` | remove the bindings, or deactivate the provider |
| the upstream's own 401, no gateway error | wrong header name, format or value in `target.auth`, or `passthrough` | check `target.auth` |
| 403 `https://affinidi.com/atg/errors/identity-required` | bindings on a surface whose caller did not authenticate, or a JWT without its principal claim or `iss` | configure caller auth and send a credential that names the user |
| 401 `consent-required` again right after `Authorization Successful` | the request's key differs from the grant's: `agent_did`, provider UUID, or the caller's method, issuer or tenant changed | compare the caller's identity hash with `fabric agent-gateway delegation-vault list -o json` |
| 401 `consent-required` with `reason` `consent_expired` or `consent_too_old` | the consent reached a time limit | the user consents again; see [Recipe: limit how long a consent lasts](#recipe-limit-how-long-a-consent-lasts) |
| every user gets the first user's data | callers of one `api_key` method | per-user JWTs or `api_key_provider` keys |
| page `Authorization Failed`, `The authorization could not be completed.` | any refused start or callback: a link older than 10 minutes, already used, or sealed under another key; the start not clicked on the page itself; no consent cookie (the IdP's redirect reached another browser, or the gateway over `http`); a path naming another provider; a provider deleted, deactivated or changed; a failed token exchange (a `redirect_uri` that differs from the IdP registration, an IdP that needs `client_secret_basic`, a loopback `did.domain`) | read the gateway log for the reason, then retry the call for a new link and finish it in one browser |
| page `Authorization Failed`, `The account you signed in with at your identity provider is not the one this link was issued to.` | `consent_confirmation` found another person at the IdP | sign in there as the caller the link was issued to |
| gateway 404 on the start page or the callback | the IdP or the browser reaches a route that is not mounted, or a reverse proxy does not forward `<callback_path>/start` | set `callback_url` to `<oauth_callback_route>/<id>` on the right host and forward both paths |
| 400 `callback_url is set by an update after create, and must end in the callback_path the create returns` | create of an authorisation-code provider with `callback_url` | create without it, then update |
| 400 `callback_url must be an https URL with a host` or `callback_url path must end in the provider's callback_path` | a `callback_url` the consent flow cannot use | `https://<public host><callback_path>` |
| 400 `token_endpoint must be an https URL` | a new or changed `http` token endpoint | use `https`, or list the exact URL in `[credential_policy]` `insecure_token_endpoints` and restart |
| boot: `Invalid key length: expected 32 bytes, got N` | the key decodes to other than 32 bytes | 64 hex characters or base64 of 32 bytes |
| boot: `Failed to decode base64 key` | a key that is not exactly 64 characters, such as 64 hex characters plus a newline from `environment` | strip the newline, or use base64 |
| boot: `Environment variable AG_MASTER_KEY not found` | `key_source` is `environment` and the variable the message names, `key_env_var` (`AG_MASTER_KEY` by default), is not set for the gateway process | set it, with no trailing newline, and restart |
| boot: `encryption backend mismatch: ...` | stored records were encrypted under another `key_source` | restore the original `key_source`, or migrate the data, before starting |
| `Failed to decrypt entity secret <id> ...` | the record was encrypted under another master key | restore the key it was written with; there is no command to re-encrypt |
| `<entity> <id> exists only as an encrypted file but encryption at rest is disabled` | encryption at rest was turned off after records were written encrypted | turn it back on with the same key, or migrate the records to plaintext first |
| any secret call: `AWS Secrets Manager backend not yet implemented. Please use filesystem backend.` | `secrets_backend = "aws"` | set `secrets_backend = "filesystem"` and restart |
| fabric: `the document sets "value" without "update_value": true, ...` | `secrets update --file` with a `value` the gateway would ignore | add `"update_value": true` to replace the value, or drop `value` |
| 503 `Delegated credentials unavailable` (JSON-RPC `-32603` on MCP) | the delegated credential cannot be resolved: provider deleted, unreadable or deactivated, API key secret unreadable, client-credentials request failed, vault read failed, `elicit` declined or unanswerable; or a `2026-07-28` grant used by a caller who did not consent, or whose refresh failed. The gateway log says which | fix the cause the log names; call as the user who consented, or revoke the grant so the user consents again |
| `2026-07-28`: 503 `-32603` `MCP credential service unavailable` | a delegating surface without `[mcp.continuations]` or `sts.mcp_issuer`, or a vault lookup that failed | configure both ([MCP `2026-07-28` requests](#mcp-2026-07-28-requests)); for a failed lookup, see the decrypt rows above |
| `2026-07-28`: 403 `-32001` `MCP credential authorization denied` | no `mcp_http.authorization`, no identity slot, a caller token not from `sts.mcp_issuer`, a provider without an HTTPS `resource`, or no grant on a method other than `tools/call`, `prompts/get` and `resources/read` | see [MCP `2026-07-28` requests](#mcp-2026-07-28-requests) |
| `2026-07-28`: 400 `-32021` `Missing required client capability` | the client did not declare `elicitation.url` and has no grant | use a client that declares it, or MCP `2024-11-05` |
| 500 `Failed to inject delegated credential into MCP metadata` | a binding with `inject_as` `{"type":"meta","field":"<f>"}`, and the request body or its `_meta` cannot take the token; the log line of the same text has the reason | send one JSON-RPC object per POST, or inject into a header instead |

## Known issues here

[KI-02](known-issues.md), [KI-03](known-issues.md),
[KI-13](known-issues.md), [KI-14](known-issues.md), [KI-15](known-issues.md), [KI-16](known-issues.md),
[KI-17](known-issues.md), [KI-18](known-issues.md), [KI-27](known-issues.md).

Sources: [Credentials](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/credentials/), [A2A protocol](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/protocols/a2a/), [Secrets concepts](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/secrets/), [Glossary](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/get-started/glossary/), [Limit surface access by agent identity](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/how-to-guides/access/limit-surface-access-by-agent-identity/), [Configure per-caller Credential Delegation](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/how-to-guides/setup/configure-per-caller-credential-delegation/), [Secrets reference](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/authentication/secrets/); gateway source: `src/proxy/handler.rs`, `src/proxy/credential_delegation.rs`, `src/credential_providers/handlers.rs`, `src/delegation_vault/handlers.rs`, `src/delegation_vault/oauth.rs`, `src/delegation_vault/consent_age.rs`, `src/source_auth/models.rs`, `src/secrets/handlers.rs`, `src/config/credential_policy.rs`, `src/auth_manager/route_scopes.rs`; fabric's `src/client.rs`, `src/commands.rs`.
