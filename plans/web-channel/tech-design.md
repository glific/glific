# Omnichannel Messaging — Technical Design

**Status:** Draft for engineering review · **Last updated:** 2026-11-29 (aligned with `master` and `glific-web-channel` `main`)

> **Rendered version:** <https://claude.ai/code/artifact/381a0eea-5253-4748-987b-3780ecfe78fe>
> — same content with the diagrams rendered. This markdown is the canonical, version-controlled copy.
> The rendered copy predates the 2026-11-29 alignment.

**Companion docs** (detail this document summarises):

| Doc | Owns |
|---|---|
| [api-auth-design.md](./api-auth-design.md) | The auth design record and its security and scalability reviews, annotated with what shipped instead |
| [custom-ui-design.md](./custom-ui-design.md) | The Blocks envelope contract, built-in blocks, authoring model, cross-channel direction |
| [frontend-hosting-decision.md](./frontend-hosting-decision.md) | Provider comparison behind the Vercel choice, egress model, cost |
| [ngo-api-integration.md](./ngo-api-integration.md) | The proposal sent to partner orgs, corrected to the shipped contract |

**Shipped contracts and implementation notes** live next to the code and win over this document
where the two disagree:

| Where | Owns |
|---|---|
| `api.docs/glific_api/web-channel/` — the Bruno collection's Web Channel folder (#6192, #6194) | The NGO-facing contract: token claims, the signing secret, the socket, every event and error reason. It replaced `api.docs/includes/_web_channel.md` |
| [`plans/contact-identities-design.md`](../contact-identities-design.md) | `contact_identities`, nil-phone safety, NGO-token login and linking |
| [`plans/web-channel-optin-and-admin-send.md`](../web-channel-optin-and-admin-send.md) | Web opt-in and staff replies from the inbox |
| [`plans/web-channel-flows.md`](../web-channel-flows.md), [`plans/web-channel-send-messages.md`](../web-channel-send-messages.md), [`plans/web-channel-presigned-uploads.md`](../web-channel-presigned-uploads.md) | Phase 1 implementation plans |

**Research** (primary sources behind Parts 3 and 4):

| File | Covers |
|---|---|
| [research/telegram-rcs-integration.md](./research/telegram-rcs-integration.md) | Telegram Bot API 10.3 and RCS/RBM, with citations, exact limits, and 18 enumerated gaps. UNVERIFIED items marked |
| [research/web-channel-frontend-inventory.md](./research/web-channel-frontend-inventory.md) | What the widget repo contains today — stack, components, theming substrate, tests |
| [research/glific-infra-inventory.md](./research/glific-infra-inventory.md) | AppSignal, telemetry, CI, Cypress, staging, clustering, pool sizes |

---

# Part 1 — Summary

Glific is a WhatsApp product. This describes the work that makes it **channel-plural** — one contact reachable over WhatsApp, a browser, and later Telegram, through one inbox, one flow engine and one `messages` table — and specifies the web channel, the first channel built on that foundation.

### Status markers

This design spans shipped code and intended work, so every non-obvious claim is marked: `[Today]` on `master`, in production · `[Prototype]` on the abandoned `web-channel-prototype` branch, working but never merged · `[Target]` agreed, not yet written · `[Risk]` a known hazard.

**Phase 1 has shipped, and most of Phase 2's foundation with it.** This document was written before
any of it existed, and has been revised as each piece landed rather than rewritten.

