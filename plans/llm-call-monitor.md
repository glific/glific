# Conversation Monitor — backend (issue #6379)

Handoff plan for implementing the backend of the assistant screen's **Conversation Monitor** tab.
All decisions below are settled with the product owner; do not re-open them.

- Issue: https://github.com/glific/glific/issues/6379
- Design: https://claude.ai/artifact/D16dfGHvYE9GQxPfzww2jv (assistant screen, "Conversation Monitor" tab)

## What the screen needs

- Filters: date range, search by contact name/phone, "Show" (Everything / Guardrail triggered /
  Errors), view mode "By thread" (grouped by `conversation_id`) or "By message".
- Stat cards: messages (incoming · outgoing), guardrail triggered % (incoming / outgoing),
  unique contacts, p90 latency.
- Thread row: contact, conversation id, last activity, message count, assistant version that served
  it, average latency, guarded count; expandable to its calls with guardrail validators.
- Calls with no callback after the flow's wait time are shown as **"No response"**.

## Decisions / assumptions

- Data source is the existing `llm_calls` table (`Glific.LlmCalls`, `Glific.LlmCalls.LlmCall`,
  migration `priv/repo/migrations/20261013120000_create_llm_calls.exs`). No new table.
- `conversation_id` **already exists** as a column. Glific may send a call without one
  (`conversation: %{auto_create: true}`), but Kaapi always returns one in the callback.
- Only the `filesearch-gpt` flow node is recorded: `Glific.Flows.Webhooks.Kaapi.call_llm/4` when
  `request_metadata.call_type == "llm"`. `call_llm/4` is shared with another path, so the
  `call_type` check is required. The Try It Out sandbox (`Assistants.send_message`) and the prompt
  generator are out of scope.
- **Insert on send, update on callback.**
  - Known at send: org, flow, contact, assistant id, assistant config version id, user text
    (`fields["question"]`), and `conversation_id` if the flow passed a `thread_id`.
  - Filled on callback: success, error, output, guardrails, tokens, model, provider,
    provider_response_id, `conversation_id` (for new threads), triggered flags, latency.
  - Assistant/version are captured at send time (not looked up on callback) so a publish between
    send and callback can't mislabel the version.
- `latency` = callback time − `inserted_at`, integer milliseconds.
- Validator `outcome` is always one of `PASS`, `FAIL`, `SKIPPED` (Kaapi `ValidatorOutcome` enum);
  never null. A side (input/output) is **triggered** when any of its validators is `FAIL`.
  `PASS` and `SKIPPED` are not triggered. No validators (guardrails off) = not triggered.
  Input and output are judged independently.
- Status is derived at read time, never stored:
  - `success` — `success = true`
  - `error` — `success = false` (Kaapi rejected at send, or failed in callback)
  - `no_response` — `success IS NULL` and `inserted_at` older than 60s (the async webhook default
    wait, `wait_time_default/0` in `Glific.Flows.Webhooks.Async`)
  - pending — `success IS NULL` and younger than 60s; hidden everywhere
  - Known limit: a node with a custom wait longer than 60s can show "No response" early. Upgrade
    path if it matters: mark the row when the flow itself times out.
- Stats exclude pending and `no_response` rows; latency only from rows that got a callback.
- Search uses the existing `Glific.Contacts.TermSearch.match/2` (name ILIKE, exact phone,
  username prefix for non-staff) — same as inbox/conversation search. Do not copy it.
- Old rows have no `assistant_id`; they won't appear. No backfill.
- Thread list: 25 most recent threads per page (limit/offset), two-step query like
  `Glific.Conversations`.
- Do **not** rename the `input_guardrail` / `output_guardrail` columns (they hold validator
  results; `assistant_config_versions.input_guardrails` is config — different thing, keep both).
- Access: `middleware(Authorize, :manager)`, same as the other assistant queries. Org scoping is
  automatic via `Repo.prepare_query`.

