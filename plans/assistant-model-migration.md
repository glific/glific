# Assistant model migration — plan

Issue #6263 · Parent #6259 · Default model: #6294 · Deprecation fields AC from #6262

## 1. Facts the design rests on

| Fact | Where |
|---|---|
| Live pointer is `assistants.active_config_version_id`; flow calls send that version's `kaapi_version_number` | `Flows.Webhooks.Kaapi.lookup_kaapi_config/2` |
| So rollback = repoint in Glific. No Kaapi call | — |
| Inserting with `bump_type: :major` gets the next major number from the DB trigger | `Assistants.promote_draft_to_major/2` |
| Kaapi config version is created after the Glific row (`:in_progress` → `:ready` + `kaapi_version_number`, or `:failed`) | `Assistants.create_kaapi_config_version/3` |
| `gpt-6-luna` exists in Kaapi: `config` = `effort` (none…max, default medium) + `summary`. No `temperature` | kaapi-backend `alembic/versions/090_seed_current_generation_model_configs.py` |
| With no tunable left, Glific fills `effort: "low"` | `Kaapi.put_default_tunable_param/3` |
| `status` is the Kaapi lifecycle `[:in_progress, :ready, :failed]`; `set_live_version` needs `:ready` | `Enums.Constants`, `Assistants.validate_version_ready/1` |
| Sheets writes go through one org's `google_sheets` credential | `Sheets.GoogleSheets.insert_row/3` |

Decisions: active = has a live version · drop `temperature` · no Golden Q&A · PII comms done · no rollback window.

## 2. Design

### Per assistant (one Kaapi call, no long transaction)

1. Skip (reported) if: live model ≠ source and PII present, any version `:in_progress`, `kaapi_uuid` nil, live KB version not `:completed`.
2. Insert copy of live version: `bump_type: :major`, `model: target`, settings filtered to keys in target's Kaapi `config`,
   `input_guardrails` + `%{"type" => "pii_remover"}` if absent, same KB link, prompt/output guardrails unchanged,
   `description: "Model change: <source> → <target>"`, status `:in_progress`.
   Assistants already off the source model but missing PII get the same copy with model unchanged.
3. `Kaapi.create_config_version/3`. Fail → row `:failed` with reason, live untouched, next assistant.
4. Success → `:ready` + `kaapi_version_number`, repoint `active_config_version_id` under advisory lock on assistant id. `last_evaluation_run_id` → nil.
5. Stamp `deprecated_at` + `deprecation_reason` on every version of the assistant on source model, drafts included, where `deprecated_at IS NULL`.

### Per organization

- Before: assistants, versions, non-null live pointers.
- After: assistants same, versions = before + created, live pointers same, none of this run's assistants live on source.
- Mismatch → roll this org back from the run's in-memory results, report, next org.

### Run (IEx)

```elixir
alias Glific.Scripts.MigrateAssistantModel, as: M
plan = M.plan("gpt-4o", "gpt-6-luna", reason: "gpt-4o shutdown 2027-01-14", org_ids: [12])  # read-only
M.summary(plan)                                   # orgs / assistants / versions, skips with reason
M.apply(plan, sheet_url: url, sheet_org_id: 1)    # refuses if live state drifted since plan
M.rollback(sheet_url, sheet_org_id: 1, org_ids: [12])                    # org
M.rollback(sheet_url, sheet_org_id: 1, org_ids: [12], assistant_ids: [7]) # assistant
M.verify()                                        # live versions on gpt-4* or without PII, per org (expect [])
```

`org_ids: :all` for full run. Re-run safe: migrated assistants skip, stamps only where null.

### Rollback (from the sheet)

Read rows with `dry_run = false` and `status = migrated` (`GoogleSheets.read_sheet_data/2`), filter by org/assistant.
Per row: if live is still `to_version_id`, repoint to `from_version_id` and clear stamps matching the row's
`deprecation_reason`; otherwise skip and report (someone changed live since). New version stays in history.
Sheet is the rollback record: share edit access narrowly, don't edit rows.

