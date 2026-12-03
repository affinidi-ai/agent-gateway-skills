# Agent Surfaces

Read this before you create, change, disable or delete an Agent Surface, and when a surface answers 404, 503, dashboard
HTML or a variant error. It also covers Transit Points (the managed agent's outbound calls) and where each
feature lands in the surface document. Every command here is in [commands.md](commands.md).

## Contents

- [The model](#the-model)
- [Before you create](#before-you-create)
- [Recipe: first surface, A2A](#recipe-first-surface-a2a)
- [Recipe: change a surface safely](#recipe-change-a-surface-safely)
- [Recipe: disable or delete with a backup](#recipe-disable-or-delete-with-a-backup)
- [Why a saved surface is not serving](#why-a-saved-surface-is-not-serving)
- [Variants](#variants)
- [Transit Points](#transit-points)
- [Feature placements](#feature-placements)
- [When it fails](#when-it-fails)
- [Known issues here](#known-issues-here)

## The model

A surface is one JSON document with two required parts:

- the **Access Point**: `listen_address` (a listener's external URL), `route` (the path callers use) and `protocol`
  (`a2a`, `ap2`, `mcp` or `didcomm`, lowercase);
- the **target**: `endpoint`, the managed agent's URL; policies, networking and the rest are optional.

Optional parts: `transit` ([Transit Points](#transit-points)), `variants` ([Variants](#variants)), `identity_slots`,
`outbound_credentials` and `browser_origins` (up to 20 exact `https` origins whose browser pages may call this
surface; `[]` clears the list, and a PUT that leaves it out keeps it). `status` is `active` (the default),
`disabled` or `deleted`; only `active` surfaces are loaded on reload. Unknown keys, such as a typo or a
dashboard-only key, fail the save at the top level and in `access_point` and `target`. Inside `transit`,
`transit.points[]` and `target.auth` they are dropped without an error, so read the saved document back.

**A new Access Point is closed.** `surfaces create` stores `access_point.public: false`, so the surface admits only
callers that its caller authentication verifies ([identity.md](identity.md)), and refuses a missing or invalid
credential with 401 before any policy. Until it has a caller authentication method (or, on MCP,
`mcp_http.authorization`), the save answers with a `Warning` header `This Access Point is not ready for external
access. …` and every request, discovery reads included, gets 503 `This Access Point is not available.` (a JSON-RPC
`-32603` error on MCP). Every surface response carries a read-only `access_point_status`: `ready`, or `not_ready`
while that holds. A surface that takes a DID from an API Key Provider key it may not use gets the same 503 while
`access_point_status` stays `ready`; a single `surfaces get` or save then shows `serving_status` `not_serving` and
the key under `api_key_references` ([When it fails](#when-it-fails)). `access_point.public: true` opens the
surface to callers without credentials, and a failed credential then goes on to policy as
`input.source_auth.method == "failed"`. A surface stored without `public` (older, or edited by hand) keeps serving
callers without credentials, but refuses a failed credential with 401 when it has caller authentication (`AccessPointStatus` and `apply_public_access` in `src/config/agent_surface.rs`,
`access_point_unavailable` in `src/source_auth/errors.rs`).

The save runs many validators. It refuses with 400:

- a route that ends like a public discovery path, such as `/discovery`, `/agent.json` or `/agent-card.json`:
  `route '<r>' matches an always-public discovery path`;
- a route that is not a plain path, such as one with `$`, `%` or an empty, `.` or `..` segment:
  `access_point.route '<r>' must be a plain path: …`;
- a new or changed route that no surface prefix serves: `access_point.route '<r>' is not served by any surface
  prefix, so callers cannot reach the surface. Choose a route under one of: <prefixes>.`, or `… is served by
  <entry>, so callers cannot reach the surface there.` when another `gateway.json` entry owns the path
  (`check_route_against` in `src/config/route_claims.rs`). A route an active surface already had is not checked
  again.

A route is stored without a trailing `/`, and two routes that differ only by one are the same route. The save never
tests that the listen address maps to a listener, and it accepts private and loopback targets, so review target
URLs yourself.

Pick the target scheme by what sits behind the surface:

| `target.endpoint` | Use it for | Read |
| --- | --- | --- |
| `https://…` or `http://…` | Your own MCP server or A2A agent | this file, [protocols.md](protocols.md) |
| `proxy://<mcp-proxy-id>` | A REST API exposed as MCP tools | [proxies.md](proxies.md) |
| `a2a-proxy://<a2a-proxy-id>` | A Copilot Studio agent (A2A or AP2 surfaces only) | [proxies.md](proxies.md) |
| `fabric://<gateway-id>/<surface-id>` | A surface on another organisation's gateway | [g2g.md](g2g.md) |

Any other scheme, no scheme, or a `did:<method>:…` endpoint gets 403 `Request blocked by egress policy`. Only
`did://…` reaches a stub, which answers 200 `text/plain` `Routing to DID: <endpoint> (path: <path>)` and forwards
nothing; do not use it.

The docs, the surface document and the code name the same things differently:

| Docs term | In the surface document or the routing view | In code, policy input and errors |
| --- | --- | --- |
| Agent Surface | the whole document | channel: `input.channel.config_id` is the surface ID |
| Access Point | `access_point` | AP |
| Target | `target` | target |
| Transit Point | an entry in `transit.points` | TP, keyed by its `alias` |
| Surface Variant | an entry in `variants` | virtual channel, selected by a variant alias (`input.channel.variant_alias`) |
| Channel Route (the dashboard's Entry point URL) | `listen_address` plus `route` | a route under a channel prefix (`channel_path_prefix`) |
| Caller Context | `access_point.caller_authentication` | source auth: `input.source_auth` |
| Public access | `access_point.public` | a closed Access Point is `public: false` |

The other dashboard elements map to the keys in [Feature placements](#feature-placements). The **A2A Protocol**
section of an A2A Access Point is `access_point.a2a`: the versions the surface accepts and how much of a request
it checks ([protocols.md](protocols.md#a2a-surface-settings)).

## Before you create

Run `fabric agent-gateway runtime show surface-routing -o json` and `fabric agent-gateway surfaces list -o json` first, and copy values from
them, never from docs or memory. The routing view has these fields:

| Field | What it is | What you do with it |
| --- | --- | --- |
| `available_listen_addresses` | External URLs of the inbound listeners | Copy one verbatim into `access_point.listen_address` |
| `available_outbound_listen_addresses` | External URLs of the outbound listeners | Copy one into `transit.outbound_listen_address` |
| `channel_path_prefix` | List of `{id, name, prefix}` | Start every `route` with one `prefix` |
| `outbound_channel_path_prefix` | The same prefixes under `/outbound` | Start a Transit Point `listen_path` with one ([Transit Points](#transit-points)) |
| `shared_hostname_outbound_addresses` | Outbound addresses that share an inbound listener's hostname | There, a `listen_path` must start with `/outbound` |
| `mcp_proxy_path_prefix` | Prefixes for MCP proxies | Not a surface route |
| `oauth_callback_route` | Delegation callback base path | [credentials.md](credentials.md) |

The rules:

- **The listen address must equal a listener's external URL**, compared with `http://` or `https://` stripped. The
  save accepts any non-empty value, and the failed apply falls back to a full reload of every surface; the surface
  is then skipped with only a log line. The `--listen-address` default `0.0.0.0:8080` matches no listener in the
  example configuration.
- **The route must start with a channel prefix.** Only `<prefix>` and `<prefix>/…` are routed to surfaces, plus
  `<prefix>/…` of any `type: proxy` entry in `routes`, which the routing view does not show. The save refuses any
  other new route with 400. The `--route` default is `/` plus a URL-safe form of the name (`Sales Agent` gives
  `/sales-agent`), with no prefix, so pass `--route`.
- **Longest route wins.** Routes in a prefix are tried longest first; a route of `/` matches every path.
- **One route per listener.** Two active surfaces on the same listener port and route are refused with
  `access_point.route '<r>' on <listener> is already in use by surface '<name>' — …`. A disabled surface reserves
  no route.
- **A new Access Point is closed.** Open it, or give it caller authentication, before callers use it
  ([The model](#the-model)).
- **No placeholder targets.** A target host that does not resolve from the gateway gets 403
  `Request blocked by egress policy`. For an endpoint containing `example.com`, `placeholder.` or `your-domain.com`,
  any other send failure is 503 instead of 502, with that failure's text. The `uses a placeholder domain` text
  needs a send-time DNS error, which a direct target does not reach (inference).

`runtime show surface-routing` reads `gateway.json` on every call, so it shows what the file says, not what the
listeners serve ([KI-36](known-issues.md)).

## Recipe: first surface, A2A

This puts an A2A agent behind the gateway and proves it with the agent card and one `message/send`. The MCP version
is in [SKILL.md](../SKILL.md). `GATEWAY` is the gateway URL fabric is connected to; `UPSTREAM_URL` is your agent's
base URL, the one that serves `/.well-known/agent-card.json`.

**Change.** Create the surface with a listen address and prefix from the routing view. The `jq` line prefers the
address equal to `GATEWAY`, else the first; pick another if your callers reach the gateway elsewhere.

<!-- e2e: quickstart-a2a -->
```bash
UPSTREAM_URL="${UPSTREAM_URL:?set UPSTREAM_URL to your A2A agent base URL}"
SURFACE_NAME="${SURFACE_NAME:-orders-a2a}"
fabric agent-gateway runtime show surface-routing -o json > routing.json
LISTEN_ADDRESS="$(jq -r --arg gw "${GATEWAY%/}" '.available_listen_addresses | (map(select(. == $gw)) + .)[0]' routing.json)"
PREFIX="$(jq -r '.channel_path_prefix[0].prefix' routing.json)"
fabric agent-gateway surfaces create --name "$SURFACE_NAME" --protocol a2a --listen-address "$LISTEN_ADDRESS" \
  --route "$PREFIX/$SURFACE_NAME" --target-endpoint "$UPSTREAM_URL" -o json > surface.json
jq '{surface_id, status, route: .access_point.route, access_point_status}' surface.json
jq -r '.access_point.listen_address + .access_point.route | if test("^https?://") then . else "http://" + . end' \
  surface.json > surface-url.txt
```

The new surface is closed and has no caller authentication, so `access_point_status` is `not_ready` and every
request, the agent card included, gets 503:

<!-- e2e: quickstart-a2a -->
```bash
curl -sS -w '\nHTTP %{http_code}\n' "$(cat surface-url.txt)/.well-known/agent-card.json"
```

**Open it**, or give it caller authentication instead ([identity.md](identity.md)). **Confirm with the user:**
anyone who can reach the listener can call this surface.

<!-- e2e: quickstart-a2a -->
```bash
SURFACE_ID="$(jq -r .surface_id surface.json)"
fabric agent-gateway surfaces update "$SURFACE_ID" --set access_point.public=true -o json \
  | jq '{surface_id, access_point_status}'
```

`--set` is a merge patch; with `--file`, put `"public": true` in `access_point` instead. Expect
`access_point_status` `ready`.

**Verify.** A 201 means stored, not serving. Fetch the card through the gateway, then send
one message. The gateway answers the card request itself: it fetches `<target.endpoint>/.well-known/agent-card.json`
and rewrites `url` to the listener's first external URL plus the route, so callers never see the upstream URL.

<!-- e2e: quickstart-a2a -->
```bash
SURFACE_URL="$(cat surface-url.txt)"
curl -sS -f "$SURFACE_URL/.well-known/agent-card.json" | jq '{name, url}'
curl -sS -f "$SURFACE_URL" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m-1","parts":[{"kind":"text","text":"hello"}]}}}'
```

Expect the card with the gateway's URL, then the agent's JSON-RPC `result`. Wire format, card fields and the
identity extension: [protocols.md](protocols.md). **Undo.** **Confirm with the user:** the delete runs at once and the route stops serving
([KI-34](known-issues.md)). `fabric agent-gateway surfaces delete <surface_id>`.

**If it fails.** 404 `No surface is served at <path>`: [Why a saved surface is not
serving](#why-a-saved-surface-is-not-serving). 503 `This Access Point is not available.`: the surface is still
closed with no caller authentication, or, with `access_point_status` `ready`, takes a DID from an API Key Provider
key it may not use ([When it fails](#when-it-fails)). 400 `… is not served by any surface prefix`: put the route
under a prefix from the routing view. 422 `Request protocol … does not match access point protocol`: an MCP body
on an A2A surface or the reverse. 502: the gateway cannot reach `UPSTREAM_URL`; 403
`Request blocked by egress policy`: its host does not resolve from the gateway. Next: [identity.md](identity.md), [credentials.md](credentials.md).

## Recipe: change a surface safely

**Confirm with the user:** what callers will notice; a new target, policy or limit applies to live traffic at once.
**Before.** `fabric agent-gateway surfaces get "$SURFACE_ID" -o json > before.json`. This file is your undo.
`fabric agent-gateway surfaces features "$SURFACE_ID"` shows which features the surface has and where
([Feature placements](#feature-placements)).

**Name or ID.** `surfaces get`, `update`, `delete`, `features`, `add-feature`, `remove-feature`,
`add-transit-point`, `remove-transit-point` and `tool-gate-preview` take the surface's `name` wherever they take
its ID. fabric lists the surfaces first, so:

- A name that picks one surface prints `note: using surface <id> (<name>)` on standard error, and the command acts
  on that ID.
- A name several surfaces share is refused with `'<name>' matches more than one surface; pass one of these ids
  instead:` and their IDs. A name or ID that matches nothing gets `surface not found: no surface has the ID or name
  '<x>'`, and the command sends nothing more.
- The lookup needs `surfaces.view`. A token without it must pass the ID, a UUID, which goes to the gateway
  unchecked.
- Other commands that take a surface, such as `runtime reload --surface`, `api-keys --agent-id` and
  `tenant-ownership`, take only the ID.

**Preview it.** Add `--dry-run` to the `update`, `add-feature`, `remove-feature`, `add-transit-point` or
`remove-transit-point` you are about to run. fabric reads the surface, merges the change on your machine and
checks the required fields, prints the patch and each changed field as `path: before -> after` under
`Changes (checked on this machine only):`, then `Dry run: nothing was saved.`, and sends no change to the gateway.
The gateway runs none of its checks on a preview: referenced policies, secrets and credential providers, route
collisions and the rest run only on the real save, so read the gateway's answer to that save too.

- It exits 1 when fabric's check refuses the change, with that error, such as `access_point.route is required`.
- Otherwise it exits 3 and prints, on standard error,
  `error: dry run incomplete: only the checks on this machine ran, and nothing was saved`, after a
  `warning: the gateway's checks did not run …` line in table output. Every preview that passes fabric's check
  ends this way, so do not run one under `set -e`.
- With `-o json` it prints one object, `{"dry_run": true, "checked": "local", "patch", "before", "after"}`, plus
  `warning` when fabric's check passed and `error` when it refused the change.
- A Transit Point added without an `id` has none in the preview; the real save gives it one.
- `--dry-run` cannot be combined with `--file`.

**Change single fields.** `update --set <path>=<value>` and `--unset <path>`, each repeatable, send one JSON
Merge Patch that changes only the fields named:

```bash
fabric agent-gateway surfaces update "$SURFACE_ID" --set description='Orders agent, v2' -o json | jq '{surface_id, description}'
```

- Without `-o json`, `update`, `add-feature` and `remove-feature` print only `Updated surface '<id>'`; with
  `--dry-run` they print the preview instead.
- fabric reads the surface first, merges the change and refuses it before sending anything when `name`,
  `access_point.listen_address`, `access_point.route` or `target.endpoint` would end up empty, with the
  gateway's own message, such as `access_point.route is required`. `update --file` checks its file the same way.
  A token without `surfaces.view` cannot read the surface: `--set` and `--unset` then warn
  `could not read the surface to check the edit first (needs surfaces.view), sending it unchecked` and send the
  edit anyway.
- A path is object keys joined by dots, such as `access_point.rate_limit.requests`. A path with a list position in
  it, such as `transit.points.0.policy`, is refused: change list items with `--add` and `--remove`.
- A value is read as JSON when it parses and as text otherwise, and one with leading or trailing spaces is always
  text: `5` is a number, `'"1.0"'` forces text and `'{"requests":100,"window_secs":60}'` is an object. An object
  merges into the stored one, so keys it leaves out stay; a list replaces the stored list.
- `null`, alone or inside an object, is refused: use `--unset`. So are a path given twice and a path inside
  another one.
- The merged document must still be a whole surface: `--set access_point.rate_limit.requests=5` on a surface with
  no rate limit gets 400 `Merged surface failed to deserialise: …`, naming the missing field `window_secs`.

**Change one list item.** `update --add <path>=<item>` and `--remove <path>=<item>`, each repeatable and
combinable with `--set` and `--unset`, change one item of a list and keep the rest:

```bash
fabric agent-gateway surfaces update "$SURFACE_ID" --add tags=beta -o json | jq '{surface_id, tags}'
```

- `<path>` is the list's own path, such as `tags`, `transit.points` or `access_point.trust_check_list`. An item
  is read the same way as a `--set` value. For one Transit Point, `add-transit-point` and `remove-transit-point`
  are simpler ([Transit Points](#transit-points)).
- `--remove` names a text item by its value and an object by its `id`, else its `alias`, else some of its fields as
  JSON, such as `outbound_credentials='{"credential_provider_id":"<provider-id>"}'`.
- Removes run before adds. An added item takes a removed item's place when it has the same `id` or `alias`, or,
  having neither, holds the fields you gave to `--remove`; it then keeps the removed item's `id`. Any other added
  item is appended, and the removed one is gone.
- An item already in the list is refused with `already has`, and an item that is not there with `has no item`. A
  `--remove` that fits several items fails with `matches more than one item`: give its `id` or more fields.
- Both need `surfaces.view`, because fabric reads the list and sends it whole with only these items changed. A
  change someone else makes to that list between the read and the write is lost ([KI-32](known-issues.md)).
- To add or remove one MCP Tool Gating pattern without resending its gate, name the gate in square brackets and
  quote the flag so the shell leaves the brackets alone:
  `--add 'target.mcp_tool_gating.gates[<gate>].action.patterns=<regex>'`, or
  `transit.points[<point>].mcp_tool_gating.gates[<gate>].action.patterns` for a gate on a Transit Point. A gate
  is picked by `id`, else `name`, and a point by `id`, else `alias`. The pattern is always text, with surrounding
  spaces trimmed. fabric sends the whole gates list, or the whole `transit.points` list, with only that pattern
  changed ([KI-32](known-issues.md)). Before sending anything it refuses a pattern that is blank, over 512 bytes
  or not valid regex, a gate or point the surface lacks, a pattern the gate already has or does not have, and a
  removal that would leave the gate with no pattern. `--set` and `--unset` refuse brackets. Preview the gates with
  `tool-gate-preview` ([policies.md](policies.md#check-mcp-tool-gating-before-you-save-it)).

**Or change the whole document.** `update --file` is a PUT of the whole document, for many fields at once; it
cannot be combined with `--set`, `--unset`, `--add` or `--remove`. When the file leaves out `mcp_http` (on the
surface, or on a Transit Point with the same `id`), the `authorization` inside it, `mcp_legacy_metadata_output` or
`access_point.a2a`, the PUT keeps the stored value. Remove `mcp_http` or `mcp_legacy_metadata_output` with
`--unset`, such as `--unset mcp_http`; `--unset access_point.a2a` puts that block's defaults back. Edit a
copy and keep `surface_id` or drop it:

```bash
jq '.description = "Orders agent, v2"' before.json > after.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file after.json -o json | jq '{surface_id, description}'
```

**Or add one feature**, for example
`fabric agent-gateway surfaces add-feature "$SURFACE_ID" policy --policy-id "$POLICY_ID"`. `add-feature` reads the
surface and patches one place ([Feature placements](#feature-placements)):

- An object or policy value replaces what is there, including keys the new value leaves out. A value that is
  `null` or holds `null` is refused, because a merge patch reads `null` as a removal.
- A list feature (`trust-check`, `credential-delegation`) appends the value and sends the whole list.
- A Transit Point feature sends the whole `transit.points` list with that point changed.

`--policy-id` builds `{"policy_definition_id": "<id>", "require_agent_context": false}`. Other values take
`--json` or `--file` (`-` reads standard input). fabric works out the place from the feature's name, so most
features need no flag; add `--response` for the response leg or `--transit-point <alias>` for one Transit
Point ([Feature placements](#feature-placements)).

`remove-feature` clears the place and fails with `is not set at` when nothing is there. **Confirm with the user:**
on a list feature it removes every entry, every Trust Check or every credential binding at that place; to drop one
entry, use `update --remove <list path>=<id>`, or its fields as JSON for a credential binding, which has no `id`. `add-feature` and `remove-feature` run the same required-field check
as `update`, need `surfaces.view` to read the surface, and take `--dry-run`.

- Every write here runs the same validators and reload as `update --file`, and none checks a version, so a
  whole-list or whole-surface write can lose a concurrent edit ([KI-32](known-issues.md)).
- fabric refuses the mask `<hidden; pass --reveal to show>` in `--file`, `-` and `--data` bodies; `--set` and
  `add-feature --json` values are not checked. Edit a fresh document and set secret references, not values.
- `create` skips the workload-binding validator that `update` runs (`create_surface` and
  `validate_and_save_surface` in `src/identity/handlers/surfaces.rs`). After creating from a file with a workload
  binding, re-save with `update` so every validator runs.
- A PUT or merge patch that leaves `access_point.public` out keeps the stored value. The read-only
  `access_point_status` in a document you send back is dropped.
- `fabric agent-gateway api patch /v1/surfaces/<id>` sends a JSON Merge Patch without the checks `update` runs on
  your machine. Use `update --set`.
- A serde error naming a field is an unknown key. The stored name of the dashboard's agent identity setting is
  `identity_injection`.

**Verify.** `fabric agent-gateway surfaces get "$SURFACE_ID" -o json`, then one real request. A 200 from `update` does not prove
the runtime applied it. A reload never compiles a surface's policies; a save and
`fabric agent-gateway policies update` do ([policies.md](policies.md)). **Undo.**
`fabric agent-gateway surfaces update "$SURFACE_ID" --file before.json`.

## Recipe: disable or delete with a backup

**Confirm with the user:** callers of this route stop being served. **Before.**
`fabric agent-gateway surfaces get "$SURFACE_ID" -o json > before.json`. **Change.**

- Disable: set `"status": "disabled"` and update. The surface stays stored but leaves the runtime, so its route
  answers 404 `No surface is served at <path>`, not the 503 the docs describe (`no_route_response` in
  `src/proxy/handler.rs`).
- Delete: `fabric agent-gateway surfaces delete "$SURFACE_ID"`. No prompt, no soft delete
  ([KI-34](known-issues.md)). It also revokes the surface's API keys for good, so callers using them are refused
  even after you recreate the surface; when a key could not be revoked, the answer carries an
  `api_keys_left_active` warning. fabric prints `Deleted surface '<id>'`; with `-o json` it prints the gateway's
  answer, `{"success":true,"message":"Surface '<id>' deleted"}`.

Disabling, and any save of a surface with variants or Transit Points, runs a full in-process reload. The listeners
stay bound: a reload swaps new routes into them and binds a port again only when its addresses or TLS setting in
`gateway.json` change (`full_reload_after_surface_change` in `src/identity/handlers/surfaces.rs`).

**Verify.** The route answers 404 `No surface is served at <path>`; after a delete, `fabric agent-gateway surfaces get` fails with
`surface not found: no surface has the ID or name '<id>'`. **Undo.** Disabled: set `"status": "active"` and update. Deleted:
`fabric agent-gateway surfaces create --file before.json`, which keeps the `surface_id` from the file. While the
deleted surface's API key records remain, that create gets 400 `Surface ID '<id>' is not available`; drop
`surface_id` from the file to create it under a new ID, then issue new keys ([identity.md](identity.md)).

## Why a saved surface is not serving

A surface can be stored and active and still get 404 or 503. Check in this order:

1. **The answer.** 404 `application/problem+json` with `"code": "no_route"` and `No surface is served at <path>.
   Check the entry point URL, and that the surface is saved and enabled.` means no surface matched; the body is the
   same for a disabled, deleted or unknown surface (`no_route_response` in `src/proxy/handler.rs`). Dashboard HTML,
   or 405 on a POST (inference), means the path is outside every prefix: a surface saved before the gateway
   checked routes, or a mistyped URL. 503 `This Access Point is not available.` means the surface matched but is
   closed with no caller authentication (`access_point_status` `not_ready`), or takes a DID from an API Key
   Provider key it may not use (`access_point_status` `ready`, `serving_status` `not_serving`)
   ([The model](#the-model)).
2. **The listen address** equals an `available_listen_addresses` entry, scheme aside.
3. **The route** starts with a `channel_path_prefix` value, and no route on the same prefix that is longer than it catches the path first.
4. **The status.** A `disabled` surface gets the same 404. Never run
   `fabric agent-gateway runtime reload --surface <id>` on one: the single reload does not check the status and puts the surface back
   into service until the next full reload (inference).
5. **The runtime's own answer.** For an active surface, `fabric agent-gateway runtime reload --surface <id>` reloads that one
   surface and reports the mapping error the save hid: `Could not map channel listen_address to internal port: <addr>`.
   An unknown ID gets a 500 that fabric rewords as not found ([KI-43](known-issues.md)). Never
   run a bare `fabric agent-gateway runtime reload` for this: it reloads every surface on the gateway ([KI-35](known-issues.md)).

**Worked example.** Store a surface with the flag default listen address, see the 404, let the runtime name the
cause, fix it. **Confirm with the user:** the first save cannot apply the surface, so it runs a full in-process
reload of every surface. Run it only on a gateway nobody else is using.
`UPSTREAM_URL` is your MCP server's URL.

<!-- e2e: route-not-serving -->
```bash
UPSTREAM_URL="${UPSTREAM_URL:?set UPSTREAM_URL to your MCP server URL}"
SURFACE_NAME="${SURFACE_NAME:-orders-mcp}"
fabric agent-gateway runtime show surface-routing -o json > routing.json
PREFIX="$(jq -r '.channel_path_prefix[0].prefix' routing.json)"
# The mistake: no --listen-address, so the default 0.0.0.0:8080 is stored.
fabric agent-gateway surfaces create --name "$SURFACE_NAME" --protocol mcp --route "$PREFIX/$SURFACE_NAME" \
  --target-endpoint "$UPSTREAM_URL" -o json > surface.json
jq '{surface_id, status, listen_address: .access_point.listen_address}' surface.json
BASE="$(jq -r --arg gw "${GATEWAY%/}" '.available_listen_addresses | (map(select(. == $gw)) + .)[0]' routing.json)"
for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null "$BASE/" && break; sleep 1; done
curl -sS -w '\nHTTP %{http_code} %{content_type}\n' "$BASE$(jq -r .access_point.route surface.json)" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

<!-- e2e: route-not-serving expect-fail -->
```bash
fabric agent-gateway runtime reload --surface "$(jq -r .surface_id surface.json)"
```

The fix sets the listen address and, because the new surface is closed, opens it. **Confirm with the user:**
anyone who can reach the listener can call this surface.

<!-- e2e: route-not-serving -->
```bash
SURFACE_ID="$(jq -r .surface_id surface.json)"
LISTEN_ADDRESS="$(jq -r --arg gw "${GATEWAY%/}" '.available_listen_addresses | (map(select(. == $gw)) + .)[0]' routing.json)"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json > before.json
jq --arg listen "$LISTEN_ADDRESS" '.access_point.listen_address = $listen | .access_point.public = true' before.json > fixed.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file fixed.json -o json \
  | jq '{surface_id, listen_address: .access_point.listen_address, access_point_status}'
curl -sS -w '\nHTTP %{http_code}\n' "$LISTEN_ADDRESS$(jq -r .access_point.route fixed.json)" \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
```

Expect 404 problem+json, then the mapping error from the reload, then 200 with the upstream's tools.

A route outside every prefix is refused at the save, so it never reaches this state. This create puts the route
at the root, outside the prefixes, and gets 400 naming the prefixes to use instead:

<!-- e2e: route-not-serving expect-fail -->
```bash
OUTSIDE_NAME="${SURFACE_NAME:-orders-mcp}-outside"
fabric agent-gateway surfaces create --name "$OUTSIDE_NAME" --protocol mcp \
  --listen-address "$(jq -r '.available_listen_addresses[0]' routing.json)" \
  --route "/$OUTSIDE_NAME" --target-endpoint "${UPSTREAM_URL:?set UPSTREAM_URL}" -o json
```

## Variants

A variant is a named set of overrides on one surface, selected by an alias in the path:
`<listen-address><route>$<alias>[/<rest>]`, with `%24` accepted for `$` and no slash before it. It works on any
route under a prefix.

| Request | Surface without variants | Surface with variants |
| --- | --- | --- |
| no alias | base surface | the `default_variant_id` variant; the base surface when that is unset |
| known alias | none: 404 | that variant; 404 if it is disabled |
| unknown alias | 404 | 404 |

Every refusal is the same 404 `No surface variant is served at this URL`; a `default_variant_id` that names no
variant gets 500 `Surface variant configuration error`, and a save that sets one is refused with 400. This holds on
the Access Point, the Transit Point and Fabric receive, for every MCP version. Only a `2026-07-28` MCP request
on the Access Point or a Transit Point gets JSON-RPC `-32603` with its own `id`; a session revision, and Fabric
receive, get the plain problem+json (`has_modern_header` in `refuse_access_point_variant` in
`src/proxy/handler.rs`). The audit records it as `request_rejected` with the reason `unknown_variant`,
`variant_disabled` or `misconfigured_default` (`select_variant` in `src/config/agent_surface_variants.rs`,
`refuse_routing` in `src/audit/request_events.rs`).

Variants have no fabric commands; use `fabric agent-gateway api`:

| Do | Call | Body |
| --- | --- | --- |
| Create | `fabric agent-gateway api post /v1/surfaces/<id>/variants` | `alias` (`^[a-z0-9-]{1,32}$`), `name`; optional `description`, `source_alias` |
| Change | `fabric agent-gateway api put /v1/surfaces/<id>/variants/<variant-id>` | any of `alias`, `name`, `description`, `enabled`, `overrides` |
| Make default | `fabric agent-gateway api post /v1/surfaces/<id>/variants/<variant-id>/promote-to-default` | none |
| Inspect | `fabric agent-gateway api get /v1/surfaces/<id>/variants/<alias>/resolved` | none |
| Delete | `fabric agent-gateway api delete /v1/surfaces/<id>/variants/<variant-id>` | none |

- A new variant is enabled, copies the overrides of `source_alias` or else of the default variant, and does not
  become the default. PUT keeps the fields you leave out and replaces `overrides` whole.
- The API refuses to delete the only variant or the default one. To drop the last one,
  update the surface with `"variants": []` and no `default_variant_id`.
- Never disable the default variant. Nothing stops you, and every alias-less call then gets 404
  ([KI-31](known-issues.md)). Promote another variant first.

**Worked example: a beta upstream.** **Confirm with the user:** callers who use `$beta` reach a different agent,
and every variant write here, the undo included, runs a full in-process reload of every surface.
Run it only on a gateway nobody else is using.
`UPSTREAM_URL` is the current A2A agent, `BETA_UPSTREAM_URL` the beta one. The first block creates the starting
surface; for an existing one, write its `get -o json` to `surface.json` instead.

<!-- e2e: variant-a2a -->
```bash
UPSTREAM_URL="${UPSTREAM_URL:?set UPSTREAM_URL to the current A2A agent base URL}"
SURFACE_NAME="${SURFACE_NAME:-orders-a2a}"
fabric agent-gateway runtime show surface-routing -o json > routing.json
LISTEN_ADDRESS="$(jq -r --arg gw "${GATEWAY%/}" '.available_listen_addresses | (map(select(. == $gw)) + .)[0]' routing.json)"
fabric agent-gateway surfaces create --name "$SURFACE_NAME" --protocol a2a --listen-address "$LISTEN_ADDRESS" \
  --route "$(jq -r '.channel_path_prefix[0].prefix' routing.json)/$SURFACE_NAME" --target-endpoint "$UPSTREAM_URL" \
  -o json > surface.json
jq '{surface_id, route: .access_point.route}' surface.json
```

Open the new surface, which is closed ([The model](#the-model)). Skip this step for an existing surface: it
already serves its callers, and the Undo below does not close it again. **Confirm with the user:** anyone who can
reach the listener can call this surface and each of its variants.

<!-- e2e: variant-a2a -->
```bash
fabric agent-gateway surfaces update "$(jq -r .surface_id surface.json)" --set access_point.public=true -o json \
  | jq '{surface_id, access_point_status}'
```

<!-- e2e: variant-a2a -->
```bash
BETA_UPSTREAM_URL="${BETA_UPSTREAM_URL:?set BETA_UPSTREAM_URL to the agent the beta variant should reach}"
SURFACE_ID="$(jq -r .surface_id surface.json)"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json > before.json
fabric agent-gateway api post "/v1/surfaces/$SURFACE_ID/variants" --data '{"alias":"beta","name":"Beta upstream"}' -o json > variant.json
jq -n --arg endpoint "$BETA_UPSTREAM_URL" '{overrides: {target: {endpoint: $endpoint}}}' > beta.json
fabric agent-gateway api put "/v1/surfaces/$SURFACE_ID/variants/$(jq -r .id variant.json)" --file beta.json -o json \
  | jq '{alias, enabled, overrides}'
```

**Verify.** Each variant save runs a full reload, so wait for the route first. Then call
with the alias, without it, and with an alias that does not exist:

<!-- e2e: variant-a2a -->
```bash
SURFACE_URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null "$SURFACE_URL/.well-known/agent-card.json" && break; sleep 1; done
for alias in '$beta' '' '$nope'; do
  curl -sS -w '\nHTTP %{http_code}\n' "$SURFACE_URL$alias" -H 'Content-Type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"method\":\"message/send\",\"params\":{\"message\":{\"role\":\"user\",\"messageId\":\"m-1\",\"parts\":[{\"kind\":\"text\",\"text\":\"via ${alias:-base}\"}]}}}"
done
```

Expect the beta agent to answer `$beta`, the current agent the alias-less call, and 404 `No surface variant is
served at this URL` for `$nope`. **Undo.** `fabric agent-gateway surfaces update "$SURFACE_ID" --file before.json`
(the variant DELETE refuses the only variant). Per-variant policies: [policies.md](policies.md).

## Transit Points

A Transit Point (TP) is a named outbound destination that the managed agent calls through the gateway, so the
gateway's policy, limits and credentials also cover that call. TPs live in `transit.points`.

- **URL.** The managed agent calls `<outbound-listen-address>/outbound<route>/<tp-alias>[/<rest>]`, or
  `/outbound<route>$<variant>/<tp-alias>[/<rest>]` (`%24` accepted for `$`) for one of the surface's variants. A
  call through a disabled or unknown variant gets 404 ([Variants](#variants)). A TP with a `listen_path` is also
  served at `<listen_path>` and `<listen_path>$<variant>`. The prefix is `/outbound`; the docs say `/outgoing`,
  which no route serves. An agent card fetched through a TP without a `listen_path` is rewritten to name the
  `/outbound<route>/<alias>` route (`src/a2a/url_rewriter.rs`). A path no enabled TP serves, a wrong alias
  included, gets 404 problem+json `"code": "no_route"`, `No Transit Point is served at this path. …`
  (`no_transit_point_response` in `src/protocols/mod.rs`).
- **`listen_path`.** It must sit under a prefix from `outbound_channel_path_prefix` in the routing view, or under
  a `channel_path_prefix` prefix on an outbound address of its own, with a segment of its own after the prefix.
  On an address listed in `shared_hostname_outbound_addresses` only the `/outbound` form is reachable. A save that
  introduces another path gets 400 with the code `listen_path_not_a_channel_prefix`, `listen_path_is_outbound_prefix`,
  `listen_path_invalid` or `listen_path_not_served`; a path a stored TP already has keeps saving.
- **Listener.** A TP is served only on an outbound listener, at its own `listen_address` or else
  `transit.outbound_listen_address`. Otherwise it is skipped with the log line
  `has no resolvable outbound listen address - skipping`.
- **Shared hostname.** When an outbound listener has an external URL with the same hostname as an inbound
  listener's, whatever the ports, that inbound listener also serves `/outbound` and `/outbound/…` and forwards
  them, `X-Transit-Token` included, to the outbound listener. One reverse-proxy hostname then reaches both, and so
  does anyone who can reach the inbound listener. A body declared over `a2a.max_body_size` gets 413 there before
  it is read. An outbound listener that does not answer gives an empty 502. The inbound listener logs this when
  it starts:
  `Shared-domain detected: registering outbound transit-point proxy on inbound listener -> outbound listener`.
- **Token.** On the inbound leg the gateway adds `X-Transit-Token` to each request it forwards to the managed agent,
  which copies it onto its outbound call: an HS256 JWT for every TP alias of the surface, signed with a random key
  the gateway keeps in its key storage and names in the `kid` header (`src/proxy/transit_token.rs`). It lives
  `transit.transit_token_lifetime_secs`, 300 seconds by default, from 30 up to the appliance ceiling
  `transit_token_max_lifetime_secs` in `gateway.json` (300 unless set, at most 900), with 5 seconds of clock
  allowance. Without a valid token the call gets 401 problem+json `Transit token missing or invalid`; why is only
  in the log. A `GET` or `HEAD` of a discovery document directly below the TP (`.well-known/agent-card.json`,
  `agent.json`, `discovery` and the like) needs the token too, and passes the TP's policies and Trust Checks; it
  reaches the target without a caller credential (`is_transit_discovery_request` in `src/proxy/paths.rs`).
  Keep the outbound listener off public networks, and give it a hostname that no inbound listener uses.
- **Callers without a token.** A TP can authenticate its own callers with `source_auth` (`api_key` or
  `api_key_provider` from a header, `jwt_bearer` with an audience, or `mtls`), refused with 401 before anything is
  forwarded ([identity.md](identity.md)). `require_transit_token: false` with neither `source_auth` nor
  `mcp_http.authorization` needs `allow_unauthenticated_callers: true`, or the save gets 400 `Transit Point
  '<alias>' authenticates no caller: …`; a TP stored that way answers 503 until fixed.

| TP field | Rule |
| --- | --- |
| `alias` | Required, `^[a-z][a-z0-9-]{0,62}$`, unique per surface; the API does not derive it from `name` |
| `target_endpoint` | Required: the destination URL; `proxy://<mcp-proxy-id>` reaches an MCP proxy ([proxies.md](proxies.md)) |
| `protocol` | `a2a` (default), `ap2`, `mcp` or `http`; a request of another protocol gets 422 |
| `require_transit_token` | Default `true` |
| `per_caller_rate_limit` | `requests`, `window_secs`, optional `burst`: one bucket per caller the token or `source_auth` names; a refusal is 429 with `Retry-After` |
| `trust_check_list` | This TP's own Trust Checks ([Transit Point Trust Checks](#transit-point-trust-checks)) |
| Other optional fields | `name`, `listen_address`, `listen_path`, `agent_card_path`, `target_auth`, `policy`, `response_policy`, `networking`, `rate_limit`, `mcp_tool_gating`, `payment_policy`, `source_auth`, `allow_unauthenticated_callers` and `transit_credentials` |

**Add or remove one TP** on a saved surface:
`fabric agent-gateway surfaces add-transit-point "$SURFACE_ID" --alias orders --endpoint "$DOWNSTREAM_URL"` sets
`alias` and `target_endpoint`, gives the TP the surface's own `protocol`, as `update --add transit.points=...`
does for an item without one, and leaves every other field at its default, and
`fabric agent-gateway surfaces remove-transit-point "$SURFACE_ID" orders` takes the alias or the `id`. Before
sending anything, `add-transit-point` refuses a blank alias or endpoint, an alias the table above does not allow,
and one the surface already has; `remove-transit-point` lists the TPs there are when none matches. Both send the
whole `transit.points` list ([KI-32](known-issues.md)) and take `--dry-run`. **Confirm with the user:** a save
that leaves the surface with any TP runs a full reload.

`transit.transit_policy` is stored but not enforced, and `sign_requests` has no effect; a save that stores it as
`false` warns ([KI-20](known-issues.md)). The save refuses `transit_token_mode: reference`, and refuses
`transit.source_auth` with `transit.source_auth is not enforced, so a surface that sets it has every Transit Point
request refused; remove it, and set source_auth on each Transit Point instead`; a surface stored with it answers
503 on every TP. Outbound policy goes in `transit.opa_policy_definition_id` (every TP) or per TP with
`fabric agent-gateway surfaces add-feature <id> policy --transit-point <alias> --policy-id <policy-id>`; a deny is
403 `Request blocked by surface policy`, followed by `: <deny_reason>` when the TP's own policy sets one. A variant's
TP runs the gating and policies of the surface's TP with the same alias, and a save that sets others on it is
refused. Delegation through a TP: [credentials.md](credentials.md).

### Transit Point Trust Checks

Each TP has its own `trust_check_list`, and a call runs only the checks of the TP it goes through.
`target.trust_check_list` runs only for an `a2a-proxy://` or `fabric://` target. A surface stored with one shared
list has it copied onto every TP when it first loads. Write the new shape with `"trust_check_split": true` in the
document: a write without it that changes a target or TP list on a surface whose TPs hold lists gets 400
(`trust_check_split` on `AgentSurface` in `src/config/agent_surface.rs`). fabric's
`add-feature trust-check --edge ma-tp` still writes `target.trust_check_list` ([KI-60](known-issues.md)), and fabric refuses
`trust-check --transit-point`, so edit the TP's list in the whole document.

`trust-check.json` holds one Trust Check element ([g2g.md](g2g.md#add-a-trust-check-and-act-on-it)), and its
`trust_registry_id` must name a Trust Registry record on this gateway. An element with
`"subject": "managed_agent"`, allowed only in a TP's list, asks the registry about the managed agent calling out
instead of the destination, and its result is `input.trust_check_results.managed_agent` (`TrustCheckSubject` in
`src/trust_registry_verification/trust_check_element.rs`).

**Before.** Save the surface and list the checks each TP holds now:

<!-- e2e: transit-trust-check -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the surface whose Transit Point gets the check}"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json > before.json
jq '{trust_check_split, points: [.transit.points[]? | {alias, checks: [.trust_check_list[]?.id]}]}' before.json
```

**Change.** **Confirm with the user:** calls through the `orders` TP are checked from the next call, a check that
fails can refuse them once a policy reads it, and the save runs a full reload of every surface.

<!-- e2e: transit-trust-check -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the surface whose Transit Point gets the check}"
jq --slurpfile check trust-check.json '.trust_check_split = true
  | (.transit.points[] | select(.alias == "orders") | .trust_check_list) += $check' before.json > after.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file after.json -o json > /dev/null
```

**Verify.** Read the lists back:

<!-- e2e: transit-trust-check -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the surface whose Transit Point gets the check}"
fabric agent-gateway surfaces get "$SURFACE_ID" -o json \
  | jq '{trust_check_split, points: [.transit.points[]? | {alias, checks: [.trust_check_list[]?.id]}]}'
```

Expect `orders` to list the new element's `id` after the ones it had, every other TP to keep its list, and
`trust_check_split` to be `true`: the gateway stores the marker while the surface holds any Trust Check list.

**Undo.** Send `before.json` with the marker, so a TP list it leaves out is saved as empty; without the marker the
gateway keeps the stored lists of TPs sent without one, answers 200, and the check stays
(`settle_undeclared_put` and `keep_stored_point_lists` in `src/identity/handlers/surfaces.rs`). Then read the
lists back:

<!-- e2e: transit-trust-check -->
```bash
SURFACE_ID="${SURFACE_ID:?set SURFACE_ID to the surface whose Transit Point gets the check}"
jq '.trust_check_split = true' before.json > undo.json
fabric agent-gateway surfaces update "$SURFACE_ID" --file undo.json -o json > /dev/null
fabric agent-gateway surfaces get "$SURFACE_ID" -o json \
  | jq '{trust_check_split, points: [.transit.points[]? | {alias, checks: [.trust_check_list[]?.id]}]}'
```

Expect the lists of the Before step; `trust_check_split` is `null` again when no list is left.

**If it fails.** 400 that names `trust_check_split` means the document left the marker out. 400 `Trust Registry
reference is not accessible` means `trust_registry_id` names no Trust Registry record this gateway holds, or one
outside the token's tenant ([g2g.md](g2g.md#connect-a-trust-registry)). No `orders` entry in the Verify output
means the surface has no TP with that alias and the save changed nothing; add one first ([Transit Points](#transit-points)).

**Worked example: an MCP agent that calls an A2A agent.** **Confirm with the user:** the save runs a full reload,
and the surface is created open (`"public": true`), so anyone who can reach the listener can call it.
`UPSTREAM_URL` is the managed MCP agent, `DOWNSTREAM_URL` the A2A agent it calls, and
`OUTBOUND_ADDRESS` an outbound listen address the managed agent can reach (default: the first).

<!-- e2e: transit-a2a -->
```bash
UPSTREAM_URL="${UPSTREAM_URL:?set UPSTREAM_URL to the managed MCP agent URL}"
DOWNSTREAM_URL="${DOWNSTREAM_URL:?set DOWNSTREAM_URL to the A2A agent the managed agent calls}"
SURFACE_NAME="${SURFACE_NAME:-orders-mcp}"
fabric agent-gateway runtime show surface-routing -o json > routing.json
OUTBOUND_ADDRESS="${OUTBOUND_ADDRESS:-$(jq -r '.available_outbound_listen_addresses[0] // empty' routing.json)}"
jq -n --arg name "$SURFACE_NAME" --arg route "$(jq -r '.channel_path_prefix[0].prefix' routing.json)/$SURFACE_NAME" \
  --arg listen "$(jq -r --arg gw "${GATEWAY%/}" '.available_listen_addresses | (map(select(. == $gw)) + .)[0]' routing.json)" \
  --arg target "$UPSTREAM_URL" --arg outbound "${OUTBOUND_ADDRESS:?no outbound listener in the routing view}" \
  --arg downstream "$DOWNSTREAM_URL" '{name: $name, target: {endpoint: $target},
    access_point: {listen_address: $listen, route: $route, protocol: "mcp", public: true},
    transit: {outbound_listen_address: $outbound,
      points: [{alias: "orders", name: "Orders agent", target_endpoint: $downstream, protocol: "a2a"}]}}' > new-surface.json
fabric agent-gateway surfaces create --file new-surface.json -o json > surface.json
jq '{surface_id, points: [.transit.points[] | {alias, protocol, require_transit_token}]}' surface.json
```

Send one inbound call; the managed agent receives it with `X-Transit-Token`. Then call the TP without the token,
and fetch the destination's agent card through it without the token:

<!-- e2e: transit-a2a -->
```bash
SURFACE_URL="$(jq -r '.access_point.listen_address + .access_point.route' surface.json)"
OUTBOUND_URL="$(jq -r '.transit.outbound_listen_address + "/outbound" + .access_point.route + "/orders"' surface.json)"
for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null -X POST "$SURFACE_URL" && break; sleep 1; done
curl -sS "$SURFACE_URL" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"echo","arguments":{"text":"order 42"}}}'
curl -sS -w '\nHTTP %{http_code}\n' "$OUTBOUND_URL" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":"1","method":"message/send","params":{"message":{"role":"user","messageId":"m-1","parts":[{"kind":"text","text":"status"}]}}}'
curl -sS -w '\ndiscovery HTTP %{http_code}\n' "$OUTBOUND_URL/.well-known/agent-card.json"
```

**Verify.** The tokenless call and the tokenless card fetch both get 401 `Transit token missing or invalid`. The managed agent's own call, with `-H
"X-Transit-Token: <value it received>"`, returns the destination agent's `result`; a wrong alias gets 404. **Undo.** **Confirm with the user:** callers and the managed agent's TP calls stop being served.
`fabric agent-gateway surfaces delete <surface_id>`, or update the surface without `transit`.

## Feature placements

`fabric agent-gateway surfaces add-feature <surface> <key>` writes these places, and `remove-feature` clears
them. fabric works out the place from the key, so a flag is needed only to pick another place:

- With no flag it uses the place on the whole surface, and the request place when the feature has both.
- `--response` picks the response place, and `--transit-point <alias>` the place on that Transit Point (add
  `--response` for its response place).
- `--edge` names a pipeline edge: `ap-ma` (caller to managed agent), `ma-external` (managed agent to external
  services) or `ma-tp` (managed agent to a Transit Point). It picks the target leg of `trust-check` and the
  slots of `identity`, and fabric refuses `identity --response` until you add one. Flags that name a place
  explicitly still work.

"List" keys append to an array; the others replace. `fabric agent-gateway surfaces features` prints the catalogue
from the binary you have, with each place's edge and direction; with `-o json` each entry has `feature`,
`aliases`, `description` and `placements[]` of `edge`, `direction`, `pointer` and `kind`.

| Key (aliases) | Flags → JSON pointer | Kind |
| --- | --- | --- |
| `policy` (`opa`) | none → `/target/policy`; `--response` → `/target/response_policy`; `--transit-point <alias>` → `/transit/points/{tp}/policy`, with `--response` `/transit/points/{tp}/response_policy` | PolicyRef |
| `inbound-policy` (`access-point-policy`) | none → `/access_point/inbound_policy` | PolicyRef |
| `caller-auth` (`authentication`, `source-auth`) | none → `/access_point/caller_authentication` | object |
| `rate-limit` (`throttling`, `network.throttling`) | none → `/access_point/rate_limit` | object |
| `networking` (`timeout`, `retry`, `circuit-breaker`) | none → `/target/networking`; `--transit-point <alias>` → `/transit/points/{tp}/networking` | object |
| `payment` (`x402`, `mpp`) | none → `/target/payment_policy`; the gateway accepts only an `agent_pay` policy there ([protocols.md](protocols.md)) | object |
| `extension-validation` | none → `/access_point/extension_validation` | object |
| `extension-rules` | none → `/target/extension_rules` | object |
| `custom-metadata` (`metadata-injection`) | none → `/target/custom_metadata`; `--response` → `/target/response_custom_metadata` | object |
| `header-metadata` (`metadata-extraction`, `header-mapping`) | none → `/access_point/header_metadata_mapping` | object |
| `trust-check` | none → `/access_point/trust_check_list` (caller leg); `--edge ma-tp` → `/target/trust_check_list` (target leg, which runs only for an `a2a-proxy://` or `fabric://` target; a Transit Point's own list: [Transit Point Trust Checks](#transit-point-trust-checks)) | list |
| `trust-recorder` | none → `/access_point/trust_recorder`, a response place | object |
| `identity` (`identity-slot`) | none → `/identity_slots/inbound`; `--edge ma-external` → `/identity_slots/external`; `--edge ap-ma --response` → `/identity_slots/protected` | object |
| `mcp-tool-gating` (`tool-gating`) | none → `/target/mcp_tool_gating`; `--transit-point <alias>` → `/transit/points/{tp}/mcp_tool_gating` | object |
| `credential-delegation` (`outbound-credentials`) | none → `/outbound_credentials` | list |
| `workload-binding` | none → `/target/workload_binding` | object |

An unknown key fails with `unknown feature '<f>'`, and a flag the feature has no place for with
`feature '<f>' cannot use <flags>; use one of: <flags>`, or `has no response place` for `--response`.
`identity --response` alone gets `can go in more than one place; add one of these flags:` with both choices.
`--transit-point` on a feature with no Transit Point place gets `cannot go on a transit point`, on
`trust-check` `has no place per transit point alias`, and `--edge ma-tp` on a per-point feature
`goes on one transit point, so use --transit-point <alias> instead of --edge ma-tp`. An alias the surface lacks
fails with `transit point '<alias>' not found on surface`. The values are described in the file for each domain,
such as [policies.md](policies.md).

**What a surface has.** `fabric agent-gateway surfaces features <surface>` reads one surface and prints
`FEATURE  ON  WHERE`: every feature, `on` or `off`, and each place it is set with the flags `remove-feature` needs
there, such as `access point: rate_limit (remove with no flags)`. A place holding `{}` counts as on, an empty list
as off. It reads the surface itself, not its variants: a `Notes` section under the table names each enabled
variant that sets a feature, says that Transit Point features may not match when a variant changes the Transit
Points, and for a complete variant names the blocks it replaces, whose features the variant leaves out are off
for the gateway even when the table shows them on. With `-o json` it prints a list of `{feature, on,
placements}`; each placement has `edge`, `direction`, `pointer`, `kind`, `place`, `field`, `transit_point` (the
alias, or `null`), `index` (the point's position, or `null`) and `remove_flags`, which is `""` when no flag is
needed and `null` when `remove-feature` cannot pick that place: a Transit Point with no alias, or one whose alias
an earlier point also has. A feature a note concerns also has `variant_notes`.

## When it fails

| Exact text | Cause | Fix |
| --- | --- | --- |
| 201 or 200 from the save, then 404 `No surface is served at <path>` (`"code": "no_route"`) | Listen address maps to no listener, or surface disabled | [Why a saved surface is not serving](#why-a-saved-surface-is-not-serving) |
| `Could not map channel listen_address to internal port: <addr>` | Listen address is not a listener's external URL | Copy one from `available_listen_addresses` and update |
| Dashboard HTML, or 405 on POST (inference) | A route saved outside every channel prefix before the gateway checked routes, or a mistyped URL | Put the route under a `channel_path_prefix` |
| 503 `This Access Point is not available.` (JSON-RPC `-32603` on MCP); `access_point_status` `not_ready` | A closed Access Point with no caller authentication | Add caller authentication ([identity.md](identity.md)), or, once the user agrees, `update --set access_point.public=true` |
| The same 503 while `access_point_status` is `ready`; `serving_status` `not_serving` on `surfaces get <id>` | The surface takes a DID from an API Key Provider key that is revoked (deleting the surface that owns it revokes it), missing or unreadable, or, under `[credential_policy] tenant_credential_isolation = "enforce"`, another surface's; `access_point_status` looks only at `public` and caller authentication (`NotReadyReason` in `src/source_auth/errors.rs`) | Name a key the surface may use: the `blocking` entries of `api_key_references` are the ones to replace ([identity.md](identity.md#when-it-fails)) |
| 401 on a request with a missing or wrong credential | A closed Access Point refuses it before policy | Send a valid credential; [identity.md](identity.md) |
| 400 `access_point.route '<r>' is not served by any surface prefix, …` or `… is served by <entry>, …` | A new or changed route outside every surface prefix, or on a path another `gateway.json` entry serves | A route under one of the prefixes the message lists |
| 400 `access_point.route '<r>' must be a plain path: …` | `$`, `%`, or an empty, `.` or `..` segment in the route | A plain path |
| 400 `Surface ID '<id>' is not available` | `create --file` with the ID of a deleted surface whose API key records remain | Drop `surface_id` from the file |
| 413 | A request body over `a2a.max_body_size` | A smaller body, or raise `[a2a] max_body_size` and restart |
| `name is required`, `access_point.listen_address is required`, `access_point.route is required`, `target.endpoint is required` | Missing field; fabric refuses an edit that would leave one empty before sending it | Add it |
| `target.endpoint: URL host '<h>' is blocked` | Cloud metadata host | Use the real upstream |
| `surface_id in body does not match URL parameter` | Wrong ID in the PUT body | Keep or drop the stored ID |
| `access_point.route '<r>' on <listener> is already in use by surface '<n>'`, or `listen_path '<p>' on <listener> is already in use by surface '<n>'` | Route collision on that listener, or a Transit Point `listen_path` that another surface's TP uses on that outbound listener | Another route or `listen_path`, or disable the other surface |
| `route '<r>' matches an always-public discovery path` | A route ending in a discovery path, such as `/agent.json`, `/agent-card.json`, `/.well-known/ucp` or `/discovery` | Another route |
| A serde error naming an `unknown field` | Key the model does not have | Remove it; send stored names |
| 400 `Merged surface failed to deserialise: …` | `update --set` or `add-feature` left a document that is not a surface: a required field missing, a wrong type, or an unknown field | Set the whole object, quote text as `'"…"'`, or drop the key |
| `--set <path>=null would remove the field: use --unset <path> instead`, or `would remove <path>` | `null` in a `--set` value | `--unset <path>` |
| `the request body still carries the masked placeholder <hidden; pass --reveal to show>` | A `--file`, `-` or `--data` body copied from a masked `get` | Re-read with `--reveal`, or remove the masked field to keep the stored credential |
| `points at a list item by position` | `--set`, `--unset`, `--add` or `--remove` path with a list position in it | `--add` or `--remove` on the list's own path |
| `'<path>' already has <item>: remove it first to replace it` | `--add` of an item the list holds | `--remove` it and `--add` the new one in the same command |
| `'<path>' has no item '<item>'` | `--remove` of an item the list lacks | Read the list with `surfaces get`; name an object by its `id` or `alias` |
| `matches more than one item` | `--remove` fields that fit several objects | Give its `id`, or more of its fields |
| `'<path>' is not a list: use --set <path>=<value> to change it` | `--add` or `--remove` on a field that is not a list | `--set` |
| `could not read the surface to check the edit first (needs surfaces.view), sending it unchecked` | Token without `surfaces.view` on `--set`/`--unset`; `--add`, `--remove`, `--dry-run` and the feature commands fail instead | A token with `surfaces.view` |
| `dry run incomplete: only the checks on this machine ran, and nothing was saved`, exit 3 | Every `--dry-run` that passes fabric's check: the gateway runs none of its checks on a preview | Read the printed change, then run the command without `--dry-run`; the gateway's own checks run on that save |
| 415 `Content-Type must be application/merge-patch+json` | A PATCH to a surface sent with another content type, such as `application/json` from `curl` | `surfaces update --set` |
| `surface not found: no surface has the ID or name '<x>'` | No surface has that ID or name, or it was deleted | `fabric agent-gateway surfaces list` |
| `'<name>' matches more than one surface; pass one of these ids instead:` | Several surfaces share the name | Pass one of the IDs it lists |
| `if the token lacks surfaces.view, the CLI can't look names up` | A name given with a token that cannot list surfaces | Pass the surface ID, or use a token with `surfaces.view` |
| `unknown feature '<f>'` | Key typo | `fabric agent-gateway surfaces features` |
| `feature '<f>' cannot use <flags>`, `has no response place`, `can go in more than one place`, `cannot go on a transit point` | A flag the feature has no place for, or `identity --response` without `--edge` | A flag the error lists ([Feature placements](#feature-placements)) |
| `feature '<f>' is not set at <pointer>` | `remove-feature` with nothing there | `fabric agent-gateway surfaces features <surface>` shows where it is set and the flags to remove it |
| `has no tool gate '<g>'`, `already has the pattern`, `has no pattern`, `would leave gate '<g>' ... with no patterns` | A bracketed tool-pattern edit that names a missing gate, adds a pattern twice, removes one the gate lacks, or removes its last pattern | Read the gates with `surfaces get`; remove a whole gate with `--remove <path to gates>=<gate>` |
| `can't use brackets in '<path>'` | Brackets on `--set` or `--unset` | `--add` or `--remove` on the gate's patterns |
| 403 on create before anything is saved | Appliance surface limit reached | Delete unused surfaces or raise the limit |
| 403 on a surface write or `runtime reload` | Token below administrator | Administrator token |
| 422 `Request protocol '<d>' does not match access point protocol '<e>'` | MCP body on an A2A surface, or the reverse | Fix the protocol or the client |
| 503 with a send-failure text, such as `Connection failed to target endpoint` | `example.com` or a placeholder in the endpoint, and the send failed | Set the real endpoint |
| 404 `No surface variant is served at this URL` | Alias typo, an alias on a surface without variants, or a disabled variant (the default included, for calls with no alias) | Check `.variants[].alias`; enable the variant or promote another |
| 500 `Surface variant configuration error` | `default_variant_id` names no variant | Set it to a variant's `id`, or remove it |
| TP call to `/outgoing/…` gets 404 `No Transit Point is served at this path. …` | The docs' `/outgoing` prefix | `/outbound<route>/<alias>` |
| 401 `Transit token missing or invalid` on a TP | Agent did not copy the header, the token expired (`transit.transit_token_lifetime_secs`, 300 s by default), or it is not this gateway's or this surface's, or the signing key was replaced and this instance has not reloaded it yet; discovery reads need it too | Forward the header from the current inbound request; after replacing the key, run `fabric agent-gateway runtime reload` on every instance |
| 400 `Transit Point '<alias>' authenticates no caller: …`; 503 from a stored TP like that | `require_transit_token: false` with no `source_auth` or `mcp_http.authorization` | Turn the token back on, add `source_auth`, or set `allow_unauthenticated_callers: true` |
| 400 `transit.source_auth is not enforced, …`; 503 from every TP of a stored surface | `transit.source_auth` set | Remove it; set `source_auth` on each TP |
| 400 with `listen_path_not_a_channel_prefix`, `listen_path_is_outbound_prefix`, `listen_path_invalid` or `listen_path_not_served` | A TP `listen_path` outside the routing view's prefixes, or one the outbound listener cannot serve | A path under `outbound_channel_path_prefix` |
| 429 with `Retry-After` on a TP | `per_caller_rate_limit` or `rate_limit` reached | Wait, or raise the limit |
| 403 `Request blocked by surface policy`, or `Request blocked by surface policy: <reason>`, on a TP | Outbound or per-TP policy denied | [policies.md](policies.md) |
| Behaviour unchanged after a 200 update; the log has `Surface <action> for '<id>' persisted to storage but in-process reload failed: <e>` | The save was stored but not applied | For an active surface, `fabric agent-gateway runtime reload --surface <id>`; after a disable or delete, a full `fabric agent-gateway runtime reload` ([KI-35](known-issues.md)). If that fails too, recover per [operations.md](operations.md) |

## Known issues here

[KI-20](known-issues.md), [KI-31](known-issues.md), [KI-32](known-issues.md),
[KI-34](known-issues.md), [KI-35](known-issues.md), [KI-36](known-issues.md), [KI-43](known-issues.md). Details and workarounds:
[known-issues.md](known-issues.md). Anything else: [triage.md](triage.md).

Sources: [Surface routing model](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/surface-routing-model/), [Surfaces](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/concepts/surfaces/), [Create your first surface](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/get-started/create-first-surface/), [Glossary](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/get-started/glossary/), [Surface reference](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/surface-reference/), [Transit Points](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/transit-points/), [Variants](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/variants/), [Target](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/target/), [Managed Agent](https://docs.affinidi.com/products/affinidi-trust-fabric/agent-gateway/reference/surfaces/managed-agent/); gateway source: `src/identity/handlers/surfaces.rs`, `src/config/agent_surface.rs`, `src/config/route_claims.rs`, `src/source_auth/errors.rs`, `src/protocols/mod.rs`, `src/proxy/handler.rs`, `src/proxy/outbound_handler.rs`, `src/proxy/server.rs`, `src/proxy/paths.rs`, `src/proxy/transit_token.rs`, `src/identity/handlers/config.rs`, `src/a2a/url_rewriter.rs`, `src/config/agent_surface_variants.rs`, `src/audit/request_events.rs`, `src/trust_registry_verification/trust_check_element.rs`; fabric's `src/commands.rs`, `src/features.rs`, `src/surface_patch.rs`, `src/surface_validate.rs`, `src/tool_gate_preview.rs`.