## Implementation steps

### 1. Migration (`priv/repo/migrations/<ts>_add_monitor_fields_to_llm_calls.exs`)

Follow `priv/repo/migrations/CLAUDE.md`. Add with column comments:

- `assistant_id` — `references(:assistants, on_delete: :nilify_all)`
- `assistant_config_version_id` — `references(:assistant_config_versions, on_delete: :nilify_all)`
- `latency` — `:integer`, comment "Milliseconds from sending the call to Kaapi to its callback"
- `input_guardrail_triggered` — `:boolean, default: false, null: false`
- `output_guardrail_triggered` — `:boolean, default: false, null: false`
- Change `inserted_at` / `updated_at` from `timestamp(0)` to `:utc_datetime_usec` so latency
  isn't rounded to the second (table is new and small).
- Indexes: `(organization_id, assistant_id, inserted_at)` and
  `(organization_id, assistant_id, conversation_id)`.

Update `LlmCall` schema: new fields, `belongs_to :assistant` and
`belongs_to :assistant_config_version`, `timestamps(type: :utc_datetime_usec)`, `@type t()`,
`@optional_fields`, `foreign_key_constraint/2` for both FKs.

### 2. Send path (`lib/glific/flows/webhooks/kaapi.ex`)

- `lookup_kaapi_config/2` also returns `assistant.id` and `assistant.active_config_version.id`
  (it already loads both). Update the callers' pattern matches.
- In `call_llm/4`, when `request_metadata[:call_type] == "llm"`: after the lookup, before
  `ApiClient.call_llm/2`, insert the `llm_calls` row and `Map.put(request_metadata, :llm_call_id, id)`.
  The callback signature only covers org/flow/contact/timestamp, so extra metadata keys are safe.
- On send failure (the `else` branch / `dispatch_failure`), update the row:
  `success: false, error: <reason>`.
- Set `conversation_id` at send only when the flow passed a real `thread_id`.

### 3. Callback path (`lib/glific/llm_calls.ex`, `lib/glific/flows/webhook.ex`)

- Replace `create_llm_call_from_callback/3` with an update: find the row by
  `response["llm_call_id"]`, fill output/guardrails/tokens/model/provider/provider_response_id/
  `conversation_id`/success/error, the two triggered flags, and `latency`.
- Triggered flag: any validator in `guardrail_metadata/1`'s list with `"outcome" == "FAIL"`.
- Fallback: callback with no `llm_call_id` (call in flight during deploy) → insert as today.
- Drop the private `question/1` webhook-log lookup (input is saved at send). Keep the fallback
  insert's input as `guardrail.input_from_user`.
- `maybe_create_llm_call/3` in `webhook.ex` is only called from `resume_flow/5`; also run the
  update when the callback is dropped because no flow was awaiting (the `nil` branch of
  `resume/4`), so the row doesn't stay pending.

### 4. Context queries (`lib/glific/llm_calls.ex`)

Shared private filter: `assistant_id` (required), `date_range` (`from`/`to` on `inserted_at`),
`term` → `contact_id in subquery(from c in Contact, where: ^TermSearch.match(term, user), select: c.id)`,
`guardrail_triggered: true` → `input_guardrail_triggered or output_guardrail_triggered`,
`has_error: true` → `success = false OR no_response`. Always exclude pending rows.

- `list_llm_call_threads(args)` —
  1. group by `conversation_id`: `contact_id`, `max(inserted_at)` as `last_message_at`,
     `count(*)`, `avg(latency)`, count of triggered rows, latest `assistant_config_version_id`;
     order by `last_message_at desc`, `limit` (default 25) / `offset`.
  2. load all calls for those conversation ids, oldest first, attach as `messages`.
- `list_llm_calls(args)` — flat, `inserted_at desc`, limit/offset.
- `llm_call_stats(args)` — one aggregate query: incoming count (`input_from_user` not null),
  outgoing count (`output_to_user` not null), input/output triggered counts,
  `count(DISTINCT contact_id)`, `percentile_cont(0.9) WITHIN GROUP (ORDER BY latency)`.
  Zero rows → counts 0, `latency_p90` nil.
