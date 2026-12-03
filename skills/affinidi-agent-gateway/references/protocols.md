# MCP and A2A on the wire

What a client sends and receives when it talks to a surface, for both protocols, and what that means
for real clients. Load this when a client cannot connect, when you see `-32022`, `-32009`, `-32602` or 406,
when an agent card looks wrong, when choosing between MCP and A2A or between A2A v0.3 and v1.0, or when a
surface must charge for calls.

## Contents

- [Before you change anything](#before-you-change-anything)
- [Two protocols](#two-protocols)
- [MCP on the wire](#mcp-on-the-wire)
- [MCP client matrix](#mcp-client-matrix)
- [A2A on the wire](#a2a-on-the-wire)
- [Worked example: an A2A agent over HTTPS, end to end](#worked-example-an-a2a-agent-over-https-end-to-end)
- [Worked example: your own MCP server behind the gateway](#worked-example-your-own-mcp-server-behind-the-gateway)
- [Paywalled surfaces](#paywalled-surfaces)
- [Error shapes per protocol](#error-shapes-per-protocol)
- [When it fails](#when-it-fails)
- [Known issues here](#known-issues-here)

## Before you change anything

These read-only commands tell you what a client will reach. No `fabric` command calls a surface;
clients use curl or an MCP or A2A client, as in the recipes below.

| Command | What it tells you |
| --- | --- |
| `fabric agent-gateway runtime show surface-routing -o json` | Inbound listen addresses (`available_listen_addresses`) and channel prefixes (`channel_path_prefix`). A surface is reachable at its listen address plus its route. |
| `fabric agent-gateway surfaces get <SURFACE_ID> -o json` | `access_point.protocol`, `access_point.route`, `access_point.listen_address`, `target.endpoint`, any `target.payment_policy`, and on an MCP surface any `mcp_http` limits (absent means the defaults). |
| `fabric agent-gateway api get /v1/payment-gateways -o json` | The payment gateways a surface's `agent_pay` policy can name ([Paywalled surfaces](#paywalled-surfaces)). |
| `fabric agent-gateway payments list` | Payment records from the payments ledger. |

## Two protocols

A surface speaks one protocol at both ends: `a2a` (the `fabric agent-gateway surfaces create` default), `mcp`, `ap2`
or `didcomm`, with no translation between them. Choose MCP for a model client
that lists and calls tools, A2A for an agent that sends messages and tracks tasks; a REST API without
an MCP server goes behind an MCP proxy ([proxies.md](proxies.md)). A method of the other protocol
(`message/*`, `tasks/*`, `agent/getAuthenticatedExtendedCard` and the A2A v1.0 names such as `SendMessage`
and `GetTask` are A2A; `tools/*`, `prompts/*` and `resources/*` are MCP) gets 422 problem+json with the
`detail` `Request protocol 'a2a' does not match access point protocol 'mcp'`, or the reverse. Any other method,
`initialize` included, passes this check, and on an MCP surface so does every `2026-07-28` request
(rule 1 below). AP2 is experimental: with the `ap2_experimental` feature flag off, the default, an AP2 POST
with a body gets 501, and with the flag on a request that carries a mandate still gets 501. DIDComm is the gateway-to-gateway transport ([g2g.md](g2g.md)).

Limits added by the extra hop:

- On an MCP surface, every request meets the surface's `mcp_http` limits, whatever its MCP version, before
  any MCP handling: headers over `max_header_bytes` (16 KiB by default) get 431, an `Origin` header that
  names neither the origin of an inbound listener's `external_urls` nor an `allowed_origins` entry gets
  403, and a body over `max_request_bytes` (1 MiB by default) gets 413, each with JSON-RPC `-32600`. A
  request without `Origin` passes, so `allowed_origins` matters only to browser-based clients. Change the
  limits in the surface's `mcp_http` object, for example
  `fabric agent-gateway surfaces update <SURFACE_ID> --set 'mcp_http={"allowed_origins":["https://app.example.com"]}'`;
  each entry must be an exact origin, and fields you leave out keep their values or defaults. A surface whose
  Access Point is not MCP refuses the object with `mcp_http requires an MCP Access Point`.
- A browser page on another origin calls a surface only from an origin in the appliance's `network.cors` or
  in the surface's own top-level `browser_origins`, up to 20 exact `https` origins, applied from the next
  request after a save; credentials are never allowed cross-origin.
- A path on a surface listener that no enabled surface serves gets 404 problem+json with `code` `no_route`,
  the same for a disabled, deleted or unknown surface. The caller's `Cookie` header never reaches the agent,
  and the agent's `Set-Cookie` never reaches the caller.
- On any surface whose target is not `fabric://`, a body over `[a2a] max_body_size`, 10 MiB by default, gets
  413 problem+json; the check does not test the protocol.
- Session POSTs that accept SSE, and MCP GETs that reach the upstream (a `/sse` path, or no SSE
  `Accept`), get a 24 h upstream timeout; plain JSON POSTs keep the surface's request timeout. A
  `2026-07-28` request gets 504 `Modern MCP upstream response headers timed out` when the upstream's
  headers take longer than the surface's request timeout (30 s when unset). A streamed answer on either
  version, a session `text/event-stream` passthrough included, measured as the time the gateway waits for the upstream, is cut off after
  `mcp_http.stream_idle_timeout_secs` without data (60 by default) or `stream_max_lifetime_secs` in all
  (3600 by default), so an upstream that is quiet for longer between events needs a larger idle timeout. The
  GET notification stream never reaches the upstream.

## MCP on the wire

The gateway serves five MCP versions on every MCP surface, and no setting turns any of them off: the
session revisions `2024-11-05`, `2025-03-26`, `2025-06-18` and `2025-11-25`, which open a session with
`initialize`, and `2026-07-28`, which has none (`MODERN_CAPABLE_VERSIONS` and `SESSION_VERSIONS` in
`src/mcp/request_validation.rs`). A request without the `2026-07-28` signals in rule 1 is session traffic,
handled in stateless session mode whatever session revision it names: on a direct target every request is
forwarded to `target.endpoint` with its `MCP-Protocol-Version` header unchanged, including one whose method
the gateway does not know. An `initialize` that asks for a session revision is forwarded unchanged, so the
upstream negotiates it; one that asks for any other version is forwarded asking for `2024-11-05` instead
(`cap_legacy_initialize` in `src/mcp/request_validation.rs`). The upstream's result comes back with its
`protocolVersion` untouched. These rules decide whether a client gets through:

1. **The version gate.** A POST is checked as a `2026-07-28` request when it has an `MCP-Protocol-Version`
   header other than a single session revision, an `io.modelcontextprotocol/protocolVersion`,
   `clientCapabilities`, `clientInfo` or `logLevel` key in `_meta`, or an `Mcp-Method` or `Mcp-Name` header
   without a session-revision `MCP-Protocol-Version`. A session request that also sends `Mcp-Method` or
   `Mcp-Name`, as some clients do on every request, stays a session request, but those headers must match
   the body: `Mcp-Method` the method, and `Mcp-Name` the `params.name` of `tools/call` and `prompts/get` or
   the `params.uri` of `resources/read`, or it gets 400 (`has_session_header` and `validate_mcp_post` in
   `src/mcp/request_validation.rs`). The check runs after caller authentication, the rate limit and the
   `mcp_http` limits, before other MCP handling, on every target, and no setting widens it.
   - A version the gateway does not serve, such as `2025-01-01`, gets HTTP 400 with JSON-RPC `-32022`
     "Unsupported protocol version", `data.requested` and `data.supported`: the five versions above, oldest
     first, or only those of them the upstream listed when a client last ran `server/discover` through the
     surface in the past five minutes (`restrict_unsupported` in `src/mcp/upstream_versions.rs`). A request
     is refused on its header alone; a notification is refused when its header or `_meta` names the version.
   - A complete `2026-07-28` request has the version header, `Mcp-Method`, `Mcp-Name` on `tools/call`,
     `resources/read` and `prompts/get`, and both `io.modelcontextprotocol/protocolVersion` and
     `clientCapabilities` in `params._meta`. It also needs `Content-Type: application/json` (415
     otherwise) and an `Accept` that names both `application/json` and `text/event-stream` (406 otherwise).
     A `proxy://` target answers `server/discover`, `tools/list`, `tools/call` and `subscriptions/listen`
     itself, and any other method with 404 `-32601` `MCP method is not implemented by this proxy`. A direct target gets the
     request without `Mcp-Session-Id` and `Last-Event-ID`, and the gateway checks the answer as a
     `2026-07-28` result: when the upstream answers in a session revision's shape, without `resultType`, the
     caller gets HTTP 502 `Invalid modern MCP upstream response`. An upstream that serves only session
     revisions and refuses the request for its missing session, with HTTP 400 and JSON-RPC `-32000` or
     `-32600` for another `id`, is answered for it with `-32022` listing only the four session revisions in
     `data.supported`, so the client can open a session instead (`session_only_refusal` in
     `src/mcp/modern.rs`).
   - A request whose header names `2026-07-28` but that has no `params._meta` gets `-32602` `Modern MCP
     requests require params._meta`, and so does a client that sends `Mcp-Method` without a session-revision
     version header and without `params._meta`. `-32602` `MCP <version> cannot use modern per-request
     metadata or mirrored headers` goes to a message whose `params._meta` names a session revision as
     `io.modelcontextprotocol/protocolVersion`. The gate's error texts are in [When it fails](#when-it-fails).
2. **One JSON object per POST, sent as JSON, that every parser reads the same.** With no `2026-07-28` signal
   from rule 1, a POST whose `Content-Type` lacks `application/json`, or whose body has no top-level
   `"jsonrpc": "2.0"`, gets HTTP 200 with JSON-RPC `-32600` `Invalid JSON-RPC request`, and a body that is not
   JSON gets HTTP 200 `-32700` `Invalid JSON` with `data.details`. JSON that is not an object, an object with
   two keys that are equal or differ only in case at any depth, and a field the gateway reads spelled in
   another case (`Method`, `params.Name`) also get HTTP 200 `-32600` `Invalid JSON-RPC request`; a batch
   array gets 422 problem+json `JSON-RPC batches are not supported`. With a `2026-07-28` signal the same
   faults are HTTP 400: `-32700` `Invalid JSON: <e>`, `-32600` `Modern MCP POST body must be one JSON-RPC
   object`, or `-32600` `Invalid JSON-RPC request` for ambiguous keys (`single_object_refusal` in
   `src/mcp/tool_analyzer.rs`). Access Points, Transit Points and fabric receive all apply this.
3. **Session notifications stop at the gateway.** On a direct target, a notification such as
   `notifications/initialized` gets 204 with an empty body and is never forwarded. Any other message
   without an `id` gets the same, a `tools/call` included, unless rule 1 refuses it or admits it as
   `2026-07-28`: it never reaches the upstream, and only the gateway-level policies see it; no surface or
   per-tool policy evaluates it. On a `proxy://` target the same notification gets HTTP 200 with JSON-RPC
   `-32603` `MCP proxy error: Unknown MCP method: <method>`, which clients ignore for a notification. A
   `2026-07-28` notification is forwarded instead, and the upstream's 202 comes back; a `proxy://` target
   answers it with 404 `-32601`.
4. **`Accept` must include `text/event-stream`.** On a session POST that includes it, the gateway asks
   the upstream for `text/event-stream, application/json`. When it does not, the client's `Accept` goes
   upstream unchanged, and a spec-strict MCP server answers 406, which the gateway relays. A `2026-07-28`
   request whose `Accept` does not name both `application/json` and `text/event-stream` gets 406 from the
   gateway itself.
5. **Sessions.** On a session revision, if the client accepts SSE and the upstream answers JSON, the reply
   comes back as one SSE `message` event, and an `initialize` reply carries the upstream's `Mcp-Session-Id`,
   or a gateway-minted one when the upstream sent none. With `Accept: application/json` alone nothing is
   wrapped or minted. The gateway never checks the ID later: an unknown ID is admitted, and a known one is
   used only for the gateway's own elicitation, keyed by surface and ID, so another surface's client cannot
   pick up its consent prompts. The client's `Mcp-Session-Id` and `MCP-Protocol-Version` headers go upstream
   unchanged. `tools/list` is
   always buffered so filtering and MCP Tool Gating can run; other SSE replies stream through. An answer to a
   session request that the upstream sends as `text/event-stream`, unless the request is `tools/list`, goes back
   without the response policy or any other check the gateway makes on an answer, such as response extension
   validation: the stream pass-through in `src/proxy/handler.rs` returns before them. A
   `2026-07-28` request has no session: the gateway removes `Mcp-Session-Id` and `Last-Event-ID` before
   forwarding it and mints none.
6. **The GET stream and `DELETE` are the gateway's own.** A `GET` with `Accept: text/event-stream`, on any
   path but `/sse`, opens the gateway's notification stream, and any `DELETE` gets 204. Either one with
   `MCP-Protocol-Version: 2026-07-28` gets 405 with `Allow: POST` instead, and either one with a repeated or
   unreadable `MCP-Protocol-Version` gets 400 `-32020` `MCP-Protocol-Version requires one valid header
   value`. `PUT`, `PATCH` and any method other than `POST`, `GET`, `DELETE`, `HEAD` and `OPTIONS` get 405,
   and a body on any method but `POST` gets 400 `-32600` `Only MCP POST requests may carry a body`. Neither
   the stream nor the `DELETE` reaches the upstream, so a stateful upstream never learns that a session ended. Both
   are answered after the gateway policies and payment but before `inbound_policy`, the appliance-wide
   surface plane and `target.policy`, so a surface policy that denies everything still lets them through
   ([KI-48](known-issues.md)). A `GET` that names an `Mcp-Session-Id` while the stream registry is full
   gets 429 `Too many active SSE sessions` as `text/plain`.
7. **Server-to-client requests cannot be answered.** A session POST that carries a JSON-RPC response
   (an `id` with `result` or `error` and no `method`) gets 202 and is not forwarded; it only completes an
   elicitation the gateway itself started ([credentials.md](credentials.md)). An upstream's
   `sampling/createMessage`, `roots/list` or `elicitation/create` does reach the client inside a POST's
   SSE stream, but the client's answer never reaches the upstream ([KI-50](known-issues.md)).
8. **HTTP+SSE upstreams.** When a direct upstream answers a session POST to the surface route
   with 400, 404 or 405, the gateway retries the body over the `2024-11-05` HTTP+SSE transport (`GET
   <target.endpoint>/sse`, then a POST to the endpoint that stream names) and returns the reply as JSON.
   The retry carries no `target.auth` and none of the caller's headers ([KI-49](known-issues.md)). Its reply
   goes through MCP Tool Gating, the per-tool policies and the surface's response policy, as a plain POST's
   does. Serve Streamable HTTP at `target.endpoint` instead.

### Recipe: check the version gate on a surface

Run this against a new MCP surface in front of your server: the gateway passes a session revision through,
asks the upstream for `2024-11-05` when a client asks for a version it does not serve, absorbs the
notification and refuses an unserved version, and a `2026-07-28` request shows whether the upstream serves
that version too. Set `UPSTREAM_URL` to the server's URL.

**Before.** Nothing existing changes: the recipe makes its own surface.

**Change.** **Confirm with the user:** this creates a test surface and deletes it at the end. Create the surface:

<!-- e2e: mcp-version-gate -->
```bash
UPSTREAM_URL="${UPSTREAM_URL:?set UPSTREAM_URL to your MCP server URL}"
SURFACE_NAME="${SURFACE_NAME:-weather-mcp}"
fabric agent-gateway runtime show surface-routing -o json > routing.json
LISTEN_ADDRESS="$(jq -r '.available_listen_addresses[0]' routing.json)"
PREFIX="$(jq -r '.channel_path_prefix[0].prefix' routing.json)"
fabric agent-gateway surfaces create --name "$SURFACE_NAME" --protocol mcp --listen-address "$LISTEN_ADDRESS" \
  --route "$PREFIX/$SURFACE_NAME" --target-endpoint "$UPSTREAM_URL" -o json > surface.json
jq '{surface_id, status, url: (.access_point.listen_address + .access_point.route)}' surface.json
```

A new surface admits no caller until it has caller authentication or is public. Open it.
**Confirm with the user:** anyone who can reach the listener can call this surface.

<!-- e2e: mcp-version-gate -->
```bash
SURFACE_ID="$(jq -r .surface_id surface.json)"
fabric agent-gateway surfaces update "$SURFACE_ID" --set access_point.public=true -o json \
  | jq '{surface_id, access_point_status}'
```

Expect `access_point_status` `ready`; until then every request gets 503 `This Access Point is not available.`

**Verify.** Send `initialize` asking for `2025-11-25`, a session revision the gateway serves. Expect HTTP 200
and the `protocolVersion` the upstream chose: the gateway forwards the request unchanged.

<!-- e2e: mcp-version-gate -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$URL" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'
```

Send `initialize` asking for `2025-01-01`, which the gateway does not serve. Expect HTTP 200: the gateway
asked the upstream for `2024-11-05` instead, and an upstream that serves it answers with it:

<!-- e2e: mcp-version-gate -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$URL" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-01-01","capabilities":{},"clientInfo":{"name":"curl","version":"1"}}}'
```

Send `notifications/initialized`. Expect HTTP 204; the upstream never sees it:

<!-- e2e: mcp-version-gate -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -o /dev/null -w 'HTTP %{http_code}\n' "$URL" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
```

Send `tools/list` once with each session revision in `MCP-Protocol-Version`. Expect HTTP 200 for every one;
the header reaches the upstream unchanged:

<!-- e2e: mcp-version-gate -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
for v in 2024-11-05 2025-03-26 2025-06-18 2025-11-25; do
  printf '%s ' "$v"
  curl -sS -o /dev/null -w 'HTTP %{http_code}\n' "$URL" -H 'Content-Type: application/json' \
    -H 'Accept: application/json, text/event-stream' -H "MCP-Protocol-Version: $v" \
    -d '{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}'
done
```

Send the same call naming `2025-01-01`. Expect HTTP 400, `-32022` and `data.supported` listing the five
versions the gateway serves; the upstream never sees it:

<!-- e2e: mcp-version-gate -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$URL" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' -H 'MCP-Protocol-Version: 2025-01-01' \
  -d '{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{}}'
```

Send a complete `2026-07-28` request. The gateway admits and forwards it: expect the upstream's result with
`resultType` if the upstream serves `2026-07-28`; HTTP 400 `-32022` listing the four session revisions if it
refuses the request for want of a session; or HTTP 502 `Invalid modern MCP upstream response` if it answers
in a session revision's shape. A `-32602` or `-32020` means the request's shape is wrong, not its version:

<!-- e2e: mcp-version-gate -->
```bash
URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$URL" -H 'Content-Type: application/json' \
  -H 'Accept: application/json, text/event-stream' -H 'MCP-Protocol-Version: 2026-07-28' \
  -H 'Mcp-Method: tools/list' -d '{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{"_meta":
  {"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

**Undo.** Run `fabric agent-gateway surfaces delete <SURFACE_ID>`; it does not ask for confirmation
([KI-34](known-issues.md)).

**If it fails.** A 503 `This Access Point is not available.` means the surface is not open: run the
`access_point.public` step again and read `access_point_status`. If an `initialize` comes back with a
`protocolVersion` that is none of the five, a client that echoes it on its next POST is refused with
`-32022`: make the upstream serve a session revision, or front the service with an MCP proxy (`proxy://`),
whose built-in server answers `initialize` with `2024-11-05` and serves `2026-07-28` discovery, `tools/list`,
`tools/call` and `subscriptions/listen`. A 502 or `-32022` on the `2026-07-28` request means this upstream's
clients must use a session revision. A 403 means the request carried an `Origin` the surface does not allow,
and a 413 or 431 that it exceeded the surface's `mcp_http` limits.

## MCP client matrix

A spec-current client echoes the negotiated version in `MCP-Protocol-Version` on every POST after
`initialize`, starting with `notifications/initialized`, so the version the upstream answers decides. The
gateway forwards an `initialize` for any session revision unchanged and serves every session revision, so a
session settles on whatever revision the upstream picks, unless that is a version the gateway does not serve.
The gateway-side facts are read from gateway source. Every client cell is an inference from reading that
client's code at the version named: unverified until a live probe against a gateway confirms it.

| Client (version read) | Direct target, upstream serves a session revision | `proxy://` target | GET stream for `elicit` |
| --- | --- | --- | --- |
| Claude Code 2.1.280 | Connects | Connects | Never opened: it waits for a 202 and gets 204 |
| VS Code 1.138.0 | Connects; logs the 204 as unexpected | Connects | Opened after the first POST |
| MCP Inspector, `mcp-remote` (TypeScript SDK 1.30.0) | Connects | Connects | Never opened |
| GitHub Copilot CLI, Claude Desktop native connectors, Cursor | Not inspected | Not inspected | Not inspected |
| curl or a hand-written client | Works with or without a version header | Works | Only with a manual GET and `Mcp-Session-Id` |

What follows for an operator (inference from the table):

- To serve spec-current clients through a direct target, the upstream must answer `initialize` with one of
  the four session revisions, or the service must sit behind an MCP proxy. The clients listed send both
  `Accept` types, so a 406 points at curl or a hand-written client.
- On a session revision, `elicit` consent needs a client that opens the GET stream; of the clients read, only
  VS Code does. Which clients handle each consent mode is in [credentials.md](credentials.md).

## A2A on the wire

An A2A surface relays JSON-RPC to the agent at `target.endpoint`. The gateway serves A2A v0.3 and v1.0 and
never translates between them: the caller and the agent must speak the same version, and the agent card
tells callers which one the agent speaks. Each A2A surface sets which versions it accepts and how much of a
request it checks, in `access_point.a2a` ([A2A surface settings](#a2a-surface-settings)). After gateway
policy, and before any payment, egress check, body-size limit or forwarding, it runs up to three checks, in
this order, and a refused request is not forwarded:

1. **Version.** The `A2A-Version` request header names the caller's version. No header, or an empty one,
   means `0.3`, and only major and minor count, so `1.0.1` is `1.0` and a bare `1` is refused. A version
   the surface does not accept gets HTTP 400 with `id: null` and JSON-RPC `-32009` `Unsupported A2A
   protocol version '<v>'`, with `data.requested` and `data.supported`, the surface's accepted versions. This
   check runs at every validation level, and a request that also fails a later check reports only the
   version. The gateway logs `A2A request refused with -32009:` with what the surface accepts and the header
   the caller must send.
2. **Envelope.** At validation `envelope`, the default, and `full`, a non-empty body must be JSON with
   `jsonrpc` equal to `"2.0"` and a string `method`, so a JSON-RPC batch is refused too. Otherwise the caller
   gets HTTP 400 with `id: null` and `-32700` `Parse error: invalid JSON`, or `-32600` `Invalid JSON-RPC:
   missing or invalid 'jsonrpc' field` or `... 'method' field`, and the gateway logs `A2A request refused:
   JSON-RPC validation failed:`.
3. **Request shape.** At validation `full` only, `params`, when present, must be an object or an array, and
   the methods below are checked for the fields A2A requires. The spelling of the method picks the version
   whose rules apply: `message/send` is checked against A2A 0.3 and `SendMessage` against A2A 1.0, whatever
   `A2A-Version` the caller sent. So a well-formed v0.3 `message/send` sent with `A2A-Version: 1.0` passes, and
   a `SendMessage` with `role: "user"` is refused. A failure is HTTP 400 with `id: null`, JSON-RPC `-32602`
   `Invalid params`, and one `{field, message}` per problem in `error.data.errors[]`, with a dotted `field`
   such as `params.message.role` and a message that, for a value the version does not allow, names the
   version and the method, such as `must be ROLE_USER or ROLE_AGENT in A2A 1.0 (SendMessage)`. The list stops at 20 entries, and `error.data.truncated`
   is `true` when there were more. The gateway logs `A2A request refused: request shape validation failed`.

| v0.3 method | v1.0 method | Shape check |
| --- | --- | --- |
| `message/send`, `message/stream` | `SendMessage`, `SendStreamingMessage` | `params.message` is an object with a non-empty string `messageId` (in v1.0 also spelled `message_id`), a `role` of `user` or `agent` in v0.3 and `ROLE_USER` or `ROLE_AGENT` in v1.0, and non-empty `parts`. A v0.3 part carries exactly one of `text` (a string), `file` (an object with a string `bytes` or `uri`, not both) or `data` (an object), and a `kind`, when present, names that member; a v0.3 message's `kind`, when present, is `message`. A v1.0 part carries exactly one of `text`, `raw` or `url` (strings) or `data` |
| `tasks/get`, `tasks/cancel`, `tasks/resubscribe` | `GetTask`, `CancelTask`, `SubscribeToTask` | a non-empty string `params.id` |
| `tasks/list` | `ListTasks` | `params.status`, when present, is a lowercase task state such as `working` in v0.3, and a `TASK_STATE_*` name such as `TASK_STATE_WORKING` in v1.0 |
| `tasks/pushNotificationConfig/set`, `/get`, `/list`, `/delete` | `CreateTaskPushNotificationConfig`, `GetTaskPushNotificationConfig`, `ListTaskPushNotificationConfigs`, `DeleteTaskPushNotificationConfig` | none beyond `params` |
| `agent/getAuthenticatedExtendedCard` | `GetExtendedAgentCard` | none beyond `params` |

Fields a version does not define are ignored: a `kind` on a v1.0 part, `raw` or `url` on a v0.3 part, or
`file` on a v1.0 part does not fail the check by itself, but a part whose only content member belongs to the
other version fails, because it carries none of its own. An agent built on an official A2A SDK may still
refuse such fields itself. A method outside the table is checked only for a structured `params`, and the
agent's own JSON-RPC errors come back to the caller. The forwarded body and the policy input keep the caller's
spelling: a v0.3 caller's `message/send` reaches `input.a2a.method` as `message/send`, a v1.0 caller's as
`SendMessage`. Policy also gets `input.a2a.method_canonical`: the v0.3 spelling of any method in the table,
whichever spelling was sent, and absent for a method outside it, so one rule on it covers both
([policies.md](policies.md)). A v1.0 message also has `role` `ROLE_USER` and parts with no `kind`, and
neither is normalised.

Which targets get which checks:

| Target | Version | Envelope | Shape |
| --- | --- | --- | --- |
| Direct `http(s)` | the surface's accepted versions | at `envelope` and `full` | at `full` |
| `a2a-proxy://` | the surface's accepted versions, fixed when the surface's own target is the A2A proxy ([proxies.md](proxies.md)) | always | never: the proxy runs its own checks |
| `fabric://` | on the sending gateway, as for a direct target | on the sending gateway | on the sending gateway |
| Transit Point (outbound) | no | no | no |

On a `fabric://` surface the sending gateway decides, before the request is paid for or sent over the fabric,
and the receiving gateway does not check again: the receiving surface's own `access_point.a2a` does not apply
to fabric requests ([g2g.md](g2g.md)).

Every forwarded request carries the gateway's `X-Gateway-Trace-Id` header, which
continues a well-formed ID the caller sent. A caller-sent header is also copied through unchanged, so
the agent can see two values ([KI-09](known-issues.md)).

### A2A surface settings

`access_point.a2a` holds two fields; the dashboard shows them as the **A2A Protocol** section of the Access
Point:

| Field | Default | Values |
| --- | --- | --- |
| `accepted_versions` | `["0.3", "1.0"]`; `["1.0"]` on a surface created with an `a2a-proxy://` target or moved to one | At least one of `0.3` and `1.0`, each once |
| `validation` | `"envelope"` | `"off"` skips the envelope and shape checks, `"envelope"` checks the JSON-RPC envelope, `"full"` the envelope and the request shape; the version check always runs. The dashboard calls them **Off**, **JSON-RPC envelope** and **Envelope + A2A fields** |

```bash
fabric agent-gateway surfaces get <SURFACE_ID> -o json | jq '.access_point.a2a'
```

Change a field with `fabric agent-gateway surfaces update <SURFACE_ID> --set 'access_point.a2a.<field>=<value>'`,
as in [Recipe: accept only A2A v1.0 on a surface](#recipe-accept-only-a2a-v10-on-a-surface).
**Confirm with the user:** narrower versions refuse callers, `full` refuses messages that `envelope` forwards,
and `off` lets requests with no readable method reach surface policy and the agent, where rules on
`input.a2a.method` cannot match them.

- Every A2A and AP2 surface stores the block: a create without one stores the defaults, and an
  `update --file` without one keeps the stored block. A change takes effect when it is saved, without a
  restart. `--unset access_point.a2a` puts the defaults back (on an A2A proxy surface, its
  fixed versions with `envelope`), and a surface whose protocol changes away from A2A or AP2 drops the block. On any other protocol the block is refused with
  `access_point.a2a requires an A2A or AP2 Access Point`.
- The block belongs to the surface: a variant cannot override it. Every variant takes the surface's versions,
  and a variant whose target is a URL also takes its `validation`.
- `"off"` lets a JSON-RPC batch, a body that is not JSON and a non-string `method` reach payment, surface
  policy and the agent, with no method that a rule on `input.a2a.method` or a payment's method filter could
  match; such a request is then charged by an `agent_pay` policy, not skipped. Only an
  appliance-wide caller can set it: a personal access token with a tenant, a resource pattern or required
  headers that sets `"off"` on a surface that is not already `"off"` gets 403 `only an appliance-wide
  administrator can set access_point.a2a.validation to "off"`. Global and gateway policy run before the
  envelope check, so they see such a request at every level.
- A JSON-RPC batch that holds an extended agent card request is refused with `-32600` at every level, `"off"`
  included, because a card inside a batch answer cannot be rewritten.
- A surface stored without the block, such as one written by hand or restored from a backup, is given one at
  startup or on a configuration reload. An active node saves it; a standby node holds it in memory, serves the
  surface with the defaults until a reload, and saves it when promoted. `accepted_versions` is `["1.0"]` when the settings'
  `a2a_legacy_compatibility` flag, which has no other effect, is `false`, and both versions otherwise, A2A proxy targets included;
  `validation` is `envelope` where every target is an A2A proxy, `off` elsewhere when `config.toml` sets
  `[a2a] validate_messages = false`, and `envelope` otherwise, never `full`. Set `full` on a surface that must
  refuse malformed messages. With `channel_config_source = "dynamodb"` nothing is given, and the defaults
  apply.
- Rolling back to a gateway version from before per-surface settings needs the block removed from every stored
  surface first: those versions refuse unknown Access Point fields and serve no surface that has one, and almost
  every A2A or AP2 surface has one after the first start. **Confirm with the user:** this rewrites every stored
  surface. Back the gateway up ([operations.md](operations.md#back-up-and-restore-the-same-gateway)) and stop
  it. Then, as the user the gateway runs as and in the folder that holds `_storage`
  (`[storage_paths] agent_surfaces`, if set, names another folder), rewrite each surface file in place, which
  keeps its owner and mode:
  `for f in _storage/agent_surfaces/*.json; do [ -e "$f" ] || continue; jq 'del(.access_point.a2a)' "$f" > "$f.tmp" && cat "$f.tmp" > "$f" && rm "$f.tmp"; done`.
  Start the older version only once `jq -s -e 'all(.[]; .access_point.a2a == null)' _storage/agent_surfaces/*.json`
  prints `true`. With `channel_config_source = "dynamodb"`, the surfaces created or saved on this version hold the
  block in the table, and the API cannot remove it, because `--unset` stores the defaults: remove it from those
  items in the table itself (inference).

**Who sends which version.** A request with no `A2A-Version` header counts as `0.3`, so a surface that does not
accept `0.3` refuses it with `-32009` and `"supported": ["1.0"]`, a GET to any path but the agent card included.
The agent card is not negotiated, so a client with no header can still fetch it. The counter
`agent_gateway_a2a_protocol_version_total` shows who would break before you narrow a surface's versions. It counts
every A2A and AP2 request the version check sees, refused ones included, by `channel_id` (the surface name),
`negotiated_version` (`0.3`, `1.0`, or `rejected` for a request refused with `-32009`) and `method_era` (`0.3`,
`1.0`, `unknown` for a method outside the table, or `none`). A `fabric://` request is counted on the sending
gateway only. The version and the era can differ, because either spelling is accepted under either version.
[Recipe: accept only A2A v1.0 on a surface](#recipe-accept-only-a2a-v10-on-a-surface) narrows one surface.

**`[a2a]` in `config.toml`** ([operations.md](operations.md#configuration-files)). `max_body_size` (10 MiB by
default) is the 413 limit (an MCP surface reaches its own `mcp_http.max_request_bytes`, 1 MiB by default,
first) and caps every upstream response the gateway buffers: a larger one is 502 `Upstream response too
large`. `default_version` is the preferred version on the cards the gateway writes itself, such as an A2A proxy card,
when the card lists that version; an A2A proxy card lists only the versions its surface accepts, and a managed
agent's card keeps its own. The code default and the example `config.toml` are both `1.0`, but a `config.toml`
can pin `0.3`, so read the file. It is read when the process starts, and a value whose major and minor are not
`0.3` or `1.0` stops the configuration from loading with `a2a.default_version '<v>' is not a supported A2A
protocol version (supported: 0.3, 1.0)`. A `validate_messages` key under `[a2a]` is deprecated and logs a
warning at startup: it only sets `validation` on a surface loaded without `access_point.a2a`, as above.

**The agent card.** A GET to a path ending in `/.well-known/agent-card.json` or `/.well-known/agent.json`
is answered by the gateway, not proxied. It fetches the card once from `target.endpoint` plus
`/.well-known/agent-card.json`, with no fallback to `agent.json`, rewrites the URLs in it to point at the
gateway, and serves it without running the caller authentication gate. Details:

- The URL written into the card is the first `external_urls` entry of the listener on the surface's port,
  plus the route; with none, `webauthn.external_origin`. It replaces `url`, `endpoint`, `endpoints[].url`,
  and the `url` of every entry in `supportedInterfaces[]` and `additionalInterfaces[]`, camelCase or
  snake_case, keeping their order. A card with none of those fields is served unmodified, so upstream
  URLs leak.
- Every rewritten interface points at the surface's JSON-RPC URL, whatever its `protocolBinding`. A gRPC
  or `HTTP+JSON` interface stays listed but points at a JSON-RPC endpoint, so a client that picks it
  fails (inference). Publish a card whose interfaces are all `JSONRPC`.
- The card keeps the agent's own `protocolVersion`. It is served as `application/a2a+json` when the caller
  sends `A2A-Version: 1.0` and the surface accepts `1.0`, or asks for that type in `Accept`, and as
  `application/json` otherwise. A card fetch never answers `-32009`, whatever the header says.
- `securitySchemes` are the agent's own, passed through unchanged: the card does not describe the surface's
  caller authentication. Tell callers the surface's credential another way, and do not publish a scheme
  they cannot use against the gateway.
- The extended card is rewritten the same way: the JSON-RPC `agent/getAuthenticatedExtendedCard` or
  `GetExtendedAgentCard` result, and `GET <route>/extendedAgentCard` (v1.0) or `GET <route>/v1/card` (v0.3), on
  the inbound, fabric and outbound paths. A successful extended-card answer the gateway cannot rewrite, such as
  a non-JSON or SSE body, gets 502 `Failed to process extended agent card`; JSON-RPC errors pass through
  (`EXTENDED_AGENT_CARD_REFUSAL` in `src/a2a/url_rewriter.rs`).
- Push-notification config calls are forwarded unchanged, and the agent then calls the caller's webhook
  directly, so those notifications never pass the gateway's policies or audit (inference).
- `access_point.agent_card_path` fetches the card from the target's origin plus that path instead,
  ignoring the path part of `target.endpoint`.
- The fetch presents the surface's `target.auth`, a credential provider's token included. With a credential
  it forwards only the caller's `Accept`, `Accept-Language` and `User-Agent` and follows no redirect, so a 3xx
  is 502 `Upstream redirected`. A credential that cannot be obtained, unless `target.auth.fallback` is
  `passthrough`, is problem+json `Target authentication failed` with a `reason`: 500
  `target_auth_misconfigured` (a missing secret or provider, or a token endpoint that refuses the request) or
  503 `target_auth_unavailable` (a store that cannot be read, or a token endpoint that is down)
  (`TargetAuthFailure` in `src/proxy/handler.rs`). Anonymous callers get the card as fetched, so keep
  credential-only content off the card path. The agent's own error status, such as 401 or 403, reaches the
  caller as problem+json `Upstream error: <status>`.
- The fetch asks the agent for an uncompressed answer; a card compressed all the same is refused with 502
  `Upstream response is compressed`.
- On a surface with a managed identity, a managed agent whose card carries no identity extension, as a
  Microsoft Foundry agent's does not, has its card served without the identity credential, with every other
  change applied, and the gateway logs a warning once per surface ([identity.md](identity.md)).
- `fabric agent-gateway api get /v1/surfaces/<surface-id>/agent-card -o json` shows the card the route
  serves beside the agent's own and how the gateway's fetch went; `api post
  /v1/surfaces/<surface-id>/agent-card/refresh` fetches it again (`surfaces.edit`). Both are limited to a
  burst of 10, then one fetch every 6 seconds, per user and surface; past that a refresh gets 429.
- `access_point.supported_extensions` is not published into the card, and the Extension Validation
  element is never enforced.

**Identity and streaming.** Inbound agent identity travels in `params.message.extensions` and
`params.message.metadata` and is self-asserted by the caller: input for policy, not proof. Its binding
format is in [identity.md](identity.md), and the problem+json it fails with in
[identity.md](identity.md#identity-errors).
When a direct `http(s)` target answers `message/stream`, `SendStreamingMessage`, `tasks/resubscribe` or
`SubscribeToTask` with `text/event-stream`, the gateway forwards each event as it arrives, in order
(`src/a2a/streaming.rs`). Each event gets the checks a whole answer gets: its identity claim is replaced by
the signed credential, response custom metadata is added, and the response extension rules and response
policy run on it. Comments, `id` and `retry` lines are dropped. The status went out before the first event,
so a refused or failed event ends the stream with a JSON-RPC error event, code `-32603`, whose `data.code`
names the cause, such as `upstream_stream_idle`, `upstream_stream_lifetime`, `upstream_event_too_large` or
`upstream_event_invalid`. A stream runs for at most `[a2a] stream_max_lifetime_secs` (3600 by default, 1 to
86400) and ends when the target sends nothing for the surface's idle timeout; one event may hold up to
`[a2a] max_body_size`. The target must still send its response headers within the request timeout, and a
streaming call is never retried. A slow caller slows the target rather than filling a buffer. A `fabric://`
surface and a Transit Point still deliver the stream whole, when it ends ([operations.md](operations.md)).

### Recipe: check the agent card and the relay

Run this against a new A2A surface in front of your agent. Set `UPSTREAM_URL` to the agent's base URL.

**Before.** Nothing existing changes: the recipe makes its own surface.

**Change.** **Confirm with the user:** this creates a test surface and deletes it at the end. Create the surface:

<!-- e2e: a2a-agent-card -->
```bash
UPSTREAM_URL="${UPSTREAM_URL:?set UPSTREAM_URL to your A2A agent base URL}"
SURFACE_NAME="${SURFACE_NAME:-orders-a2a}"
fabric agent-gateway runtime show surface-routing -o json > routing.json
LISTEN_ADDRESS="$(jq -r '.available_listen_addresses[0]' routing.json)"
PREFIX="$(jq -r '.channel_path_prefix[0].prefix' routing.json)"
fabric agent-gateway surfaces create --name "$SURFACE_NAME" --protocol a2a --listen-address "$LISTEN_ADDRESS" \
  --route "$PREFIX/$SURFACE_NAME" --target-endpoint "$UPSTREAM_URL" -o json > surface.json
jq '{surface_id, status, url: (.access_point.listen_address + .access_point.route)}' surface.json
```

A new surface admits no caller, its card included, until it has caller authentication or is public. Open it.
**Confirm with the user:** anyone who can reach the listener can call this surface.

<!-- e2e: a2a-agent-card -->
```bash
SURFACE_ID="$(jq -r .surface_id surface.json)"
fabric agent-gateway surfaces update "$SURFACE_ID" --set access_point.public=true -o json \
  | jq '{surface_id, access_point_status}'
```

Expect `access_point_status` `ready`; until then every request gets 503 `This Access Point is not available.`

**Verify.** Fetch the card at both paths. Expect HTTP 200 twice, a `url` that is the surface's URL, not the
agent's, and an empty list of strings that still name the agent:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -o card.json -w 'agent-card.json HTTP %{http_code}\n' "$BASE/.well-known/agent-card.json"
curl -sS -o card-legacy.json -w 'agent.json HTTP %{http_code}\n' "$BASE/.well-known/agent.json"
jq -r '"url: " + .url' card.json card-legacy.json
jq -c --arg up "${UPSTREAM_URL:?}" '{leaked: [.. | strings | select(contains($up))]}' card.json
```

Send a message. Expect the agent's JSON-RPC `result`:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$BASE" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":"req-1","method":"message/send","params":{"message":{"role":"user","messageId":"msg-1","parts":[{"kind":"text","text":"hello"}]}}}'
```

Ask for a task that does not exist. Expect HTTP 200 with the agent's own JSON-RPC error:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$BASE" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":"req-2","method":"tasks/get","params":{"id":"no-such-task"}}'
```

Send a body with no `method`. Expect HTTP 400 and `-32600` from the gateway; the agent never sees it:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$BASE" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":"req-3","params":{}}'
```

Ask for the card as a v1.0 caller. Expect `application/json`, then `application/a2a+json`:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -o /dev/null -w 'no header: %{content_type}\n' "$BASE/.well-known/agent-card.json"
curl -sS -o /dev/null -w 'A2A-Version 1.0: %{content_type}\n' "$BASE/.well-known/agent-card.json" -H 'A2A-Version: 1.0'
```

Name a version the surface does not accept. Expect HTTP 400 and `-32009` with `data.supported`, the
surface's accepted versions; the agent never sees it:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$BASE" -H 'Content-Type: application/json' -H 'A2A-Version: 9.9' \
  -d '{"jsonrpc":"2.0","id":"req-4","method":"tasks/get","params":{"id":"no-such-task"}}'
```

Turn on the request-shape check. Expect `"validation":"full"`:

<!-- e2e: a2a-agent-card -->
```bash
SURFACE_ID="$(jq -r '.surface_id' surface.json)"
fabric agent-gateway surfaces update "$SURFACE_ID" --set 'access_point.a2a.validation=full' -o json \
  | jq -c '.access_point.a2a'
```

Send a v1.0 message with no `messageId` and the v0.3 `role` value `user`. Expect HTTP 400, `-32602` and one
entry per problem in `error.data.errors`; at the default validation, `envelope`, the same message would be
forwarded for the agent to judge:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$BASE" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
  -d '{"jsonrpc":"2.0","id":"req-5","method":"SendMessage","params":{"message":{"role":"user","parts":[{"text":"hello"}]}}}'
```

Send a well-formed v1.0 message. It passes the shape check and is forwarded as sent: a v1.0 agent replies,
and a v0.3-only agent answers with its own error, such as `-32601`, because the gateway does not translate:

<!-- e2e: a2a-agent-card -->
```bash
BASE="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
curl -sS -w '\nHTTP %{http_code}\n' "$BASE" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
  -d '{"jsonrpc":"2.0","id":"req-6","method":"SendMessage","params":{"message":{"role":"ROLE_USER","messageId":"msg-2","parts":[{"text":"hello"}]}}}'
```

**Undo.** Run `fabric agent-gateway surfaces delete <SURFACE_ID>`.

**If it fails.** [When it fails](#when-it-fails).

### Recipe: accept only A2A v1.0 on a surface

**Confirm with the user:** from the next request, callers of this surface that send `A2A-Version: 0.3` or no
header at all are refused. Other surfaces are not affected.

**Before.** The agent behind the surface must speak v1.0: the gateway does not translate, so once only v1.0
callers reach a v0.3-only agent, it refuses every request with its own error, such as `-32601`. Read its card
through the surface, and stop unless `versions` lists `1.0`. Any series for this surface (`channel_id` is its
name) with `negotiated_version="0.3"` is a caller that will break; a series appears only after its first
request:

<!-- e2e: a2a-v1-only -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the A2A surface}"
SURFACE_URL="$(fabric agent-gateway surfaces get "$SURFACE_ID" -o json \
  | jq -r '.access_point.listen_address + .access_point.route')"
curl -sS "$SURFACE_URL/.well-known/agent-card.json" | jq -c '{name, versions: ([.protocolVersion,
  .supportedInterfaces[]?.protocolVersion] | map(select(. != null) | split(".")[0:2] | join(".")) | unique)}'
fabric agent-gateway metrics scrape | grep '^agent_gateway_a2a_protocol_version_total' \
  || echo 'no A2A request counted yet'
```

Save the surface's settings:

<!-- e2e: a2a-v1-only -->
```bash
fabric agent-gateway surfaces get "$SURFACE_ID" -o json | jq -c '.access_point.a2a' > a2a-before.json
cat a2a-before.json
```

**Change.**

<!-- e2e: a2a-v1-only -->
```bash
fabric agent-gateway surfaces update "$SURFACE_ID" --set 'access_point.a2a.accepted_versions=["1.0"]' -o json \
  | jq -c '.access_point.a2a'
```

**Verify.** A request with no `A2A-Version` gets HTTP 400 `-32009`, and `data.supported` lists only `1.0`. The
same request in its v1.0 spelling, `GetTask` with `A2A-Version: 1.0`, is forwarded, and the agent answers it with
its own result or error, such as `Task not found`. A `-32601` from the agent means it does not speak v1.0: undo.

<!-- e2e: a2a-v1-only -->
```bash
SURFACE_URL="$(fabric agent-gateway surfaces get "$SURFACE_ID" -o json \
  | jq -r '.access_point.listen_address + .access_point.route')"
curl -sS -w '\nHTTP %{http_code}\n' "$SURFACE_URL" \
  -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"tasks/get","params":{"id":"probe"}}'
curl -sS -w '\nHTTP %{http_code}\n' "$SURFACE_URL" -H 'A2A-Version: 1.0' \
  -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":2,"method":"GetTask","params":{"id":"probe"}}'
```

**Undo.** Put the saved settings back:

<!-- e2e: a2a-v1-only -->
```bash
fabric agent-gateway surfaces update "$SURFACE_ID" --set "access_point.a2a=$(cat a2a-before.json)" -o json \
  | jq -c '.access_point.a2a'
```

**If it fails.** 400 `the accepted A2A versions of a surface whose Target is an A2A proxy are fixed at [...]`:
the surface's target is an A2A proxy, whose versions cannot change ([proxies.md](proxies.md)). The request is
forwarded instead of refused: the surface you changed is not the one the caller reaches; on a `fabric://`
surface, change the surface on the sending gateway. The undo fails because `a2a-before.json` holds `null`: the
surface had no block, so undo with `--unset access_point.a2a`. Every request, the card read included, gets 503 `This Access Point is
not available.`: the surface has no caller authentication and is not public, so add caller authentication
([identity.md](identity.md)) and send the caller's credential, or open it as in the card recipe. **Confirm with
the user:** an open surface lets anyone who can reach the listener call this agent.

## Worked example: an A2A agent over HTTPS, end to end

One A2A agent, end to end. Do the steps in order and check each before the next.

1. **Routing.** In `fabric agent-gateway runtime show surface-routing -o json`, confirm a channel prefix, and that the
   listener you use has its public URL as `external_urls[0]`: the card is rewritten from it.
2. **Surface.** Create the A2A surface under that prefix, with the agent's `https://` URL as
   `target.endpoint`: the first-surface recipe in [surfaces.md](surfaces.md). It answers every request with
   503 until it has caller authentication, so do step 5 before step 3, or open it as in the card recipe.
3. **Card.** Run the card recipe above. Every URL in the card must be the gateway's. A 401 or 403 is the
   agent's own answer to the card fetch: give the surface the `target.auth` the agent expects
   ([credentials.md](credentials.md)), or serve a public card and point `agent_card_path` at it.
4. **Variant.** To route some callers to a second agent, add a variant and call `<route>$<alias>`
   ([surfaces.md](surfaces.md)). A card fetched through a variant still names the base route
   (inference).
5. **Caller key.** Require an API key ([identity.md](identity.md)); every later call needs it.
6. **Deny policy.** Attach a `package surface.policy` policy that denies a method or a message, matching
   the method on `input.a2a.method_canonical` and parts by `text`, not `kind`. An A2A deny is HTTP 403, and
   the reason is only in the audit log ([policies.md](policies.md)).
7. **Delegation.** For each user's own token, bind a credential provider with `required_for: "all"` and
   a header injection ([credentials.md](credentials.md)). A missing grant is an HTTP 401 problem+json,
   not an A2A task state.
8. **Direct path.** Make the agent reachable only from the gateway ([identity.md](identity.md)).
9. **Verify.** As the caller, replay the card fetch, one allowed and one denied `message/send`, and the
   same two as `SendMessage` with `A2A-Version: 1.0`.

## Worked example: your own MCP server behind the gateway

The same path for an MCP server you run.

1. **Surface.** Create the MCP surface: the quickstart in [SKILL.md](../SKILL.md).
2. **Version.** Run the version-gate recipe above. If an `initialize` comes back with a version that is none of
   the four session revisions, make the server answer with one before you onboard Claude Code or TypeScript SDK
   clients ([MCP client matrix](#mcp-client-matrix)).
3. **Caller key.** Require an API key ([identity.md](identity.md)).
4. **Tool allow-list.** Allow only the tools callers need with per-tool policies, and hide the rest
   with MCP Tool Gating ([policies.md](policies.md)). A per-tool deny is HTTP 200 `-32000`; a surface policy
   deny of `tools/call` is HTTP 200 `-32001` with the policy's reason.
5. **Target credential.** If the server needs its own key, store it as a secret and attach target auth
   ([credentials.md](credentials.md)).
6. **Delegation.** For per-user tokens, limit the binding to the tools that need it, so `initialize`
   does not ask for consent ([credentials.md](credentials.md)).
7. **Direct path.** Close it ([identity.md](identity.md)).
8. **Verify.** As the caller: `initialize`, `tools/list`, one allowed and one denied `tools/call`.

## Paywalled surfaces

A surface charges per call by handing the payment, over the fabric, to agent-pay, a paired gateway that takes
payments. agent-pay owns the price, the accepted x402 and MPP methods, verification and settlement; this gateway decides
which requests are chargeable and relays agent-pay's answer (`AgentPayPolicy` in `src/config/agent_surface.rs`,
`src/proxy/handler/agent_pay_gate.rs`). This covers the operator side only: no recipe here takes a payment.

**Payment gateway.** agent-pay is a remote gateway record with `role: "payment"`, listed by
`fabric agent-gateway api get /v1/payment-gateways -o json` and managed under `/v1/payment-gateways/*` with the
`payment_gateways.*` permissions. Connecting one (`api post /v1/payment-gateways/connect-via-oob`, the same body
as a gateway pairing, [g2g.md](g2g.md)) and turning a paired peer into one (`api post
/v1/gateways/<gateway-id>/payment-role`) need the `agent_pay_delegation` feature flag, off by default, and
otherwise get 403. A payment gateway exposes none of this gateway's surfaces and is never a `fabric://` route;
`payment-role` answers 409 while a surface routes to the peer over `fabric://`. agent-pay's administrator
approves every connection.

**Shape.** `target.payment_policy` (or a variant's override) is `{"type":"agent_pay", ...}`, written with the
`payment` feature. A policy that charges MCP tools whose name starts with `premium_`:

```json
{
  "type": "agent_pay",
  "payment_gateway_id": "<payment-gateway-id>",
  "payment_surface_id": "<payment-surface-id>",
  "mcp_payment_triggers": { "mode": "match", "patterns": ["^premium_"] },
  "timeout_ms": 15000
}
```

```bash
fabric agent-gateway surfaces add-feature "$SURFACE_ID" payment --file pay.json
```

- `payment_surface_id` is a surface on the payment gateway, optionally `<id>$<alias>` for one of its variants;
  `fabric agent-gateway api get /v1/gateways/payment-providers -o json` lists the payment gateways that expose
  one. Other fields: `a2a_method_filters`, `require_all` (charge every request), `timeout_ms` (1000 to 120000,
  15000 by default) and `share_payer_email` (send the caller's email, which agent-pay pseudonymises).
- Every save fetches the payment surface's manifest over the fabric and stores it as `manifest_snapshot`, so a
  value you send there is replaced. A manifest that is missing or offers no payment point gets 400
  `payment_manifest_invalid`; a malformed policy, or a gateway that is not a payment gateway, 400
  `invalid_payment_policy`; a Target or Transit Point route to `fabric://<payment gateway>/...` 400
  `fabric_route_to_payment_gateway`. When the payment gateway cannot be reached, the save goes ahead with a
  `payment_unverified` warning in the answer.
- A `{"type":"x402"}` or `{"type":"mpp"}` policy that verifies payments on this gateway cannot be saved (400
  `local_payment_unsupported`), and a surface stored with one enabled answers every request with 503
  `{"error":"payment_unavailable"}` ([KI-61](known-issues.md)). Move such a surface to an `agent_pay` policy. A stored
  `{"type":"x402","provider":"agent_pay"}` policy is read as `agent_pay`.
- **What is charged.** On MCP, `tools/call` whose tool matches `mcp_payment_triggers` (`all`, `match` or
  `exclude` with regular expressions), and every `tools/call` when the policy names no trigger. On A2A, the
  methods in `a2a_method_filters`, each with optional `message_patterns`: plain text matched exactly, and
  case-sensitively, against the message's text parts joined by single spaces, never as a regular expression.
  With no filter, `message/send` and `message/stream` are charged, in either spelling. A body the filters
  cannot read is charged. On any other protocol every request is charged. A `GET` or `HEAD` of an agent card or
  other discovery path is never charged, and a request that is not chargeable makes no call to agent-pay.
- **When it is charged.** Last, just before forwarding: after gateway and surface policy, per-tool policies
  and MCP Tool Gating, target authentication and credential delegation, on the direct Access Point, a
  `fabric://` Target, an MCP or A2A proxy Target, and on fabric receive. A request refused before then is never
  charged; one that fails after it, such as on an upstream error, keeps its receipt.
- **The credential.** The caller sends it as `PAYMENT-SIGNATURE` (or the header the appliance's x402
  configuration names), as `Authorization: Payment <credential>` for MPP, or in the body: on MCP `tools/call`
  the `payment_signature` (x402) or `payment_credential` (MPP) argument, and on any JSON-RPC request
  `_meta["org.paymentauth/credential"]` or, on A2A, the message's `metadata`. The gateway removes it before
  policy and forwarding, whether or not the request is charged. Over a `fabric://` hop the sending gateway
  drops `Authorization`, so an MPP credential must travel in the body (gateway `docs/PROTOCOLS.md`).
- **Answers.** An unpaid call gets 402 with agent-pay's challenge headers and body; on MCP and A2A, HTTP 402
  with JSON-RPC `1001` and `data.challenges` (`-32042` for a session-revision MCP caller). A refused payment is
  402 with JSON-RPC `1002` (`-32043`) and `data.failure.reason`. A payment held for review is 202
  `{"status":"held_for_oversight","case_id","reason"}`, or HTTP 200 with JSON-RPC `1003`; the client retries
  once the case is decided. A paid call is forwarded and its receipt comes back as `PAYMENT-RESPONSE` (x402) or
  `Payment-Receipt` (MPP), and in the JSON-RPC result's `_meta` or metadata as
  `org.paymentauth/receipt`. One credential pays for one forwarded request: reusing it gets 402 with reason
  `payment_already_used`.
- **Retry or not.** `payment_unconfirmed` (502, 503 or 504, `Retry-After: 2`) means the gateway cannot tell
  whether agent-pay took the money: send the same request with the same credential within 120 seconds and
  agent-pay answers it again without charging twice. 409 `payment_in_progress` means the same request is
  already being charged; retry after `Retry-After`. `payment_unavailable` (502 or 503) means agent-pay was not
  reached or refused the link, a configuration problem rather than a refused payment; after 5 failures in a
  row the gateway answers it at once for 30 seconds.
- **Records.** `fabric agent-gateway payments list` and `fabric agent-gateway payments get <ID>` read the
  payments ledger, older x402 and MPP records included.

## Error shapes per protocol

Branch on the HTTP status first, then on the body: `-32000` at HTTP 429 is a rate limit, at HTTP 200 a
tool-policy deny, and `-32020` at HTTP 400 on an MCP surface is the gateway's header check, at HTTP 200 on
an A2A surface the A2A proxy.

| Where it came from | HTTP | Body | Where the reason is |
| --- | --- | --- | --- |
| Routing, gateway policy, egress, body size, upstream response limits, agent card, protocol mismatch | 400, 403, 404, 413, 422, 502, 503, 504; a card fetch also relays the agent's own error status | `application/problem+json` of type `https://a2a-protocol.org/errors/proxy-error` | `detail` |
| Caller authentication fault on the gateway's side | 500 | problem+json; `type` `about:blank` on MCP, the `proxy-error` type on A2A | `detail` ([identity.md](identity.md#when-it-fails)) |
| Agent identity slot | 422, 500, 503 | problem+json whose `type` ends in its `code`, with `code`, `slot` and `channel` fields | `code`, `detail` ([identity.md](identity.md#identity-errors)) |
| MCP version gate | 400 | JSON-RPC `-32022`, `data.requested`, `data.supported` | `error.data` |
| MCP modern request shape or headers | 400 | JSON-RPC `-32602`, `-32020`, `-32600` or `-32700` | `error.message` |
| MCP HTTP admission: `Origin`, header or body size, `Accept`, `Content-Type` | 403, 431, 413, 406, 415 | JSON-RPC `-32600` | `error.message` |
| MCP `2026-07-28` reply the gateway cannot pass on | 502 | problem+json `Invalid modern MCP upstream response` | `detail`; the reason is in the log |
| MCP malformed body, no modern header or `_meta` key | 200 | JSON-RPC `-32600` or `-32700` | `error.message`, `error.data.details` |
| MCP client response to the server | 202 | empty | none: dropped |
| MCP per-tool deny | 200 | JSON-RPC `-32000` "Access denied: insufficient permissions for this tool" | Audit only |
| MCP surface policy deny of `tools/call` | 200 | JSON-RPC `-32001` "Tool '...' is not allowed by policy: ..." | In the message |
| MCP rate limit | 429 | JSON-RPC `-32000` "Rate limit exceeded" | `data.retry_after` is a sentence; the `Retry-After` header gives whole seconds ([KI-29](known-issues.md)) |
| MCP `2026-07-28` on `fabric://`, sending gateway's stream cap full | 429, `Retry-After: 5` | JSON-RPC `-32603` "Too many concurrent MCP requests over Fabric" | `error.message`; `Retry-After` header ([g2g.md](g2g.md)) |
| A2A version | 400 | JSON-RPC, `id: null`, `-32009` | `error.data.requested`, `error.data.supported` (the surface's accepted versions) |
| A2A envelope, at validation `envelope` or `full` | 400 | JSON-RPC, `id: null`, `-32700` or `-32600` | `error.message` |
| A2A request shape, at validation `full` | 400 | JSON-RPC, `id: null`, `-32602` "Invalid params" | `error.data.errors[]` (`field`, `message`), at most 20; `error.data.truncated` when there were more |
| A2A policy deny | 403 | JSON `{"error":"Forbidden",...}` | Audit only: [policies.md](policies.md) |
| A2A rate limit | 429 | problem+json | `detail` |
| Delegation needs consent, either protocol | 401 | problem+json `consent-required` | `consent_required[].authorization_url`: [credentials.md](credentials.md) |
| Payment, HTTP caller | 402, 202, 409, 502, 503, 504 | agent-pay's challenge, or `{"error":"<reason>",...}` | Headers and body ([Paywalled surfaces](#paywalled-surfaces)) |
| Payment, MCP or A2A caller | 402, 200, 409, 502, 503, 504 | JSON-RPC `1001` unpaid, `1002` refused, `1003` held (`-32042` and `-32043` for a session-revision MCP caller), `-32603` otherwise | `error.data` |
| Local `x402` or `mpp` policy stored on the surface | 503 | `{"error":"payment_unavailable"}` | Move the surface to an `agent_pay` policy |
| AP2 | 501 | "AP2 is experimental and not enabled on this gateway", or with the flag on "AP2 experimental processing failed and request was rejected" | The message |

## When it fails

MCP rows first, then A2A, then the card and payments.

| Exact text | Cause | Fix |
| --- | --- | --- |
| 400 `-32022` "Unsupported protocol version" right after `initialize` | The client echoes a version the gateway does not serve, one of neither the four session revisions nor `2026-07-28`, which the upstream answered with | Make the upstream serve a session revision, or use an MCP proxy |
| 400 `-32022` on a `2026-07-28` request, `data.supported` listing only the session revisions | The upstream serves only session revisions and refused the request for want of a session | Open a session with `initialize` on a session revision |
| 400 `-32602` `Modern MCP requests require params._meta`, `Missing io.modelcontextprotocol/protocolVersion`, `Missing io.modelcontextprotocol/clientCapabilities` | A modern header or `_meta` key without the rest of the modern shape | Send a complete `2026-07-28` request, or a `2024-11-05` request with none of them |
| 400 `-32602` `io.modelcontextprotocol/protocolVersion must be a non-empty string`, `io.modelcontextprotocol/clientCapabilities must be an object`, `io.modelcontextprotocol/clientInfo must contain string name and version fields`, `io.modelcontextprotocol/logLevel must be a defined logging level`, `progressToken must be a string or number` | A modern request whose `params._meta` holds a value of the wrong type | Send each key with the type named |
| 400 `-32602` `MCP <version> cannot use modern per-request metadata or mirrored headers` | A message whose `params._meta` names a session revision as `io.modelcontextprotocol/protocolVersion` | Drop the modern `_meta` keys and send a plain session request |
| 400 `-32602` `Modern MCP metadata must be in params._meta`, `MCP params must be an object`, `MCP params._meta must be an object`, `<method> requires string params.<name>` | A modern request with metadata at the top level, `params` of the wrong type, or no tool, prompt or resource name | Put `_meta` inside an object `params`, with the name the method needs |
| 400 `-32602` `MCP canonical _meta must be a JSON object`, `Conflicting MCP metadata aliases for '<k>'`, `Invalid MCP metadata key '<k>'` | `_meta` the gateway cannot normalise, session requests included | Send `_meta` as an object with each key once |
| 400 `-32020` `Header <h> must appear exactly once`, `Header <h> contains invalid characters`, `Missing required MCP-Protocol-Version header`, `Missing required Mcp-Method header`, `Mcp-Method header does not match method`, `Missing required Mcp-Name header`, `Mcp-Name header does not match request params`, `MCP-Protocol-Version header does not match params._meta` | A modern request whose headers are missing, repeat or disagree with the body | Send each header once, matching the body |
| 400 `-32700` `Invalid JSON: <e>`; 400 `-32600` `Modern MCP POST body must be one JSON-RPC object`, `Invalid or missing JSON-RPC version`, `Missing or invalid method`, `MCP request id must be a string or integer` | A modern request whose body is not one well-formed JSON-RPC object | Fix the body |
| 200 `-32600` `Invalid JSON-RPC request`; 400 with a `2026-07-28` signal | A `Content-Type` without `application/json`, a body without `"jsonrpc": "2.0"`, JSON that is not an object, or keys that repeat or differ only in case at any depth (`method` and `Method`, `params.Name`) | Send `Content-Type: application/json`, a full envelope, and each key once in its exact spelling |
| 200 `-32700` `Invalid JSON` with `data.details` | No modern header, and a body that is not JSON | Fix the body |
| 403 `-32600` `Origin is not permitted on this MCP endpoint` | The request's `Origin` is neither the origin of an inbound listener's `external_urls` nor in the surface's `mcp_http.allowed_origins`, whatever the MCP version | Add the exact origin to `mcp_http.allowed_origins`; a request with no `Origin` is not checked |
| 413 `-32600` `MCP request body exceeds the configured limit`; 431 `-32600` `MCP request headers exceed the configured limit` | The body is over the surface's `mcp_http.max_request_bytes` (1 MiB by default), or the headers over `max_header_bytes` (16 KiB) | Raise the limit in the surface's `mcp_http` |
| 406 `-32600` `Accept must explicitly permit application/json and text/event-stream`; 415 `-32600` `MCP POST requires one application/json Content-Type with UTF-8 encoding`; 400 `-32600` `Invalid Accept media ranges or quality values` | A `2026-07-28` request without both `Accept` types, or a `2026-07-28` message without one JSON `Content-Type` | Send `Content-Type: application/json` and `Accept: application/json, text/event-stream` |
| 502 `Invalid modern MCP upstream response` | A `2026-07-28` request whose upstream answered with something other than a valid `2026-07-28` reply, such as a session revision's result without `resultType` | Serve `2026-07-28` at the upstream, or send session requests |
| 429 `-32603` `Too many concurrent MCP requests over Fabric`, with `Retry-After: 5` | A `2026-07-28` request to a `fabric://` surface while the sending gateway's Fabric stream caps are full | Retry after the delay; see [g2g.md](g2g.md) for the caps |
| 504 `Modern MCP upstream response headers timed out` | The upstream took longer than the surface's request timeout to answer a `2026-07-28` request | Raise the surface's request timeout, or speed up the upstream |
| 405 with `Allow: POST`; 400 `-32020` `MCP-Protocol-Version requires one valid header value` | A `GET` or `DELETE` with `MCP-Protocol-Version: 2026-07-28`, or with that header repeated or unreadable | Send `2026-07-28` requests as POSTs |
| 405 with `Allow: POST, GET, DELETE, HEAD, OPTIONS`; 400 `-32600` `Only MCP POST requests may carry a body` | A `PUT`, `PATCH` or other method an MCP endpoint does not serve; a body on a `GET`, `DELETE`, `HEAD` or `OPTIONS` | Send MCP requests as POSTs, and a `GET` or `DELETE` with no body |
| 404 `-32601` `MCP method is not implemented by this proxy` | A `2026-07-28` notification, or a request other than `server/discover`, `tools/list`, `tools/call` or `subscriptions/listen`, on a `proxy://` surface | Use one of those methods, or a session revision |
| 422 `JSON-RPC batches are not supported` | A batch array | One object per POST |
| 422 `Invalid MCP identity presentation` | An identity presentation in `_meta` that fails verification | See [g2g.md](g2g.md) for presentations |
| 406 "Not Acceptable", for example `Not Acceptable: Client must accept both ...` | The client's `Accept` lacks `text/event-stream`, and the upstream is strict | Send `Accept: application/json, text/event-stream` |
| The upstream never sees `notifications/initialized` | Session notifications stop at the gateway | Do not make the upstream wait for it before serving requests |
| Upstream server-to-client notifications never arrive on GET | The GET stream is the gateway's own and carries only gateway messages | Stream inside POST responses instead |
| The upstream's `sampling/createMessage`, `roots/list` or `elicitation/create` never gets an answer | The client's reply is a POST that gets 202 and stops at the gateway | Do not rely on server-to-client requests behind the gateway |
| 429 `Too many active SSE sessions` (`text/plain`) | The gateway's GET stream registry is full, or it already holds 10,000 HTTP+SSE sessions (`GET <route>/sse` on `proxy://` and `fabric://` surfaces and standalone MCP proxies) | Close idle streams and sessions |
| 404 `SSE session not found or expired` | A `proxy://` surface's HTTP+SSE `POST <route>/mcp/messages?session_id=` names a stream that closed or never opened | Open `GET <route>/sse` again and use its `endpoint` ([proxies.md](proxies.md)) |
| 500 `Invalid MCP HTTP configuration` | The surface's `mcp_http.allowed_origins` holds an entry that is not an exact `http(s)` origin; every MCP request on the surface fails, and the log says `Invalid MCP HTTP configuration: <reason>` | Write each entry as scheme, host and port only, such as `https://app.example.com` |
| 500 `Invalid MCP metadata configuration` | `target.custom_metadata`, `target.response_custom_metadata` or `access_point.response_custom_metadata` is invalid; every MCP POST on the surface fails | Fix that field ([identity.md](identity.md)) |
| 400 `Failed to read request body`, or on an MCP surface 400 `-32600` `Failed to read MCP request body` | The request body could not be read: a client disconnect or broken chunking | Retry; check the client or a proxy in front |
| 503 `This Access Point is not available.` (MCP: JSON-RPC `-32603`; A2A: problem+json), every request including the agent card | The surface's Access Point is closed and authenticates no caller (`access_point_status` `not_ready` on `surfaces get`), or the surface takes a DID from an API Key Provider key that is revoked, missing or unreadable, or, under `enforce`, another surface's (`access_point_status` stays `ready`; `serving_status` is `not_serving`, and `api_key_references` marks the key `blocking`) | Add caller authentication ([identity.md](identity.md)), or set `access_point.public` to `true`; for a key, name one the surface may use |
| 422 `Request protocol 'mcp' does not match access point protocol 'a2a'`, or the reverse | An MCP method sent to an A2A surface, or an A2A method (either spelling) to an MCP surface | Use a surface of the caller's protocol |
| A2A 400 `-32009` `Unsupported A2A protocol version '<v>'` | `A2A-Version` names a version the surface does not accept; on a surface that accepts only `1.0`, such as a new A2A proxy surface, also `0.3` or no header | Send a version from `error.data.supported`, usually `A2A-Version: 1.0`, or, unless the target is an A2A proxy, add `0.3` to the surface's `access_point.a2a.accepted_versions` |
| A2A 400 `-32602` `Invalid params` | The surface's validation is `full`, and a required A2A field is missing, empty or not allowed in the version the method's spelling belongs to; `error.data.errors[]` names each, up to 20, and `error.data.truncated` marks more | Fix the named fields, with the values of the method's version: `SendMessage` takes `ROLE_USER`, `message/send` takes `user` |
| A2A 400 `-32600` "Invalid JSON-RPC: missing or invalid 'jsonrpc' field" or "... 'method' field" | On a surface whose validation is `envelope` or `full`, the body lacks `"jsonrpc": "2.0"` or a string `method`; a JSON-RPC batch gets the `jsonrpc` message | Send one full JSON-RPC request per call |
| 400 `access_point.a2a.accepted_versions: unsupported version '<v>' (supported: 0.3, 1.0)`, `... must name at least one version`, `... lists '<v>' more than once` | A surface save with a bad version list | List `0.3`, `1.0` or both, each once |
| 400 `access_point.a2a requires an A2A or AP2 Access Point` | A surface save that sends the block on an MCP or DIDComm surface | Leave `access_point.a2a` out |
| 403 `only an appliance-wide administrator can set access_point.a2a.validation to "off"` | A personal access token with a tenant, a resource pattern or required headers set `validation` to `off` | Ask an appliance-wide administrator, or keep `envelope` |
| A2A 200 `-32601` from the agent for `SendMessage` or `GetTask` | A v1.0 caller in front of a v0.3-only agent; the gateway does not translate | Match the caller's version to the agent's card |
| 422 `identity_validation_failed`, slot `inbound_identity` | The caller's identity extension fails the surface's inbound identity schema | Fix the caller's extension, or the schema |
| 422 `identity_extension_missing`, `identity_invalid_response` or `identity_validation_failed`, slot `protected_identity` or `external_identity` | The agent's reply, or its card, lacks the identity extension, is not JSON or fails the slot's schema; the agent already answered | Make the agent return a valid identity extension |
| 500 or 503 `identity_did_failed` | The gateway could not create or fetch a DID for the identity slot (503: the identity backend is unavailable) | Retry; check the gateway's identity backend |
| The card shows the agent's own URLs, or the wrong host | No rewritable field, the agent's URL sits in a field the rewrite leaves alone, such as `documentationUrl` or `provider.url`, or the listener on the surface's port has no `external_urls` | Put the URL in `url` or `supportedInterfaces` and keep the agent's host out of other fields; set the listener's `external_urls[0]` |
| A client fails on a card interface that is not `JSONRPC` | The rewrite points every interface at the JSON-RPC surface | Publish only `JSONRPC` interfaces |
| 502 `Failed to process extended agent card` | The agent's extended card came back in a form the gateway cannot rewrite: not JSON, an SSE stream, a card or `result` that is not an object, or both `result` and `error` | Serve the extended card as one JSON object |
| 502 `Failed to rewrite agent card URLs`, `Invalid rewritten agent card JSON` | The gateway fetched the card but could not rewrite it; the log line of the same text has the reason | Serve a plain JSON card at `agent-card.json` or `agent_card_path` |
| Card fetch returns 401 or 403, `Upstream error: <status>` | The agent wants a credential for its card that the surface's `target.auth` does not supply | Give the surface the `target.auth` the agent expects ([credentials.md](credentials.md)), or serve a public card at `agent_card_path` |
| Card fetch returns 502 `Upstream redirected` | The agent redirects its card path, and a fetch that carries `target.auth` follows no redirect | Point `agent_card_path` at the final path |
| Card fetch returns 500 or 503 `Target authentication failed`, `reason` `target_auth_misconfigured` or `target_auth_unavailable` | The surface's target credential cannot be obtained and `fallback` is `reject`: a missing secret or provider (500), or a store or token endpoint that is down (503) | Fix the secret or provider ([credentials.md](credentials.md)) |
| Card fetch returns 502 `Upstream response is compressed` | The agent compressed its card although the gateway asked for none | Serve the card uncompressed |
| A paywall never charges an A2A message, or `^buy.*` never matches | `message_patterns` are plain text matched exactly against the message's text, never regular expressions | Use the exact text, or leave `message_patterns` out to charge every message of the method |
| 400 `local_payment_unsupported` on a surface save | The payment policy is `x402` or `mpp`, verified on this gateway | Write an `agent_pay` policy ([Paywalled surfaces](#paywalled-surfaces)) |
| 400 `payment_manifest_invalid`, `invalid_payment_policy` or `fabric_route_to_payment_gateway` on a surface save | The payment surface offers no payment point; the policy or its gateway is wrong, or the gateway is not a payment gateway; a route points at the payment gateway | Pick a payment surface from `api get /v1/gateways/payment-providers`; route traffic to another gateway |
| 503 `{"error":"payment_unavailable"}` on every request | A local `x402` or `mpp` policy is still enabled on the surface, or its payment gateway is not one any more | Move the surface to an `agent_pay` policy that names a payment gateway |
| 502 or 503 `payment_unavailable` on a chargeable request | agent-pay was not reached, refused the link, or failed 5 times in a row (then for 30 s) | Check the payment gateway with `api post /v1/payment-gateways/<id>/ping` and its pairing ([g2g.md](g2g.md)) |
| 502, 503 or 504 `payment_unconfirmed` with `Retry-After: 2` | The gateway cannot tell whether agent-pay took the payment | Send the same request with the same credential within 120 seconds |
| 402 with reason `payment_already_used` | The credential already paid for a forwarded request | Pay again |
| An MPP credential over a `fabric://` hop is answered as unpaid | The sending gateway drops `Authorization` | Send the credential in the body (`payment_credential` or `_meta`) |

## Known issues here

- [KI-26](known-issues.md): MCP versions other than the four session revisions and `2026-07-28` get `-32022`.
- [KI-61](known-issues.md): a surface with a local x402 or MPP payment policy answers 503 `payment_unavailable`.
- [KI-27](known-issues.md): MCP OAuth discovery only with `sts.mcp_issuer`, and no authorisation-code sign-in.
- [KI-28](known-issues.md): the A2A proxy speaks only Copilot Direct Line.
- [KI-29](known-issues.md): on an MCP rate-limit 429, `data.retry_after` is a sentence, not seconds.
- [KI-48](known-issues.md): the MCP GET stream and `DELETE` are answered before surface policies.
- [KI-49](known-issues.md): the HTTP+SSE retry carries no target auth.
- [KI-50](known-issues.md): a client's answer to an upstream's request is dropped.
- [KI-16](known-issues.md): A2A delegation with `required_for.tools` never matches.

Sources: [A2A protocol](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/protocols/a2a/), [AP2 protocol](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/protocols/ap2/), [MCP protocol](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/protocols/mcp/), [MPP (Machine Payments Protocol)](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/protocols/mpp/), [Glossary](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/get-started/glossary/), [Payments](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/payments/payments/), [A2A Proxy](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/proxies/a2a-proxy/), [Access Point](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/access-point/), [Payment element](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/payment/); gateway source: `src/proxy/handler.rs`, `src/identity/handlers/surfaces.rs`, `src/surfaces/store.rs`, `src/mcp/request_validation.rs`, `src/mcp/modern_http.rs`, `src/mcp/upstream_versions.rs`, `src/a2a/version.rs`, `src/a2a/validation.rs`, `src/a2a/url_rewriter.rs`, `src/a2a/streaming.rs`, `src/mcp/modern.rs`, `src/proxy/handler/agent_pay_gate.rs`, `docs/CONFIGURATION_REFERENCE.md`, `www/default/src/components/surface-builder/elements/payment/PaymentPanel.tsx`, `src/mcp/tool_analyzer.rs`, `www/default/src/components/surface-builder/elements/access-point/a2aSettings.ts`, `www/default/src/components/surface-builder/elements/access-point/AccessPointPanel.tsx`; fabric's `src/commands.rs`, `src/features.rs`.