### Sheet row (append per assistant)

`run_at | dry_run | org_id | org | assistant_id | assistant | from_version_id | from_version | to_version_id | to_version | from_model | to_model | pii_added | dropped_settings | deprecation_reason | status | reason`

## 3. PRs

| PR | Contents | Depends |
|---|---|---|
| 1 | Deprecation fields, prompt generator → `gpt-6-luna` | #6294 merged |
| 2 | `Glific.Scripts.MigrateAssistantModel` + `Assistants.copy_live_version/2` | PR 1 |

Then: staging run → pilot org → `gpt-4o` all orgs → `gpt-4o-mini`, `gpt-4.1*` runs → `verify/0` posted on issue.

### PR 1 — fields

- Migration `<ts>_add_deprecation_to_assistant_config_versions.exs`: `deprecated_at :utc_datetime_usec`, `deprecation_reason :text`. Both nullable, no backfill.
- `AssistantConfigVersion`: fields, `@type`, `@optional_fields`.
- `lib/glific/prompt_generator.ex:363`: `model: "gpt-6-luna"`, drop `temperature: 0.7` (Kaapi fills `effort`).
- Tests: changeset casts new fields; prompt generator payload.

### PR 2 — script

- `Assistants.copy_live_version(assistant_id, %{model:, deprecation_reason:, description:})` → `{:ok, %{from:, to:, pii_added:, dropped_settings:}} | {:skip, reason} | {:error, reason}`. Reuses `build_config_version_changeset`, `create_kaapi_config_version`, `maybe_link_knowledge_base`.
- `Glific.Scripts.MigrateAssistantModel`: `plan/3`, `summary/1`, `apply/2`, `rollback/2`, `verify/0`. `reason` required. Per-org work under `Repo.put_process_state/1`; `skip_organization_id: true` only to list orgs. `sleep_ms` between Kaapi calls. Sheet failure → `Glific.log_error/2`, run continues.
- `@moduledoc` = runbook: next change needs only `source`, `target`, `reason`.
- Tests (Kaapi + Sheets via `Tesla.Mock`): copy with/without KB; PII added once; temperature dropped; Kaapi failure → `:failed`, live unchanged; each skip; dry run writes nothing; drift refuses; one assistant failing doesn't block others; reconcile mismatch rolls org back; re-run no-op; rollback from sheet rows restores pointer, clears only that reason's stamps, skips rows whose live changed, ignores dry-run rows.
- Review: live never repointed before Kaapi success; lock taken; no cross-org writes.

## 4. Hard-coded `gpt-4o` outside assistants

| Path | Action |
|---|---|
| `prompt_generator.ex` (via Kaapi) | PR 1 |
| `parse_via_chat_gpt.ex:38` default + `temperature: 0` | Exception: direct OpenAI, flows can set model/temperature. Breaks at gpt-4o shutdown 2027-01-14 |
| `chat_gpt.ex:160` `gpt-4o-2024-08-06` pin for `json_schema` | Exception, same deadline |
| Flow definitions with `"model": "gpt-4o"` | User data, not edited. `verify/0` reports count |

Per-call model override in the assistant call webhook isn't possible: Kaapi `LLMCallConfig` takes a saved
`id` + `version` XOR an inline blob.

## 5. Open

- `effort` for migrated assistants: Glific default `"low"`, or `"none"` (closest to gpt-4o latency)?
- `gpt-5`, `gpt-5-mini`, `gpt-5-nano` shut down 2026-12-11: run them first under this plan?
- Owner for `parse_via_chat_gpt` / `chat_gpt.ex` before 2027-01-14?
- Notify orgs whose flows set `"model": "gpt-4o"`?
- `sheet_org_id`: which production org holds the `google_sheets` credential?
- Pilot org?
- New target date (1 Dec 2026 passed)?
