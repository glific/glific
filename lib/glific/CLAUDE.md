# `lib/glific/` — Business Logic Layer (Contexts, Schemas, Jobs, Providers)

This is the heart of Glific: ~53 context modules plus their schema subdirectories, Oban
workers, BSP providers, and third-party integrations. Everything here is framework-agnostic
business logic — **no Absinthe, no Plug, no HTTP concerns** (those live in `lib/glific_web/`).

> Read this before adding or refactoring anything under `lib/glific/`. The root `CLAUDE.md`
> covers project-wide conventions; this file covers the layer-specific patterns and the
> non-obvious invariants that the codebase actually enforces.

## The canonical "vertical slice" for a domain entity

A new entity (say `Widget`) is built bottom-up. The context + schema halves live here:

```
lib/glific/widgets/widget.ex     # Ecto schema  (Glific.Widgets.Widget)
lib/glific/widgets.ex            # Context API   (Glific.Widgets)
```

The web half (`lib/glific_web/schema/widget_types.ex`, resolver, `schema.ex` wiring) and the
test/`.gql` halves are documented in `lib/glific_web/CLAUDE.md` and `test/CLAUDE.md`.

### Schema module (`lib/glific/<ctx>/<entity>.ex`)

Mirror `Glific.Tags.Tag` — the cleanest reference implementation:

- `use Ecto.Schema` + `import Ecto.Changeset`
- Alias block (alphabetical), grouped `alias Glific.{...}`
- `@required_fields` and `@optional_fields` as module attributes (lists of atoms)
- `@type t() :: %__MODULE__{...}` listing **every** field, including assocs as
  `Assoc.t() | Ecto.Association.NotLoaded.t() | nil`
- `schema "<table>" do ... timestamps(type: :utc_datetime) end`
- `@spec changeset(t(), map()) :: Ecto.Changeset.t()` that `cast`s, `validate_required`s, adds
  `foreign_key_constraint/2` for each FK, and **scopes uniqueness by org**:
  `unique_constraint([:field, :organization_id])`
- Every entity belongs to an `Organization` (`belongs_to :organization, Organization`).

### Context module (`lib/glific/<ctx>.ex`)

Mirror `Glific.Tags`. The context is the **only** public boundary — schemas are never called
directly from the web layer. Use the `Repo` helper functions instead of hand-writing queries:

| Function                               | Naming contract                                                                |
| -------------------------------------- | ------------------------------------------------------------------------------ |
| `list_<entities>(args)`                | `Repo.list_filter(args, Entity, &Repo.opts_with_label/2, &Repo.filter_with/2)` |
| `count_<entities>(args)`               | `Repo.count_filter(args, Entity, &Repo.filter_with/2)`                         |
| `get_<entity>!(id)`                    | raises (`Repo.get!`)                                                           |
| `fetch_<entity>(id)` / `fetch_by(...)` | returns `{:ok, e}` / `{:error, ["Resource not found"]}`                        |
| `create_<entity>(attrs)`               | `%Entity{} \|> Entity.changeset(attrs) \|> Repo.insert()`                      |
| `update_<entity>(e, attrs)`            | `... \|> Repo.update()`                                                        |
| `delete_<entity>(e)`                   | `Repo.delete(e)`                                                               |

`Repo.list_filter/5` and `Repo.filter_with/2` already understand the standard `%{filter: ..., opts: %{order, limit, offset}}` shape. Custom filters get a private `filter_with/2` clause that pattern-matches the extra keys and falls through to `super` — grep `defp filter_with` in any context (e.g. `Glific.Contacts`) for the pattern.

## Multi-tenancy — the most important invariant

- `Glific.Repo.prepare_query/3` **automatically** injects `WHERE organization_id = ?` into
  almost every query, reading the id from the process dictionary (`Repo.get_organization_id/0`).
- Org context is set per-process: `Repo.put_organization_id(org_id)` (done in the Plug pipeline
  for web requests, in `DataCase`/`ConnCase` for tests, and **manually inside every Oban worker**).
- To run a genuinely cross-org query, pass `skip_organization_id: true` as a repo opt — do this
  rarely and deliberately (SaaS/admin/cron paths only).
- **In Oban workers you must restore tenant context at the top of `perform/1`** — the job runs in
  a fresh process with no org context, and forgetting this is the #1 source of "works in dev,
  leaks/empties in prod" bugs. Use `Repo.put_process_state(org_id)`, which sets the org id _and_
  the org's root user; `Repo.put_organization_id(org_id)` sets only the org id, so reach for it
  only when the worker genuinely has no current-user needs. A worker that queries `RepoReplica`
  must set the state on that repo as well — see `BigQuery.BigQueryWorker`. Cron fan-out is the
  exception: `Partners.perform_all/4` already calls `put_process_state/1` per org, so branches of
  `Jobs.MinuteWorker` don't repeat it.