Phase 1 (epic #5659), on `master` by 2026-09-29:

| | PR |
|---|---|
| `web_channel_enabled` per-org feature flag | #5666 |
| `messages.channel`, `flow_contexts.channel`, `flows.channels`, `message_broadcasts.channel` | #5709 |
| Per-org branding at a runtime endpoint | #5675, #5772 |
| OTP login over WhatsApp, JWT, renewal | #5710 |
| Text, audio, image, file and location both ways | #5714 |
| Staff reply from the inbox | #5717 |
| Brand colours, business profile, the organisation's own on/off switch | #5772 |
| Flows reply on the web channel | #5775 |
| Rate limiting across the API and the web channel | #5797 |

Phase 2 (epic #5702), on `master` by 2026-11-29:

| | PR |
|---|---|
| Start a contact flow on a chosen channel (`startContactFlow(channel:)`) | #5780 |
| `flows.channel` — authored, immutable, with a blocking publish gate for WhatsApp-only nodes | #5781 |
| Rate-limit budgets renamed; per-second authenticated budget | #5814 |
| Contact identities: nil-phone safety, `contact_identities`, nullable `contacts.phone`, NGO-token login, inbox and search | #5842, #5849, #5864, #5878 |
| One signing secret per organisation verifies every web-channel token | #5909 |
| Web opt-in recorded on the web identity, required to send on web; consent and session state dual-written to identities, then backfilled | #5913, #6061 |
| Keywords match only on their flow's channel; default flows are WhatsApp-only | #6107 |
| Web channel socket and template docs in the Bruno collection | #6194 |
| Web login and flow-stop history; per-channel terminate and clear | #6217 |
| A 48-hour token and a 7-day session | #6239 |
| A trigger cannot start a web flow | #6240 |
| Web channel product metrics in AppSignal | #6258 |

And in `glific-web-channel`: the `web_channel:conversation` join (#13), the consent checkbox sent
with `verify-otp` (#17), readable brand colours and a growing composer (#18), the WhatsApp-style
composer (#19), `?text=` and `?start=` chat links (#20), QA fixes — status ticks, list replies,
voice-note review (#21) — and PostHog and Sentry (#22).

A `[Prototype]` chip now means *the prototype branch had this and `master` does not* — what remains
is the capability registry, the `:blocks` enum values and custom nodes in general (#5704), and
`channel_message_id` idempotency.

### The three claims this document makes

| Claim | Evidence |
|---|---|
| **Adding a channel should cost one parser, one adapter, one dispatch clause.** | The *ingest* seam already delivers this — every provider converges on `Communications.Message.receive_message/2` today. |
| **It does not cost that today, and we can name why.** | The *dispatch* seam doesn't exist. Send routing resolves one handler per *organisation*, so the web channel got a parallel context plus a bypass clause. Channel #3 would add a third. |
| **The web channel is the proof, and Telegram is the test.** | Telegram fits the model once `contact_identities` and `dispatch` exist. RCS does not fit, for reasons that are architectural rather than modular — §3. |

> **The one-sentence version**
>
> The web channel proved the **ingest seam works** and the **dispatch seam doesn't** — and building dispatch properly is the difference between the next channel taking a fortnight and taking a quarter.

### What is being built now

- **The web channel** — an NGO-branded browser chat, for people who have no phone of their own: students on a school's shared device, or on a parent's handset. It reuses Glific's contacts, messages and flows unchanged.
- **The omnichannel foundation underneath it** — a channel discriminator on the message, a per-channel identity model, flows that declare the channel they run on, and later a capability registry.
- **Not** a second backend, not message bridging between channels, not WhatsApp Groups (a separate domain — §2.2), and not the embeddable third-party widget, which is deferred (§4.1).

---

# Part 2 — Omnichannel design

*What makes Glific channel-plural, and what each additional channel costs.*

## 2.1 Seams: what adding a channel costs

**A channel is not a subsystem. It is two functions plugged into two seams.** Everything else — the flow engine, the staff inbox, the message store, reporting — is shared and untouched.

```mermaid
flowchart TB
  subgraph SEND["S E N D  ·  fan out"]
    S1["Messages.create_and_send_message"]:::mod
    S2["create_message · stamps channel"]:::mod
    DISPATCH{{"DISPATCH SEAM<br/>route on message.channel<br/>DOES NOT EXIST YET"}}:::gap
    A1["WhatsApp adapter<br/>Oban → HTTP → status webhook<br/>async, store-and-forward"]:::mod
    A2["Web adapter<br/>presence gate → socket broadcast<br/>sync, no retry"]:::mod
    A3["Telegram adapter<br/>later"]:::later
  end
  subgraph RECV["R E C E I V E  ·  fan in"]
    P1["WhatsApp parser"]:::mod
    P2["Web parser"]:::mod
    P3["Telegram parser<br/>later"]:::later
    INGEST{{"INGEST SEAM<br/>resolve contact · dedup<br/>create_message · publish<br/>ALREADY WORKS"}}:::seam
  end
  MSG[("messages · channel")]:::db
  FLOW["Flow engine<br/>replies on the originating channel"]:::mod
  INBOX[["Staff inbox · Absinthe subscriptions"]]:::sink
  S1 --> S2 --> DISPATCH
  DISPATCH -->|"whatsapp"| A1
  DISPATCH -->|"web"| A2
  DISPATCH -.->|"telegram"| A3
  S2 --> MSG
  P1 --> INGEST
  P2 --> INGEST
  P3 -.-> INGEST
  INGEST --> MSG
  INGEST --> FLOW
  INGEST -.-> INBOX
  FLOW --> S1
  classDef seam fill:#d3f9d8,stroke:#2b8a3e,stroke-width:2px,color:#1a4d24
  classDef gap fill:#ffe3e3,stroke:#c92a2a,stroke-width:2px,color:#7d1a1a
  classDef mod fill:#e8f0ea,stroke:#0b7a45,color:#073f24
  classDef db fill:#ffe8cc,stroke:#e8590c,stroke-width:2px,color:#5c2000
  classDef sink fill:#e7f5ff,stroke:#1971c2,color:#0b4a8b
  classDef later fill:#f1f3f5,stroke:#adb5bd,stroke-dasharray:4,color:#495057
```

### The ingest seam already works `[Today]`

Every inbound provider converges on one provider-agnostic function. The Gupshup controller is three lines, and the shape is exactly right (`lib/glific_web/providers/gupshup/controllers/message_controller.ex:30`):

```elixir
params
|> Gupshup.Message.receive_text()                                    # channel-specific
|> update_message_params(%{organization_id: conn.assigns[:organization_id]})
|> Communications.Message.receive_message()                          # channel-agnostic
```

Gupshup Enterprise and Maytapi follow the same pattern. What it still needs is a `channel` stamped on the normalised params. Contact resolution is no longer phone-only `[Today]`: every lookup goes through `Contacts.fetch_by_identity(channel, identifier)` (#5842, #5864), so a new channel's parser names an identifier, not a phone.

**Per-organisation routing is already solved too**, and this is the most underrated asset in the codebase. `GlificWeb.Plugs.SubdomainPlug` resolves the org from the Host header before any provider code runs, so a new channel's webhook at `https://.glific.com/` arrives with `organization_id` populated. No per-bot lookup table, no path tokens, no tenant resolution to write.

### The dispatch seam does not exist `[Today]`

`Communications.Message.send_message/2` resolves the handler from the *organisation*, then picks the function by message *type* (`lib/glific/communications/message.ex:60`):

```elixir
apply(
  Communications.provider_handler(message.organization_id),  # org → module
  @type_to_token[message.type],                              # type → function
  [message, attrs]
)
```

There is no channel dimension in that call. `provider_handler/1` reads a single `services["bsp"]` from a single `organizations.bsp_id` foreign key, so "this message goes to the browser, that one to WhatsApp, same org" is inexpressible.

> **The evidence, and the cost of not fixing it**
>
> The web channel did not get a dispatch clause. It got a **parallel context**, `Glific.Communications.WebMessage`, plus a bypass wedged into a function named after HSM messages:
>
> ```elixir
> defp check_for_hsm_message(%{channel: "web"} = attrs, _contact),
>   do: send_web_channel_message(attrs)
> ```
>
> The reason is `Contacts.can_send_message_to?/3` — WhatsApp's 24-hour session window and template rules — which sits *in front of* the channel abstraction rather than behind it. Every non-WhatsApp channel must route around it. **Channel #2 cost one bypass; channel #3 costs the third.**

### What a channel costs once dispatch exists `[Target]`

| You write | Roughly | You do not touch |
|---|---|---|
| Inbound parser — provider payload → normalised params | 1 module | The `messages` schema — `channel` gains one enum value, not a column |
| Outbound adapter implementing `MessageBehaviour` | 1 module | The `contacts` schema — identities are their own table |
| Dispatch clause routing that channel | ~3 lines | The flow engine or flow editor |
| Capability declarations | ~1 line each | The staff inbox — it reads `messages` |
| Identity namespace — a row type, no schema change | 1 row type | BigQuery — it emits the `channel` string |
| Ingress — a webhook route or a socket | 1 route | Tenant resolution — `SubdomainPlug` already does it |

***One caveat on "no migration".** A new channel needs one `ALTER TYPE message_channel_enum ADD VALUE` (§2.2), and a channel introducing genuinely new *message types* — RCS rich cards, carousels — needs a second on `message_type_enum`. Both are catalog-only and sub-millisecond. What stays untouched is the shape of the schema: no new column, no new table, no backfill.*

## 2.2 Design decisions

### The channel lives on the message, not the contact

A contact is a *human*; a channel is a *route*. The same person may be reachable three ways at once, so a channel field on the contact would have to be a set — and even then it could not say which route a particular message took. On the message, every row is self-describing, which is what both the flow engine and the staff inbox need in order to reply correctly.

### The channel column is a Postgres enum, not a varchar

`messages.channel` and `flow_contexts.channel` are `message_channel_enum` — written and in review on `add-channel-columns`, superseding the prototype's varchar. The decision was reopened on the concern that a string discriminator would be expensive to join on once a chatty web channel multiplies message volume. Neither half of that turned out to be where the cost is, and the reasons are worth recording because they will be asked again for Telegram.

**`channel` is not a join key.** There is exactly one SQL reference to it in the whole prototype — `where([m], m.contact_id == ^contact_id and m.channel == ^channel)` in `Messages.list_conversation_messages/3`. Everything else that reads a channel pattern-matches an already-loaded struct. `Conversations`, the inbox pagination path, never mentions it, and `message_filter` has no channel field. It is a one-shot equality predicate inside a lookup already scoped by `contact_id`, so no type choice can make a join cheaper — there is no join.

**Nor is it a storage decision.** Measured on a synthetic 5M-row table replicating the `messages` column layout, on PG 15:

| | tuple bytes | heap, 5M rows | `(contact_id, channel)` index | 2000 point lookups |
|---|---|---|---|---|
| varchar | +9 raw | 1509 MB (+37) | 36 MB | 4.65 ms |
| PG enum | +4 raw | 1509 MB (+37) | 36 MB | 4.73 ms |
| smallint | +2 raw | 1472 MB (+0) | 36 MB | 4.65 ms |

varchar and enum are **identical on disk** — row alignment absorbs the five-byte difference — and all three index sizes are byte-identical because B-tree item alignment absorbs it there too. Lookup times are indistinguishable at ~2.3 µs.

**So it is a schema-hygiene decision, and on hygiene the enum wins.** `messages` already carries four enum-typed columns — `type`, `flow`, `status`, `bsp_status` — and the schema has 20 enum types across 26 `defenum`s. A bare varchar discriminator would be the outlier. More concretely, the enum enforces the domain in the database, which a changeset `validate_inclusion` cannot: nothing otherwise stops an Oban worker, a backfill script or a `Repo.update_all` writing `"Web"` or `"whatsap"`.

**The tradeoff accepted.** Enum values are permanent — Postgres cannot drop or rename one — so a speculative channel shipped and then abandoned is permanent schema debt. That is the same reasoning applied to `:blocks` elsewhere in this design, and it is why only `:whatsapp` and `:web` ship: the prototype's `:telegram, :rcs, :sms, :fb_messenger, :instagram` must not. In exchange, every later channel costs a one-line migration instead of a one-line constant.

*Two rejected alternatives.* `smallint` saves ~78 MB on 10M rows against a ~3 GB table and costs readability in `psql` and in the BigQuery export — not a trade worth making for 2.5%. A lookup table with an FK introduces exactly the join the original concern was trying to avoid, for a two-value domain.

*A stale comment corrected along the way:* `20260812154401_add_blocks_to_message_type_enum.exs` says `ALTER TYPE ... ADD VALUE` "cannot run inside the migration's default transaction". That was true before PG 12. On PG 15 the statement commits fine inside a transaction; what is still forbidden is *using* the new value in that same transaction — so `@disable_ddl_transaction true` remains correct for any migration that writes the value it just added, and unnecessary otherwise.

> **Where the volume cost actually is.** The concern behind the question is real, it is just not about this column. Every message insert fires `message_before_insert_callback`, which does `UPDATE contacts SET last_communication_at, last_message_number ... WHERE id = NEW.contact_id`. A chatty conversation serialises on that contact's row lock and produces one dead `contacts` tuple per message. That is the write-path ceiling for a high-volume web channel, it is entirely type-independent, and it compounds the `message_number` question settled below.

### The message counter stays shared across channels

`messages.message_number` and `contacts.last_message_number` are a per-contact counter assigned by `message_before_insert_callback` (`structure.sql:370`), keyed on **`contact_id` alone** — no channel, no profile — and incremented by inbound and outbound alike. It is hand-rolled rather than a sequence: gapless and 1-based only because the read-then-write is serialised by the row lock the `UPDATE contacts` takes. `[Target]`: **it stays shared.** The channel-filtered read is fixed instead — #5708.

**Nothing needs it per channel.** Sorted by what each consumer actually requires:

| Requires | Consumer |
|---|---|
| **Gapless** | `Erase.clean_message_for_contact/4` (`erase.ex:265-325`) uses `last - first` as a *row count* and prunes `message_number < last - 250` |
| **1-based** | `Contacts.new_contact?/1` (`contacts.ex:496`), and a duplicate of the same test off the message struct at `taggers/status.ex:13`, which gates new-contact tagging |
| **As a cursor** | `Conversations.add_special_offset/4`, and the staff frontend |
| Monotonic only | Collection-count badges, the search tiebreak, `tickets.message_number` pointers, both GraphQL output fields |

Every one of these needs per-contact monotonicity, which it already has. **BigQuery does not consume it at all** — `message_schema/0` has no such column, dedup runs on `bq_uuid` and the sync watermark is the primary key — so the coupling that would have been hardest to unpick does not exist.

**The defect is the read, not the counter.** Reading a conversation is a two-stage query with no `LIMIT` in either stage: a numeric window selects ids, and filters are applied to the result afterwards. A channel filter therefore cannot widen the search, only subtract from a page chosen without it. This already bit once — the commented-out `include_labels` filter at `messages.ex:1074-1078` was resolved by deleting the filter, which is not available for channel. The fix is keyset pagination on `(contact_id, channel, message_number)` with a real `LIMIT`: one concurrent index, **no backfill**, reversible, write path untouched, and it repairs the identical latent bug in the WhatsApp Groups inbox for free. The prototype's widget path already does exactly this and is the working reference.

> **The cost that makes this a coordinated change, not a backend refactor.** `message_number` is an *addressable coordinate* in the staff UI, not an internal detail: `ChatMessages.tsx` derives the paging `offset` from it (`:638`), derives `limit` from it (`:673`), uses the first message's number as a limit when jumping to a search hit (`:545`), and builds scroll anchors as `#search{messageNumber}` DOM ids. The offset contract is real and honoured, so backend and frontend must ship together.

**Two alternatives rejected.** A *second per-channel counter* needs `message_number` recomputed per channel across ~10M rows — a full-table `UPDATE` rewriting every tuple, the same cost ruled out for the `channel` column itself — and makes the write path strictly worse by adding a second `UPDATE contacts` per insert. *Re-keying the existing counter to (contact, channel)* looks cheapest and is the most dangerous: `message_number` remains one column, so two channels' numbers interleave, every existing row needs renumbering, and `Erase` would then delete `message_number < last_whatsapp - 250` and **destroy the entire web history** of any contact with more WhatsApp traffic. Irreversible once renumbered.

**WhatsApp Groups is not a precedent to copy here.** It solved this by cloning — a separate `wa_messages` table with its own counter and trigger — which is the architecture the web channel already rejected, and it had no backfill because the table was new. Tellingly, WA *search* declined the counter: `searches.ex:584-585` orders by `inserted_at, id` with a real limit and offset. Someone already reached for keyset ordering the moment they needed a filter alongside pagination.

*Recorded because it is easy to miss and unrelated to channels:* the counter is **not stable over a contact's lifetime**. `Messages.reset_contact_fields/1` sets `last_message_number: 0` on the `clear_messages` path, restarting at 1 while leaving `first_message_number` untouched, so a `tickets.message_number` bookmark taken before a clear silently repoints. Noted on #5708, worth its own ticket.

### A flow declares its channel when it is created

`flows.channel` is a single value, chosen by the author in the create-flow dialog and **fixed for the life of the flow** `[Today]` #5781 (UI: glific-frontend#4182). `Flow.validate_channel_unchanged/1` refuses a change on a persisted flow, and the channel survives copy, export and import — without that, a web flow would round-trip into a WhatsApp one and skip the publish gate below.

**The publish gate.** Publishing walks every node through `Glific.Flows.Channels`, which hands each one to the module that owns that channel's refusals — today only `Glific.Flows.Channels.Web`. A web flow carrying WhatsApp-only work is refused: HSM templates, `set_wa_group_field`, the group-poll webhook, splitting by collection, or entering a WhatsApp sub-flow. These errors carry `blocking: true` and stop the publish; every other validation error stays advisory. `publish_flow_error` gained `category`, `blocking` and `node_uuid` so the editor can point at the offending node. A channel with no module refuses nothing, so the enum can grow ahead of its rules.

**This reverses an earlier revision of this document, which had the value derived from the definition on every save.** Two things decided it. The flow editor filters its node panel by channel, so the channel has to be known *before* there are any nodes to derive it from. And product asked for the channel to be something an author picks and can see on the flow, rather than a property they infer from which nodes they happened to use — a flow that is "for the web channel" is how the people building them already think about it.

**It cannot change afterwards.** A flow with nodes already in it would, on a change, be left holding nodes the new channel cannot render; triggers pointing at it would silently repoint to a channel they were never checked against; and contexts already running carry the old value in `flow_contexts.channel` regardless. Running the same journey on both channels is two flows, which is also what the node palette implies — it can only offer one channel's nodes at a time.

**The migration default is `whatsapp`**, which is what every existing flow demonstrably is. There is no backfill to do and no decision to ask of any existing author.

The cost of authoring rather than deriving, recorded because it is real: a cautious author will create a WhatsApp flow where an omnichannel one would have served, and nothing detects that. Deriving would have caught it, at the price of an editor that cannot filter its own palette.

### A trigger cannot start a web-only flow

Triggers are scheduled, *outbound-initiated* flow starts against a collection. On WhatsApp, initiating outside the 24-hour session window requires an approved HSM template — `Contacts.can_send_message_to?/2` rejects any non-template send when `bsp_status` has left the session states, and an hourly cron demotes every contact idle for 24 hours. The web channel has no equivalent: a browser contact is reachable only while their widget session is open, and there is no template concept to fall back on. A trigger on a web-only flow is therefore not merely degraded, it is meaningless.

**What would happen without a check is worse than "it sends over WhatsApp instead."** `FlowContext.seed_context/4` defaults `channel` to `"whatsapp"`, and group broadcasts still run as WhatsApp. So the flow runs *as WhatsApp*, every contact in the collection hits the session wall, and each one gets a warning notification and a `reset_all_contexts`. One trigger fire on a 5,000-contact collection is 5,000 notifications and 5,000 aborted contexts, with nothing surfaced to the trigger's author.

**Shipped: refused at creation, not at fire time** `[Today]` #6240 (UI: glific-frontend#4232).

- **At creation and on a flow change, refuse it.** `Triggers.create_trigger/1` and `update_trigger/2` look the flow up from the input attrs, scoped to the trigger's organisation, *before* building the changeset (`validate_flow/3`), and return *"Triggers cannot start a web flow, …"*. The trigger form no longer lists web flows. Because `flows.channel` is fixed, a flow cannot become web-only under a trigger that was valid when it was made. The same lookup closed an older gap: the changeset's `foreign_key_constraint` checked that a flow existed, not that it was the trigger's organisation's.
- **At fire time, nothing changes.** The earlier design also had `Triggers.do_start_flow/1` skip and notify for triggers that predate the check. That was dropped: the web channel had no production traffic when the creation check shipped, so a read-only audit query run before release (in #6240) covers the only triggers that could predate it.

**The two hazards this section warned about were both handled.** `Triggers.update_next/1` calls `update_trigger/2` on every fire with a hard `{:ok, _} =` match, so the check is **skipped when `flow_id` is unchanged** — a schedule-only edit of a trigger already on a web flow still succeeds, and the scheduler's own update can never be refused. And `Resolvers.Triggers.update_trigger/3` now returns the real error instead of the hardcoded *"Trigger start_at should always be greater than current time"*.

`validate_trigger/1` — the advisory *"first message node is not an HSM template"* check behind `validateTrigger` — deliberately does **not** check for web flows: only the form calls it, and the form can no longer send one. It did get two fixes: it no longer crashes on an unpublished flow, and it is scoped by organisation.

### Every entry point states its channel; only a reply inherits one

A reply knows its channel because `flow_contexts.channel` was written from the message that started the flow. Anything that **initiates** has nothing to inherit, and silently becomes WhatsApp. The trigger above is one instance of a class with seven members. The rule: every initiating entry point takes an optional channel argument **defaulting to `whatsapp`**, so no existing caller changes behaviour and a web start becomes expressible at all. Where each one stands on `master`:

| Entry point | Names a flow? | Channel | Status |
|---|---|---|---|
| `startContactFlow` | yes | optional `channel` argument; an explicit `null` is treated as WhatsApp | `[Today]` #5780 |
| `startGroupFlow` | yes | none — runs as WhatsApp; `message_broadcasts.channel` exists but is not mapped | `[Target]` |
| Trigger | yes | refused for web flows instead (above) | `[Today]` #6240 |
| `start_session` node, contacts and collections | yes | inherits the running flow's channel for the flow's own contact, else WhatsApp | `[Today]` #5780 |
| `enter_flow` sub-flow | yes | `context.channel`; a web flow entering a WhatsApp flow is refused at publish | `[Today]` #5781 |
| Periodic / out-of-office / default | yes | WhatsApp only — never started by a web message | `[Today]` #6107 |
| Inbound keyword | yes | the message's; the keyword must belong to a flow on that channel | `[Today]` #6107 |
| Opt-in, new-contact and regex flows | yes | WhatsApp only | `[Today]` #6107 |
| Exotel inbound call | yes | telephony, left defaulted (#5705) | — |
| Group message **broadcast** | **no — a raw message** | none | out of scope |

**Keywords are per channel, and unique per organisation** `[Today]` #6107. The cached keyword map carries each flow's channel, and `Flows.published_keyword_flow_id/3` returns a flow only when its channel is the message's. So a WhatsApp flow's keyword typed in the widget starts nothing, and a WhatsApp message cannot start a web flow. `Flow.validate_keywords/2` still checks every flow in the organisation regardless of channel, so each keyword has exactly one flow and routing only decides whether that flow's channel matches. An unmatched web message waits for staff in the inbox. Two consequences worth knowing: the simulator is a WhatsApp contact, so a *published* web flow must be tested from the widget (draft keywords are not channel-checked); and a web-first contact never gets the new-contact flow, which is decided by `message_number <= 1` across both channels.

**Chat links start web flows without a new event.** A link `https://web.<org>.glific.com/?start=adopt` makes the widget send `adopt` as the contact's ordinary `new_message` once the chat has joined; the keyword routing above decides whether anything starts. #6107's description proposed a dedicated `start_flow` socket event for this; it is not on `master`, and the widget does not use one (glific-web-channel#20, #21). `?text=` only pre-fills the composer.

**`startGroupFlow` is not a group conversation, and this is the one thing to get right.** It takes *collection* ids and fans out to every contact in them, producing N ordinary **1-1 conversations**. The proof is a per-contact `INSERT ... SELECT FROM contacts` (`broadcast.ex:560-567`) followed by one `FlowContext.init_context/4` per contact (`broadcast.ex:409`) — every row it creates is `contact_id`-scoped. So it needs the channel argument exactly as `startContactFlow` does, and it is the highest-volume such path, because triggers route through it. The genuine group conversation is `start_wa_group_flow` — WhatsApp Groups over Maytapi, seeding a context with a `wa_group_id` and **no `contact_id`** (`flow_context.ex:732`) and writing to `wa_messages`. That one has no web equivalent and is deliberately untouched.

> **Two obstacles on the group path, one now cleared.**
>
> `Broadcast.broadcast_for_contacts/3` used to build its task opts from a three-key allowlist — `:delay`, `:message_broadcast_id`, `:default_results` — which silently dropped a `:channel`. #5780 added `:channel` to it, which is what lets `startContactFlow` run on web.
>
> The remaining one: `message_broadcasts` **needs its column mapped and written**; opts cannot carry it. `broadcast_flow_to_group/4` only enqueues, and execution happens later in a different process, where `process_broadcast_group/1` rebuilds `opts` entirely from the persisted row (`broadcast.ex:213`). Nothing in memory survives that gap. `default_results` is the exact precedent — an `init_context` opt that had to be persisted for the same reason. The column reuses `message_channel_enum`, so no `ALTER TYPE`.

**`enter_flow` inherits** `[Today]`. The prototype's `Flow.start_sub_flow/3` dropped `:channel`, so a web parent produced a WhatsApp child; `master` passes `channel: context.channel`, so the child's replies route the same way and the parent is found again, by channel, when the child completes.

**Reachability is now partly checked, at send time rather than at start.** When this was written nothing durable marked a web contact. Two things changed that: a contact who has signed in on the web holds a `(web, …)` row in `contact_identities` (#5864), and **every web send requires a web opt-in** — `Contacts.can_send_message_to?/3` refuses a blocked contact or one with no opted-in web identity, *"Contact has not opted in on the web channel."* (#5913). That gate covers flow replies, staff replies and API sends alike. What is still not checked is *presence*: a `web` start on an opted-in contact who is not connected seeds a context whose outbound is marked `:sent` and waits in history for their next join (§4.3). Starting a flow still validates nothing about the contact up front.

**A reachability predicate does not belong in `ChannelCapability`.** The registry is a static `capability => channels` table that takes no contact, so it cannot express *this human on this channel*; and §2.2 already forbids the conflation — `supports?/2` answers "can this channel render X", never "is this the web channel". Overloading it with `can_initiate` rebuilds the channel enum behind a second, worse interface. The home is a contact-aware predicate, and it now exists in the second form: a channel-aware clause on `can_send_message_to?/3`, where WhatsApp answers from `bsp_status` and the 24-hour window as it always has, and web answers from the web identity's opt-in (#5913). Presence is not part of it. That is the "reachability precondition on every outbound path" §3.3 already names as one of the three gaps Telegram surfaced.

**Group message broadcasts cannot be gated this way at all.** They send a raw message rather than starting a flow, so there is no `flows.channel` to consult. They either take their own channel input or stay WhatsApp; that is a separate decision and not part of this work.

### Contact identities: one contact, one row per channel

A person reaching an NGO on WhatsApp, on the web and later on Telegram is **one contact** carrying **one identity row per channel** `[Today]` #5849, #5864, #5913. The detailed design is [`plans/contact-identities-design.md`](../contact-identities-design.md); the shape on `master`:

```sql
CREATE TABLE contact_identities (
  id              bigserial PRIMARY KEY,
  contact_id      bigint NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
  organization_id bigint NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  channel         message_channel_enum NOT NULL,  -- same enum as messages.channel (§2.2)
  identifier      varchar(255) NOT NULL,   -- WhatsApp: the phone as stored; web: username or OTP phone, lowercase
  -- consent and session state, per channel (#5913)
  optin_time, optin_status, optin_method, optout_time, optout_method,
  bsp_status, last_message_at,
  inserted_at, updated_at
);
-- unique (organization_id, channel, identifier) — also serves lookups by organisation
-- (organization_id, channel, identifier varchar_pattern_ops) — username prefix search (#5878)
```

- **Per-channel rows are forced by disjoint namespaces.** A phone number, a web username and a Telegram id are three different kinds of thing; one column holds one of them, and a second column per channel is the same problem deferred.
- **Linking is an insert, not a merge.** Attaching a web login to an existing WhatsApp contact is one row, reversible by deleting it, rewriting no message history. Merging two contacts is destructive and is exactly where comparable products have had cross-account vulnerabilities. `addContactIdentity` gives an existing contact a web username and never moves one another contact holds.
- **`contacts.phone` stays**, as the WhatsApp reachability field — not the identity field. It is nullable (#5849), but never synthetic. The `(phone, organization_id)` unique index is unchanged: NULLs don't collide.
- **Web identifiers are case-insensitive.** A web identifier may contain letters, digits, `_`, `@` and `.`, and is stored lowercase. A WhatsApp identifier is the phone exactly as stored.

**What changed from the design here, and why.** `verified_at` was not added — it would have been NULL on every row. `messages.contact_identity_id` was not added — `messages.channel` already records the channel and nothing routes on the login, so it would have cost a `CONCURRENTLY` index on the largest table for nothing. And per-channel consent and session state went onto the identity row itself, rather than into a separate `contact_channels` table that an intermediate review proposed (#5913).

**Web usernames and OTP phones share one namespace.** A phone-and-code login records `(web, <phone>)`; an NGO login records `(web, <sub>)`. So an NGO `sub` equal to someone's phone reaches that person's contact. The NGO contract forbids it, and a username colliding with a phone makes that phone's OTP login fail closed rather than take the account over (a clearer 409 is a follow-up, #5909).

**The price was paid once.** Making a contact not-necessarily-a-phone meant classifying every phone-keyed lookup as *"who is this"* (→ identities) or *"how do I reach them on WhatsApp"* (→ `contacts.phone`). That shipped in #5842: every lookup goes through `Contacts.fetch_by_identity/2`, every WhatsApp send destination through `Contacts.whatsapp_phone/1` (which refuses a phone-less contact with *"Contact has no WhatsApp number."* before reaching the provider), and a custom Credo check, `GlificCredo.Checks.ContactPhoneLookup`, catches new ad-hoc phone lookups outside `Glific.Contacts`. Two claims made here earlier were corrected on the way. `Repo.get_by(Contact, %{phone: nil})` does not return an arbitrary contact — Ecto raises; the real hazard is the tempting "fix", `where: is_nil(c.phone)`, which matches every phone-less contact. And the inbox filter `contact_type in ["WABA","WABA+WA"]` was widened not by a `contacts.channels` column but by an organisation-scoped subquery on web identities (#5878, §2.3).

**WhatsApp state is mid-migration onto identities.** #5913 dual-writes WhatsApp opt-in, opt-out, `bsp_status` and `last_message_at` to both `contacts` and the WhatsApp identity; #6061 backfilled existing contacts. `contacts` is still the source of truth for WhatsApp. Switching reads to identities, then dropping the old columns (#5893), are the remaining two steps. Web consent is the exception: it lives only on the web identity and is read from there today.

### Contacts, profiles and identities are three different things

Glific already has `profiles` (1 contact → N profiles), and the overlap with identities is real enough to be worth settling explicitly. They answer different questions:

|  | Question it answers | Mutated by use? | Uniqueness | Chosen by |
|---|---|---|---|---|
| **`contacts`** | Who is authorized and attributed? — the principal | — | `(phone, org)` | — |
| **`contact_identities`** | Which contact is this external name? — the index | No | `(org, channel, identifier)` | The transport, from a token or webhook |
| **`profiles`** | Which persona of this contact is active? — the state | **Yes** — rewrites `contact.fields`, `language_id` | `(name, type, contact_id, org)` | The end user, typing "2" in a flow |

**Decision: keep them separate tables.** Two details make reuse unworkable. First, the profiles unique index *includes* `contact_id`, so you cannot look up a profile by name within an org — which is precisely the query identity exists to serve. Second, `Profiles.switch_profile/2` copies `profile.fields` onto the contact row and `ContactField.maybe_update_profile_field/2` mirrors writes back; the contact row is a working copy of the active profile. An identity must never mutate the contact — and if identity rows lived in `profiles`, every one would be reachable by `fetch_indexed_profile/2`, so an end user typing a number in a flow could switch into an identity.

The clean statement: **identity is per-channel, profiles are per-contact, and each channel can support whichever profiles the org has defined.** Profiles are *not* per-channel — no `profiles.channel` column, and the unused `profiles.type` is not repurposed for it, because that would rebuild the identity table inside profiles.

### A capability registry instead of `channel == "web"`

What a channel can *render* is declared in one registry `[Target]` — the prototype's
`lib/glific/channels/channel_capability.ex`, which `master` does not have. It arrives with custom
nodes (#5704), the first feature that needs it:

```elixir
@capabilities %{ blocks: MapSet.new(["web"]) }

def supports?(channel, capability) do
  @capabilities |> Map.get(capability, MapSet.new()) |> MapSet.member?(channel)
end
```

The failure mode this prevents is inevitable otherwise: a feature ships gated on `if channel == "web"`, the check spreads to five call sites, and the second channel that can render it has to find all five. It also enables graceful degradation — on a channel that cannot render a custom node, the message downgrades to its derived plain text and raises a flow notification rather than erroring.

**What shipped in its place, for flows.** The publish gate (#5781) needed the same thing for a narrower question — which flow nodes a channel refuses — and answers it with `Glific.Flows.Channels`, a `channel => module` map that `Node` and `Action` call without naming a channel. It is the same shape this section asks for, scoped to flow validation; the rendering registry above is still unbuilt.

**What it is not for:** `supports?/2` answers "can this channel render X", never "is this the web channel". Presence, sockets and OTP are genuinely web-specific and belong in web-specific code. Conflating the two turns a capability registry into a second, worse channel enum.

### Delivery semantics differ per channel, and the contract must admit it

|  | WhatsApp | Web | Telegram |
|---|---|---|---|
| Transport | HTTPS to the BSP | WebSocket to the browser | HTTPS to Telegram |
| Timing | Async — Oban | Sync — inline broadcast | Async — Oban |
| Recipient offline | Provider queues and retries | **Nothing to deliver to** — marked `:sent`, picked up from history on the next join | Telegram queues |
| Status source | Status webhook | None today — a client ack is `[Target]`; web messages stop at `:sent` | **None — no receipts exist** |
| Send eligibility | 24-hour window, HSM rules | Not blocked, and opted in on the web identity; no templates | User must `/start` first |

`MessageBehaviour` already types its returns as a union — `{:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()} | {:error, String.t()}` — and that looseness is the only reason an async and a sync channel can implement the same behaviour. `[Target]`: widen it with `{:ok, :deferred}`, for a send that could not be delivered now and has paused the flow at that node.

### WhatsApp Groups stay off this axis

Groups already have their own table, `wa_messages`, and their own domain. That is not historical accident: the `messages` axis is *one contact, one conversation*, and a group message has many recipients and a group identity that is not a contact. Folding them in would mean a nullable `contact_id` on the hottest table in the schema, or synthetic contacts for groups. Maytapi is also a *provider*, not an identity namespace — it addresses people by phone, exactly as Gupshup does.

## 2.3 Schema changes

Everything the omnichannel foundation needs, in one place. All additive; all rewrite-safe.

| Table | Change | Status |
|---|---|---|
| `messages` | `channel` `message_channel_enum`, default `"whatsapp"`, `NOT NULL`. No index — §2.2 and the review on #5660 | `[Today]` #5709 |
| `flow_contexts` | `channel` `message_channel_enum`, default `"whatsapp"`, `NOT NULL`. This is what makes a flow reply on the channel it was triggered from — the inbound message's channel is written onto the context and every outbound send reads it back | `[Today]` #5709, #5775 |
| `flows` | `channel` `message_channel_enum`, default `"whatsapp"`, `NOT NULL`. Authored at creation and immutable after (§2.2). Replaced the `channels` array #5709 shipped, which was never mapped into the Ecto schema and which nothing read | `[Today]` #5781 |
| `contacts` | `phone` nullable | `[Today]` #5849 |
| `contacts` | ~~`channels` `{:array,:string}` with a GIN index, denormalised for inbox filtering~~ — **not built.** The inbox shows a contact with a WABA `contact_type` *or* a web identity, through an organisation-scoped `IN` subquery on `contact_identities` that reads 2–9 ms over the old filter (#5878). A correlated `EXISTS` was measured and rejected: it hashed every organisation's web identities on each inbox query | Dropped |
| `contact_identities` | New table (§2.2), with per-channel consent and session columns | `[Today]` #5849, #5913 |
| `message_broadcasts` | `channel` `message_channel_enum`, default `"whatsapp"`, `NOT NULL` — the channel a scheduled or collection-initiated send runs on. Not derivable from `flow_id`, which is nullable. **Shipped but dormant:** the column exists, nothing maps or writes it, so group flows still run on WhatsApp | `[Today]` #5709 |
| `message_type_enum` | `:blocks` added for custom nodes. Irreversible, as every PG enum value is — including `message_channel_enum`'s. Deliberately unshipped until custom nodes are | `[Target]` #5704 |
| `interactive_message_type_enum` | `:blocks` added, same caveat | `[Target]` #5704 |

**Why the defaults matter.** Every existing row reads `"whatsapp"`, and the migrations do not bump `updated_at` — so nothing re-syncs downstream and no existing behaviour changes on deploy.

> **The default was never dropped, and that is now outstanding debt.** An earlier revision of this
> section specified a sequence — ship with the default, stamp every insert path, then drop the
> default and move `:channel` into `Message.@required_fields`, so a forgotten stamp fails as an
> `{:error, changeset}` rather than becoming a silent WhatsApp send. #5709 shipped step one;
> `:channel` is still in `@optional_fields` on `master` and the default is still in place. The
> hazard the sequence existed to prevent is live: a new insert path that forgets the stamp routes
> to WhatsApp and nothing complains. `contact_type` is deliberately left alone: it is written by the Gupshup and Maytapi controllers and read by `reports.ex` and the stats dashboards, so the inbox widened *around* it (an `or` on web identities) rather than replacing it, which would be a downstream break for no present gain.

---

# Part 3 — Telegram & RCS — integration exploration

*Neither is being built. Both are here to test the design: Telegram is the channel that fits, RCS is the one that doesn't, and the gap between them is what tells you where the architecture actually ends.*

## 3.1 Telegram — the channel that fits

*Against Telegram Bot API 10.3 (2026-08-24).*

### How it maps to the seams

| Seam | Module | What it does |
|---|---|---|
| Ingest | `…Telegram.Plugs.Shunt` | Verify `X-Telegram-Bot-Api-Secret-Token`; branch on which `Update` field is present; rewrite `path_info` |
| Ingest | `…Telegram.Router` | `/message/{text,photo,document,voice,…}`, `/callback_query`, `/my_chat_member` |
| Ingest | `…Controllers.MessageController` | The standard three-line chain into `Communications.ingest` |
| Dispatch | `Providers.Telegram.Adapter` | `MessageBehaviour`: `sendMessage`, `sendPhoto`, `sendDocument`, `sendVideo`, `sendAudio`/`sendVoice`, `sendSticker` |
| Dispatch | `Providers.Telegram.ApiClient` | Tesla; token from `services["telegram"]` |
| Dispatch | `Providers.Telegram.Worker` | Oban `queue: :telegram` with a rate limit |
| Seam | `Communications.dispatch` | One `channel: "telegram"` clause |
| Config | `ChannelCapability` | `blocks: […, "telegram"]`, `quick_reply`, `location_request_message` |

### What is genuinely free

- **Per-org routing.** Each NGO calls `setWebhook` with `https://.glific.com/telegram`; `SubdomainPlug` populates `organization_id` exactly as it does for Gupshup. No lookup table, no path tokens.
- **Credential storage.** A `providers` row with `shortcode: "telegram"` and per-org `credentials.secrets["bot_token"]`, already encrypted by `Glific.Encrypted.Map` and already surfaced as `organization.services["telegram"]`. **No schema change.**
- **Onboarding is minutes** — @BotFather `/newbot`. No verification, no carrier, no approval.
- **Blocks render natively via Mini Apps** — arbitrary HTTPS HTML/JS with an HMAC-authenticated `initData`. Telegram is the only non-web channel that could render custom nodes properly rather than degrading to text, which makes it the strongest available proof that the Blocks abstraction is real and not web-shaped.

### What isn't free

| Gap | Why it isn't a clause |
|---|---|
| **`contact_identities` was a hard prerequisite — now met** `[Today]` | A Telegram user *has no phone* — it is obtainable only if the user taps a `request_contact` button. The web channel first dodged this by inventing phone+OTP; Telegram has no such escape hatch. Since #5849 a contact may have no phone and is found by `(channel, identifier)`, so Telegram needs one `ALTER TYPE` for its channel and a `(telegram, chat.id)` identity row, not a model change. |
| **Bots cannot initiate** | Users must `/start` first. Broadcasts, triggers and contact import all assume you can message any contact you hold. Acquisition is deep-link only (`t.me/?start=`, ≤64 chars). Every outbound path needs a reachability precondition that does not exist. |
| **No delivery receipts at all** | The exhaustive `Update` type list contains no delivery or read event. `MessageStatus` has `:delivered` and `:read` that can never fire, so a delivery-rate report shows Telegram at 0% rather than N/A. The status model needs a per-channel notion of which states are *observable*. |
| **`answerCallbackQuery` is mandatory** | Telegram shows a spinner until you call it. That is an *outbound API call triggered by an inbound event*, and it is not a message. `MessageBehaviour` is send-only plus parse-only; the ingest seam has no "acknowledge the provider" step. Genuinely new surface. |
| **Rate limits are per-chat** | 1 message/second *per chat*, ~30/s per bot. The `gupshup` Oban queue is plain `gupshup: 10` with no rate limiting. Oban Pro's `rate_limit` with `partition` can express it — config work, not architecture. |
| **Media is per-bot, and the URL is a secret** | `getFile` URLs embed the bot token in the path — never log or persist them. `file_id` is bot-scoped, so one bot per NGO means a shared asset must be re-uploaded per org. |
| **Groups are a separate domain** | The Maytapi precedent is unambiguous — `wa_messages`, its own context, its own workers. Telegram groups would be a third such domain, not a parser clause. |

***Identity detail worth recording now:** persist `chat.id` from inbound updates as the `contact_identities.identifier`. Do *not* synthesise it from `user.id` — that `chat.id == user.id` in private chats is community folklore, never documented. `User.id` is globally scoped (not per-bot), but the docs make **no permanence guarantee** for it, in pointed contrast to `File.file_unique_id` where they explicitly do. Never key on `username`; it is optional.*

## 3.2 RCS — the channel that doesn't fit

RCS is worth examining precisely because it fails, and it fails in ways that are architectural rather than modular. Provider selection is deliberately out of scope here; what follows is about the RCS/RBM API shape itself, which every aggregator wraps.

### The parts that map cleanly

Inbound is *better* suited to Glific's existing model than the web channel was. Messages arrive as a typed union — `text` | `userFile` | `location` | `suggestionResponse` — carrying `messageId` and `senderPhoneNumber`, with separate `DELIVERED` and `READ` events keyed by `messageId`. That is `bsp_message_id` plus the existing `message_event_controller` almost unchanged. The webhook is a Phoenix controller. Suggested replies map onto `quick_reply` well, and `shareLocationAction` is a native `location_request_message`.

> **Where it breaks — three architectural problems**
>
> **1 · Capability-check-then-fallback is a multi-day saga.** RCS requires checking whether a handset supports RCS before sending; a non-capable number returns 404. And the platform does no fallback for you — the documented-safe sequence is *send → await `DELIVERED` or TTL expiry (up to 15 days) → revoke the original → only if the revoke succeeds, send SMS*. `send_message/2` is a synchronous `apply/3` that enqueues one Oban job. It has no pre-send hook, no post-send wait state, no revoke concept — and there is **no cross-channel fallback anywhere in `lib/glific`**. This does not fit the dispatch seam; it needs something above it.
>
> **2 · RCS shares the phone namespace with WhatsApp.** RCS addresses users by E.164. Under `contact_identities` that is fine — same `identifier`, different `channel`, no uniqueness violation, resolving to one contact exactly as intended. The problem is downstream: **for the first time one contact is reachable on two channels at the same address, and nothing decides which to use.** Today `channel` is an *input* to send, stated by the caller. With RCS it becomes an *output* of a routing decision over preference, capability, cost and reachability. **No channel-selection policy exists in Glific**, and `provider_handler/1` cannot express one.
>
> **3 · Rich content needs an enum migration.** Rich cards and carousels have no `messages.type` value, and `message_type_enum` is a Postgres enum. Either overload `:quick_reply`/`:list` and lose fidelity, or ship a migration — and enum values cannot be reversed.

### Commercial friction, briefly

Not our design problem, but it decides whether the engineering is ever worth starting: agent launch requires partner registration, brand verification by a named employee, and **per-carrier** launch approval including a screen recording demonstrating a working STOP flow. India promotional caps are reputation-tiered over 28 days, and every new agent starts at the lowest tier — **2 messages per user per 28 days**, which is likely disqualifying for an NGO broadcast use case unless the agent classifies as transactional.

*One thing worth resolving with a provider rather than designing around: whether India's DLT regime applies to RCS A2P traffic. TRAI's own regulations were full-text searched and contain **zero** occurrences of "RCS"; the claims that it applies come from vendors who sell DLT registration. DLT unambiguously governs the SMS fallback leg.*

## 3.3 What this exploration proves

Two channels, examined against the same design, giving opposite answers — which is more informative than either alone.

|  | Telegram | RCS |
|---|---|---|
| Identity namespace | Telegram `chat.id` — no phone | E.164 — *shares WhatsApp's namespace* |
| Delivery receipts | None | `DELIVERED` + `READ` + typing |
| Can initiate? | No — user must `/start` | Yes, if launched and capable |
| Custom nodes | **Native** via Mini Apps | Partial — `glific/*` only |
| Onboarding | Minutes | Weeks to months, per carrier |
| Fits the two seams? | **Yes**, once dispatch exists — identities have shipped | **No** — needs a saga layer and a routing policy above dispatch |

> **The conclusion worth carrying forward**
>
> **Telegram is the channel that would justify building `dispatch` properly. RCS is the channel that would break it again.**
>
> Three things the design does *not* yet accommodate, surfaced by this exercise and worth building toward rather than discovering later: a **per-channel observable-status model** (Telegram has no receipts), a **reachability precondition** on every outbound path (Telegram bots cannot initiate), and an **inbound-triggered outbound acknowledgement** step in the ingest seam (`answerCallbackQuery`). None blocks the web channel. All three are cheap to design for now and expensive to retrofit.

---

# Part 4 — Web channel implementation

*The channel being built now. This is the section that will move into the repo as implementation detail.*

## 4.1 Deployment

```mermaid
flowchart LR
  U["End user's browser<br/>web.&lt;shortcode&gt;.glific.com"]
  subgraph V["Vercel — static hosting + edge CDN, India PoPs"]
    ASSETS["glific-web-channel<br/>React 19 + Vite 8 + TS<br/>immutable deploys · preview URLs"]
  end
  subgraph G["Glific backend — the existing Phoenix deployment"]
    REST["/api/v1/web_channel/*<br/>auth · theme · upload"]
    WS["/web_socket · WebChannelSocket<br/>joins web_channel:conversation"]
    CORE["Communications · Flow engine<br/>PostgreSQL"]
  end
  U -->|"1 · first load"| ASSETS
  U -->|"2 · auth, theme, upload"| REST
  U -->|"3 · chat"| WS
  REST --> CORE
  WS --> CORE
  classDef vercel fill:#e7f5ff,stroke:#1971c2,color:#0b4a8b
  classDef back fill:#e8f0ea,stroke:#0b7a45,color:#073f24
  class ASSETS vercel
  class REST,WS,CORE back
```

**`glific-web-channel` is a standalone repo** — React 19.2, Vite 8, TypeScript 6, yarn, Tailwind v4 (CSS-first, no config file), shadcn vendored into `src/components/ui/`, Radix via the unified package, react-hook-form + zod, the `phoenix` JS client and axios, plus PostHog and Sentry loaded lazily (#22). No Apollo. Keeping it out of `glific-frontend` avoids shipping the staff GraphQL schema in a public bundle and avoids entangling two unrelated auth models. It is ~8,000 lines of TypeScript in `src/`, with 23 Vitest files and a Playwright suite run on Chromium, Firefox and WebKit in CI.

### Why Vercel

The widget is served from Vercel `[Today]` — production and preview environments, with `VITE_*` values set per environment there. The Docker + nginx image the repo still carries was the earlier deployment. Vercel was chosen because it solves most of the current `glific-frontend` pain in one move: **India edge PoPs** (first load is the whole experience for a chat widget), **immutable versioned deploys** (no more lazy-load chunk 404s after a deploy), **zero-config preview deployments** per PR, and ~1–3 minute builds. Each org's `web..glific.com` points at it by CNAME.

**No new backend service.** Same Phoenix app, same PostgreSQL, same deployment.

> **Tenancy constraint that shapes several later sections**
>
> Today **one deployed widget serves exactly one org**. `VITE_*` variables are inlined at build time, and the backend resolves the org from the request hostname — the client sends no org identifier anywhere. That is why theming must be a *runtime* fetch (§4.8) rather than build args: otherwise every NGO needs its own build, and a colour change becomes a redeploy.

### The embeddable widget is deferred

The widget is a full-page SPA at `/login` and `/chat`. An embeddable build — a script or iframe snippet for a third-party NGO site — needs shadow DOM or scoped Tailwind for style isolation, a host script, `postMessage` plumbing, and origin allowlisting. That is its own project and is explicitly **not in this scope**. What matters now is that the SPA avoids foreclosing it: no reliance on page-level globals, no assumptions about owning the document, and styling that already funnels through scoped tokens.

***One thing to check before the widget:** `check_origin` is driven by `REQUEST_ORIGIN`/`REQUEST_ORIGIN_WILDCARD` in `runtime.exs`, and it gates WebSocket upgrades. A widget on arbitrary customer domains is rejected by it unless the web-channel socket declares its own `check_origin`.*

## 4.2 Schema changes — the full list

Everything the web channel needs, including what §2.3 already covers, so this section stands alone when it moves to the repo.

| # | Change | Detail | Status |
|---|---|---|---|
| 1 | `messages.channel` | `message_channel_enum`, default `"whatsapp"`, `NOT NULL`; no index (§2.2). The default was never dropped — see §2.3 | `[Today]` #5709 |
| 2 | `flow_contexts.channel` | `message_channel_enum`, default `"whatsapp"`, `NOT NULL` — carries the reply channel through a flow run | `[Today]` #5709 |
| 3 | `flows.channel` | `message_channel_enum`, default `"whatsapp"`, `NOT NULL`, authored and immutable. Replaced #5709's dormant `channels` array | `[Today]` #5781 |
| 4 | `message_type_enum` | add `:blocks` | `[Target]` #5704 |
| 5 | `interactive_message_type_enum` | add `:blocks` | `[Target]` #5704 |
| 6 | `contact_identities` | New table — one row per human per channel (§2.2) | `[Today]` #5849 |
| 7 | `contacts.phone` | Nullable, after the lookup audit (§2.2). BigQuery's ten phone columns relaxed to `NULLABLE` in the same change | `[Today]` #5842, #5849 |
| 8 | `contacts.channels` | Not built — the inbox reads web identities instead (§2.3) | Dropped |
| 9 | Session store | `current_session_id` — the one-session-per-contact enforcement point (§4.5). **Not built.** The JWT carries `jti` and `sst`, and the 7-day session bound is enforced on renewal, but nothing stores a current session or evicts a previous one | `[Target]` |
| 10 | Branding storage | Shipped as the `web_channel` provider's credential rather than a new column or table: non-secret `keys` holding the two brand colours, logo URL, display name and the business profile (§4.8). The same credential's encrypted `secrets` holds the organisation's token-signing secret (§4.5) | `[Today]` #5675, #5772, #5909 |
| 11 | Web-channel opt-in | On the web identity, never on `contacts.optin_*`, which keeps its WhatsApp meaning. Recorded from the NGO token's `optin` claim, `verify-otp`'s `optin` flag, `optinContact(channel: WEB)` and a web flow's opt-in action; **required before anything is sent on web** (§2.2) | `[Today]` #5913 |
| 11a | Identity consent and session columns | `optin_*`, `optout_*`, `bsp_status`, `last_message_at` on `contact_identities`. WhatsApp's are dual-written and backfilled; reads still come from `contacts` | `[Today]` #5913, #6061 |
| 12 | `messages.bsp_message_id` → `channel_message_id` | **Rename, not a new column.** Plus a re-scoped unique index and a redefinition of the `message_before_insert_callback` trigger, which references the old name (§4.4) | `[Target]` |

> **#12 — why rename rather than add a column**
>
> A new `web_message_id` would be easier, but it sets a precedent: Telegram then wants `telegram_message_id`, RCS wants `rcs_message_id`, and the schema grows one nullable column per channel for a single concept.
>
> `bsp_message_id` is *already* that concept — "the identifier the other side of the channel assigned to this message" — and it is **already the inbound deduplication mechanism**. `Communications.Message` catches the unique-constraint violation explicitly, logs *"Duplicate inbound message ignored"* and increments an AppSignal counter, because Gupshup delivers webhooks at-least-once. For the web channel the client is simply the other side, so the machinery the design needs is battle-tested rather than new.
>
> Two changes come with the rename:
>
> - **Re-scope the unique index.** It is `(bsp_message_id, organization_id)` today. That is safe for a *provider*-assigned value, but a *client*-supplied one turns it into an attack primitive: contact A claims an id, contact B's message with the same id fails to insert — suppression, plus an existence oracle. It must become `(organization_id, channel, contact_id, channel_message_id)`, which still catches a duplicate webhook because a redelivery carries the same contact too. Keep a separate non-unique index on `channel_message_id` alone: the status-webhook path looks up by that value with no other scoping, and the composite index cannot serve it.
> - **Redefine the trigger.** `message_before_insert_callback` resolves reply context with `WHERE bsp_message_id = NEW.context_id`, so the migration has to rewrite that plpgsql function. This is the only non-mechanical part of the rename.
>
> Also worth changing: the column comment currently reads *"Whatsapp message ID"*.

## 4.3 End-to-end flow

One round trip, from a cold browser to a flow reply.

```mermaid
sequenceDiagram
  autonumber
  participant B as Browser
  participant R as REST
  participant S as Socket
  participant DB as PostgreSQL
  participant F as Flow engine
  participant P as Presence

  Note over B,R: Cold start
  B->>R: GET branding
  R-->>B: colours, logo, org name, business profile
  B->>R: POST request-otp with phone
  B->>R: POST verify-otp with otp and optin
  R->>DB: resolve or create contact, record web opt-in
  R-->>B: token, contact id, name

  Note over B,S: Connect
  B->>S: connect with token
  S->>DB: org from host, verify token with the org's secret, contact from sub
  B->>S: join web_channel:conversation
  S->>DB: last 100 messages where channel is web
  S-->>B: contact id and history
  S->>P: track presence

  Note over B,F: Conversation
  B->>S: new_message
  S->>DB: persist inbound, channel web
  S-->>F: process asynchronously
  F->>DB: persist reply, channel web
  F->>P: is the browser connected
  alt connected
    P-->>F: yes
    F->>B: broadcast new_message
    F->>DB: mark delivered
  else not connected
    P-->>F: no
    F->>DB: pause flow at node, resume on reconnect
  end
```

*An NGO's user skips the cold start: their browser connects with the token the NGO signed, and a
first connect may create the contact (§4.5). The "evict any previous session" step an earlier
revision drew here is not built.*

**The two things this diagram is really saying.** First, the flow engine is untouched — it runs exactly as it does for WhatsApp, and the only difference is that `FlowContext.channel` is `"web"`, so its sends route to the browser. Second, delivery is *presence-gated*: unlike a BSP there is no store-and-forward, so "recipient not connected" is a first-class outcome rather than an error.

*This was the prototype's largest functional gap — the disconnected branch marked the message
`bsp_status: :error`, so it was persisted and silently never delivered. **Closed** `[Today]` #5714,
though not the way the diagram above draws it: `Providers.Web.Message` marks a send `:sent` and
lets the widget pick it up from the history it fetches on its next join. There is no flow pause and
no offline queue, and a web message never reaches `:delivered` because nothing acknowledges
receipt. Delivery is best-effort by design, and the diagram's "pause flow at node, resume on
reconnect" branch remains `[Target]`.*

## 4.4 APIs — what exists and what's needed

### REST

| Endpoint | Purpose | Status |
|---|---|---|
| `GET /api/v1/web_channel/branding` | Per-org colours, logo, display name and business profile (§4.8). **Named `branding`, not `theme`** — it carries more than a palette | `[Today]` #5675, #5772 |
| `POST /api/v1/web_channel/request-otp` | Send an OTP to a phone number | `[Today]` #5710 |
| `POST /api/v1/web_channel/verify-otp` | Verify; resolve or create the contact; record the web opt-in when `optin: true` (#5913); return the socket token, an HS256 JWT signed with the organisation's secret (§4.5) | `[Today]` #5710 |
| `POST /api/v1/web_channel/renew-token` | Exchange a still-valid Glific session token for a fresh one — 48 hours, capped at the 7-day session end (§4.5) | `[Today]` #5710, #6239 |
| `POST /api/v1/web_channel/upload-url` | Mints a pre-signed PUT URL; the browser uploads straight to the organisation's bucket and Glific never sees the bytes (§4.15). Accepts an NGO token as well as a Glific one since #5909 | `[Today]` |
| ~~`GET /api/v1/web_channel/me`~~ | Not needed: the client joins the constant `web_channel:conversation` and the join reply carries `contact_id` | Dropped |
| `POST /api/v1/web_channel/logout` | Ends the session and evicts the socket | `[Target]` |

Two pipelines carry these. `:web_channel_public` holds branding, the OTP pair and renewal, and runs
`RateLimitPlug` with the web channel's own budgets (#5797) — the channel sits on public sites where
a school or carrier NAT fronts many unrelated beneficiaries, so sharing the staff budget would
throttle real users. `:web_channel_api` holds `upload-url`, and its plug does the token check and
the feature-flag check together, so a route added there inherits both; `/logout` belongs on it.

The web channel's budgets on `master` (all overridable by environment): API 1,200/min per address;
OTP one per phone per 30 s and 100/min per address; messages 20 per 10 s per contact; socket
connects per address plus a node-wide connect total; uploads per contact, per address and in total.
The staff API's authenticated budget is now per second, `RATE_LIMIT_API_AUTHENTICATED_PER_SEC`
(80/s), and the unrouted-path budget is `RATE_LIMIT_API_UNROUTED`; the per-phone API budget was
removed because OTP already has its own (#5814).

**`branding` answers 200 whether or not the channel is on.** With it off it returns
`enabled: false` plus the organisation's name and WhatsApp number, so the widget can tell a visitor
where to go instead of guessing from a 404 (#5772). Every *other* web-channel endpoint refuses.

### Socket

Mounted at `/web_socket`, deliberately separate from the staff `/socket` (which carries Absinthe GraphQL subscriptions). The split exists because the principals differ: staff authenticate as a `User`, web end-users as a `Contact`. A client connects with `?token=<jwt>` and joins **`web_channel:conversation`** `[Today]` #5864, glific-web-channel#13. A refused connect answers HTTP 403, except a node that has spent its connect budget, which answers 503 so a busy server is distinguishable from a bad token.

| Direction | Event | Payload |
|---|---|---|
| → server | `new_message` | `{body}`, at most 4,096 bytes. A `?start=` chat link's keyword arrives this way too (§2.2) |
| → server | `new_media_message` | `{type, url, content_type?, filename?, caption?}` |
| → server | `new_location_message` | `{latitude, longitude}` |
| → server | `load_more` | `{offset}` — pages of 100 |
| → server | `renew_token` | `{token}` — a renewed Glific token, or a fresh NGO token. Verified exactly as at connect, and its `sub` must resolve to the socket's own contact; it never creates or switches a contact. Every refusal is `invalid_token` |
| ← client | `new_message` | Serialised message |
| ← client | `token_expiring` | Sent once, inside the 10-minute renewal window, so the widget can renew before the sweep ends the session |
| ← client | `session_expired` | The token has passed its expiry plus grace; the room stops |
| ← client | `web_channel_disabled` | The organisation switched the channel off; the room stops and the widget signs the contact out (#5772) |
| → server | `new_message` with `channel_message_id` | Idempotency `[Target]` |
| → server | `blocks_response` | `{message_id, component, values, summary}` — custom nodes `[Target]` #5704 |

*Events an earlier revision listed that do not exist on `master`: `update_name`, `contact_updated`
and `session_ended`, never built; and `start_flow`, proposed in #6107 and replaced by sending the
keyword as an ordinary message. The eviction event is `session_expired`, which is about expiry
rather than eviction — one session per contact (§4.5) is still unbuilt.*

### Two properties that are not obvious

- **The joinable topic is constant; the PubSub topic stays per-contact.** An earlier convenience proposal — every client joins `web_channel:me` — was withdrawn because in Phoenix *the channel topic string is the PubSub topic*: a literal would put every contact in every tenant on one topic and empty `join/3`'s only authorization check. #5864 got the convenience without the hazard by separating the two. The client joins `web_channel:conversation`, which always means *the socket's own contact*, taken from the verified token at connect; `RoomChannel` then subscribes the channel process to `web_channel:<contact_id>` and relays from it. **Nothing is ever broadcast to `web_channel:conversation`.** Glific broadcasts to the per-contact topic, so isolation is the same as before, and a client that never learns its id (an NGO's) can still join. The join reply carries `contact_id` and the history.
- **Rejection is uniform.** Any topic other than `web_channel:conversation` — including the numeric `web_channel:<id>` clients used to join — returns the same `"unauthorized"`, and every refused connect gets the same 403, so neither can be used to enumerate contacts.

### Idempotency

Inbound has none today. A retried send from the client can create two messages and **advance a flow twice**. An ack does not fix this — the lost ack *is* the failure mode.

The fix reuses the existing mechanism rather than adding one: the client supplies an id in `channel_message_id` (the renamed `bsp_message_id`), and the unique-constraint handling that already deduplicates at-least-once Gupshup webhooks deduplicates these too. See §4.2 #12 for the rename, the index re-scoping, and why a per-channel column was rejected.

**`bsp_status` is deliberately *not* renamed.** Same instinct, very different blast radius: 111 references in `lib/`, six GraphQL fields across two types with two different enums, exported to BigQuery under *two* names (`bsp_status` and `provider_status`), and consumed by fifteen frontend files. `bsp_message_id` by contrast has 66 internal references, one GraphQL field, **zero** BigQuery exposure, and appears in the frontend only inside simulator mocks. The web channel does not need status anyway — so the naming debt stays recorded (§5 #4) rather than paid here.

## 4.5 Authentication

Two modes, one socket, one verifier `[Today]` #5864, #5909. **OTP** for Glific's own widget; **an NGO-minted JWT** for a partner org embedding messaging in its own product, where Glific never issues credentials to that org's end users. The NGO-facing contract is the Bruno collection's Web Channel folder, `api.docs/glific_api/web-channel/`; this section records the decisions behind it.

**Both modes present the same kind of token, verified the same way.** `GlificWeb.WebChannel.Token` is the only token module. For every token, on the socket and on `upload-url` alike:

1. **The organisation comes from the request host**, never from the token.
2. **The signature is checked against that organisation's own secret**, HS256 pinned — the token's own `alg` is never trusted.
3. **The contact comes from `sub`**, the contact's web identity.

The mode is only *who signed it*. Glific signs a session token at `verify-otp` with the organisation's secret, `sub` being the phone (already the contact's `(web, <phone>)` identity); an NGO signs its own with the same secret, `sub` being its username for the person. An earlier design gave Glific's token its own key derived from `secret_key_base`, with an `org_id` claim. #5909 removed it: two verification paths had already drifted — `upload-url` only knew the Glific kind, so NGO users could not send files — and a global key meant one rotation signed out every organisation at once.

**One check differs after verification, and it is on the claims, not a token kind.** A token carrying session claims (`jti`, `sst` — Glific's own) only resolves an **existing** contact; one without them (an NGO's) may **create** the contact on first connect. Otherwise a still-valid OTP session for an erased contact would recreate a contact holding that phone's web identity, and the real person's next OTP login would fail for good.

### The signing secret

**One secret per organisation**, in the `web_channel` provider credential's encrypted `secrets` as `jwt_signature_secrets: [{name, secret}]`. The list keeps its shape, but a second entry is refused.

- **Created for the organisation** — 32 random bytes — when it saves the web channel credential active and has none; kept if the channel is later switched off. No secret means every token is refused.
- **Replace-only.** A saved secret can be replaced but not removed, and must be at least 32 characters; both are checked when the credential is saved, not at the first failed login.
- **Replacing it is the revocation lever,** and it signs out everyone in that organisation, web and NGO alike. It takes effect at once on the node that saved it; other nodes read the secret through the organisation cache and accept the old one until it expires (up to 24 hours).

**What this replaced.** The design had a `web_channel_signing_keys` table, up to five keys per organisation selected by a `kid` header, and two-key rotation. Signing only ever uses one key, so several added nothing but surface; and the host already identifies the organisation, so a `kid` had nothing left to resolve. None of the table, `kid` or the keys GraphQL was built.

### Token claims and lifetimes

```elixir
Header  { "alg": "HS256", "typ": "JWT" }
Payload { "sub":     "member_4471",   // required, ≤255; the contact's web identity, case-insensitive
          "channel": "web",           // required
          "iat":     1764400000,      // required
          "exp":     1764486400,      // required; exp - iat ≤ 7 days
          "name":    "Asha Kumari",   // optional
          "phone":   "919876543210",  // optional; digits, no "+"
          "optin":   true }           // optional; boolean — the NGO vouches for web consent
// Glific's own session token also carries "jti" (the session) and "sst" (when it started)
```

| Rule | Why |
|---|---|
| HS256 pinned; the token's `alg` is ignored | Prevents algorithm confusion and `alg: none` |
| `iat` and `exp` mandatory; `exp - iat` ≤ 7 days for any token; 60 s leeway | An org cannot mint an effectively immortal token |
| Glific's token lasts 48 hours; `renew` extends it to `min(now + 48 h, sst + 7 days)` | A beneficiary who closes the tab and returns within two days is still signed in; after a week they log in again (#6239, replacing one hour and 24 hours) |
| `sub` + `channel` resolve through `contact_identities` | Identity is the index; the contact is the principal |
| `optin` must be a boolean if present | Any other type makes the token invalid rather than silently recording nothing |
| Every refusal looks the same | `verify` distinguishes `:expired`, `:session_expired` and `:invalid` for metrics only; callers answer all three identically |

**The `phone` claim is the sharpest risk.** If the org sends a phone we treat it as verified by them — we do not verify it. It exists so a web user can be linked to an existing WhatsApp contact instead of creating a duplicate. The rule on `master` is narrower than "match any contact with that phone": a first NGO login is linked to an existing contact only if WhatsApp has confirmed that number — it has a WhatsApp identity or has messaged. A phone another web login stored but that never messaged is not linked to, and a new contact keeps the phone only if no other contact has it. A phone stored this way gets no WhatsApp identity until it first messages on WhatsApp. The organisation's own contact and simulator contacts are never linked. If the phone later changes, it is ignored. Multiple people on one phone is not supported through this claim; that is what profiles are for.

**The `optin` claim** is how an NGO's users become reachable: sending on web requires a web opt-in (§2.2), recorded with method `NGO` when a token carrying `optin: true` connects. `false` or absent records nothing. A failed write is logged and the sign-in still succeeds.

### One session per contact `[Target]` — not built

*Nothing below exists on `master`. The socket carries a `session_id` — the `jti` of a Glific
session, or `"web:" <> sub` for an NGO token, so an NGO user's reconnects and second tab look like
one session — but nothing stores a current session or evicts another. Several tabs and devices
simply coexist. The design is kept because the reasoning about how eviction must work still holds
if it is built. The NGO `jti` it relied on is not part of the shipped contract.*

The rule applies to **both** modes. The session identifier is our UUID for OTP logins and the org's `jti` for JWTs — stored in one place, checked by one code path in `connect/3`: **equal** ⇒ same session, allow (so reconnects and multiple tabs work); **different** ⇒ new session, evict the previous socket and store the new identifier.

> **Why enforcement lives in the auth check, not the socket**
>
> The naive approach — `Endpoint.broadcast(socket_id, "disconnect", %{})` — fails twice. It disconnects *every* socket sharing that id, including the one that just connected; and even done correctly, the phoenix JS client auto-reconnects on an unexpected close with the same still-valid token, so the evicted browser displaces the winner and the two flip-flop indefinitely.
>
> **"Newest wins" is a statement about tokens, not sockets.** Because Phoenix subscribes a socket to its id topic in `__init__` — *after* `connect/3` returns — a broadcast issued from inside `connect/3` reaches only the previous socket. And because the new session id is written to the database first, the evicted client's reconnect fails the auth check rather than looping. The database write is the serialisation point, so two simultaneous logins cannot both win.

**Renew** verifies identity only — no other claim is re-checked — and updates the stored session identifier so a later reconnect isn't misread as a new session. Making renew narrow is deliberate: anything it verifies becomes something it can be used to change.

> **Guidance the NGO documentation must carry prominently**
>
> Because `jti` identifies the session, an org must **mint one token per user session and cache it** — *not* mint per page load. The widely-copied Intercom pattern mints a JWT at every page load; implemented that way here, every navigation starts a new session and evicts the previous one, so two tabs fight. The failure is intermittent and reads as an auth bug. The eviction error should say *session replaced*, not *unauthorized*.

### Profiles on the web channel

Profiles work on the web channel `[Today]`, but not through a token claim. The contact's `active_profile_id` applies exactly as on WhatsApp: the database triggers in §5 #2 stamp `profile_id` onto messages, flow contexts, flow results and contact history, and flows switch profiles through the existing Switch Profile action. Glific's own widget never names a profile.

**The `profile_id` claim designed here was not built.** It would have let an NGO name the profile on the token, with the invariant that a `profile_id` not belonging to the resolved contact is rejected rather than ignored — otherwise the claim is a cross-contact profile read. That invariant is the thing to keep if it is ever added.

History is *not* profile-scoped: the conversation query is per contact per channel, matching WhatsApp, where several people sharing one handset already share one thread.

*The `"9999"` OTP bypass this section once warned about no longer exists — there is no
`web_channel_otp_bypass` setting on `master`. The upload endpoint, the other item once listed here,
is authenticated — see §4.15.*

## 4.6 Custom nodes

Rich, app-like UI delivered inside a conversation — an image panel, a carousel, a form — rendered by the widget instead of being flattened into text.

`[Target]` #5704. None of this is on `master` or the widget's `main`: no `:blocks` enum value, no
`blocks_response` event, no renderer. The prototype branch is the only implementation. What the web
channel renders today is WhatsApp's own interactive types — quick replies, lists shown WhatsApp-style
behind one button, and location requests with a *Send location* bar (glific-web-channel#21).

> **It is not a new flow node**
>
> Custom nodes are a **fourth interactive message type** on the existing Interactive Messages page, next to Reply buttons / List / Location request. Flows attach them through the existing *Send Interactive Message* node. That reuses template storage, per-language translations, variable substitution and the flow editor unchanged — **zero floweditor fork changes**, so no npm release is on the critical path.

### The contract

A message carries an **opaque typed envelope**: a namespaced `component` plus its props. Two namespaces, deliberately:

- **`glific/*` — built-in blocks** (`image-panel`, `carousel`, `form`). Glific owns the schema, validates it on save, and the widget renders them richly out of the box.
- **`/*` — org namespaces** (e.g. `tap/attendance`). Glific validates only the envelope, never the payload, and renders a generic fallback card. The org's own client registers a renderer at runtime.

Every custom node carries a **required, translatable fallback text**. On a channel that cannot render it, `ChannelCapability.supports?/2` returns false, the message is sent as that plain text, and a flow notification records the downgrade. Nothing errors.

### Responses

A response pushes `blocks_response` with the originating `message_id`, the component, the values and an auto-built summary. The backend matches it to the outbound message, checks it has not already been answered, marks it answered and creates the inbound reply. Unmatched or already-answered responses are dropped — which is what makes the answered state in history truthful rather than cosmetic.

*Permanent-by-choice regardless of branch: the two enum values, the template type name, the envelope field names, and the `glific/*` block names and schemas. Everything else can move.*

**Channel compatibility is shown and warned about.** Interactive templates are grouped by the channels they render on — *Web + WhatsApp*, *Web only*, later *RCS only* — as a badge on the template. A template the flow's own channel cannot render does not narrow the flow any more; the editor does not offer it, and publishing refuses it as a blocking channel error for anything already in place, the way it refuses an HSM template in a web flow today (US8).

## 4.7 UI library — shadcn

**shadcn/ui on Radix primitives, with Tailwind v4.** Chosen because the components are *copied into the repo* rather than imported as a dependency: no version pin to fight, no upstream breaking change, and every component is editable in place. That matters more than usual here, because NGOs may fork this widget.

Current usage is deliberately thin — six components (`button`, `card`, `dialog`, `input`, `label`, `scroll-area`) and four Radix primitives (`Slot`, `Dialog`, `Label`, `ScrollArea`). Radix gives the Dialog a focus trap and Escape handling for free, which is the kind of accessibility work that is expensive to retrofit and invisible when done right.

**Why not the staff app's toolkit:** the staff console is a different product with a different auth model and a much larger bundle. A public chat widget's first-load size *is* its user experience, and it should not carry the staff GraphQL schema.

*Two oddities in the current vendoring worth tidying: the `shadcn` npm package is a *runtime* dependency whose stylesheet is imported, and 13 sidebar and chart tokens are carried over from the default template and unused.*

## 4.8 Theming — per-organisation branding

**Shipped** `[Today]` #5675, #5772 — and wider than this section originally scoped it. What follows records what was built and where it departed from the plan.

**But the substrate is ideal.** The widget contains *zero* hex, rgb or oklch literals and zero inline styles outside `src/index.css`; the whole palette funnels through about twenty CSS custom properties on `:root`. Overriding a handful of them at runtime retheme almost everything, including message bubbles.

### The decision: runtime fetch

`GET /api/v1/web_channel/branding` at boot, writing tokens onto `:root` before first paint. **One build serves every NGO**, and a colour change takes effect on reload rather than requiring a redeploy. Build-time theming would mean a deploy per org — which does not scale to Glific's org count and makes "change our colour" an engineering ticket.

| Controllable | Maps to | Notes |
|---|---|---|
| Primary colour | `--brand` + a **computed** `--brand-foreground` for the header and sign-in band; a **derived** shade on `--primary` and `--ring` for buttons, links and option chips | `Branding.readable_on/1` takes the primary's WCAG relative luminance and returns whichever of the widget's two neutrals contrasts with it more. Since glific-web-channel#18 the raw colour paints only the top of the screen; everywhere text sits on or in it, the widget uses `readableShade()`, which darkens the colour in HSL — keeping hue and saturation — only until it clears WCAG AA against light button text and as link text on white. A light yellow becomes ochre; a colour that already clears AA is used as chosen. Message bubbles are always white or grey |
| Secondary colour | — | **No longer painted** (glific-web-channel#18). The server still stores and sends `secondary_color`; the widget ignores it. It was decorative only — chip borders, selected rings — and the chips now use the readable shade |
| Logo | Chat header, sign-in hero, About screen | A white rounded square, falling back to the organisation's initials. Also becomes the tab icon, so the Glific mark no longer leaks into an NGO's browser tab |
| Display name | Hero, chat header, document title | |
| Business profile | The About screen | Description, address, website, contact email and hours — the web equivalent of a WhatsApp business profile |

*Follow-up: the Settings page preview in glific-frontend (#4213) shows the raw colour on its sample
button; it should port `readableShade()` so the preview matches the widget.*

**Scope widened once, deliberately.** This section originally specified accent, logo and name only,
and argued that full palette control lets every org produce an unreadable widget. The resolution was
not to narrow the palette but to *compute the part that has to be safe*: an author picks two
colours, and the one that sits behind text has its foreground derived rather than chosen. The
business profile came with it, because an organisation identified only by a name and a colour has
nowhere to put an address.

> **The generic credential form was not enough, and the plan flagged exactly this.** WC-05's
> "verify personally" note asked whether the Settings page renders a provider credential form
> generically from `provider.keys`, warning the ticket would double if not. It does, but the design
> is sectioned, pairs the two colours side by side and carries a note about what each drives — so
> the page is bespoke. Storage is still the `web_channel` credential, and field metadata still comes
> from the provider row, so only the layout is hand-written.

***Implementation notes.** Values are `oklch()`, so a hex from an admin form needs conversion — or the tokens must accept arbitrary colour syntax. Override the *raw* vars (`--primary`), not the `--color-*` aliases, which are compiled through `@theme inline`. Hold first paint behind the fetch to avoid a flash of default styling. And the dark palette is currently **dead code** — a complete `.dark` block that nothing ever activates; decide whether theming activates it or it is deleted.*

## 4.9 Localisation

There is **no i18n at all** today. Every user-facing string is a hardcoded English literal — *Type a message*, *Send OTP*, *Reconnecting…* — and `index.html` hardcodes `lang="en"`.

That is a sharper gap than it looks, because the *message content* is already multilingual: flows send whatever language the org authored, and Glific contacts carry a `language_id`. So a Hindi conversation currently sits inside English chrome.

**In scope, and early.** Not because translations are urgent, but because extraction is cheap now — 41 files, roughly 40 strings — and expensive after another few thousand lines. The costly-to-retrofit part is threading the contact's `language_id` through to the client and wiring the string catalogue; shipping actual translations can follow whenever an NGO needs one.

*Also outstanding on the same axis: no RTL support (`components.json` sets `"rtl": false`), and time formatting forces 24-hour while otherwise respecting the browser locale.*

## 4.10 Feature tours

`[Target]` — not started; the widget has no tour dependency yet.

**react-joyride**, for introducing features in-product — pointing out the attach button, the location control, a new custom node — without shipping a manual.

> **Package vetting — Medium risk**
>
> Latest 3.2.0 published 2026-07-09; 7,846 stars; 1.37M weekly downloads; MIT; no security advisories; peer deps `react: "16.8 - 19"`, so React 19.2.8 is supported. **The concern is bus factor:** 133 of 134 commits in the last twelve months are by the sole maintainer. Accepted knowingly — the surface area we depend on is small and replaceable. `driver.js` and `@reactour/tour` are the alternatives if that changes; `intro.js` is AGPL-dual and unsuitable.

Keep the integration shallow: a tour definition per feature, a per-viewer "seen" flag, and no coupling between tour steps and component internals beyond stable selectors. Tours should be skippable, must respect `prefers-reduced-motion`, and must not run on first login — a student's first experience should be the conversation, not a walkthrough.

## 4.11 BigQuery

Glific streams tables to each org's BigQuery dataset via a cron-triggered Oban worker, with a hand-maintained schema and an explicit named-key row builder. Two consequences:

1. The Postgres migration is **inert for BigQuery** until the row builder emits `channel`.
2. **Emitting before patching is a silent, per-org failure.** If the row builder emits `channel` to an org whose BigQuery `messages` table lacks the column, `insertAll` returns fatal `insertErrors`, the job raises with `max_attempts: 1` (no retry), and that org's message sync stalls — with no self-heal and no alert, because the schema-patch path is fire-and-forget.

> **Rollout order — not negotiable**
>
> 1. Ship the Postgres migration. *(inert for BigQuery)*
> 2. Add `channel` as a **NULLABLE STRING** to `message_schema`. **Do not touch the row builder.**
> 3. Bulk-patch every BigQuery-enabled org, then **verify each org's table schema individually** — the patch loop does not report failures.
> 4. **Only then** add `channel` to the row builder and deploy.
>
> Never collapse 2 and 4 ahead of 3.

Historical rows read `NULL`; `COALESCE(channel,'whatsapp')` is the documented idiom for report authors, and no existing dashboard breaks. `flows.channel` has no such caveat: the BigQuery `flows` table is insert-only and never re-synced on update, and an immutable authored-at-creation value can never drift from it.

**This is what the reporting user stories depend on.** Per-channel and deduplicated reach (US9) and channel-labelled session metrics (US10) are BigQuery queries over a `channel` column that does not exist downstream yet — `channel` is still absent from `Glific.BigQuery.Schema` on `master` (#5759). So is "distinct active web contacts per day", which #6258 left to BigQuery for the same reason.

**What did reach BigQuery: nullable phones** `[Today]` #5849. A web contact has no phone, and a `REQUIRED` phone column rejects a whole `insertAll` batch and stalls that organisation's sync for good. The ten contact phone columns are `NULLABLE` in the schema module, pushed to every BigQuery-enabled organisation with the existing `:sync_bigquery` migration before anything could create a phone-less contact, and the sync now logs each table or dataset update BigQuery refuses. This is the same rollout rule as the box above, run for real. One gap remains: the `contacts_messages` view inner-joins on `contact_phone = phone`, so a phone-less contact's messages are absent from it until it joins on `contact_id`.

## 4.12 Testing plan

### What exists

| Layer | Today |
|---|---|
| Backend unit | ExUnit. Tesla.Mock is the standard for external HTTP. `GlificWeb.ChannelCase` now has users — the socket, `RoomChannel` and `Token` suites |
| Backend coverage | ExCoveralls → Codecov, project target **88.25%**, `if_ci_failed: error`. `coveralls.json` no longer skips `lib/glific_web/channels/` — only `user_socket.ex` `[Today]` |
| Widget unit | Vitest, 23 test files. CI `[Today]` — `ci.yml` runs typecheck, lint, unit tests, a production build and the Playwright suite, and `promote-production.yml` fast-forwards a release |
| Full-stack e2e | Cypress — 24 specs, a typed ~25-command support layer, two symmetrical cross-repo CI rigs that boot a real backend + frontend + Postgres behind an ngrok tunnel, 3-way sharding, plus a production smoke test every 27 minutes wired to Instatus |
| Load / performance | **k6** `[Today]` #5797 — `k6/dos/` drives a denial-of-service profile and was what measured the rate-limiting work (200 rps over 12,000 requests). Nothing yet exercises socket concurrency, which is what §4.14 asks for |

### Backend — ExUnit on ChannelCase

**`lib/glific_web/channels/` is out of `coveralls.json`'s skip list** `[Today]`. That skip made sense when the directory held only a thin Absinthe socket declaration; `RoomChannel` contains an authorization check and must not be the one file that can lose coverage without CI noticing. Phase 1 shipped with the skip in place; it has since been narrowed to `user_socket.ex` alone.

Cases that matter more than line coverage:

- `join/3` refusing any topic but `web_channel:conversation` — including another contact's numeric topic — with the same `"unauthorized"`, so it isn't an enumeration oracle.
- **Two contacts isolated**: a broadcast to one contact's PubSub topic reaches that contact's socket exactly once and never another's.
- **Channel isolation**: a contact with both WhatsApp and web history sees only web on join. This is a security property, not formatting.
- A token signed for another organisation's host, with a replaced secret, or past 7 days, is refused; `renew_token` resolving to a different contact is refused.
- The web send gate: no web opt-in, no message.
- Delivery's branches — connected, simulator, disconnected.
- `[Target]` Session eviction: second login evicts the first; the evicted token then fails `connect/3` rather than looping.
- `[Target]` A `profile_id` claim belonging to another contact is rejected.
- Custom-node clause ordering: a Blocks message on a non-web channel downgrades; an empty envelope errors rather than reaching the browser.
- `Repo.put_process_state/1` re-established in the channel process — separate from `connect/3`'s.

### End-to-end — Playwright, scoped to the widget

Playwright in `glific-web-channel` `[Today]` — an `e2e/` suite with a typed support layer, run by `ci.yml` against the production build on Chromium, Firefox and WebKit, with the server mocked; a separate `e2e/live` suite exercises OTP against a real backend. **Scope it there and leave the staff-side flows in Cypress** — the two suites should not overlap. Worth being explicit about the cost: two harnesses, two auth vocabularies, two sets of CI plumbing to maintain, and the existing Cypress rig already boots exactly the environment these tests need. The offsetting arguments are real — native WebSocket inspection, the trace viewer, and a greenfield repo where nothing has to be migrated.

The new problem either way: the widget is a **third repo** that neither existing CI rig clones, so the cross-repo harness needs extending regardless of tool.

Journeys worth covering: first-time OTP → new contact → flow reply (US1) · existing WhatsApp number recognised, no duplicate (US2) · opt-in checkbox recorded and decline not blocking (US3) · reconnect after a dropped socket without duplicate or missing messages · second login evicting the first (§4.5) · a custom node rendering, answering, and showing answered on reload · media upload and playback · OTP resend and rate-limit copy (US17).

### Security testing

Two layers, both automated and run per release rather than once:

- **Static** — a Claude-driven audit across all three repos, targeting the classes a generic scanner misses: cross-tenant leakage through the process-dictionary org scoping, IDOR on any endpoint taking an id, socket authorization, and secret handling. Sobelow should also be *actually enabled* — `.check.exs` currently sets `{:sobelow, false}` and no workflow invokes it, contrary to what the root `CLAUDE.md` claims. Dependency auditing (`mix_audit`) is disabled too.
- **Dynamic** — driven against staging: authenticated-as-A probing B's socket topic, contact enumeration through `join` and OTP, token replay after logout and after eviction, upload endpoint abuse, and OTP brute force.

Explicit non-goal: this does not replace a human review of the auth design. Automated scanning finds implementation slips, not design mistakes — the `web_channel:me` topic error would have passed every scanner.

### Performance

Tool choice is deferred; **what to measure is not** — see §4.14, which names the specific limits and the tests that would establish them.

## 4.13 Monitoring

Glific's observability is AppSignal, with a well-established in-house pattern: `Glific.Appsignal` as the telemetry bridge, per-domain `instrumentation.ex` modules, and `Glific.Appsignal.set_namespace/1` called from each provider shunt. The web channel should follow it exactly rather than invent anything.

> **Two traps to avoid on day one**
>
> **1 · Emitting telemetry is not enough.** This was true when it was written and is no longer: `lib/glific/application.ex` now attaches eleven handlers `[Today]`, and #5797's rate-limit breaches are reported through one of them. The rule still holds for anything new — an event without a matching `attach` produces nothing in production — but the mechanism is now there to attach to.
>
> **2 · Decide the namespace deliberately.** `ignore_namespaces` excludes the three highest-volume webhook paths from APM sampling. A web-channel namespace would *not* be excluded by default, so every socket event is sampled unless we say otherwise — which at socket volumes is a cost decision, not a detail.

### What is counted today `[Today]` #6258, glific-web-channel#22

`Glific.Providers.Web.Instrumentation` reports the web channel as a provider, `provider: "web"`, through
the same counters Gupshup and Maytapi use, so web traffic charts next to WhatsApp in AppSignal. Every
metric carries `organization_id` and nothing else variable — no PII, every event a fixed string — so a
rollout can be judged one organisation at a time.

| Metric | What it counts |
|---|---|
| `provider_receive_count`, `provider_send_count` | Inbound by type; outbound `success` or `error` |
| `provider_action_count` | `otp_send`, `sign_in`, `media_upload_url` — success or failure |
| `web_channel_event_count` | The sign-in funnel (`otp_requested` → `otp_sent` or one `otp_refused_*`, `otp_verified`, `otp_verification_failed`, `sign_in_failed`); `message_sent_staff` vs `message_sent_flow`; `media_upload_issued` vs `media_upload_completed`; `opt_in_recorded` |
| `web_channel_token_count` | `renewed`, `renew_refused_token_expired`, `renew_refused_session_expired`, `renew_refused_invalid`, and `expired` when the sweep closes a room |

User errors — a wrong code, an invalid phone, a rate limit — are not failures in these counts, so the
failure series move only when something on Glific's side breaks and are safe to alert on. Nothing is
written to `trackers`.

The widget runs PostHog (autocapture, pageviews, session replay once enabled in the project) and
Sentry, each loaded lazily and only when its key is set. `cross_subdomain_cookie` is off because every
organisation is a subdomain of `glific.com` and a shared cookie would link one person across
organisations; a link's `?text=`/`?start=` are masked; Sentry sends no default PII; both projects are
to discard client IPs. Autocapture and replay do record visible message text, a deliberate change from
the plan in #6195 — `maskTextSelector: '*'` is the switch if that has to be reversed.

### What to monitor

Still to build, from the list below: connected sockets, joins and leaves, disconnect reasons, join
duration, the presence-gate outcome, latency and alerts.

| Signal | Type | Why it matters |
|---|---|---|
| Connected sockets | Gauge | The single most important number. Nothing measures it today because no Phoenix Channels exist on `master` |
| Joins / leaves | Counter | A leave rate tracking the join rate is a reconnect loop, not usage |
| Disconnect reason | Counter, tagged | Distinguishes normal close from token failure, eviction and transport error |
| Join duration | Distribution | Join runs a 100-row query with a media preload — the most expensive thing a reconnect storm multiplies |
| Presence-gate outcome | Counter | *Connected* vs *absent* on send. A rising absent rate means messages are being silently dropped |
| Undelivered messages | Counter | Directly the §5 item 1 failure. Should be alertable |
| Inbound → reply latency | Distribution | The user-perceived number. Note the existing `[:glific, :message, :sent]` events hardcode `duration: 1` — **no real latency is measured anywhere in Glific today** |
| OTP request / verify / failure | Counter | Failure spikes are either an SMS outage or an attack. `[Today]` — the sign-in funnel above |
| Session evictions | Counter | A high rate means an org is minting per page load (§4.5). Only once eviction exists |
| DB pool queue time | Distribution | Already instrumented as `glific.repo.queue_time`. This is the first thing to blow under a reconnect storm |

**Alerts worth having**, given none exist in-repo today: undelivered-message rate above a threshold; connected sockets dropping sharply (a mass disconnect); OTP failure rate spiking; DB pool queue time crossing a bound. Alert rules currently live only in the AppSignal UI and are not version-controlled — worth changing while adding the first ones that matter.

*There is also **no `/health` or readiness endpoint**. If load-balancer socket draining is ever wanted, that has to exist first. LiveDashboard is already mounted in all environments behind basic auth, and is an immediately useful surface for live socket and process inspection.*

## 4.14 Scaling — limits, and what to measure

**Glific runs one replica today.** That makes the constraints below latent rather than live — but two of them become correctness bugs, not performance problems, the moment a second replica appears.

### The blocker: PubSub is node-local

> **This must be fixed before replica two, not after**
>
> `Phoenix.PubSub` is started as `{Phoenix.PubSub, name: Glific.PubSub}` with **no adapter**, so it defaults to PG2 — which broadcasts across *connected BEAM nodes*. But `libcluster` and `dns_cluster` are not dependencies, there is no `Cluster.Supervisor`, and `rel/env.sh.eex` has `RELEASE_DISTRIBUTION` commented out. **Nodes never connect.**
>
> Consequences at two replicas: a web message published on node A never reaches a socket held on node B; `Presence` reports a connected browser as absent, so the send is marked undelivered; and — *independently of the web channel* — `Absinthe.Subscription` rides the same PubSub, so staff inbox subscriptions break for WhatsApp too.
>
> The fix is small and well-trodden: add `libcluster`, uncomment `RELEASE_DISTRIBUTION`, and let PG2 do its job. It is cheap now and an incident later.

### Maximum sockets per node

Two ceilings, and the binding one is not the obvious one.

| Ceiling | Value | Notes |
|---|---|---|
| **BEAM port limit** | ~65,536 | Every TCP socket consumes a port, and so do DB connections and the hackney pools. `+Q` is **commented out** in `rel/vm.args.eex`, so the default applies. **This binds first.** |
| Host file descriptors | — | `ulimit -n` must exceed `+Q`, or the port limit is never reached |
| Memory, 8 GB node | ~100–150k | At an assumed 30–50 KB per connection (two processes plus TCP buffers) against ~5 GB usable. **This number is an estimate and must be measured** — per-connection cost varies several-fold with buffer tuning |

So the practical ceiling today is **roughly 65k sockets per node, set by a limit nobody chose**. Raising `+Q` moves the ceiling to memory, at which point 8 GB plausibly holds low six figures. Neither number should be trusted until measured.

### The real risk is reconnect storms, not steady state

Holding idle sockets is cheap. **Re-establishing them all at once is not.** On a deploy or node restart, every connected client reconnects on the phoenix JS client's backoff, which starts in the tens of milliseconds. Each reconnect costs at least three database round trips — token verification, contact fetch, and the join query for the last 100 messages with a media preload.

At 20,000 connected clients that is ~60,000 queries arriving within a few seconds, against a connection pool of **20**. The pool saturates, queue time climbs, connects begin failing, and failures trigger further retries. **The failure mode is self-amplifying**, and it is reached at a fraction of the socket ceiling.

One mitigation is in place `[Today]`: `WebChannelSocket.connect/3` charges a per-address budget and a node-wide connect total *before* looking at the token, and answers 503 once the total is spent, so a storm is shed at the cheapest point rather than at the pool. The budget is a ceiling someone must set to the measured capacity (test 3 below), not a substitute for measuring it.

Mitigations still worth designing for: jittered reconnect backoff on the client; a cheaper join (a cursor rather than an unconditional 100-row replay, which also fixes the duplicate-history problem in §5); routing history reads to `Glific.RepoReplica`, which already exists and is currently used only by `Glific.Searches`; and raising the pool for the web-channel path specifically.

### What to test

| # | Test | What it establishes |
|---|---|---|
| 1 | **Per-connection memory** — ramp idle sockets, sample RSS and BEAM memory | The real KB-per-socket figure, replacing the estimate above |
| 2 | **Socket ceiling** — ramp to failure with `+Q` at default, then raised | Confirms the port limit binds first and quantifies what raising it buys |
| 3 | **Reconnect storm** — connect N, restart the node, measure recovery time and error rate | The dominant operational risk. Run at several N to find where the pool breaks |
| 4 | **Join cost under concurrency** — many simultaneous joins | Isolates the 100-message query as the reconnect-storm amplifier |
| 5 | **Fan-out latency** — inbound → flow → outbound at load, p50/p95/p99 | The user-perceived number, and where flow-engine CPU shows up |
| 6 | **Presence cost** — memory and lookup time as tracked entries grow | Whether the CRDT is affordable or should be replaced with a lighter connected-check |
| 7 | **Two-replica correctness** — cross-node delivery with clustering configured | Verifies the PubSub fix before it is needed in production |

**Where:** `glific-staging` exists and auto-deploys on merge to master, so it is viable. Two caveats — CD runs with `MIGRATIONS: false`, so schema changes need a manual step; and staging's replica count and database tier are not in the repo, so a result there is only predictive of production once those are confirmed to match.

### Future work, in order

1. **Clustering** — libcluster plus distribution. Prerequisite for any second replica.
2. **A lighter connected-check** than the Presence CRDT, which replicates full metadata to every node for a question that is a boolean.
3. **Read routing** — history queries to `RepoReplica`, and connection pooling in front of Postgres.
4. **A thin websocket gateway** split from `glific-core`. The motivation is coupling as much as capacity: one application currently holds sockets, the flow engine and Oban, so a flow-engine CPU spike degrades chat delivery. Out of MVP scope; worth filing.

## 4.15 Media uploads

*Added after the messaging work landed (#5663, #5714). It supersedes the prototype's
`POST /web_channel/upload`, which proxied file bytes through Glific into a Glific-owned bucket.*

A beneficiary sends a photo, a voice note or a document. Where those bytes travel, who owns them, and
who can read them afterwards are four separate decisions, and only the first three are settled.

### The shape

The browser uploads **directly to the organisation's own Google Cloud Storage bucket**. Glific never
sees the file:

```
1 · browser  →  POST /api/v1/web_channel/upload-url   { type, content_type, size }
2 · Glific   →  a V4 pre-signed PUT URL, valid for minutes, bound to one object
3 · browser  →  PUT the bytes straight to storage.googleapis.com
4 · browser  →  socket "new_media_message" { type, url, content_type }
5 · Glific   →  signed HEAD on the object; verify it; then persist the message
```

### Decisions taken

| # | Decision | Why |
|---|---|---|
| 1 | **Direct to the NGO's bucket, never through Glific** | An earlier design put uploads in a Glific bucket with a 7-day expiry and a background sync to the NGO's, mirroring how BSP media is handled. Reversed: the file is the NGO's data from the moment it exists, and a copy sitting in Glific's bucket is a second place it can leak from. The consequence is that **enabling the web channel now requires an organisation to configure GCS** (#5711). |
| 2 | **A pre-signed PUT per upload, not a shared credential** | The browser never holds anything reusable. The URL binds the method, the object name, the content type and an expiry — it cannot be replayed for a different object or a different type. |
| 3 | **Signed with the organisation's own service-account key, passed as an argument** | `Glific.GCS.SignedUrl` takes the credential as a function argument. waffle's signer and the old `GCS.load_goth/1` both stashed `client_email`/`private_key` in `Goth.Config`, a single GenServer slot shared by every organisation on the node — two organisations signing at the same time could interleave and sign with each other's identity. Multi-tenant correctness, not preference. |
| 4 | **The server owns the object name and the file extension** | Objects are `uploads/<uuid>.<ext>`. The UUID is so a file cannot be guessed or attributed to an organisation from its URL. The extension is derived **server-side from the validated content type** — an earlier version took it from the client, which is a path-traversal and stored-XSS hole. |
| 5 | **The object is verified *after* the upload, not before** | A signed PUT URL cannot constrain size and cannot inspect bytes, so anything the client declares at step 1 is a claim. After the upload Glific reads the object's real metadata and checks it against the declared content type, the type allowlist and the size limit. A message whose object fails is refused. |
| 6 | **Metadata is read with a signed HEAD, not an anonymous GET** | So the check does not depend on the bucket being publicly readable, and so it stays correct if #5715 makes media private. A HEAD also means the bytes never cross the wire. |
| 7 | **`url`, `source_url` and `gcs_url` all take the same value at creation** | The file is already in the organisation's bucket, so there is nothing to sync. `is_nil(gcs_url)` is what `GCS.base_query/1` and `GcsWorker` gate on, so leaving it nil would have them re-download and re-upload the file into the same bucket under a second name. |
| 8 | **The socket only accepts a URL this server issued** | `new_media_message` rejects any URL that is not on the expected host and under this organisation's own upload prefix, so the socket cannot be used to attach an arbitrary internet URL to a conversation. |
| 9 | **The accepted type list is wider than WhatsApp's** | A browser produces `webp` images and `webm`/`m4a` audio that WhatsApp never sends, and desktop users attach Office documents. Sizes still follow WhatsApp's limits per type — see the open question below. |

### Open questions

Ordered by what they block.

**1 · Can media be private? — decided for v1: no. Deferred to #5715**

Media stays in the organisation's own **public** bucket and the raw URL is rendered straight to the
client. An unguessable v4 UUID object name is the only thing between a URL and the file: anyone who
obtains one has it permanently, and links leak. **That is obscurity, not access control**, and v1
accepts it deliberately.

Two things make the trade hold. It is the status quo for every other kind of Glific media, WhatsApp
included, so the web channel inherits an exposure rather than creating one. And the flip is not a
web-channel change at all — the BSP and OpenAI both fetch media URLs **server-side with no Glific
session**, so a private bucket takes WhatsApp media down for every organisation unless each is
handled first.

#5715 is that work and carries the consequences in full. It has a compliance dimension and should be
scheduled before an organisation handling sensitive beneficiary material is onboarded — not deferred
indefinitely because v1 got away with it.

**2 · Brand assets need the opposite policy — moot in v1, blocking for #5715**

The display picture and favicon (#5711) render on the **sign-in page, before anyone authenticates**.
They cannot be behind an authorising redirect. So "the NGO's bucket is private" and "the NGO's brand
assets are public" have to be true at once — either two buckets, or two prefixes with different
policies. #5711 currently asks NGOs to disable public URLs, which contradicts both this and the point
above. With v1 keeping buckets public that instruction is simply wrong today and should be removed;
it becomes a real design question when #5715 flips them.

**3 · CORS on a real bucket is unverified — engineering, tracked in #5722**

The browser PUTs across origins to `storage.googleapis.com`. No test suite can see a CORS rejection —
it happens in the browser, against Google's servers. This is the most likely first failure when a new
organisation configures its bucket. Glific hands out a signed URL and never learns directly whether the
upload happened, but the gap is now visible: `media_upload_issued` against `media_upload_completed`,
per organisation, in AppSignal (#6258).

**4 · Nobody owns cleanup — needs an engineering decision**

An object whose verification fails at step 5 stays in the bucket, unreferenced. So does one uploaded
by a client that never sends the socket message. The current answer is "a bucket lifecycle rule", which
no one has written, and which lives in the NGO's project rather than ours. Either it becomes part of
the configuration #5711 walks an NGO through, or Glific needs a sweep of its own.

**5 · An organisation without GCS cannot enable the web channel — needs a product answer**

A direct consequence of decision 1. Configuring GCS is a real barrier for a small NGO: a Google Cloud
project, a bucket, a service account, a key. Is that acceptable for every organisation, or does the
smallest tier need a Glific-hosted fallback — which is exactly the design that was reversed? If it is
acceptable, the failure needs to be legible: today an organisation that switches the channel on without
GCS gets uploads that fail at the moment a beneficiary tries to send a photo.

**6 · Retention and deletion — needs a product answer**

Message rows are Glific's; the objects are the NGO's. Erasing an organisation deletes its rows
(`Erase.org_data_deletion_order/0`) and leaves every file in its bucket. A beneficiary asking to be
forgotten is the same gap, one contact wide. Not a bug — nobody decided otherwise — but it should be a
decision rather than an omission.

**7 · Size limits are inherited from WhatsApp — needs a product answer**

Per-type limits mirror WhatsApp's, because that is where they came from. The web channel has no BSP
constraining them. Whether a beneficiary on a browser should be able to send a larger file than one on
WhatsApp is a product question nobody has been asked.

---

# Part 5 — Technical debt

*Verified, not speculative. Grouped so the list is reviewable in one pass — scattering these across sections is how they stay invisible.*

## 5 Known technical debt

### Data model

| # | Debt | What it costs | Blocks? |
|---|---|---|---|
| 1 | **`contacts.fields` and `profiles.fields` both exist** and are bidirectionally synced — `switch_profile/2` copies profile → contact, `ContactField.maybe_update_profile_field/2` mirrors contact → profile | Two sources of truth for the same data. A reader cannot tell which is authoritative, and every field write has to remember to do both. This is the confusion that made "should identities reuse profiles?" hard to answer | No — but it should be resolved before anything else is layered on profiles |
| 2 | **`profile_id` is populated by database triggers, not by Elixir.** Nothing in `lib/` ever assigns it — instead four plpgsql triggers do, each reading `contacts.active_profile_id`: `message_before_insert_callback` on `messages`, plus `update_profile_id_on_new_flow_context`, `…_new_flow_result` and `…_new_contact_history` | Attribution *works*, including on the web channel, for free. But it is invisible to anyone reading the Elixir — a developer greps for `profile_id`, finds only reads, and reasonably concludes it is dead. It also silently pins attribution to whichever profile was active *at insert time*, which is correct but undocumented | No — and it means "leave `profile_id` unset for web" was never implementable; the trigger sets it regardless |
| 3 | **`profiles.type` is unused.** `Profiles.filter_with/2` handles only `contact_id` and `is_active`; `type` is written from the flow action and never read | A public field in the GraphQL API that means nothing. It is also a tempting place to put a channel — which would rebuild the identity table inside profiles | No |
| 4 | **`bsp_` prefixes on channels with no BSP.** `bsp_status` and `bsp_message_id` now apply to web, and would to Telegram | Naming that actively misleads. Inbound web messages are stamped `bsp_status: :delivered` on a channel where no BSP exists | No. Renaming touches BigQuery and the GraphQL surface, so it needs its own plan |
| 5 | ~~`searches.ex` filters `contact_type in ["WABA","WABA+WA"]`~~ — **resolved** `[Today]` #5878. `Searches.where_in_inbox/1` also admits a contact holding a web identity, across the main list, search and every status tab, and web usernames are searchable by prefix (managers and above) | It made a web-only contact silently absent from the staff inbox. A Telegram contact will need its channel added to the same condition | — |

### Backend

| # | Debt | What it costs | Blocks? |
|---|---|---|---|
| 6 | **`Communications.WebMessage` is a fork** of `Communications.Message`, not a reuse | Every future ingest fix must be made twice, and one will be missed. It was forked because the original unconditionally does two WhatsApp-specific things: phone-keyed contact resolution, and `set_session_status(contact, :session)` — the 24-hour window, applied to every channel. #5775 widened the fork rather than closing it: the web path now enqueues `Processor.MessageWorker` itself, so the handoff to the flow engine exists in both modules. #5842 removed the first reason — the web path takes the socket's authenticated contact and never looks a sender up by phone — but the fork remains | **Yes** for channel #3. This is the dispatch-seam work |
| 7 | **The bare rescue.** `send_message/2` ends in `rescue _ -> log_error(message, "Could not send message to contact: Check Gupshup Setting")` | Any exception from any adapter is reported to the user as a Gupshup configuration problem. A new channel inherits a misleading error path on day one, and real bugs hide behind it | No, but fix it while building dispatch |
| 8 | **`@type_to_token` has no catch-all** — an unmapped message type raises rather than returning an error | Why the Blocks type must be intercepted upstream. The clause ordering that does so is a correctness requirement enforced only by a comment | No |
| 9 | ~~Telemetry events have no permanent handler~~ — **resolved** `[Today]`. `lib/glific/application.ex` now attaches eleven handlers, one of which reports #5797's rate-limit breaches | It cost production metrics emitted into the void for as long as it stood. The rule it implies still applies to every new event: emitting is not collecting | — |
| 10 | **No real latency is measured anywhere.** `[:glific, :message, :sent]` and `:received` hardcode `duration: 1`, with a source comment saying so | There is no baseline for "how fast is Glific today", so no way to tell whether the web channel made anything worse | No |
| 11 | **Every web-channel action runs as the organisation's root user** | The highest-privilege principal in the tenant performs end-user actions. Sound only because the handlers are narrow and never act on a user-supplied id — an invariant nothing enforces | No, but it should be a named review item on every new handler |

### Infrastructure and CI

| # | Debt | What it costs | Blocks? |
|---|---|---|---|
| 12 | **Sobelow does not run in CI.** `.check.exs` sets `{:sobelow, false}` and no workflow invokes it — contrary to the root `CLAUDE.md`, which claims CI covers it. `mix_audit` is disabled too, and `hex.audit` is never invoked | We believe we have security and dependency scanning that we do not have. The documentation asserting otherwise is the dangerous part | No |
| 13 | **`+Q` is commented out** in `rel/vm.args.eex` | The default BEAM port ceiling (~65k) caps concurrent websockets below what the hardware could hold — a limit nobody chose (§4.14) | Not for MVP; yes at scale |
| 14 | **PubSub has no distributed adapter** and release distribution is commented out | Latent at one replica. At two, web delivery and staff GraphQL subscriptions both break — silently (§4.14) | **Yes** before replica two |
| 15 | **No `/health` or readiness endpoint** | No load-balancer socket draining, no HTTP-level uptime probe. Uptime is currently inferred from a Cypress smoke test running every 27 minutes | No |
| 16 | ~~`coveralls.json` skips `lib/glific_web/channels/`~~ — **resolved** `[Today]`. Only `user_socket.ex` is still skipped | Web-channel code, including `RoomChannel`, escaped the 88.25% Codecov gate through Phase 1 | — |
| 17 | ~~`glific-web-channel` has no CI~~ — **resolved** `[Today]` | `ci.yml` runs typecheck, lint, unit tests and a production build on push and PR | — |

### Widget

| # | Debt | What it costs | Blocks? |
|---|---|---|---|
| 18 | **Dark mode is dead code** — a complete `.dark` palette that nothing ever activates | Maintenance surface with no user. Either wire it to the theme work or delete it | No |
| 19 | **Send-failure UX** — partly resolved `[Today]` glific-web-channel#21: the contact's own messages show a single tick until the server accepts them, then a double tick, and a send that fails or never leaves keeps the single tick. No blue read ticks — the widget cannot know when staff read a message. Still no offline queue and no automatic retry | Without idempotency (§4.4) a retry could double-send, so the single tick is the honest state for now | No |
| 20 | ~~No session-expiry handling~~ — **resolved** `[Today]`. `useSessionRefresh` renews on `token_expiring`, and `session_expired` and `web_channel_disabled` sign the contact out rather than leaving a "Reconnecting…" label | — | — |
| 21 | **Stale `README` and `bunnyshell.yaml`** — the structure section predates `blocks/` and `hooks/`, the documented dev proxy port is wrong, and `BUNNYSHELL.md`'s hostname table doesn't match the yaml | Onboarding friction, and `# CONFIRM` markers left in config | No |

---

# Part 6 — Product user scenarios

*Lifted from the Cross-Channel User Stories companion, with each story mapped to the design section that answers it.*

## 6 User scenarios and coverage

> **Numbering in the source needs a pass**
>
> **US4 is used three times** — once in Epic 1 (shared phone) and twice in Epic 2 (shared contact data; independent flow state). **Epic 5 is absent entirely**, as are US5, US6, US11 and US14–16. The refs below preserve the source labels and disambiguate the collisions as `US4a/b/c`; the gaps may be deliberate or may be missing stories, and that is worth confirming before the plan is cut against them.

### Epic 1 — Fresh & transitioning users: landing and identity

| Ref | Story | Design coverage | Status |
|---|---|---|---|
| US1 `[Risk]` | First-time web visitor with no WhatsApp history completes phone + OTP and lands on a journey. No matching contact ⇒ create one. A declined WhatsApp opt-in never blocks web access | §4.4 OTP endpoints, §4.5 auth. Default flows do not run on web (§2.2), so the journey starts from a web flow's keyword — typed, or carried by a `?start=` link | `[Today]` |
| US2 `[Risk]` | Existing WhatsApp user tapping a web link is recognised by phone. No duplicate contact. Contact fields, flow variables and collection membership load. **Web starts its own journey** — no replay of WhatsApp progress | §2.2 identities · §2.3 per-channel history. OTP login resolves the phone's contact; an NGO login links through a WhatsApp-confirmed `phone` claim. The channel filter on `list_conversation_messages/3` is what makes "own journey" true | `[Today]` |
| US3 `[Risk]` | Explicit, unchecked-by-default WhatsApp opt-in at the OTP step. Consent or decline recorded with a timestamp. If the number has no WhatsApp account, opt-in fails silently without erroring the OTP flow | §4.2 #11. **What shipped is web consent, not WhatsApp opt-in:** a required checkbox at sign-in, sent as `optin` on `verify-otp` and recorded on the web identity with its time and method (#5913, glific-web-channel#17). It does not touch `contacts.optin_*`, and declining it means not signing in. A separate WhatsApp opt-in control at the OTP step is not built | `[Target]` for the WhatsApp opt-in |
| US4a `[Today]` in part | Students sharing a household phone keep separate progress. "Contact profile nodes to be compatible with web channel" | §2.2 profiles vs identities · §4.5. Profiles apply on web through `active_profile_id` and the Switch Profile action; the `profile_id` token claim was not built | `[Today]` via flows · flagged open in the source |

***One tension to resolve in US2.** The story title says the user wants Glific to "load my existing history", but the acceptance criteria say web starts its own journey with no replay of WhatsApp progress. The criteria are what this design implements — shared *contact* data, separate *conversation*. Worth aligning the wording so nobody builds to the title.*

### Epic 2 — Multi-channel and simultaneous usage

| Ref | Story | Design coverage | Status |
|---|---|---|---|
| US4b `[Risk]` | Contact fields, flow variables and collection membership shared across channels; only the in-progress flow run is channel-specific | §2.1 — one contact, one `contacts` row. This is the core omnichannel property and needs no new work | `[Today]` |
| US4c `[Risk]` | Each channel keeps its own active-flow-run pointer. No auto-resume or auto-skip across channels without explicit org configuration | §2.3 `flow_contexts.channel`. Staff can also terminate one channel's flows and clear one channel's conversation (#6217) | `[Today]` |

### Epic 3 — Flow and node compatibility (builder-facing)

| Ref | Story | Design coverage | Status |
|---|---|---|---|
| US7 | NGO staff preview a flow as it will appear on a given channel before publishing | **New work in `glific-frontend`.** The simulator exists for WhatsApp; a channel toggle plus web rendering is the gap. §4.6 custom-node previews are per-namespace and already specified | `[Target]` |
| US8 | Channel-support badge on flows; the flow list grouped by channel; "share responder link" generates a channel-specific link | §2.2 authored `flows.channel`, filterable on `flows` (#5781, glific-frontend#4182). The link exists on the widget side — `?start=<keyword>` and `?text=` (§2.2); showing and copying it per flow in glific-frontend is the remaining work | `[Today]` in part |

### Epic 4 — Admin visibility and reporting

| Ref | Story | Design coverage | Status |
|---|---|---|---|
| US9 | Per-channel contact counts plus one combined, deduplicated reached / active / engaged figure | §4.11 — depends on `channel` reaching BigQuery, which is deferred to production rollout. Deduplication is natural because one human is one contact | `[Target]` |
| US10 | Session metrics labelled or filterable as web-specific; WhatsApp-only contacts never show blank session fields | §4.11. "Session" means something different per channel — a web socket session versus WhatsApp's 24-hour window — so the labelling is the substance, not cosmetics | `[Target]` |
| US12 | One contact profile showing activity across both channels | §2.1 — true structurally. The profile lists the contact's identities (#5878, glific-frontend#4204), and History tags web logins and flow stops with their channel (#6217, glific-frontend#4229) | `[Today]` in part |
| US13 | Web-channel infrastructure cost alongside WhatsApp/Gupshup cost, attributed per org | **Out of scope for this design.** Ties to the separate Billing & Subscriptions work — the source note asks to confirm one dashboard, not two | Not covered |

### Epic 6 — Failure and recovery

| Ref | Story | Design coverage | Status |
|---|---|---|---|
| US17 `[Risk]` | OTP resend with reasonable rate limiting; a fallback contact path (e.g. a WhatsApp support link) after repeated failures | §4.4. Rate limiting exists (#5797, #5814): one code per phone per 30 s, a per-address budget, at most 5 attempts per code. The fallback contact path is not built | `[Today]` in part |
| US18 | Recovery after losing access to the verified number | **No committed solution.** There is no email or alternate identity today, so this likely needs a facilitator-assisted path. The source explicitly says not to build silently around the gap — and this design does not | Open · flagged |

> **What the stories add that this design did not already have**
>
> Three things, all in Part 7's plan: **US3's WhatsApp opt-in consent** at the OTP step, which is a genuinely new requirement; **US7 and US8's builder-facing surfaces** — channel preview, badges, grouped flow list, channel-specific responder links — which are frontend work this design had not scoped; and **US17's OTP resilience**, which converges with the rate-limiting hardening the prototype needs anyway.

---

# Part 7 — Implementation plan

*Deployable increments, each one shippable to real users for feedback before the next begins.*

> **This part is now a record of how Phase 1 was planned, not a live plan.** Phase 1 shipped —
> the epic is #5659 and the PRs are listed under Status markers in Part 1. The estimates and the
> chunking are kept because the assumptions behind them are worth checking against what the work
> actually cost, not because anything here is still scheduled. **Phase 2 is #5702**, and its
> sub-tickets are the live list.

**Where each chunk stands on 2026-11-29**, so the plan can be read against what happened:

| # | Done | Not done |
|---|---|---|
| M0 | Upload authenticated; OTP rate limiting; coverage skip removed; widget CI with Playwright; OTP bypass gone; first web metrics (#6258) | Socket-level metrics (connected sockets, joins, disconnect reasons) |
| M1 | `contact_identities`; nullable `contacts.phone`; the lookup audit and Credo check; inbox and search widened; NGO-token login (#5842–#5878) | `contacts.channels` — dropped, not deferred |
| M2 | — | The dispatch seam, `WebMessage` convergence, `{:ok, :deferred}`, the bare rescue |
| M3 | Session-expiry handling and status ticks in the widget | One session per contact, `jti`, `channel_message_id` idempotency, a cursor join |
| M4 | US1, US2; web consent recorded on the web identity and required to send (#5913) | US3's WhatsApp opt-in at the OTP step; the `profile_id` claim |
| M5 | Branding (#5675, #5772), readable shades (glific-web-channel#18) | i18n, the dark palette decision |
| M6 | `flows.channel` with a publish gate (#5781); `?start=` links; web flows hidden from triggers | Channel preview in the simulator; per-flow link sharing in glific-frontend |
| M7 | — | Custom nodes (#5704) |
| M8 | Nullable phones in BigQuery | `channel` in BigQuery (#5759) and the reporting stories |
| M9 | A node-wide socket connect budget | Clustering, `+Q`, `/health`, the §4.14 tests, alerts |

Work no chunk anticipated: the single per-organisation signing secret (#5909), keyword routing by
channel (#6107), per-channel terminate and clear (#6217), and moving WhatsApp consent onto identities
(#5913, #6061).

## 7 MVP chunks and estimates

> **What the numbers assume**
>
> - **Two developers working in parallel**, building and reviewing each other's work.
> - **AI-driven implementation** — the build column is compressed accordingly.
> - **The prototype exists and needs refinement, not rewriting.** Where a chunk is mostly prototype hardening, that is stated.
> - **Review & soak is separate** — PR review, staging deployment, and fixing what real use surfaces. AI compresses building far more than it compresses waiting for users to try something, so collapsing these two columns would flatter the plan.
> - Elapsed assumes ~60 combined productive hours per week across the pair.

| # | Chunk | What ships | Build | Review & soak | Total |
|---|---|---|---|---|---|
| M0 | **Make the prototype safe** | Compile-time guard on the `"9999"` OTP bypass · authenticate the upload endpoint · OTP rate limiting, phone-format validation and resend (**US17**) · remove the `channels/` coverage skip and write the ChannelCase suite · CI for `glific-web-channel` · attach the telemetry handler and add the first socket metrics. *Deployable to a pilot org.* | 40 h | 16 h | 56 h |
| M1 | **Identity foundation** | `contact_identities` + backfill · `contacts.phone` nullable · `contacts.channels` + GIN index · the ~34-site semantic audit · widen the `searches.ex` `contact_type` filter so new-channel contacts appear in the inbox · `maybe_create_contact/1` resolves through identities with the existing on-conflict handling. *Phone-less contacts become possible. Unblocks Telegram entirely.* | 80 h | 32 h | 112 h |
| M2 | **Dispatch seam** | `Communications.dispatch` routing on `message.channel` · converge `WebMessage` back into `Communications.Message` · move the session-window check behind the channel abstraction · widen `MessageBehaviour` with `{:ok, :deferred}` and pause/resume flows on reconnect · narrow the bare rescue. *No visible change — except messages to disconnected browsers stop being silently lost.* | 56 h | 24 h | 80 h |
| M3 | **Session & reliability** | One session per contact, enforced in `connect/3` against a stored session id · mandatory `jti` · `channel_message_id` idempotency, including the index re-scoping and the trigger migration · replace the unconditional 100-message join replay with a cursor · send-status and failure UX in the widget · session-expiry handling. *Conversations become trustworthy: no duplicates, no ghost sends, no repeated history.* | 40 h | 16 h | 56 h |
| M4 | **Identity & consent journeys** | **US1** new visitor → new contact → flow · **US2** existing WhatsApp number recognised with no duplicate · **US3** explicit opt-in control, consent and decline recorded with timestamps, silent failure when the number has no WhatsApp · **US4a** profiles on the web channel, including the `profile_id` claim and its ownership check. *The identity stories are complete end to end.* | 32 h | 16 h | 48 h |
| M5 | **Branding & localisation** | Theme storage and admin fields · `GET /theme` · runtime token application with computed foreground contrast · resolve the dead dark-mode palette · i18n extraction across ~40 strings and threading the contact's `language_id` through. *An NGO's widget looks like theirs and speaks the contact's language.* | 48 h | 16 h | 64 h |
| M6 | **Builder surfaces** | **US8** channel badge on flows, flow list grouped by channel, channel-specific responder links · **US7** channel preview toggle in the simulator rendering the flow as web. *NGO staff can tell what a flow will do before publishing it.* | 48 h | 16 h | 64 h |
| M7 | **Custom nodes hardening** | Mostly built. Authoring form and preset gallery · envelope and block-schema validation on save · per-namespace preview · answered-state persistence · fallback-and-notify on unsupported channels. *Rich in-conversation UI authorable by staff.* | 24 h | 12 h | 36 h |
| M8 | **Reporting** | The four-step BigQuery rollout with per-org schema verification · **US9** per-channel and deduplicated reach · **US10** channel-scoped session metrics · **US12** channel shown on the unified contact profile. *NGOs can see what the web channel is actually doing.* | 40 h | 20 h | 60 h |
| M9 | **Scale readiness** | libcluster and distribution · raise `+Q` · `/health` endpoint · the seven performance tests in §4.14 on staging · complete the monitoring set and the first alert rules. *Second replica becomes safe; real ceilings are known rather than estimated.* | 40 h | 24 h | 64 h |
| **Total** | **448 h** | **192 h** | **640 h** |

*At ~60 combined hours per week, **640 hours is roughly 10–11 weeks elapsed** — assuming the pair is not doing anything else, which is the assumption most likely to be wrong.*

### Sequencing and parallelism

```mermaid
flowchart LR
  M0["M0 · Make safe"] --> M1["M1 · Identity"]
  M0 --> M3["M3 · Session"]
  M1 --> M2["M2 · Dispatch"]
  M1 --> M4["M4 · Journeys"]
  M2 --> M8["M8 · Reporting"]
  M3 --> M4
  M0 --> M5["M5 · Branding + i18n"]
  M1 --> M6["M6 · Builder"]
  M0 --> M7["M7 · Custom nodes"]
  M2 --> M9["M9 · Scale"]
  classDef crit fill:#ffe3e3,stroke:#c92a2a,color:#7d1a1a
  classDef norm fill:#e8f0ea,stroke:#0b7a45,color:#073f24
  class M0,M1,M2 crit
  class M3,M4,M5,M6,M7,M8,M9 norm
```

**The critical path is M0 → M1 → M2.** Everything else can be scheduled around it, which is what makes two developers useful rather than merely twice as expensive: one carries the critical path while the other takes M3, M5 and M7, none of which depend on identities.

**M1 is the estimate to distrust.** Eighty hours assumes the 34-site audit finds what we expect. Each site has to be individually classified as *"who is this"* or *"how do I reach them on WhatsApp"*, several sit inside thinly-tested per-NGO client modules, and a mechanical substitution produces code that compiles and is wrong. If any chunk overruns, it is this one.

**M0 is the one worth shipping fastest.** Everything in it is either a security fix or a prerequisite for trusting the numbers everything else is judged by — and until it lands, the prototype cannot be put in front of a real user at all.

### What is deliberately not in this plan

- **The embeddable widget** (§4.1) — shadow DOM, host script, origin allowlisting. Its own project.
- **Telegram** — unblocked by M1 and M2, but not scoped here. Once those land it is genuinely a parser, an adapter and a dispatch clause, plus the four named gaps in §3.1.
- **RCS** — needs a saga layer and a channel-selection policy above the dispatch seam (§3.2), and the commercial constraints should be settled before any engineering.
- **US13 web-channel cost visibility** — belongs to the separate Billing & Subscriptions work.
- **US18 recovery after losing the verified number** — no committed solution; likely a facilitator-assisted path. Flagged, not silently designed around.
- **Most of Part 5's technical debt.** Only the items that block — the `contact_type` filter, the `WebMessage` fork, the missing CI, and the coverage skip — are inside these chunks. The rest is recorded so it can be scheduled deliberately rather than discovered.

---

*Draft for engineering review · claims marked `[Today]` `[Prototype]` `[Target]` `[Risk]` · §4 is the section intended to move into the repo as implementation detail*


---

# Open items

Decisions and gaps that are **not** resolved in this document. Recorded so they are scheduled rather
than rediscovered.

## Needs a product answer

- **User-story numbering.** `US4` is used three times in the source (Epic 1 shared-phone; Epic 2
  shared-data; Epic 2 flow-state — disambiguated here as US4a/b/c). **Epic 5 is absent entirely**, as
  are US5, US6, US11 and US14–16. Confirm whether those are deliberate gaps or missing stories.
- **US2's title contradicts its acceptance criteria.** The title says the user wants Glific to "load my
  existing history"; the criteria say web starts its own journey with no replay of WhatsApp progress.
  This design implements the criteria. Align the wording.
- **US18 — recovery after losing the verified number.** No committed solution. There is no email or
  alternate identity today, so it likely needs a facilitator-assisted path. Flagged, not designed around.
- **US13 — web-channel cost visibility.** Belongs to the separate Billing & Subscriptions work. The
  source asks to confirm one dashboard, not two.
- **Media uploads — five product questions**, each stated in full in §4.15: whether media can be made
  private (#5715, the one with a compliance dimension), how brand assets stay public if it is, whether
  requiring GCS is an acceptable barrier for a small NGO, what happens to files on erasure, and whether
  web file-size limits should still be WhatsApp's.
- **Web opt-out.** Web consent can be recorded four ways and is required to send, but cannot be
  withdrawn: there is no web opt-out API, and a web flow's opt-out action withdraws the contact's
  *WhatsApp* consent (#5913). Either support it or refuse that action when a web flow is published.
- **US3's WhatsApp opt-in at the OTP step.** What shipped is web consent (§6). Whether the sign-in
  screen should also offer WhatsApp opt-in is still a product call.
- **Group flows on web.** `startGroupFlow` and scheduled broadcasts still run as WhatsApp, and
  `message_broadcasts.channel` is dormant. Decide whether a collection flow can run on web at all,
  given that only opted-in, connected contacts are reachable there.
- **Session analytics and privacy.** The widget's PostHog autocapture and session replay record
  visible message text from beneficiaries (§4.13). Confirm that is acceptable per organisation, or
  mask text in recordings.

## Needs an engineering decision

- **GraphQL deprecation strategy for the `bsp_message_id` → `channel_message_id` rename** (§4.2 #12).
  The field is exposed once in `message_types.ex:51` and consumed by our own frontend only in simulator
  mocks — but it is still a public API change. Proposal: expose both names in Absinthe for one release,
  with `bsp_message_id` deprecated, rather than a hard cut. Not decided.
- **Whether the dark-mode palette is wired to theming or deleted** (§4.8).
- **Whether `+Q` is raised now or at the point a second replica is added** (§4.14).
- **Who owns cleanup of orphaned upload objects** (§4.15) — a lifecycle rule in the NGO's project, or a
  sweep of Glific's own.
- **Whether one session per contact is still wanted** (§4.5). Several tabs and devices coexist today
  and nothing has broken; eviction would need a stored session id and an NGO-side `jti` the shipped
  contract does not have.
- **Switching WhatsApp reads to identities, then dropping the `contacts` columns** (#5893). The
  backfill's `find_mismatches` and `find_stale_identities` must report clean first (#6061).
- **A username equal to someone's phone** fails that phone's OTP login with a 500; a 409 is the
  agreed follow-up (#5909).
- **A replaced signing secret reaches other nodes only when their organisation cache expires** (up
  to 24 hours) — the same as every credential today, but sharper here because replacing the secret
  is the only revocation lever (#5909).
- **The `contacts_messages` BigQuery view** joins on phone, so phone-less contacts' messages are
  missing from it (§4.11).
- **Browser origins for an NGO's own UI.** The socket uses the endpoint-wide `check_origin`
  (`REQUEST_ORIGIN`, `REQUEST_ORIGIN_WILDCARD`), so a partner serving its own chat UI from its own
  domain is refused unless that origin is added (§4.1).

## Reconciled elsewhere in this directory

[api-auth-design.md](./api-auth-design.md) and [ngo-api-integration.md](./ngo-api-integration.md)
predated most of Phase 2 and were reconciled on 2026-11-29: each now opens with what shipped instead
of what it proposed, and the review findings in api-auth-design §10 are annotated where resolved. The
[`research/`](./research/) files are point-in-time inventories and were left as written.

## Corrected since earlier drafts

Recorded because each was stated wrongly at some point and someone may have read it:

- **`profile_id` is not a dormant column.** Four plpgsql triggers populate it from
  `contacts.active_profile_id` — on `messages`, `flow_contexts`, `flow_results` and
  `contact_histories`. Attribution works today, including on the web channel. See §5 #2.
- **The joinable topic is constant; the PubSub topic is per-contact.** A `web_channel:me` proposal
  was implemented and withdrawn because in Phoenix the channel topic *is* the PubSub topic. #5864
  later separated the two: clients join `web_channel:conversation`, and the channel relays from the
  per-contact PubSub topic, to which nothing on the joinable topic is ever broadcast. See §4.4.
- **There is no signing-keys table, no `kid`, and no `secret_key_base`-derived key.** One secret per
  organisation signs and verifies every web-channel token, and the organisation comes from the host
  (#5909). See §4.5.
- **Token lifetimes are 48 hours and 7 days**, not one hour and 24 hours (#6239).
- **`Repo.get_by(Contact, %{phone: nil})` raises**; it does not return an arbitrary contact, as §2.2
  once said. The real hazard was `where: is_nil(c.phone)` (#5842).
- **`?start=` links send an ordinary message.** No `start_flow` socket event exists (§2.2).
- **Triggers on web flows are refused at creation only.** The fire-time skip and notification were
  not built (§2.2).
- **`channel` is a Postgres enum, not a varchar.** Earlier drafts recorded the varchar as settled
  and justified it as "no migration per channel". The column is `message_channel_enum`; adding a
  channel costs one `ALTER TYPE`. See §2.2 for the measurements that reopened it.
- **A flow's channel is authored at creation, not derived on every save.** §2.2 argued the
  derived case and argued it well. It was overruled because the flow editor filters its node
  palette by channel, so the channel has to exist before there are nodes, and because product
  asked for it to be something an author picks and sees. `flows.channel` replaces the `channels`
  array #5709 shipped, which nothing ever read. It is also immutable once the flow exists.
- **The endpoint is `/branding`, not `/theme`**, and it carries the business profile as well as
  the palette. It answers 200 with `enabled: false` when the channel is off rather than 404, so the
  widget can name the organisation and its WhatsApp number on the disabled page.
- **`update_name`, `contact_updated` and `session_ended` are not socket events.** They were listed
  in §4.4 and never built. The events that exist are in that table now.
- **The `channel` default was never dropped.** §2.3 specified ship-with-default → stamp every
  insert → drop the default and require the field. Only the first step happened, so a forgotten
  stamp still becomes a silent WhatsApp send.
- **Two organisation switches, not one.** `web_channel_enabled` is Glific's; an active
  `web_channel` credential is the organisation's own, set on the Settings page. Both must be on,
  and switching the second off closes every open room (#5772).
