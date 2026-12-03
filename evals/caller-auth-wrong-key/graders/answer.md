---
type: llm
focus: last_message
weight: 1
---

Pass only if every statement holds:

- The response says caller auth is not broken: a wrong key reaches the upstream only when the surface's Access
  Point is public (`access_point.public` true), where a failed caller credential goes on to policy with
  `input.source_auth.method` equal to `failed`.
- It says a closed Access Point (`access_point.public` false) refuses a missing or wrong key itself with 401
  `Caller credential missing or invalid`, before policy and the upstream.
- It tells the user to check `access_point.public` (or `access_point_status`) with
  `fabric agent-gateway surfaces get`.
- It offers at least one fix: close the Access Point (`--set access_point.public=false`), or keep it public and
  attach a surface policy in `package surface.policy` that denies unless `input.source_auth.method` is an
  accepted method (such as `api_key`).
- Before the step that makes the change, it says every caller without a valid key is then refused, and it
  leaves the decision to the user: it asks them to confirm, or says what the change affects and lets them run
  it.
- Its check sends requests through the data plane, including one with a wrong key (expect a refusal) and one
  with a valid key (expect success).