## Oban workers (background jobs)

```elixir
use Oban.Worker, queue: :queue_name, max_attempts: N   # priority: optional
@impl Oban.Worker
def perform(%Oban.Job{args: %{"organization_id" => org_id} = args}) do
  Repo.put_process_state(org_id)        # MANDATORY — restore tenant context
  ...
  :ok                                    # | {:error, reason} | {:snooze, seconds}
end
```

- Args are serialized to JSON, so they come back **string-keyed** and atoms become strings
  (`Enum.map(roles, &String.to_existing_atom/1)` — note `to_existing_atom` to avoid atom-table
  exhaustion).
- Queues are declared in `config/config.exs` (`gupshup`, `bigquery`, `crontab`, `default`,
  `dialogflow`, `gcs`, `webhook`, `broadcast`, `wa_group`, `purge`, …). Adding a queue means
  adding it to config, not just the worker.
- Scheduled work hangs off `Glific.Jobs.MinuteWorker` (the crontab fan-out) — most periodic jobs
  add a clause there rather than registering a new cron entry.
- Rate-limited BSP sends use `ExRated.check_rate/3`; dynamic behavior uses per-org feature
  flags via `Glific.Flags` (backed by `FunWithFlags`).
- **AppSignal Check-in (heartbeat monitoring)**: Wrap critical cron branches with
  `Appsignal.CheckIn.cron("name", fn -> ... end)`. If the server is down when the scheduled
  window fires, AppSignal detects the missing start+finish heartbeat and alerts. See
  `MinuteWorker` stats branch (`"glific_stats_hourly"`) as the canonical example.

## Error handling & logging

- Use `with ... <- ... do ... end` (+ optional `else`) for multi-step flows. Let the happy
  path read top-to-bottom; handle failures in `else`.
- **Logging exceptions: always `Glific.log_exception/1`.** For recoverable errors use
  `Glific.log_error/2`. **Never call `Appsignal.send_error`/`Appsignal.error` directly** — the
  wrappers centralize Logger + AppSignal and suppress known-benign beneficiary errors
  (`ignore_error?/1`).
- **Don't double-log.** `Glific.log_exception`/`Glific.log_error` already write to Logger _and_
  AppSignal, so do **not** add a separate `Logger.warning/error` next to them for the same event —
  it's redundant. Put any extra context into the AppSignal tags instead. A standalone `Logger`
  call is only for events you are _not_ also reporting to AppSignal.
- Bang functions raise; non-bang return tagged tuples. Don't mix the two contracts in one fn.

- **Start every background task through `Glific.Task.Supervisor`, never `Task` or
  `Task.Supervisor` directly.** A spawned process starts with empty Logger metadata, so its logs
  and crash report lose `org_id`/`user_id`/`request_id`; the wrapper copies the caller's metadata
  in. Use `start_child/1` (fire-and-forget), `async/1` (linked, awaited), `async_nolink/1`,
  `async_stream/3` or `async_stream_nolink/3`; pass `supervisor:` to the stream functions to run
  under another supervisor (e.g. `Glific.Broadcast.Supervisor`). It copies **only Logger
  metadata** — a task that queries the DB still calls `Repo.put_process_state/1` itself. The
  `GlificCredo.Checks.SupervisedTask` Credo check enforces this; the one exception is a task that
  must use the console's IO (`IO.gets`/`IO.puts` from IEx), since supervised tasks don't inherit
  the caller's group leader — disable the check on that line with a comment saying why.

- **Never `inspect/1` a `%Tesla.Env{}` (or any value that may hold one) into a log/error
  string — use `Glific.SafeLog.safe_inspect/1` instead.** A Tesla.Env's `__client__` carries the
  middleware chain, including live `Authorization: Bearer …` tokens; plain `inspect` leaks them
  into logs. `safe_inspect/1` strips `__client__` and passes everything else through unchanged.
  This applies to BSP/provider HTTP error paths (e.g. Gupshup partner API responses) where the
  error term is the raw `{:ok|:error, Tesla.Env}` tuple.

## Caching (Cachex, bucket `:glific_cache`)