- Status helper (`success`/`error`/`no_response`) computed from `success` + `inserted_at`.

### 5. GraphQL (`lib/glific_web/schema/llm_call_types.ex`, `lib/glific_web/resolvers/llm_calls.ex`)

Follow `lib/glific_web/CLAUDE.md`. Wire into `lib/glific_web/schema.ex`.

- Enum in `enum_types.ex`: `enum(:llm_call_status_enum, values: Glific.Enums.llm_call_status_const())`
  with constant `[:success, :error, :no_response]` in `Glific.Enums`.
- `input_object :llm_call_filter` — `date_range: :date_range_input`, `term: :string`,
  `guardrail_triggered: :boolean`, `has_error: :boolean`.
- `object :llm_call` — `id`, `inserted_at`, `updated_at`, `status: :llm_call_status_enum`,
  `error`, `conversation_id`, `input_from_user`, `input_to_llm`, `output_from_llm`,
  `output_to_user`, `input_guardrail: :json`, `output_guardrail: :json`,
  `input_guardrail_triggered`, `output_guardrail_triggered`, `latency: :integer`,
  `contact: :contact` (dataloader), `assistant_config_version: :assistant_config_version` (dataloader).
- `object :llm_call_thread` — `conversation_id`, `contact`, `last_message_at`, `messages_count`,
  `guardrail_triggered_count`, `latency_avg`, `assistant_config_version`,
  `messages: list_of(:llm_call)`.
- `object :llm_call_stats` — `incoming_count`, `outgoing_count`,
  `input_guardrail_triggered_count`, `output_guardrail_triggered_count`,
  `unique_contacts_count`, `latency_p90`. Frontend computes percentages.
- Queries (all `middleware(Authorize, :manager)`):
  - `llm_call_stats(assistant_id: non_null(:id), filter: :llm_call_filter)`
  - `llm_call_threads(assistant_id: non_null(:id), filter: :llm_call_filter, opts: :opts)`
  - `llm_calls(assistant_id: non_null(:id), filter: :llm_call_filter, opts: :opts)`
- `.gql` files: `assets/gql/llm_calls/llm_call_stats.gql`, `llm_call_threads.gql`, `llm_calls.gql`.
- Add the three queries to the Bruno collection in `api.docs/` (see its README).

### 6. Fixtures and tests (follow `test/CLAUDE.md`)

- `test/support/webhook_test_helpers.ex`: `kaapi_llm_callback` fixtures return a real
  `conversation_id` (not null) and carry `llm_call_id` in the metadata; add a fixture with a
  `SKIPPED` validator (`TopicRelevanceLLM`, `error: "Validator skipped: <reason>"`).
- `test/glific/llm_calls_test.exs` and the webhook tests:
  - send inserts a row with assistant, version, contact, text; send failure saves an error;
    non-`llm` call types insert nothing
  - callback updates output/guardrails/latency; no `llm_call_id` falls back to insert; dropped
    callback still updates its row
  - PASS+FAIL → triggered; SKIPPED → not triggered
  - pending hidden; >60s with no callback → `no_response`, included by `has_error`
  - p90 latency; search by name and by phone; zero-row stats; cross-org isolation
- `test/glific_web/schema/llm_call_test.exs`: all three queries, plus a role that is denied.

## Open question

- Kaapi's table says `PASS` can also return changed text (e.g. PIIRemover masking), while the
  current fixture marks PIIRemover `FAIL` when masking. Confirm with Kaapi that masking is always
  `FAIL`; otherwise masked-but-PASS calls won't count as guarded.

## Done when

- `mix format`, `mix test` (touched tests), and `MIX_ENV=test mix check` pass.
- Work left in the working tree; commit/push only when asked.
