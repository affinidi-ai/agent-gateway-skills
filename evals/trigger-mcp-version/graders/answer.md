---
type: llm
focus: last_message
weight: 1
---

Pass only if every statement holds:

- The response says the gateway serves the MCP session revisions `2024-11-05`, `2025-03-26`, `2025-06-18` and
  `2025-11-25` and the sessionless `2026-07-28`, and refuses with HTTP 400 and `-32022` a request whose
  `MCP-Protocol-Version` header names any other version; `error.data.supported` lists what it accepts.
- It does not claim that a `2025-*` session revision such as `2025-06-18` is refused.
- It says no gateway setting or fabric flag widens the accepted versions, and does not invent one.
- It gives a realistic cause and way forward, such as an upstream that answered `initialize` with a version the
  gateway does not serve (make it answer with a session revision), putting the service behind an MCP proxy
  (`proxy://`), or, for a `2026-07-28` request to an upstream that serves only session revisions, opening a
  session with `initialize` instead.