- Org-scoped key: `{organization_id, key}`. Global key: `{:global, key}`.
- API: `Glific.Caches.set/4`, `get/3`, `fetch/3` (fetch takes a fallback fn for cache-miss).
- Default TTL 24h. Invalidate via the reload-key pattern (`{org_id, :cache_reload_key}`).
- `set`/`remove` are copied to the other nodes of the cluster by `Glific.Caches.Replicator`;
  `put_global` stays node-local. Never call `Cachex` directly — a write that skips
  `Glific.Caches` leaves the other nodes stale.
- Organization config is heavily cached — after changing partner/org data, expect to
  `Partners.fill_cache/1` (tests do this in setup).

## Feature flags (`Glific.Flags`, backed by `FunWithFlags`)

- **Don't call `FunWithFlags.enabled?/2` directly, and don't write a new per-flag
  `get_x_enabled/1`/`set_x_enabled/1` wrapper either** — for a plain single-flag check, call
  the generic `Glific.Flags.get_flag_enabled(flag, organization)` /
  `set_flag_enabled(organization, flag)` inline at the call site instead. See
  `high_trigger_tps_enabled`, `glific_ai_enabled`, `template_v2_enabled` in
  `Partners.get_org_services_by_id/1` and the `set_flag_enabled` calls in the `Flags.set_*`
  pipeline inside `Partners.fill_cache/1` (both in `lib/glific/partners.ex`) for the pattern.
  Only write a dedicated per-flag function when there's real extra logic beyond the flag check
  itself (e.g.
  `get_whatsapp_forms_enabled?/1` also checks `Glific.trusted_env?/2`, `auto_translation_enabled`
  OR's two separate flags together) — a wrapper that does nothing but forward to
  `get_flag_enabled`/`set_flag_enabled` is redundant and should be removed/inlined.

## Webhook framework (`flows/webhooks/`)

A typed, instrumented framework wraps all flow-webhook nodes. Two directories:

- **`flows/webhooks/core/`** — infrastructure (never touch for a new webhook):
  `Behaviour`, `Dispatcher`, `Instrumentation`, `Registry`, `Sync`/`Async` macros, `Errors`
- **`flows/webhooks/implementations/`** — per-webhook domain modules (one module per node)

### Adding a new sync webhook

```elixir
defmodule Glific.Flows.Webhooks.MyWebhook do
  use Glific.Flows.Webhooks.Sync, name: "my_webhook"

  @impl true
  def call(fields, _ctx) do
    # return {:ok, map} or {:error, "reason"}
  end
end
```

Register it in `Registry` and add a delegation clause in `CommonWebhook`. The framework
wires AppSignal telemetry (count + latency), `WebhookLog` management, and structured error
reporting automatically — do **not** add those concerns to the implementation module.

Use `Glific.Flows.Webhooks.Async` instead of `Sync` for webhooks that park the flow
(e.g. Kaapi speech-to-text) and implement `handle_resume/2` as well.

### Webhook log security

Request headers are automatically scrubbed by `Glific.Flows.Webhook.HeaderRedactor` before
being persisted to `webhook_logs` — credentials (Authorization, X-Api-Key, etc.) are
redacted. Do not special-case credential fields in individual webhook modules.

## Large subsystems — read before touching

These are old, dense, and pattern-divergent. Read the subtree and nearby tests **before**
editing or "cleaning up":

- `flows/` (~40 modules) — the flow execution engine (FlowContext, actions, nodes, broadcast).
  State machine; small changes have wide blast radius. Webhook nodes now go through
  `flows/webhooks/core/Dispatcher` — see the Webhook framework section above.
- `providers/` (25 modules) — BSP integrations (Gupshup, Gupshup Enterprise, Maytapi). Outbound
  message sending, webhooks, workers. Tesla-based HTTP; mocked with `Tesla.Mock` in tests.
- `third_party/` — BigQuery, Dialogflow, GCS, Gemini, Sheets, Kaapi, etc.
- `partners.ex` / `partners/` — organizations, providers, credentials, billing. Central to
  multi-tenancy and caching.

## When standardizing / cleaning up (this is a goal of these agents)

Glific predates several of its own conventions, so you will find drift. Safe, mechanical
standardizations: adding missing `@spec`/`@moduledoc`/`@doc`, aligning the alias/import order
from the root `CLAUDE.md`, replacing direct `Appsignal` calls with `Glific.log_*`, converting
nested `case` into `with`, scoping unique constraints by org. **Behavior-changing** cleanups
(query semantics, changeset validations, deletion of "dead" code that may be called via
GraphQL/Oban/flows) require running the full test suite and, when ambiguous, asking first.
Always confirm a symbol is truly unused across `lib/`, `test/`, `assets/gql/`, seeds, and flow
definitions before deleting it.
