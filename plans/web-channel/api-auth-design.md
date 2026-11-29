# Glific Web Channel — API Authentication

> ## Status (2026-11-29)
>
> This document is the **design record**: how the web channel's authentication was reasoned out,
> including choices that were later overruled. It is not the contract. What is shipped on `master`
> is described by:
>
> - the Bruno collection's web channel docs, `api.docs/glific_api/web-channel/folder.yml` (the NGO
>   contract: token claims, socket, events). It replaced `api.docs/includes/_web_channel.md`, which
>   #6192 removed when the collection moved to OpenCollection YAML;
> - `plans/contact-identities-design.md` (identities, linking, the NGO token). Its §5 still
>   describes two rotating secrets and a 24 h cap; on that point the code and the Bruno docs are
>   current (#5909, #6239).
>
> The normative sections below (§2, §3, §4, §6, §7) have been corrected to match `master`. Where a
> choice was overruled, the original reasoning is kept in a sentence or two and marked
> **Overruled**. §10 is the August 2026 review, kept as written, with resolved findings marked.
>
> | Designed here | Shipped | PR |
> |---|---|---|
> | Per-org `web_channel_signing_keys` table, `kid` header, up to 5 keys, revoke one key (§4.1) | **One secret per organization**, in the `web_channel` credential's encrypted `secrets` (`jwt_signature_secrets`, one entry), auto-generated, ≥ 32 chars, replace-only. No table, no `kid`, no JWKS. Rotation = replace, which signs everyone out | #5864, #5909 |
> | Glific's own (OTP) token signed with a `secret_key_base`-derived key, carrying `org_id` (§2.6) | Signed with the **same org secret** as NGO tokens, verified by the same code (`GlificWeb.WebChannel.Token`). No `org_id` claim; the org is always the request host's | #5909 |
> | 1 h tokens, 24 h session, NGO tokens capped at 1 h (later 24 h) | Glific token **48 h**, session renewable to **7 days** after login, any token `exp - iat` ≤ **7 days** | #6239 |
> | `kid`-org ↔ Host-org cross-check (§2.2 rule 6) | No `kid`; org taken from the host only | #5864 |
> | Mandatory `jti`; one session per contact, a new login evicts the old (§2.6, tech-design §4.5) | Glific session tokens carry `jti` + `sst`; NGO tokens carry neither. **Eviction is not built**: tabs and devices coexist | #5909 |
> | `profile_id` claim / per-session profile (§10.3) | Not built. Several usernames sharing a WhatsApp-confirmed phone all link to the same contact | #5864 |
> | `contact_identities.verified_at` (§3.3) | Not built. Identities instead carry consent/session copies (`optin_*`, `optout_*`, `bsp_status`, `last_message_at`) | #5849, #5913 |
> | `phone` claim as `+919876543210` | Digits with country code, no `+` (a `+` is accepted and stripped by `Contacts.parse_phone_number/1`); an invalid phone is ignored | #5864 |
> | Joinable topic `web_channel:<contact_id>` + `GET /api/v1/web_channel/me` (§6, §10.1) | Joinable topic is **`web_channel:conversation`**; join reply carries `contact_id`. `web_channel:<contact_id>` is internal PubSub only. No `/me` | #5864 |
> | `POST /logout` + `contacts.tokens_valid_after` (§4.2) | Not built. No per-contact revocation; replacing the org secret is the only lever | — |
> | `messages.web_message_id` idempotency key (§6) | Not built | — |
> | `contacts.channels` array + GIN index for the inbox (§3.3) | Not built. Inbox shows `contact_type in ["WABA","WABA+WA"]` **or** a web identity (org-scoped `IN` subquery) | #5878 |
> | 34 phone-keyed lookups audited "later" (§3.6) | Done: `Contacts.fetch_by_identity/2`, `Contacts.whatsapp_phone/1`, and Credo check `GlificCredo.Checks.ContactPhoneLookup` forbidding ad-hoc phone lookups | #5842, #5864 |
> | — (absent) | **Web opt-in**: `optin` boolean claim on NGO tokens, `optin` on `verify-otp`, recorded on the web identity only. Sending on web requires it | #5913 |
>
> ## First-draft changelog (historical)
>
> The table below predates the Status block above, and rows 1, 2, 5, 6 and 7 were themselves
> overtaken by it. It is kept so the reasoning is not lost.
>
> This document was written before the partner-facing proposal
> (`ngo-api-integration.md`). At the time, where the two disagreed, the NGO doc was current; both
> are now superseded by the shipped contract named in the Status block.
>
> | # | Was | Now | Why |
> |---|---|---|---|
> | 1 | Max 10 signing keys per org (§4.1) | **5** | Product call. Prod + staging + rotation spare is enough. |
> | 2 | `org` claim required (§2.1, §2.2 rule 6) | **Dropped** | `kid` resolves to exactly one org and the signature proves key possession, so the claim adds no security — only a way for an integrator to misconfigure. The `kid`-org ↔ Host-org check is retained; it is the load-bearing half. |
> | 3 | First-link OTP gates a `phone` binding (§2.3) | **Trusted `phone` claim**, no OTP | An OTP to a phone the user does not own is not a workable flow for the target population. Verification is **delegated** to the NGO, stated as their obligation. `allow_jwt_phone_binding` is not being built. |
> | 4 | No in-place renewal; `session_expired` then reconnect (§2.4) | **`renew_token` inbound event** + `token_expiring` warning | Twilio's `updateToken()` precedent. Renewal must re-verify in full **and resolve to the same contact**, else it is an identity-switch primitive on an already-joined channel. |
> | 5 | Topic `web_channel:<contact_id>` | **unchanged** — `web_channel:me` was proposed, shipped to the NGO doc, and **withdrawn**. See §10.1 finding 1: a channel topic *is* the PubSub topic, so a literal `me` puts every tenant on one topic. Resolved by `GET /api/v1/web_channel/me` returning `contact_id`. |
> | 6 | Per-contact revocation "later" (§4.2) | **v1, via logout** | `POST /api/v1/web_channel/logout` sets `contacts.tokens_valid_after` and drops the socket. Driven by shared-device use (one school tablet, many students). |
> | 7 | — | **`web_message_id`** | Client-supplied opaque idempotency key, mirrors `bsp_message_id`. A duplicate inbound message can advance a flow twice — state corruption, not a double bubble. |
> | 8 | Display name written to `contacts.name` | **Scoped to the web login** | A shared household number is one contact; a per-login name must not overwrite the WhatsApp-facing name or `contact.fields.name`. Storage (identity row vs `profile.name`) is still open — see §10.3. |
>
> **Also corrected:** §3 called Maytapi a candidate identity channel. It is not — its identifier is
> an E.164 phone, the same namespace as Gupshup WhatsApp. It is a *provider*, not a namespace. The
> same applies to RCS. Telegram and SwiftChat are the genuinely new namespaces.


**Status:** Design record, corrected to `master` on 2026-11-29 (see Status above) · **Author:** Vignesh Rajasekaran

How a partner organization's own application authenticates its end users against the Glific web
channel, how those end users are identified when they have no phone number, and how access is
revoked. Contact identity (§3) is channel-general and outlives the web channel. This replaces the prototype's phone-plus-OTP-only auth with **two modes** that share one
socket.

- **Mode A — Glific's own widget.** Phone + OTP, verified by Glific; the code is sent over
  WhatsApp. Glific mints the token, an HS256 JWT signed with the **organization's own secret** —
  see §2.6.
- **Mode B — API clients.** The NGO's backend mints an **HS256 JWT** locally, signed with the same
  organization secret, which Glific generates and shows on the org's web channel settings page. The
  browser presents that JWT **directly** to the socket. Glific only verifies; it never mints and
  never sees the token before it is used.

**Overruled:** the draft made mode a per-organization configuration choice, so that Glific could
never silently downgrade to a weaker mode when a credential was missing. Shipped (#5909), there is
**one verification path** for both modes and no per-org mode switch, so there is nothing to
downgrade to: every token is verified against the host organization's single secret, and an
organization with no secret refuses every token (fail closed). The modes differ only after
verification, by whether the token carries session claims (§2.6).

---

## 1. Why the NGO mints locally

The alternative — the NGO's server calls Glific to exchange a long-lived API key for a client
token — puts a synchronous dependency on Glific inside the NGO's own login flow. For deployments on
poor connectivity that is the wrong trade.

Local minting is also what the market does. Intercom, Zendesk Messaging / Sunshine Conversations,
Stream Chat and Twilio Conversations all have the customer's backend sign a JWT with a shared
secret; only Sendbird uses a server-to-server exchange.

**No token exchange endpoint.** An earlier draft had the browser swap the NGO's JWT for a
Glific-issued session token so the socket would see a single credential type. That bought very
little — `connect/3` can branch on credential type in a few lines — and cost an endpoint, a second
token format and a second TTL. Dropped.

---

## 2. Token contract

### 2.1 The JWT

```
Header   { "alg": "HS256", "typ": "JWT" }

Claims   {
  "sub":     "member_4471",     // REQUIRED — the web identity. 1–255 chars of a-z 0-9 _ @ .,
                                //            lowercased (case-insensitive). Never a phone number.
  "channel": "web",             // REQUIRED — namespace of `sub`. Must be "web".
  "iat":     1755590400,        // REQUIRED
  "exp":     1755604800,        // REQUIRED — at most 7 days after iat, see §2.4
  "phone":   "919876543210",    // OPTIONAL — NGO-verified linking claim, see §2.3. Digits with
                                //            country code, no "+"; an invalid phone is ignored
  "name":    "Asha",            // OPTIONAL — ≤ 255 chars; the name of a newly created contact
  "optin":   true               // OPTIONAL — boolean; true records web opt-in (method "NGO")
}
```

This is what `GlificWeb.WebChannel.Token` accepts on `master`. Notes against the draft:

- **No `kid`.** The draft's `kid` resolved a token to one of an org's several signing keys (§4.1).
  Each org has one secret and the org comes from the host, so there is nothing to resolve.
- **`sub` is a constrained identifier, not opaque.** Web identifiers are stored lowercase and may
  contain only letters, digits, `_`, `@` and `.` (`ContactIdentity` changeset). Phone + OTP logins
  write the phone as a web identifier too, so web usernames and OTP phones share one namespace: an
  NGO `sub` equal to someone's phone reaches that person's contact. The NGO contract forbids it.
- **`optin` is new** (#5913). Any non-boolean value makes the token invalid. `true` records consent
  on the contact's **web identity** when the socket connects; `false` or absent records nothing.
  A failure to record is logged and does not refuse the connection.
- **`email` is not a claim.** Unknown claims are ignored.
- **`jti` and `sst` are reserved** for Glific's own session tokens (§2.6). A token carrying only
  one of them is invalid; the NGO should send neither.

`iat` and `exp` are **required by Glific's verifier even though JWT makes them optional.** Intercom
and Zendesk both leave `exp` optional and then advise customers to set it, which makes the insecure
configuration the default. Stream makes `iat` mandatory only once revocation is configured. The
draft required both so that no token could escape a revoke-before-`iat` lever (§4.2); that lever
was not built, but both claims are still required, because `exp - iat` is what bounds a token's
life.

### 2.2 Verification rules

Each rule maps to a known failure mode. As shipped in `Token.verify/3`:

1. **Pin the algorithm.** `JOSE.JWT.verify_strict/3` with `["HS256"]`. The token's own `alg` never
   selects the verification algorithm — that is `alg: none` and HS/RS confusion.
2. **The organization is the request host's** (`SubdomainPlug.organization_id_for_host/1`), never
   the token's, and the secret is **that organization's one secret** (`Glific.WebChannel.JwtSecret`).
3. **No secret, no token.** An organization without a usable secret (≥ 32 chars) verifies nothing.
4. **Require `sub`, `channel = "web"`, `iat`, `exp`.** 60 s clock leeway. An `iat` more than 60 s in
   the future is invalid.
5. **Cap the lifetime server-side.** Reject `exp - iat` over **7 days**, even if the NGO set it, so
   an integrator cannot ship year-long tokens.
6. **Type-check the optional claims.** `name` a string ≤ 255, `optin` a boolean, `jti`/`sst` both
   or neither; otherwise invalid. An unparseable `phone` is dropped, not refused.
7. **Cap `sub` at 255 chars.** Identities are unique per organization and channel only.
8. **Refuse uniformly.** `verify/3` returns `{:error, :expired | :session_expired | :invalid}`; every
   caller answers all three the same way, so a caller cannot probe which. The reason feeds metrics
   only.

**Overruled:** the draft resolved the secret strictly by `kid` against a per-org key table, rejected
a revoked key, capped TTL at one hour, and cross-checked the `kid`'s org against the host's org.
#5864 dropped `kid` for named secrets in the `web_channel` credential, and #5909 reduced those to
one secret: multiple secrets existed for rotation, but signing only ever used one key, so they
added nothing. With the org taken only from the host there is no second org value to cross-check —
§10.1 had already found that check was not a security control. The TTL cap moved to 24 h (#5864)
and then 7 days (#6239), see §2.4.

### 2.3 The `phone` claim is the sharpest risk here

Because a human on WhatsApp and on web is **one contact** (§3), a JWT asserting `phone` binds the
web session to an existing contact — including its entire WhatsApp history. If the NGO's mint
endpoint derives `phone` from a request parameter rather than its own server-side session, anyone
can mint a token for someone else's number and take over that contact.

This is Stream's documented warning — *"an endpoint that returns a token for any user ID it is given
lets any caller impersonate any user"* — applied to an identifier with real history behind it. It is
also, in essence, the Chatwoot contact-merge vulnerability: with identity validation off, a browser
asserts an arbitrary identifier and the merge action repoints the attacker's session onto the
victim's contact.

**SUPERSEDED — see changelog #3.** The analysis above stands; the conclusion changed.

An OTP to a phone the end user does not own — a parent's handset, a shared school device — is not a
workable flow for the target population, so the first-link OTP was dropped. Verification is
**delegated to the NGO** and stated as their obligation: *include `phone` only if you verified it.*
`allow_jwt_phone_binding` was proposed as a default-off org gate and **not adopted**; it remains the
cheapest available backstop if this is revisited.

The draft specified two containments. What shipped (#5864, `Contacts.maybe_create_contact(claims,
:web, sub)`):

1. **Web history is channel-scoped — shipped as designed.** `Messages.list_conversation_messages/3`
   filters `where m.channel == ^channel`, and the join and `load_more` pass `:web`. So a linked web
   session replays only `channel = "web"` rows — it does **not** expose the contact's WhatsApp
   history. This is load-bearing for the whole delegation argument and must not regress.
2. **Linking is decided once, on first connect — shipped; the "one web identity per phone" half
   was not.** A known `sub` returns its contact and the token's other claims are ignored, so a
   changed `phone` on a later token never re-links. On a new `sub`:
   - if the `phone` belongs to a contact **WhatsApp has confirmed** (it has a WhatsApp identity or
     has messaged), the web identity is **added to that contact**;
   - otherwise a new contact is created, keeping the phone only if no other contact holds it;
   - the organization's own contact and simulator contacts are never linked to;
   - two concurrent first connects end on one contact.

   **Overruled:** the draft ignored the claim when the phone's contact already carried a different
   `web` identity. Shipped, that check does not exist: several usernames with the same confirmed
   phone all attach to the same contact. The protection that shipped instead is the
   WhatsApp-confirmed requirement — a phone that only another web login stored, and that never
   messaged, is not linked to, so one NGO assertion cannot be chained onto another.

**Consequence:** where several people share one number, they become **one contact** with several
web identities — one person in the inbox and in flows. `profiles` was the proposed answer (§10.3);
it was not wired, and no `profile_id` claim exists.

### 2.4 TTL, expiry mid-connection, and renewal

There is no industry consensus on TTL — Zendesk recommends "a few minutes", Twilio defaults to 1h
with a 24h cap and warns that under 300s is unreliable, Sendbird defaults to 7 days, Stream and
Intercom default to *no expiry at all*.

**Shipped (#6239):**

| | Lifetime |
|---|---|
| Token Glific issues (`verify-otp`, `renew-token`) | **48 hours** |
| Glific session (renewable until) | **7 days** after login (`sst`) |
| Any token, including an NGO's | `exp - iat` ≤ **7 days** |
| Clock leeway | 60 s on `iat`, `exp` and `sst` |

**Overruled:** the draft kept the TTL **short** and capped it at one hour, with a 24-hour ceiling
on the Glific session (#5710), and NGO tokens later at 24 hours (#5864). #6239 moved to 48 h / 7
days so that a beneficiary who closes the tab and comes back within 48 hours still holds a live
token and is not sent through a new OTP; while the widget is open it keeps renewing, up to 7 days
after login. The same 7-day bound applies to NGO tokens deliberately. The cost is that a leaked
token lives longer, and there is no per-contact revocation to cut it short (§4.2).

A TTL is only meaningful if something re-checks a **live** socket, since auth otherwise happens
once at `connect/3` and the effective session length becomes the connection length.

In-place renewal was rejected in the first draft and later adopted (changelog #4). The sweep below
runs; expiry *warns* before it *kills*:

```
exp − 600 s           →  push `token_expiring`   → client gets a new token, sends `renew_token`
exp + 60 s, no renew  →  push `session_expired`  → stop the channel
```

As shipped in `RoomChannel`: the sweep is a `Process.send_after` every **60 s** (the real
granularity), the warning window is 600 s (matching the widget's refresh threshold), and the grace
is 60 s (matching the token's leeway).

`renew_token` re-verifies in full through the same `Token.verify/3` as connect, **and asserts the new
token resolves to the same `contact_id` already on the socket.** Resolution is read-only
(`Contacts.fetch_by_identity(:web, sub)`): renewal never creates or switches a contact. `join/3`
authorizes exactly once and never re-checks it, so a renewal permitted to swap `current_contact`
would be an identity-switch primitive that bypasses the join guard entirely. Reject on mismatch
with the single reason `invalid_token`; never swap. On success only the socket's `token_exp`
changes.

Glific sessions are also renewed over REST, `POST /api/v1/web_channel/renew-token`, which refuses a
token without session claims (an NGO's backend reissues its own tokens) and caps the new `exp` at
`min(now + 48 h, sst + 7 days)`, so a token renewed near day 7 cannot keep a socket open past the
session.

It must be a **channel** handler — `Phoenix.Socket` exposes no user hook, and a channel's `assign`
does not propagate to the socket process.

The original first-draft decision, kept for the terminal case:

- The socket stores `token_exp` in assigns at connect.
- `RoomChannel` runs a periodic check (`Process.send_after` → `handle_info/2`). Past `exp`, it
  pushes a **`session_expired`** event and stops the channel.
- The client re-mints from its **own** backend and reconnects. No in-place credential swap on a live
  socket, and no inbound re-auth message.
- If the user was offline longer than the TTL, this is the same path: the app regenerates a token
  before reconnecting.

Two consequences worth recording:

- **The sweep belongs in the channel, not the socket.** `Phoenix.Channel` gives `handle_info/2`;
  `Phoenix.Socket` has no equivalent user callback. A socket that connected but never joined is
  therefore never swept — acceptable, because no messages flow before a join.
- **The sweep interval, not the TTL, is the real granularity.** A token expiring at T dies at
  T + interval. Choose the interval deliberately.

### 2.5 Reconnect mechanics (client-side, recorded here because the backend depends on it)

`phoenix.js` takes `params` as *either* an object or a function (`utils.js` `closure/1`), and calls
`this.params()` on **every** connect attempt when building the endpoint URL. The prototype passes a
plain object, so the token is frozen at construction and every automatic reconnect replays a dead
credential forever. It must become a function reading current storage.

`params()` is synchronous, so it cannot itself perform a mint — the resume handler must
`disconnect()`, await a fresh token, then `connect()`.

Note also that phoenix.js reconnects **eagerly and without jitter**: `visibilitychange → visible`
calls `teardown(() => this.connect())` immediately, and the default `reconnectAfterMs` ladder ends at
a flat 5000 ms with no randomisation. Jitter must be added by us, including on the first attempt
after coming back online.

---

### 2.6 The Glific-minted token (Mode A) is also a JWT

§2.1 above describes the **NGO-minted** token. This section describes the one **Glific** mints at
`verify-otp`, which is reached by a different route but, as shipped, is verified by exactly the same
code.

An earlier reading of this document took "Glific mints the token" to leave the format open, and the
prototype used an opaque `Phoenix.Token`. #5662 made it a JWT. The reason is not tidiness:

1. **One shape at the socket.** §1 settled that there is no token exchange endpoint. If both
   credentials are JWTs, the difference collapses to at most *which key verifies this*, rather than
   two parsers, two failure vocabularies and two expiry models. #5909 took this to its end: the key
   is the same too.
2. **A session identifier for the OTP path.** The technical design's one-session-per-contact rule
   (its §4.5) needed one; a JWT carries it as `jti`.

As shipped (`Token.generate/2`, #5909):

```
Header   { "alg": "HS256", "typ": "JWT" }

Claims   {
  "sub":     "919876543210",                      // the phone — the contact's (web, phone) identity
  "channel": "web",
  "jti":     "1f9c…",                             // the session id (a UUID), kept across renewals
  "sst":     1755590400,                          // session start, kept across renewals
  "iat":     1755590400,
  "exp":     1755763200                           // iat + 48 h, capped at sst + 7 days on renewal
}
```

`verify-otp` writes the `(web, <phone>)` identity before signing, and a contact it creates also
gets `(whatsapp, <phone>)` — the code went over WhatsApp, so the number is verified. It takes an
optional `optin` boolean (the widget's consent checkbox, widget #17), recorded on the web identity
with method `OTP`.

**Signing key: the organization's secret, the same one NGO tokens use.** Verification follows
§2.2 unchanged; there is no Mode A branch. After verification the one difference is deliberate:
a token **with** session claims resolves only an **existing** contact
(`fetch_by_identity(:web, sub)`), while one **without** them may create one
(`maybe_create_contact`). Otherwise a still-valid OTP session for an erased contact would recreate
a contact holding that phone's web identity and block the real person's next sign-in.

**Overruled:** the draft (and #5662) signed this token with a single global key derived from
`secret_key_base` through `Plug.Crypto.KeyGenerator`, and carried `org_id` as a claim because with
no `kid` there was nothing else to derive the organization from. #5909 removed both. Two
verification paths had already drifted — the upload endpoint understood only Glific's token, so a
user signed in with an NGO token got `401` and could not send files — and a global key meant one
rotation signed out every organization at once. With the org secret, the org comes from the host
like every other token, and `org_id` would only be an attacker-supplied input.

**Future `iat` is rejected, and checked before `exp`** — otherwise anyone who obtained the key could
date a token forward and give it an unbounded life while every individual claim still looked valid.
`sst` gets the same check. Shipped for all tokens, not only Mode A.

> **The algorithm must be pinned, and the obvious call does not do it.** `JOSE.JWT.verify_strict/3`
> takes the permitted algorithms as an argument; `JOSE.JWT.verify/2` reads `alg` from the token's
> own header and is the more natural-looking call. That is `alg: none` and HS/RS confusion, and it
> is the single mistake most likely to be made when this code is next touched.

**TTL is 48 hours, renewable for 7 days** (#6239; see §2.4 for the history from one hour / 24
hours). `jti` and `sst` carry over on renewal: a new `jti` would make every refresh look like a
second login, and a new `sst` would make renewal unbounded.

**Not built: one session per contact.** The socket assigns a `session_id` (`jti`, or `"web:" <> sub`
for an NGO token), but nothing stores a current session or evicts a previous one, so any number of
tabs and devices hold live sessions for the same contact. There is no `/logout` either (§4.2).


## 3. Contact identity

A human reaching an NGO on WhatsApp, on the web, and later on Telegram is **one contact** carrying
**one identity row per channel**.

Identity has to be per-channel because the namespaces are disjoint: a phone number, a web username
and a Telegram id are three different things, and one column can hold only one of them. This section
is therefore **channel-general, not web-specific** — the web channel is simply its first consumer,
and Telegram should arrive as a data migration rather than a schema migration.

### 3.1 Rejected: overloading `phone`

`phone` is already an opaque string in practice — simulator contacts hold values like
`"9876543210_1"` behind `@simulator_phone_prefix`. So storing `krish1231` there would "work".

The cost is already visible in the codebase. `Contacts.simulator_contact?/1` exists **only** to
answer "is this string a real reachable number?", and it is called in **14 places** across
`contacts.ex`, `messages.ex`, `consumer_tagger.ex`, `communications/message.ex`,
`bigquery_worker.ex` and both Gupshup workers. Each is a site where someone had to remember that
`phone` might be a lie. A second class of non-phone value means revisiting all fourteen with a
different predicate.

It also leaks downstream: `bigquery_schema.ex` exports `phone`, `sender_phone`, `receiver_phone`,
`contact_phone` and `user_phone`. NGOs query those. Putting usernames in them is a data-contract
change to systems we do not control.

### 3.2 Rejected: a single `username` column

An earlier draft of this document proposed one nullable `username` column beside `phone`. It fails
at the third channel: a web username and a Telegram id cannot share a column, so channel three
forces either an overloaded column (3.1 again) or a second column — and then a third, each with its
own unique index and its own branch in every lookup.

### 3.3 The model

As shipped (#5849, consent/session columns #5913):

```sql
CREATE TABLE contact_identities (
  id              bigserial PRIMARY KEY,
  contact_id      bigint NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
  organization_id bigint NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  channel         message_channel_enum NOT NULL,   -- 'whatsapp' | 'web' (later 'telegram', …)
  identifier      varchar(255) NOT NULL,           -- WhatsApp: the phone as stored
                                                   -- web: a-z 0-9 _ @ ., stored lowercase
  -- per-channel consent and session state (#5913)
  optin_time      timestamp,
  optin_status    boolean NOT NULL DEFAULT false,
  optin_method    varchar,
  optout_time     timestamp,
  optout_method   varchar,
  bsp_status      contact_provider_status_enum NOT NULL DEFAULT 'none',
  last_message_at timestamp,
  inserted_at     timestamp NOT NULL,
  updated_at      timestamp NOT NULL
);

CREATE UNIQUE INDEX contact_identities_organization_id_channel_identifier_index
  ON contact_identities (organization_id, channel, identifier);
CREATE INDEX contact_identities_contact_id_index ON contact_identities (contact_id);
-- prefix search on usernames (#5878)
CREATE INDEX … ON contact_identities (organization_id, channel, identifier varchar_pattern_ops);
```

`organization_id` sits on the row so `Repo.prepare_query/3` auto-scopes it like every other table.
Uniqueness is scoped **per organization and per channel**, never globally — matching how Zendesk
scopes `external_id` per workspace. There is no `messages.contact_identity_id`: messages stay keyed
on `contact_id` and `messages.channel`.

**Overruled: `verified_at`.** The draft carried a `verified_at` column to record how each link was
proven (first-link OTP versus NGO assertion). It was not built: the first-link OTP was dropped
(changelog #3), so nothing would have written it. The columns that did land on the identity are
the per-channel consent and session copies above. For WhatsApp they are dual-written alongside
`contacts`, which is still the source of truth (backfilled by #6061; switching reads and dropping
the `contacts` columns are later PRs, #5893). For web, consent lives **only** on the web identity
(§3.9).

Three deliberate choices around it:

**`contacts.phone` stays, as the reachability field.** It is not the identity field. The BSP send
path, opt-in/opt-out, exports, reports and the BigQuery schema all want "how do I reach this person
on WhatsApp", and that is a different question from "who is this". This is the same split described
in §3.6 — enforced by *which function you call* (`Contacts.fetch_by_identity/2` versus
`Contacts.whatsapp_phone/1`) and by a Credo check, rather than by discipline across 34 call sites.
`phone` is nullable (#5849), but never synthetic.

**Overruled: `contacts.channels`.** The draft carried a denormalized `{:array, :string}` channel set
with a GIN index for the staff inbox filter. It was not built (#5878): the inbox instead shows a
contact when `contact_type in ["WABA","WABA+WA"]` **or** it has a **web** identity, via an
organization-scoped `IN` subquery on `contact_identities` — 2–9 ms over the old filter on 1M
contacts, against ~30 ms for a correlated `EXISTS`. It checks `channel = 'web'` rather than "any
identity", because every phone contact now has a WhatsApp identity. Web usernames are searchable by
prefix, for managers and above, never `:staff`.

**`contact_type` is left alone.** It is written by the Gupshup (`"WABA"`) and Maytapi (`"WA"`)
controllers and consumed by `reports.ex` and the `stats_live` pie charts. Adding `channels` is
additive; replacing `contact_type` is a downstream break for no present gain. Deprecate it later.

### 3.4 Linking identities is additive, not a merge

This is a security property, not only a modelling preference.

With a single identity column, linking Asha's web login to her existing WhatsApp contact means
rewriting the contact row — or, if two contacts already exist, a genuine merge that repoints
messages, groups and flow results. Irreversible, and done carelessly it is exactly the Chatwoot
vulnerability: `ContactMergeAction#merge_contact_inboxes` repoints the attacker's session, carrying
its auth token, onto the victim's contact record.

With `contact_identities`, the same link is one insert. It is reversible by deleting the row, and it
touches neither the WhatsApp identity nor any message history. Shipped as designed:
`Contacts.add_identity/3` is the only linking operation, and `addContactIdentity` refuses a username
another contact holds rather than moving it.

The draft also had `verified_at` record **how** each identity was proven, so an auditor could tell
OTP-proven links from NGO-asserted ones. Not built (§3.3); the provenance that does exist is
`optin_method` on the identity, which records how *consent* was given, not how the link was made.

### 3.5 Making `phone` nullable breaks running code

Note this cost belongs to **supporting non-phone contacts at all**, not to any particular schema
choice: a web-only contact has no phone under any of the three models above.

**Shipped:** the fixes below landed in #5842 (nil-phone safety) before #5849 dropped `NOT NULL`,
and the inbox fix in #5878. The table is the audit as written; line numbers are from August 2026.

| Location | Break | Fix |
|---|---|---|
| `Contacts.simulator_contact?/1` (`contacts.ex:971`) | `String.starts_with?(nil, _)` raises. 14 call sites; these pass `contact.phone` straight in: `contacts.ex:328,355,582,808`, `messages.ex:1197`, `consumer_tagger.ex:36`, `communications/message.ex:380`, `bigquery_worker.ex:976,1241` | add `def simulator_contact?(nil), do: false` — one clause covers all |
| `Contact.populate_masked_phone/1` (`contact.ex:151`) | `String.split_at(nil, 4)` raises. Reached from the GraphQL `maskedPhone` resolver, so any console query selecting it on a web-only contact 500s | nil clause returning `nil` |
| `Contacts.maybe_create_contact/1` (`contacts.ex:450`) | The draft said `Repo.get_by(Contact, %{phone: nil})` returns an arbitrary contact. **That was wrong**: Ecto raises on a nil comparison in `get_by`. The real hazard is a hand-written `where: is_nil(c.phone)` | resolve through `contact_identities`; never look up by a nil identity (`fetch_by_identity` returns `{:error, :no_identifier}`) |
| `searches.ex:179`, `:259` | `where c.contact_type in ["WABA","WABA+WA"]` — a web contact is **silently absent from the staff inbox** | shipped as "or has a web identity", not via `contacts.channels` (§3.3) |
| GraphQL `contact_types.ex:50-54` | `phone` returns `""` for `:staff`, and `masked_phone` exists — a deliberate privacy control. An NGO identifier is often an email or member ID | gate identity fields identically |
| Flows | `@contact.phone` resolves empty for web-only contacts | document for NGOs |

### 3.6 The 34 lookup sites are a semantic audit, not a rename

There are 34 contact lookups keyed on phone in `lib/`, several inside per-NGO modules
(`clients/digital_green.ex`, `sol.ex`, `tap.ex`, `mukkamaar.ex`, `arogya_world.ex`) — thin test
coverage, so they break quietly. Each currently uses `phone` to mean one of two things and only a
human can tell which:

- *"who is this"* → resolve through `contact_identities`
- *"how do I reach them on WhatsApp"* → stays `contacts.phone`

`Contacts.contact_opted_in/4` is the second kind. `maybe_create_contact/1` and `Glific.Erase`
deleting by phone are the first. A mechanical substitution produces code that compiles and is wrong.

**Shipped — the audit is done**, not future work. Each site was classified and moved onto one of
two functions:

- *"who is this"* → `Contacts.fetch_by_identity(:whatsapp | :web, identifier)` (#5864). The
  WhatsApp clause reads `contacts.phone`; a nil or empty identifier is `{:error, :no_identifier}`,
  never a query.
- *"how do I reach them on WhatsApp"* → `Contacts.whatsapp_phone/1` (#5842), which returns
  `{:error, :no_phone}` for a phone-less contact instead of a nil that leaks into a BSP call.

A custom Credo check, `GlificCredo.Checks.ContactPhoneLookup` (`.credo/checks/`, #5842), forbids
new ad-hoc phone lookups, so the split is enforced rather than remembered.

Identity-specific consequences beyond that audit, as they landed:

- **`maybe_create_contact` is the hot path** for every inbound message. It keeps its on-conflict
  handling for the opt-in / first-message race (issue #850). The web clause,
  `maybe_create_contact(claims, :web, sub)`, also handles two concurrent first connects. Not cached.
- **`contacts/import.ex`** — CSV import stays phone-only; bulk insert writes WhatsApp identities
  (`Contacts.insert_contacts/2`).
- **BigQuery** — identities are not exported. The ten phone columns are nullable; the
  `contacts_messages` view still inner-joins on phone, so web-only contacts' messages are absent
  there.
- **`Glific.Erase`** deletes a contact's identities with its data, and can erase by identity.
- **`Contact` has `identities`**, exposed on GraphQL with Dataloader batching; `[]` for `:staff`,
  the same rule as `phone`.

### 3.7 Open question: can an identity move between contacts?

If an NGO reassigns `member_4471` to a different person, is that an update, a delete-and-insert, or
forbidden? This must be settled before dual-read (phase 0c, §7) — getting it wrong is how identity
tables accumulate orphaned history.

**Shipped answer: forbidden, for now.** `addContactIdentity` refuses a username another contact
holds and never moves it; `updateContact` refuses identity fields; changing an NGO username is
deferred (#5864). An NGO that reassigns a `sub` reaches the original contact.

### 3.8 Prior art in the codebase

- **`phone` already holds non-dialable values** (§3.1) — the `simulator_contact?/1` tax is the
  measured cost of that pattern, and the reason a real identity model is worth the migration.
- **`contact_type`** already discriminates `"WABA"` / `"WA"` / `"WABA+WA"` with merge logic at
  `contacts.ex:1052-1067` — an early, string-concatenated attempt at a channel set. The draft
  proposed `contacts.channels` to model it properly; that was not built (§3.3).
- **`profiles`** is a persona switcher (one contact, many personas), **not** a second login. It is
  orthogonal to identities and should stay out of this design.

### 3.9 Web opt-in (shipped, not in the original design)

The draft did not cover consent. #5913 added it, and it changes what an identity is for: web
consent is recorded **only on the web identity** (`optin_status`, `optin_time`, `optin_method`),
never on `contacts.optin_*`, which means WhatsApp consent and drives BSP and template checks.

| Source | Method |
|---|---|
| NGO token `optin: true` (§2.1), on socket connect | `NGO` |
| `verify-otp` with `optin: true` (the widget's consent checkbox) | `OTP` |
| GraphQL `optinContact(channel: WEB, identifier)` — creates the contact if unknown | `API` |
| Update Contact node opt-in inside a web flow | `flow` |

The first opt-in time is kept. Creating a contact never opts it in.

**Sending on web requires it.** `Contacts.can_send_message_to?/3` refuses a web send to a blocked
contact or one with no opted-in web identity ("Contact has not opted in on the web channel."). This
applies to flow replies, staff replies and API sends. HSM templates are refused on web outright.

**Not built:** web opt-out. The Update Contact node's opt-out still acts on WhatsApp.

## 4. Signing keys and revocation

### 4.1 The organization's signing secret

**As shipped (#5864, #5909):** each organization has **one** signing secret, used for every web
channel token of that organization — NGO-minted and Glific's own.

- **Where:** the `web_channel` provider credential's encrypted `secrets` (Cloak, via the existing
  `Glific.Partners.Credential`), as `"jwt_signature_secrets": [{"name": ..., "secret": ...}]`. The
  list keeps the shape the Settings page edits, but **at most one entry** is allowed.
- **Created automatically** (32 random bytes, URL-safe base64) when the organization saves the
  `web_channel` credential active and has none; kept if the channel is later switched off.
- **Checked on save** (`JwtSecret.validate_new_secret/2`): more than one entry, a secret under 32
  characters, or removing a saved secret are refused at save time, not at the next login.
- **Who sees it:** the organization's web channel settings page (glific-frontend#4208), which shows
  one "Signing secret" field that can be replaced, with confirmation, but not removed.
- **Rotation = replace.** Replacing the secret invalidates every token of that organization —
  every NGO user and every OTP session. It takes effect immediately on the node that handled the
  save; other nodes read the secret through the organization cache and keep accepting the old one
  until their cached organization expires (TTL up to 24 h).
- **Fail closed:** no usable secret, no token verifies.

**Overruled — the draft's `web_channel_signing_keys` table**, kept below for the record. The draft
wanted a `kid` per key so rotation could be zero-downtime (add a new key, migrate the NGO's minting,
revoke the old one), explicitly rejecting Stream's one-secret model as "unacceptable when the secret
lives on a partner's server". #5864 replaced the table with named secrets in the existing
credential (no `kid`; any listed secret verified), and #5909 cut that to one secret: signing only
ever used one key, the second entry added nothing but a way to leave an old secret live, and one
verifier for both token kinds removed the drift that had broken NGO uploads. The accepted cost is
exactly the one the draft named: rotating signs everyone out at once. No table, no `kid`, no JWKS,
no five-key cap, no per-key revocation.

```elixir
# NOT BUILT — first-draft design
schema "web_channel_signing_keys" do
  field :kid,          :string                    # public, globally unique, e.g. "gws_7f3a91c4"
  field :secret,       Glific.Encrypted.Binary    # Cloak, via Glific.Vault
  field :label,        :string                    # "production", "staging"
  field :prefix,       :string                    # "gws_7f3a…" for the console list
  field :last_used_at, :utc_datetime
  field :revoked_at,   :utc_datetime
  belongs_to :organization, Organization
  timestamps(type: :utc_datetime)
end

@derive {ExAudit.Tracker, except: [:secret]}
```

Both the encryption type and the audit exclusion mirror `Glific.Partners.Credential`, which already
does exactly this for BSP secrets.

- **Who can mint:** role `:admin` (or `:glific_admin`). Not `:manager`, not `:staff` — a signing key
  mints a token for *any* contact in the org, strictly more powerful than the `phone` field `:staff`
  already cannot see.
- **Max 5 per organization** (non-revoked) — prod, staging, and a rotation spare (changelog #1).
- **Secret displayed in full exactly once**, at creation.
- **`kid` is what makes rotation tractable**: add a new key, migrate the NGO's minting, revoke the
  old one. Stream has one secret per app and no `kid`, so its only rotation is "regenerate and every
  outstanding token dies at once" — unacceptable when the secret lives on a partner's server.

### 4.2 Revocation levers

As shipped:

| Lever | Who | Mechanism | Blast radius | Status |
|---|---|---|---|---|
| Replace the org secret | Org admin | Settings page, `jwt_signature_secrets` | every token of the organization (other nodes: after org cache expiry, ≤ 24 h) | **shipped** |
| Switch the web channel off | Org admin / Glific admin | `web_channel` credential inactive or `web_channel_enabled` flag off | new connects refused; open rooms get `web_channel_disabled` and close (per-org PubSub topic) | **shipped** |
| Block the contact | Staff | `contacts.status = :blocked` | sends refused (`contact_blocked`), re-checked on every send | **shipped** |
| Drop live sockets | Glific | `Endpoint.broadcast("web_socket:#{contact_id}", "disconnect", %{})` | one contact's connections (node-local, §10.2) | hook exists, no caller |
| Revoke a signing key | Org admin | `revoked_at` | every JWT signed with that `kid` | **not built** (no `kid`, §4.1) |
| Log out one end user | the end user / NGO app | `POST /api/v1/web_channel/logout` → `contacts.tokens_valid_after` vs `iat`, plus socket drop | that contact's tokens, all devices | **not built** (was v1, changelog #6) |
| Revoke an organization | Glific admin | `organizations.web_tokens_valid_after` | kill switch for a tenant | **not built** |

There is **no per-contact revocation**: a leaked token for one user stays valid until its `exp` (up
to 48 h for a Glific token, 7 days for an NGO token) unless the whole organization's secret is
replaced. The shared-device case that motivated logout (changelog #6) is unaddressed; a widget
"sign out" only clears the browser's copy. The design below is the record of what was intended.

Forced disconnect works: `WebChannelSocket.id/1` returns a stable `"web_socket:#{contact.id}"`,
which is precisely Phoenix's hook for it.

**No table of issued tokens.** Glific never witnesses issuance — the NGO mints locally — so such a
table has no insert point except first *use*, at which point it only contains tokens that happened to
be presented. At a short TTL each active user mints 4–12 tokens an hour, and every reconnect adds
another, so it would be a high-churn table whose rows are worthless minutes later. Operationally, an
admin never wants to revoke *token `a3f9c1`*; they want to revoke a person or a key.

`tokens_valid_after` compared against a mandatory `iat` does the same job with one column, no writes,
and covers tokens Glific has **never seen**. This is exactly Stream's `revoke_tokens_issued_before`,
and their docs are explicit that *"tokens which have no `iat` will be considered invalid."* Zendesk
and Twilio offer key-level revocation only.

Do **not** copy Zendesk's `logoutUser` semantics: a client-side state reset is not revocation.

---

## 5. Library choice

**Use `erlang-jose` directly. Not Joken, not Guardian, not `guardian_db`.**

- **`guardian_db` cannot work here.** It is an allow-list: rows are written only by
  `after_encode_and_sign/4` (Guardian issuing) and `on_refresh/2`; `on_verify/2` only reads. A JWT
  Glific never minted has no row and fails with `{:error, :token_not_found}`. It also requires `jti`
  and `aud`. It is built for the exact inverse of this architecture.
- **Joken** fits the shape well — `Joken.peek_header/1` for `kid`, a runtime `Joken.Signer`, and
  algorithm pinning that is structural (the signer's `alg` is passed to `JOSE.JWT.verify_strict/3` as
  a one-element allow-list). But its last release is **2.6.2, August 2024**, and its claim validation
  has a trap: `reduce_validations/3` iterates over the claims *present in the token*, so a configured
  validator for `exp` or `iat` is skipped when the claim is absent. Since §2.2 requires presence
  checks, max-TTL bounds and the `iat` comparison to be hand-written anyway, the wrapper's remaining
  value is roughly twenty lines.
- **Guardian** is actively maintained (2.5.0, Aug 2026) and *can* do per-tenant resolution via a
  custom `SecretFetcher.fetch_verifying_secret/3`, but it is an issuing framework: its default
  `allowed_algos` is `["HS512"]`, and pinning and `kid` lookup are two independent knobs. Reasonable
  fallback if the team prefers a maintained dependency over hand-rolled.
- **`jose` is already in the tree** transitively via `goth` (pinned 1.11.10; 1.11.12 is current), and
  is the layer both wrappers sit on.

**Shipped as recommended:** `jose` is an explicit `mix.exs` dependency and
`GlificWeb.WebChannel.Token` calls `JOSE.JWT.verify_strict/3` directly. The pipeline differs from
the draft sketch below only where §2.2 and §4 changed: the secret comes from
`JwtSecret.fetch(organization_id)` for the host's org rather than a `kid` lookup, the lifetime cap is
7 days, and there is no org cross-check or logout check. Draft sketch:

```elixir
with {:ok, %{"kid" => kid}} <- peek_kid(token),                    # JOSE.JWS.peek_protected/1
     {:ok, key}             <- SigningKeys.fetch_active(kid),      # DB; rejects revoked
     jwk                    =  JOSE.JWK.from_oct(key.secret),
     {true, %JOSE.JWT{fields: claims}, _jws} <-
       JOSE.JWT.verify_strict(jwk, ["HS256"], token),              # algorithm pinned HERE
     :ok <- require_claims(claims, ~w(sub channel iat exp)),
     :ok <- check_ttl(claims, max: 3600, leeway: 60),
     :ok <- check_org(key.organization_id, conn_org),
     :ok <- check_not_logged_out(claims, contact) do
  {:ok, claims}
end
```

**One line carries the whole algorithm defence.** `verify_strict/3` takes an explicit allow-list;
plain `JOSE.JWT.verify/2` does **not** pin the algorithm, and it is the more obvious-looking call.
That line needs a comment saying so.

---

## 6. Backend changes

What is on `master`, with the draft items that were not built listed at the end of each group.

**Migrations**
- `contact_identities` (§3.3, #5849); username prefix index (#5878); consent/session columns
  (#5913). Backfill of WhatsApp identities and their state: an IEx-driven Oban chain (#6061)
- `contacts.phone` drops `NOT NULL` (#5849); the existing unique index `(phone, organization_id)`
  is kept, since NULLs don't collide. BigQuery's ten phone columns made nullable
- *Not built:* `web_channel_signing_keys` (§4.1), `contacts.channels` (§3.3),
  `contacts.tokens_valid_after` (§4.2), `organizations.web_tokens_valid_after`,
  `messages.web_message_id`, `contact_identities.verified_at`

**Nil-phone fixes** — shipped first, in #5842: `simulator_contact?(nil)`, `populate_masked_phone/1`,
`Contacts.whatsapp_phone/1`, the `ContactPhoneLookup` Credo check; the inbox filter in #5878 (§3.5).

**Modules**
- `GlificWeb.WebChannel.Token` — the only token module: `verify/3`, `sign/2`, `generate/2`,
  `renew/3` (§2.2, §2.6). Replaced the draft's `GlificWeb.WebChannel.JWT` and the interim
  `JwtToken`
- `Glific.WebChannel.JwtSecret` — reads, generates and validates the organization's one secret
  (§4.1). Replaced the draft's `Glific.WebChannel.SigningKeys`
- `Glific.Contacts.Identities` / `ContactIdentities` — internal to `Glific.Contacts`; everything
  else calls `Contacts` (`fetch_by_identity/2`, `add_identity/3`, `create_contact(attrs, channel,
  identifier)`, which inserts contact and identity in one transaction). Not cached
- Web login linking lives in `Contacts.maybe_create_contact(claims, :web, sub)` (§2.3), not in a
  separate `Glific.WebChannel.Identity`
- `GlificWeb.SubdomainPlug.organization_id_for_host/1` — the host-to-org rule shared by REST and the
  socket

**Socket / channel**
- `WebChannelSocket.connect/3` — per-IP connect limit and a node-wide connect budget first
  (exhausted → HTTP `503`); then org from host → web channel enabled → `Token.verify/3` → contact
  (existing only for a session token; may create for an NGO token) → record `optin`. Any other
  refusal is HTTP `403`, undifferentiated. Assigns `token_exp`, `session_id`, `session_started_at`.
  `id/1` unchanged (`web_socket:<contact_id>`)
- `RoomChannel.join/3` — **the only joinable topic is `web_channel:conversation`**, which always
  means the socket's own contact; any other topic, numeric ids included, is refused with
  `unauthorized`. The join reply is `{contact_id, messages}` (last 100, web channel only). The
  channel subscribes to the internal PubSub topic `web_channel:<contact_id>`, which Glific broadcasts
  to, and relays; nothing broadcasts to `web_channel:conversation`. It also subscribes to a per-org
  topic so switching the channel off closes rooms (`web_channel_disabled`)
- `RoomChannel.handle_info(:sweep_token, …)` — every 60 s; push `token_expiring` inside 600 s of
  `exp`, push `session_expired` and stop after `exp + 60 s`
- `RoomChannel.handle_in("renew_token", …)` — full re-verification plus the same-contact assertion,
  read-only resolution (§2.4); replies `ok` or `invalid_token`
- Client events are exactly `new_message` (≤ 4096), `new_media_message`, `new_location_message`,
  `load_more` (validated non-negative integer offset) and `renew_token`, with a per-contact budget
  of 20 events per 10 s. No `web_message_id`, no `update_name`
- *Not built:* idempotent `new_message` replies; `MessageSerializer.media/1` content type and
  thumbnail fields (the caption is surfaced as the body)

**Overruled: the per-contact join topic and `GET /me`.** The draft kept the joinable topic as
`web_channel:<contact_id>` and added `GET /api/v1/web_channel/me` so a client that knew only `sub`
could build it — the review's fix for `web_channel:me`, which would have put every tenant on one
PubSub topic (§10.1). #5864 took the review's alternative instead: a constant client-facing topic
with a private per-contact PubSub subscription. One less endpoint and round trip, and the join no
longer depends on the client knowing its id; the PubSub topic stays per-contact, so the cross-tenant
leak cannot occur.

**REST**
- Public, behind `RateLimitPlug` (`:web_channel_public`): `GET /web_channel/branding`,
  `POST /web_channel/request-otp`, `POST /web_channel/verify-otp` (optional `optin`),
  `POST /web_channel/renew-token` (Glific sessions only)
- Token-authenticated (`:web_channel_api`, `GlificWeb.Plugs.WebChannelAuth`, same verifier as the
  socket): `POST /web_channel/upload-url` — presigned uploads; it replaced `/upload`. Resolves the
  existing contact from `sub`, never creates one
- Rate limits are named budgets in `runtime.exs` (`rate_limit_web_channel_api` 1200/min,
  `…_otp_phone` 1 per 30 s, `…_otp_ip` 100/min, `…_message` 20 per 10 s, `…_connect_ip`,
  `…_connect_total`, `…_upload_*`). `RemoteIp` trusts only `x-forwarded-for`
- *Not built:* `GET /me`, `POST /logout`

**GraphQL (console)**
- `Contact.identities` (Dataloader-batched; `[]` for `:staff`, like `phone`),
  `contactByIdentity(channel, identifier)` (read-only), `addContactIdentity(contactId, channel,
  identifier)` (web only; refuses a username another contact holds), `createContact(channel,
  identifier)`, `optinContact(channel, identifier)` — manager and above
- *Not built:* signing-key queries and mutations; `removeContactIdentity`

**Config / deps**
- `jose` is an explicit `mix.exs` dependency
- ~~Org setting `allow_jwt_phone_binding`~~ — proposed, **not adopted** (changelog #3)
- Lifetimes and leeway are module attributes on `Token`; sweep, warning and grace on `RoomChannel`
- The `"9999"` OTP bypass (`web_channel_otp_bypass`) is gone from `lib` and `config`

**Tests** — the draft's list, against `master`
- Verifier matrix: `alg: none`, wrong algorithm, wrong secret, another organization's host, missing
  `iat`/`exp`, expired, skew in and out of leeway, lifetime over the cap — covered in
  `token_test.exs` and `web_channel_socket_test.exs`. Unknown/revoked/cross-org `kid` cases are moot
- Identity: same identifier on two channels, `(org, channel, identifier)` unique, two phone-less
  contacts coexist, a web-only contact appears in the inbox, cascades — covered (#5849, #5864, #5878)
- **Renewal: a valid token for a *different* contact is rejected and does not swap
  `current_contact`**; an unknown `sub` creates nothing — covered (#5864)
- **Channel scoping: only `channel = "web"` rows are replayed** — covered at the query level
  (`messages_test.exs`, `list_conversation_messages/3`)
- *Moot:* the logout same-second boundary, `web_message_id` idempotency, and "a phone whose contact
  already carries a different `web` identity is ignored" (§2.3: that rule was not adopted)

---

## 7. Phasing

As it actually landed. The draft's ordering is kept in the right-hand column for comparison.

| Draft phase | Draft scope | What happened |
|---|---|---|
| **0a** | Nil-safety fixes (§3.5) + widen `searches.ex` | Nil safety shipped in #5842; the inbox widening came with identities in #5878 |
| **0b** | Create `contact_identities`, backfill `('whatsapp', phone)` | Table in #5849; WhatsApp identities written on every create/update from #5864; state backfill #6061 |
| **0c** | Dual-read with fallback to `contacts.phone` | `fetch_by_identity(:whatsapp, …)` reads `contacts.phone`; switching consent/session reads to identities is a later PR (#5913's PR 3) |
| **0d** | Drop `NOT NULL` on `phone`; `contacts.channels`; web-only contacts | `NOT NULL` dropped in #5849; `contacts.channels` not built |
| **1** | `web_channel_signing_keys`, 5-key cap, show-once | Not built. One org secret in the `web_channel` credential (#5864, #5909) |
| **2** | JWT verifier, pipeline, `/me`, socket/join verification, sweep, `token_expiring` + `renew_token` | Shipped (#5864, #5909) without `/me`; topic `web_channel:conversation`. Lifetimes 48 h / 7 days (#6239) |
| **3** | Logout, `tokens_valid_after`, live socket disconnect | Not built |
| **3b** | `web_message_id` idempotency + media serializer fields | Not built |
| **4** | Real OTP for Mode A | Shipped: the code goes over WhatsApp; the `"9999"` bypass is gone |
| **—** | — | Web opt-in and the web send gate (#5913) |
| **5** | Origin allowlist + embeddable widget (§8) | Not built |

---

## 8. Deferred: origin allowlisting and the embeddable widget

Not in v1, by decision. Recorded because **the order in which these two are built matters.**

Today the widget is a standalone app on its own origin, and Intercom/Zendesk-style embedded widgets
open their socket **from the host page's browsing context** — so the `Origin` header arriving at the
server is the customer's real site origin, exactly the signal a per-tenant allowlist validates.

Move the widget into a **true cross-origin iframe** on a Glific-controlled origin and that signal
disappears: the socket's `Origin` becomes Glific's own, identically for every tenant. The NGO's real
origin then has to be conveyed separately, and a client-supplied value is worthless because the whole
threat is a client lying about where it is embedded. Candidates: `Sec-Fetch-Site` + `Referer` on the
widget-document `GET`, or binding the parent origin into a short-lived server-issued handshake token
minted during that document load. This is precisely the problem Chatwoot's author abandoned.

Implementation notes for later:

- `Phoenix.Socket`'s `check_origin` accepts an **MFA** — `check_origin: {GlificWeb.WidgetOrigin,
  :check, []}` — so the tenant allowlist can be resolved dynamically at handshake time, rather than
  the compile-time global `CHECK_ORIGIN` env var in use today.
- Enforce server-side at three points (socket handshake, anonymous REST, CORS headers), plus
  `frame-ancestors` as defence in depth. Chatwoot enforces **only** `frame-ancestors`, leaving a
  copied public token fully usable from `curl`.
- Exact-origin string equality. Never `indexOf`/`endsWith`: `https://x.glific.org.attacker.com`
  defeats `indexOf('.glific.org')`, `https://evil-glific.org` defeats `indexOf('glific.org')`.
- An `Origin` allowlist is **never authentication** — spoofable by non-browser clients, so always
  paired with the bearer credential.
- CHIPS keys a partitioned cookie as *(vendor host, top-level registrable domain)*, so an iframe
  session cannot span customer domains. That is correct tenant semantics, not a bug.
- postMessage: explicit `targetOrigin`, never `'*'`; exact-FQDN check on receive; data only, never
  `eval`, never `innerHTML`; **no inbound handler may ever write a session credential** — that is
  Chatwoot's `setAuthCookie` fixation bug, still live on `develop` after the fix in PR #8879 was
  reverted. Validating `event.source` *instead of* `event.origin` is itself exploitable, because
  `WindowProxy` identity survives cross-origin navigation.

---

## 9. Known gaps

- **Abuse controls on anonymous chat endpoints are unresearched** — rate limiting, CAPTCHA,
  proof-of-work and email gates produced no verified findings for any vendor. §6 leaves a hook point
  rather than inventing a scheme.
- **No vendor evidence exists for how long an anonymous/OTP session should stay re-mintable** when
  there is no upstream identity provider. Mode A's refresh TTL is a judgement call, not a copy.
- **Vendor coverage is uneven.** Findings rest on Intercom, Zendesk, Chatwoot, Stream, Twilio and
  Sendbird. Crisp, Drift, Front, Tawk.to, HubSpot and LiveChat produced nothing.
- **No OAuth 2.0 / OWASP revocation guidance was gathered** — §4.2 is inferred from vendor behaviour,
  not from standards.

---

## 10. Review findings and open questions

> **Historical.** The findings below are as of the review date (August 2026) and were written
> against the branch and the first-draft design, not against `master`; file and line references are
> from that branch. They are not rewritten. Where a finding is now clearly resolved or moot, a
> one-line **Resolved:** / **Moot:** marker (as of 2026-11-29) follows it. Findings without a marker
> are still open or were not re-checked.

Two adversarial reviews, August 2026: a security review (§10.1) and a scalability / multi-replica
review (§10.2). **Read this triage first.**

### 10.0 What must be decided before any implementation

| # | Finding | Where | Why it blocks |
|---|---|---|---|
| 1 | ~~`web_channel:me` puts every contact in every tenant on one PubSub topic~~ **RESOLVED** | §10.1 | Topic reverted to `web_channel:<contact_id>`; `GET /api/v1/web_channel/me` added so a client knowing only `sub` can build it. NGO doc §3.2 and §6 corrected and republished. |
| 2 | **Glific has no clustering; `Endpoint.broadcast`, Presence and forced-disconnect are all node-local** | §10.2 | The web channel silently depends on all three. Passes manual testing on N replicas and fails for staff replies, `flow_wakeup`, broadcasts and triggers. **Also breaks the logout promise already published in NGO §3.5** |
| 3 | **`update_name` contradicts the name guarantee published in NGO §1.3/§2.4, and the handler is still reachable** | §10.1 | Doc and code say opposite things. "Not in the docs" is not an access control |
| 4 | **`web_message_id` scoped per-org is an attack primitive** | §10.1 | Supersedes changelog #7. Cross-contact message suppression + metadata oracle. Must be `(org, contact, web_message_id)` |
| 5 | **The `phone` claim ships with neither specified mitigation** | §10.1 | A recorded decision (changelog #3), **not reversed here.** The reviewer's blast-radius analysis is sharper than the original and works around the channel-scoping containment. Three cheap restorations proposed — the audit event I would ship regardless |
| 6 | **Presence-gated delivery is unsound even on one node** | §10.2 | Records never-delivered messages as delivered. Fix is a deletion: broadcast unconditionally |
| 7 | **Confirm the Gigalixir/GCP ingress WebSocket max connection duration** | §10.2 | If it is near GCP's 30s default, every socket dies every 30s and much of this design is moot. One support ticket, do it first |

As of 2026-11-29: **#1 Resolved** differently — topic `web_channel:conversation` with a private
per-contact PubSub subscription (#5864); `/me` was never built. **#3 Resolved:** the `update_name`
handler is gone. **#4 Moot:** `web_message_id` was not built. **#6 Resolved:** delivery broadcasts
unconditionally and marks `:sent`, never `:delivered`. #2, #5 and #7 are still open (no clustering
on `master`; no `allow_jwt_phone_binding` or link audit event).

Cheap and unambiguous, worth doing regardless of the above: the `(contact_id, channel,
message_number DESC)` index; `RemoteIp` restricted to `x-forwarded-for`; a per-socket rate limit;
`is_binary` guards and no hard `{:ok, _} =` matches in channel handlers; uncomment `+Q` in
`rel/vm.args.eex`; delete the `"9999"` OTP bypass from shipped code.


### 10.1 Security review

Adversarial review against both documents and the branch implementation. Claims below were
spot-checked against the repo; where a finding contradicts a decision already taken, it is recorded
as a finding with an assessment — **not** silently applied to §2.3.

#### CRITICAL — `web_channel:me` collapses every contact in every tenant onto one PubSub topic

**This is my error, introduced when solving "the client doesn't know its `contact_id`".** A Phoenix
channel topic *is* the PubSub topic string. If every browser joins the literal `"web_channel:me"`,
they all land in **one global topic**, and `join/3` cannot rename its own topic.

Three consequences, none needing exploit code:

- `Presence.track(socket, "contact:#{contact_id}", …)` (`room_channel.ex:71`) tracks under
  `socket.topic`. Every joined browser would receive `presence_state`/`presence_diff` enumerating
  **every online contact id across every organization**, with timestamps. A passive, continuous
  cross-tenant leak.
- `Providers.Web.Message.deliver/2` gates on `Presence.list(topic) != %{}`. Under a shared topic that
  is non-empty whenever *anyone anywhere* is online, so every message is marked
  `status: :sent, bsp_status: :delivered` — while the actual broadcast goes to
  `"web_channel:#{contact_id}"`, which nobody is subscribed to. **Messages marked delivered and
  silently lost, org-wide, for as long as one attacker stays connected.**
- The two halves don't compose at all: `me` for subscription, `<contact_id>` for delivery.

**RESOLVED — the boring option was taken.** The wire topic is `web_channel:<contact_id>` again, and
`GET /api/v1/web_channel/me` (JWT-authenticated, returns `contact_id` and display name) gives a
client that knows only `sub` the id it needs. One extra request per session, cached thereafter; it
rides the same `:web_channel_authenticated` pipeline as `/logout`, so it adds no new surface. NGO doc
§3.2 and the §6 sequence diagram are corrected and republished.

Note the second-order benefit: keeping the topic per-contact means the existing `join/3` guard
(`contact_id == socket.assigns.current_contact.id`) stays the authorization point, which the review
separately confirmed as sound. The `me` design would have removed that check's meaning entirely.

*Alternative if the round trip is unacceptable:* keep `web_channel:me` as a dumb channel that never
carries Presence or broadcasts, and have `join/3` explicitly
`Phoenix.PubSub.subscribe(Glific.PubSub, "web_channel:#{id}")` with a `handle_info` forwarder, and
`Presence.track(self(), private_topic, …)`. Workable, but note `intercept/1` + `handle_out/3` no
longer fire for forwarded messages, so `maybe_push_display_name/1` has to move. More moving parts for
one saved request — not recommended.

**Either way: add a regression test asserting two contacts in two organizations never observe each
other's presence diffs.** The NGO doc (§3.2, §6) must be corrected before it is acted on.

**Resolved (#5864), by the alternative rather than `/me`:** clients join the constant topic
`web_channel:conversation`; `join/3` subscribes to the private PubSub topic `web_channel:<contact_id>`
and relays, and nothing broadcasts to the shared topic. Presence is tracked per org via
`Presence.track_contact/3`, not on the joined topic. A test covers two contacts isolated.

#### CRITICAL — the trusted `phone` claim: both specified mitigations were dropped

**This is a recorded decision (changelog #3), not an oversight. Presented for review, not reversed.**

§2.3 originally said *"ship 1 and 2"* — first-link OTP **and** `allow_jwt_phone_binding` default-off.
The shipped proposal has neither; only mitigation 3 (documentation), which this doc itself calls
"not a control", survived. §4.1's `verified_at` column exists precisely to distinguish OTP-proven
from NGO-asserted links and is currently never written or surfaced.

The reviewer's blast-radius analysis is **more precise than mine was**, and correctly works *around*
the channel-scoping containment rather than through it:

- **Contact-field read-out via the flow engine.** Inbound web messages run the org's flows against
  the *victim's* contact. Every `@contact.fields.*` the victim supplied over WhatsApp — registration
  id, school, loan status, health data — is readable by walking any flow that echoes a field. This is
  the history leak, laundered through the bot. **Channel scoping does not contain it.**
- **Staff-mediated disclosure.** The attacker's messages appear in the staff inbox *as the victim*;
  staff answer the victim's account questions to the attacker.
- **Write access to the victim's record**, including outbound WhatsApp through the org's verified
  WABA — `contacts.phone` is untouched by the link. Harassment or phishing carrying the NGO's sender
  identity.
- **Permanent pre-emptive squat.** Per §2.3 the *first* claimant wins forever and a later phone
  change is silently ignored. An attacker who binds before the real owner ever logs in owns that
  contact permanently, and the real owner's later login **fails silently** into a fresh web-only
  contact, alerting nobody.

**Assessment.** The delegation argument still holds *if* the NGO's number is genuinely verified — the
question already asked in NGO §8. What is missing is any backstop for when it isn't. Cheapest
restorations, in order:

1. **`allow_jwt_phone_binding`, default off** — proposed and not adopted. It is one boolean, and it
   means an org must consciously assert "our numbers are verified" before the claim does anything.
   Recommend restoring.
2. **Write `contact_identities.verified_at` only on an OTP path; leave NULL for NGO-asserted**, and
   surface it in the console. Costs nothing now, makes the exposure auditable later.
3. **Audit-event every link attempt, including the "ignored, already bound" case**, so a squat is
   detectable rather than silent. This one is cheap and I would ship it regardless.

**Moot (restoration 2 only):** no `verified_at` column was built (§3.3). Restorations 1 and 3 remain
open. Note the shipped linking rule (§2.3) also changed the squat analysis: a phone links only to a
WhatsApp-confirmed contact, and a later username with the same phone attaches to the same contact
rather than failing into a fresh one.

#### HIGH — `update_name` contradicts a guarantee already published, and the handler is still live

NGO §1.3 and §2.4 promise the name is *"scoped to the login — never overwrites the contact's
WhatsApp-facing name"*. The code does exactly the opposite in **both** stores:
`room_channel.ex:216` writes `contacts.name`, and `:225` writes `contact.fields["name"]` — the
value every flow reads as `@contact.fields.name` and the staff inbox displays. On a shared family
number this renames the parent's contact across all channels.

**Compounding: `update_name` was declared out of the public API, but nothing removes the handler.**
Any client can still send the event. "Not in the docs" is not an access control.

**Fix:** implement the guarantee (store on the identity row, resolve only in the web serializer /
`DisplayName`), **and delete or authorize the `update_name` handler**. Cap length, reject control
characters. Do not ship doc and code as they stand.

**Resolved:** `RoomChannel` has no `update_name` handler; a token's `name` is used only when the
contact is created, and a known `sub` ignores its claims (§2.3).

#### HIGH — `web_message_id` scoped per *organization* is an attack primitive

Changelog #7 specified it mirroring `bsp_message_id`, i.e. `(web_message_id, organization_id)`. That
was my recommendation and the reviewer is right that it is wrong:

- **(a) Cross-contact message suppression.** Attacker in org X pre-claims a set of keys. Victim's
  client later generates a colliding value — trivial if their integrator used a counter, a timestamp,
  or `"#{member_id}-#{seq}"`. Glific returns the *original* `{id, inserted_at}` and creates nothing.
  The victim's message never persists, never reaches staff, never advances the flow — and their
  client renders it as sent, because the reply was a success. Silent, deniable censorship.
- **(b) Metadata oracle.** The dedup reply hands back `{id, inserted_at}` belonging to *another
  contact's* message. Iterate for an existence oracle plus ids and timestamps.
- **(c)** And if implemented on `bsp_message_id` itself, a client can pre-claim a value a real Gupshup
  inbound will later carry, dropping a genuine **WhatsApp** message. `room_channel.ex:113-117`
  already warns about exactly this.

**Fix:** unique on `(organization_id, contact_id, web_message_id)` in a dedicated column; return the
cached reply **only when the existing row's `contact_id` matches the caller**; cap length; expire
after a bounded window. Note `blocks_response` already gets this right
(`web_message.ex:151-167`: scoped `receiver_id`, uniform not-found error) — copy that discipline.
**Supersedes changelog #7's "mirrors `bsp_message_id` exactly".**

**Moot:** no idempotency key was built. `new_message` takes only `body`, and `bsp_message_id`
stays nil for web messages.

#### HIGH — the `"9999"` OTP bypass, and a phasing that ships Mode A fake

`web_channel_auth_controller.ex:75`. If `:web_channel_otp_bypass` is ever true in production, anyone
can POST `/verify-otp` with any phone and `"9999"` and receive a valid contact token — **for any
contact in the org resolved from the Host header**, on an unauthenticated public route. Total org-wide
account takeover, silent, and the response returns `name` and `phone`, making it a PII oracle too.
`Application.put_env/3` is runtime-mutable, so the config comment is not a guarantee.

Aggravating: §7 puts real OTP in **Phase 4**, after JWT (2) and revocation (3) — i.e. the plan ships
to production with Mode A fake for two phases.

**Fix:** delete the bypass from shipped code; make it a test-only stub injected via a behaviour/Mox.
Add a boot assertion in `runtime.exs` refusing to start `:prod` if the key is set. Re-order §7 so
Mode A cannot reach production before real OTP, or drop Mode A from v1.

**Resolved:** `web_channel_otp_bypass` no longer exists in `lib` or `config`; the code is sent as a
WhatsApp template.

#### HIGH — rate limiting keyed on a spoofable IP, and none at all on the socket

**[verified]** `endpoint.ex:89` is `plug(RemoteIp)` with **defaults and no trusted-proxy list**.
Glific's own `bsp_webhook_ip_filter.ex:31-34` documents the consequence: defaults also trust
`forwarded`, `x-client-ip` and `x-real-ip`, while the proxy only rewrites `x-forwarded-for`, so a
caller sending one of the other three wins. An attacker sends a fresh `X-Real-IP` per request and has
an unbounded budget on `/request-otp`, `/verify-otp` and `/upload`. **NGO §7.2's "rate limited per
client IP" is not true as implemented.** It is also per-node (ExRated/ETS), so the real ceiling is
50 × nodes.

The socket has **no limit at all**. One authenticated socket can pump frames; each does a DB insert,
an Absinthe fan-out, and a poolboy checkout — and a flow node may call webhooks, OpenAI or Kaapi, so
the attacker spends the NGO's third-party budget per frame and **starves WhatsApp inbound for the
whole org** (see §10.2's poolboy analysis — 20 workers per node). `load_more` passes an
attacker-chosen `offset` straight to `offset(^offset)` with no validation.

**Fix:** configure `RemoteIp` with `headers: ["x-forwarded-for"]` and an explicit `proxies:` list;
move the limiter to a shared store or document `limit × nodes`; add a per-socket token bucket in
`handle_in/3` replying `{:error, %{reason: "rate_limited"}}`; validate `offset` as bounded
non-negative.

**Resolved, except per-node:** `RemoteIp` trusts only `x-forwarded-for` (endpoint and socket);
the socket has a per-IP connect limit, a node-wide connect budget (`503`) and a per-contact budget
of 20 events per 10 s; `load_more` rejects a non-integer or negative offset. The limiter is still
ExRated, so every budget is per node.

#### HIGH — `renew_token`: resolve-or-create, and the same-contact check tests the wrong thing

Two defects beyond what §2.4 specifies:

- **Identity creation from inside a session.** §6's sequence verifies then *resolves* `sub` before
  the equality test — and resolution is resolve-**or-create**. Anyone holding a signing key can loop
  `renew_token` with a fresh `sub`, minting unbounded contacts, each firing the org's `newcontact`
  flow and consuming inbox and reporting quota. The renewal is rejected; the side effect already
  happened.
- **The invariant is wrong.** Compare the **`sub` string** bound at connect, not the resolved
  `contact_id`. Two `sub`s can resolve to one contact (the nil-phone hazard below), and comparing
  `contact_id` would then permit exactly the person-swap §2.4 promises to prevent.

Also: nothing on a live channel re-checks contact blocked/opted-out, org suspended/soft-deleted, or
`organizations.web_tokens_valid_after`. Chained renewals keep such a session alive indefinitely.

**Fix:** rate-limit renewal (≤2/min per channel); compare `claims["sub"]` and `kid`'s org **before
any identity resolution**; resolve read-only (`fetch`, never `resolve_or_create`); re-check
`tokens_valid_after`, contact status and org status; ignore `phone`/`name`/`email` on renewal
entirely — renewal extends a session, it must not be an attribute-write channel.

**Resolved in part:** renewal resolves read-only (`fetch_by_identity`), so it cannot create a contact
(tested), and it writes nothing but the socket's `token_exp`. Blocked status is re-checked on every
send. The comparison is still by `contact_id`, not `sub`.

#### HIGH — 60s of clock leeway is 60s of logout bypass

Rule 4 grants ±60s leeway; leeway on `iat` means accepting tokens stamped up to 60s in the **future**,
and the NGO controls its clock. A minting server running 45s fast issues `iat = T+35`; a logout at
wall-clock `T` writes `tokens_valid_after = T`; the token survives it. **The shared-classroom-tablet
case §3.5 exists for is defeated by ordinary NTP drift the NGO owns and Glific never sees.** A
malicious partner sets `iat = now + 59` on every mint and logout never works at all.

Also: the `<=` boundary (already specified in §6) must be stated in the NGO doc; `tokens_valid_after`
must be read **uncached** or invalidated cluster-wide (Glific's Cachex is node-local — see §10.2);
and the write must commit **before** the socket drop, else the client's auto-reconnect re-establishes
on a still-accepted token.

**Fix:** stamp `tokens_valid_after = now + max_leeway`, so every token inside the skew window dies.
Store sub-second. Never apply forward tolerance to `iat` in the revocation comparison — better,
reject `iat > now` outright. Rate-limit `/logout`, or a leaked-token holder can loop it to lock the
victim out.

**Moot:** neither `/logout` nor `tokens_valid_after` was built (§4.2). A future `iat` is still
accepted within the 60 s leeway.

#### HIGH — the end-user socket runs as the organization's root user

**[verified]** `repo_helpers.ex:442-446`: `put_process_state/1` does `put_organization_id/1` **and**
`put_current_user(Partners.organization(org_id).root_user)`. It is called in `connect/3`
(`web_channel_socket.ex:24`), `join/3` (`room_channel.ex:44`) and the upload controller. So every
frame an anonymous browser sends is processed with `skip_permission?/1` returning **true**.

The least-privileged surface in the product carries the most privileged principal. Today the blast
radius is bounded by which handlers exist — and `update_name` already exploits it: a `:staff` user
cannot even *read* `contact.phone`, while this surface writes `contacts.name` org-wide. The risk is
structural: every handler anyone adds to `RoomChannel` inherits admin. The code comment justifies it
as "same requirement as an Oban worker" — but an Oban worker is trusted internal code and a channel
is a remote attacker's input loop.

**Fix:** set `put_organization_id/1` without `put_current_user/1`, and give the channel explicit
contact-scoped context functions; or synthesize a restricted principal so the permission clauses
actually run.

#### MEDIUM — the rest

- **Rule 6 is not a security control.** The org is derived from `kid`, so replaying at another
  subdomain grants nothing either way; and the Host header is attacker-controlled, so the
  "cross-check" is satisfiable by the attacker in the one case it is meant to catch. Keep it as a
  **logged anomaly** and describe it that way, so nobody builds on it. **[verified]** Also
  `endpoint.ex:28` declares the socket with **no `connect_info`**, so `connect/3` cannot see the host
  or peer at all — rule 6 and any IP-based handshake limit require
  `connect_info: [:uri, :peer_data, :x_headers]` first.
  **Moot:** no `kid`, so no cross-check; the org comes from the host only, and the socket now
  declares `connect_info: [:x_headers, :peer_data, :uri]`.
- **The inbound path resolves the sender by phone.** `room_channel.ex:110-129` passes
  `sender: %{phone: contact.phone}` → `maybe_create_contact/1` → `Repo.get_by(Contact, %{phone: …})`.
  Once phone is nullable (phase 0d) this is `WHERE phone IS NULL` on the **hot path of every web
  message** — an arbitrary contact, or `Ecto.MultipleResultsError`. §3.5 flags the function; it does
  not flag that the web channel calls it per message. **Fix: pass `contact_id` through; the identity
  was already established at connect.** Gate 0d on this.
  **Resolved:** `WebMessage.receive_message/3` takes the socket's `%Contact{}`; no phone lookup.
- **Token in the query string.** Less bad than the classic case (upgrades bypass the plug logger,
  no `Referer`, no history, `longpoll: false`). What remains: ingress/LB access logs, APM transaction
  names, and browser error reporters shipping WS URLs as breadcrumbs to a third party. **Preferred
  fix: move the token into the join payload** — we already need an inbound token handler for
  `renew_token`, so it is nearly free; keep the socket unauthenticated until join and drop
  un-joined sockets after a few seconds. Otherwise a 30-second single-use ticket.
- **Untyped payloads + hard `{:ok, _} =` matches.** `handle_in("new_message", %{"body" => body})` has
  no `is_binary` guard; a non-binary body fails the hard match and **kills the channel**, which
  auto-rejoins and re-runs the 100-row history query — a free crash loop that also writes
  attacker-chosen content into AppSignal stacktraces. `new_location_message` interpolates unvalidated
  lat/lng into a maps URL, so a crafted value renders as a plausible link plus a phishing URL in the
  staff inbox. No length validation on `messages.body` anywhere.
  **Resolved:** handlers have fallback clauses that reply with an error; `body` is trimmed and
  capped at 4096; coordinates are range-checked (`invalid_location`).
- **`new_media_message` trusts a client-supplied `url` and `content_type`.** Nothing checks the URL
  came from `/upload` or points at the org's bucket. It renders in staff browsers, and it becomes
  `@results…media.url` which several flow paths fetch **server-side** (`Messages.validate_media/2` is
  a bare `Tesla.get`; `Glific.URI.cast/1` accepts IP literals). That is SSRF and AI-spend
  amplification reachable by an anonymous web login. **Fix: `/upload` returns an opaque media id;
  `new_media_message` references that.**
  **Resolved, by a different fix:** `new_media_message` accepts only a URL `upload-url` issued for
  the organization (`Upload.issued_url?/2`), and checks the stored object's real size and content
  type against the claim (`invalid_media_url`, `media_too_large`).
- **Revocation vs a node-local cache.** §6 specifies `fetch_active_by_kid/1` cached; Cachex is
  node-local. On multi-node, revoking on one node leaves others accepting the key until TTL — while
  NGO §1.6 promises "immediate". Invalidate via PubSub, cap TTL ≤60s, and state the real window.
  **Moot as written** (no `kid`), but the same gap applies to replacing the org secret: other nodes
  keep the old one until their organization cache expires (≤ 24 h). Documented in #5909, not fixed.
- **Phone format is unspecified, and one range collides with the simulator.** Glific stores E.164
  **without** `+` (Gupshup's `wa_id`); the documented example `"+9198…"` therefore matches nothing and
  silently creates a duplicate — permanently, per §2.3. Worse, `@simulator_phone_prefix` is
  `"9876543210"` matched by `String.starts_with?/2`, so a real number in that range is classified as
  an internal simulator across 14 call sites, including a web-delivery branch that marks messages
  delivered **without broadcasting**. Specify the format; normalize server-side; reject the simulator
  prefix.
  **Resolved:** the `phone` claim is normalized by `Contacts.parse_phone_number/1` (digits, no `+`;
  invalid → ignored), and a simulator phone is never linked to or stored by a web login.
- **`check_origin` is endpoint-global**, shared with the staff GraphQL and LiveDashboard sockets.
  Onboarding partner origins widens all three, or invites `check_origin: false`. Move `/web_socket`
  to an MFA form now (§8 already documents the pattern), even if it initially reads one list.

#### Partner-doc issues that will lead a careful integrator astray

1. **§2.4's name guarantee is false against the code** — stated twice, as a positive security
   property, with a shared-family worked example.
2. **§2.3 defines no way to observe the link outcome.** Add `identity_link: "created" | "attached" |
   "ignored_conflict"` to the join reply, define what "verified" means, and state the phone format.
3. **§4.4 names `msg-1` as a "risk" rather than forbidden**, and describes org-scoped uniqueness.
4. **§3.5's shared-device ordering advice is a client requirement with no server enforcement**, and
   §5.2's copy-pasteable snippet auto-reconnects with the caveat *below* it. **Put the guard inside
   the sample code.**
5. **"Recommended 15 minutes" next to a 1h ceiling** — some integrators will raise it to the cap.
   Consider enforcing 15m and letting orgs request more.
6. **§7.2 states a rate limit that is not real** (above).
7. **§1.5's sample has no `kid` fallback**, so §1.2's zero-downtime rotation needs a code change and
   a deploy at exactly the moment an org is responding to a leak. Show two keys and a switch.
   **Moot:** no `kid` and no zero-downtime rotation; replacing the one secret signs everyone out.
8. **No error catalogue.** A rejected token, revoked key, cross-org mismatch and rate limit all look
   identical, so the integrator's only debugging tool is retrying — which is how hot reconnect loops
   get built. Publish stable non-oracular close codes plus an admin-readable audit log.

#### Checked and cleared

`WebChannelSocket.id/1` — contact ids are globally unique bigserials, so the forced-disconnect topic
cannot collide across tenants. `join/3`'s topic authorization is correct **as written today**; the
flaw is the `me` redesign, not the check. **History is genuinely channel-scoped** — `messages.ex:70`
filters `m.channel == ^channel` and both call sites pass `"web"`, so a web session cannot read
WhatsApp rows; the phone-claim findings are written around that containment, not through it.
`blocks_response` is correctly scoped with a uniform not-found error and a guarded `update_all`.
`prepare_query/3` raises rather than defaulting when no org is set. Media upload takes its org from
the token, never the body. `longpoll: false` keeps `?token=` out of the plug pipeline. Algorithm
pinning via `verify_strict/3` is right, and the `guardian_db` analysis needs no changes. **Dropping
the `org` claim is an improvement** — it removes an attacker-controlled input from the decision.


### 10.2 Scalability and multi-replica review

Reviewed against the branch code, `mix.lock`, `config/`, `rel/` and `structure.sql`. Claims marked
**[verified]** were confirmed directly against the repo; **[inferred]** are the reviewer's reasoning
and need checking before they are acted on.

#### The headline: Glific has no clustering, and the web channel silently depends on it

**[verified]** `mix.lock` contains no `libcluster` and no Redis PubSub adapter.
`lib/glific/application.ex` starts `{Phoenix.PubSub, name: Glific.PubSub}` with **no adapter** — the
default `Phoenix.PubSub.PG2`, which delivers only to nodes in `Node.list()`. `rel/env.sh.eex` has
`RELEASE_DISTRIBUTION` and `RELEASE_NODE` **commented out**. So `Node.list()` is empty.

Every cross-node mechanism the web channel needs therefore returns "no" — not an error, a `false`
and a log line:

| Mechanism | Cross-node today | Consequence |
|---|---|---|
| `Endpoint.broadcast/3` | **No** | outbound message never reaches the socket |
| `Presence.list/1` → `connected?/1` | **No** | delivery gate says "offline" for an online user |
| Forced disconnect via socket id | **No** | **logout does not drop the socket** — see below |
| `Absinthe.Subscription.publish` | **No** | staff inbox live updates — **already broken today if >1 pod** |
| ExRated rate limiting | **No** | effective limit is N × configured |
| Per-channel expiry timers | n/a — process-local by design | fine, no action |
| Oban (Pro Smart engine, Postgres notifier) | **Yes** | already multi-replica-ready |

**Why this will pass manual testing.** The inbound-triggered reply path is entirely node-local:
browser → `RoomChannel` (node A) → `receive_message` → poolboy worker (node A) → flow (node A) →
`deliver` → `Presence.list` finds the local entry → broadcast → delivered. A tester opens the widget,
types, gets a reply, and everything looks correct on any number of replicas.

What breaks is every sender that *doesn't* originate on the user's node — **staff replies from the
inbox, `flow_wakeup` resumptions, broadcasts, triggers, crontab flows, webhook-resumed flows.** On 3
replicas those fail roughly 2/3 of the time, at random, per message. That is the bulk of Glific's
proactive messaging. The demo works; the product doesn't.

#### This breaks a promise already published to the NGO

The NGO doc §3.5 states that logout "**drops their live socket** immediately", and motivates it with
the shared-classroom-tablet handover. Splitting that promise on multi-replica:

- `tokens_valid_after` is a DB write → **works cross-node.** New connections and renewals are
  correctly blocked everywhere.
- `Endpoint.broadcast("web_socket:#{contact_id}", "disconnect", %{})` → **does not work cross-node.**

So on N replicas the previous student's socket stays open, streaming, until their token expires — up
to a full token lifetime. **This is a correctness gap against a published commitment, and it is the
reason clustering is a blocker for logout rather than a later optimisation.**

**Moot:** logout was not built (§4.2). The clustering gap itself is still open for delivery.

#### Presence-gated delivery is the load-bearing design mistake

`Providers.Web.Message.deliver/2` gates on `connected?(topic)` before broadcasting. Four independent
problems:

1. **The gate is weaker than the thing it guards.** `Phoenix.Channel.Server` subscribes the channel
   to its topic *before* `join/3` runs; `Presence.track` happens later in `handle_info(:after_join)`.
   There is a window where the channel would receive a broadcast but `connected?` says false. A
   broadcast to a topic with no subscribers is an ETS lookup that matches nothing — **the check costs
   more than not checking, and is less accurate.**
2. **Cross-node propagation makes it wrong in both directions.** `Phoenix.Tracker` defaults are
   `broadcast_period: 1500ms`, `down_period: 30s`, `permdown_period: 20min`. False negative: a
   just-connected user is marked `:error` for ~1.5 s — a window that opens on *every* reconnect.
   False positive, and worse: a just-disconnected user is broadcast into the void and the message is
   recorded **`status: :sent, bsp_status: :delivered`.** A message that was never delivered is
   recorded as delivered, which defeats the rejoin catch-up that would otherwise have saved it.
3. **Wrong tool for a per-user topic.** The topic is one-per-user, never shared. Tracker's CRDT and
   heartbeats exist for shared-room fan-out; here you pay full distributed-set replication to answer
   "is this pid alive".
4. **It implies session affinity that no LB can deliver.** Stickiness routes *a client's own*
   requests consistently. The senders that break are staff replies and Oban jobs — not that client's
   requests. **Sticky sessions cannot fix this; clustering can.** Worth stating explicitly so
   "just turn on sticky sessions" doesn't get proposed — it would make testing look *better* while
   fixing nothing.

**Recommended:** delete `connected?/1` and broadcast unconditionally. Derive delivery from a client
ack, not from presence. Keep Presence only if a genuine "who's online" indicator is wanted for staff,
decoupled from the send path.

**Resolved:** `Providers.Web.Message.deliver/1` marks the message `:sent` (never `:delivered`) and
broadcasts unconditionally; Presence is tracked per org and is off the send path. No client ack.

#### The real capacity ceiling is poolboy, not WebSockets

**[verified]** `application.ex` starts one pool: `size: 10, max_overflow: 10` — **20 concurrent flow
executions per node, shared across every organization**, with `@poolboy_checkout_timeout 25_000`.
Every inbound message, WhatsApp and web alike, funnels through it.

Little's law: 800 concurrent users at 2 msg/min = 26.7 inbound/s, which needs every flow step under
**750 ms**. Pure-Elixir steps manage that. Any step calling a webhook, Dialogflow or an LLM takes
1–10 s — at 3 s mean, the pool sustains ~6.7 msg/s, i.e. **roughly 200 concurrent web users**, before
a single WhatsApp message from any other tenant. On saturation, callers block 25 s then error.

**A busy web-channel org starves WhatsApp processing for every other tenant on that pod.** This is
the number to measure first, and it has nothing to do with sockets. 800 concurrent WebSockets is a
small number for the BEAM; this is a worker-pool problem wearing a WebSocket costume.

#### Join replay: a missing index and a thundering herd

**[verified]** The branch adds `messages_contact_id_channel_index (contact_id, channel)` — but **not
`message_number`.** So the join query index-scans `(contact_id, channel)`, heap-fetches *every* row
for that contact, sorts by `message_number DESC`, then takes 100. **Cost is linear in the contact's
total history**, not constant, and grows until the 2-month purge trims it — which NGO §7.1 says is
not on a guaranteed schedule.

Reconnect storm: 800 sockets die together, `phoenix.js` retries on an **unrandomised** ladder, so all
800 reconnect inside ~10 ms. ≈3 queries each (contact fetch, message list, media preload) = **2,400
queries into a pool of 20** (`POOL_SIZE` default 20). Under saturation `DBConnection` halves its
queue target and starts **dropping** requests — hitting every caller on the pod, including Oban and
BSP webhooks. Dropped joins crash the channel, `phoenix.js` retries on the also-unrandomised
`rejoinAfterMs`, and the herd re-forms. Transient allocation ~80–150 MB. **Every rolling deploy is a
guaranteed instance of this.**

Fixes, in order: (1) index `(contact_id, channel, message_number DESC)` CONCURRENTLY; (2) **replay by
cursor** — client sends its highest known `message_number`, server returns only the delta, which for
a 3-second blip is zero rows; (3) client jitter, which the docs already call for — but treat it as
defence in depth, since **it cannot be enforced on third-party integrators**. Cheap joins are the
fix; jitter is the mitigation.

#### Token renewal: mostly a non-issue, with one real edge

**Non-issues, and the design should not be contorted to avoid them:** BEAM timers are ~50–100 bytes
and O(1); 100k of them is unremarkable. HMAC verification is 1–2 µs, so 800 simultaneous renewals is
~1.6 ms of CPU. The HS256-vs-RS256 reasoning in the docs holds, though *operational simplicity* is
the stronger argument than verification cost — both are microseconds.

**The real edge:** if `kid → secret` resolution is a Postgres read plus a Cloak decrypt **per
verification**, every connect and renewal is a DB round trip, and the §4 storm hands 800 users tokens
in the same millisecond — so they all renew in the same millisecond, forever, on a 15-minute cycle.
Cache the per-org `kid → secret` map, invalidated on create/revoke, and **add ±10% jitter to the
`token_expiring` push time** (server-side, so it applies regardless of integrator quality).

Also: a sweep is unnecessary. `exp` is known at connect, so `Process.send_after` for exactly two
timers per session gives exact granularity with no polling — strictly better than §2.4's periodic
check, and no more code.

**[verified] Prototype/doc mismatch:** `WebChannel.Token` has `@max_age 86_400`. The shipped token
lives **24 hours**, not 15 minutes. The entire renewal apparatus is designed around a lifetime the
code does not implement.

**Moot:** there is no `kid → secret` lookup; the org secret is read through the organization cache.
The lifetime is now deliberately long (48 h / 7 days, §2.4), and the expiry push is not jittered.

#### Undelivered-with-no-retry, at the target scale

At 20,000 users with 800 concurrent, **96% of contacts are disconnected at any moment**, so almost
every outbound message takes the `bsp_status: :error` branch. A broadcast to 20,000 web users
generates ~19,200 error rows. Staff see failed-looking messages for ordinary offline users, and
delivery-rate reporting stops distinguishing "the send broke" from "their laptop is shut" — so nobody
can alert on the former. Add multi-replica and even *connected* users' messages land there ~(N−1)/N
of the time.

An Oban retry is the wrong shape — delivery is event-driven (the user reconnects), not time-driven.
The pattern is an **outbox with a client-acked cursor**: persist as `:pending` not `:error`;
broadcast unconditionally; client acks its highest rendered `message_number`; on join the client
sends its cursor and gets everything since. **This one change subsumes four problems** — the presence
gate, the undelivered gap, the expensive join, and the silent data loss when a user accumulates more
than 100 messages offline.

**Resolved in part:** offline messages are no longer written as errors — every web send is `:sent`,
and the join replays the latest 100 (older ones via `load_more`). There is no cursor, no ack and no
outbox.

#### Check this before writing any more code

**[inferred — not confirmable from the repo]** On GCP HTTP(S) load balancers the backend
`timeoutSec` (**default 30 s**) applies to WebSockets as a *maximum connection duration*, not an idle
timeout. Gigalixir runs on GKE. If their ingress is anywhere near the default, **every socket in the
fleet is killed every 30 seconds**, producing a permanent, globally-synchronised reconnect storm.
Confirm with Gigalixir before further design work — it validates or invalidates a large part of this.

Also **[verified]** `check_origin` is built from `REQUEST_ORIGIN` / `REQUEST_ORIGIN_WILDCARD`, and
the widget is served from a different origin than the API. If it is not in that list, every
WebSocket connection is refused.

#### Ranked actions

**Blockers for multi-replica**

| # | Action | Effort |
|---|---|---|
| 1 | Delete the `connected?` gate; broadcast unconditionally | ~5 lines |
| 2 | Index `messages (contact_id, channel, message_number DESC)` CONCURRENTLY | 1 migration |
| 3 | Confirm the Gigalixir/GCP ingress WebSocket max connection duration | 1 support ticket |
| 4 | Cluster the nodes — libcluster + K8s/DNS + `RELEASE_DISTRIBUTION=name`. **Alternative worth preferring:** swap `Phoenix.PubSub` for a Redis or Postgres adapter — `Phoenix.Tracker` works over any adapter, so it fixes broadcast, Presence *and* forced disconnect without distributed Erlang or open dist ports | 1 dep + config |
| 5 | Confirm `check_origin` includes the widget origin | 1 env var |
| 6 | Replay-by-cursor + `last_delivered_message_number` + client ack; `:error` → `:pending` for offline | medium |
| 7 | **[verified]** Uncomment `+Q 65536` and set `+P` in `rel/vm.args.eex` — 65k ports is a hard per-node ceiling that fails as `emfile`, not as degradation | 2 lines |

As of 2026-11-29: **#1 Resolved** (above). #2, #4, #6 and #7 still open: no `(contact_id, channel,
message_number)` index found in the migrations, no clustering, `RELEASE_DISTRIBUTION` and `+Q` still
commented out, no replay cursor. #3 and #5 were not re-checked.

**Matters at 10×**

Size or partition the poolboy pool (this is the actual ceiling); remove
`maybe_push_display_name/1`'s per-message `Contacts.get_contact!/1` (~40 wasted queries/s at 800
users × 3 msg/min); cache `kid → secret` and jitter the expiry push; per-connection socket rate limit
held in channel state (node-local by nature — do **not** build it on ExRated); move security-relevant
HTTP limits off ExRated; hibernate the channel after join; slim the socket assigns (two copies of a
full `%Contact{}` plus a root `%User{}` in the process dictionary).

**Premature — do not spend time here**

Replacing Phoenix.Presence with a custom tracker; worrying about BEAM process or timer counts;
cursor paging for `load_more` (decide on UX grounds, not scaling — though #6 makes it nearly free);
socket write-path backpressure; splitting the WebSocket layer into its own deployment.

#### Confirmed sound

One socket + one channel per user is the correct Phoenix shape. Per-channel timers are a non-issue.
HS256 is the right call. Media over HTTP rather than the socket avoids head-of-line blocking on an
interactive connection. The `params`-must-be-a-function finding is correct and non-obvious. Oban is
already multi-replica-ready. `RemoteIp` is correctly positioned so rate-limit buckets key on real
client IPs. The `bsp_message_id`-stays-nil reasoning is sound. **800 concurrent WebSockets is a small
number for the BEAM** — if anyone frames this as a connection-scaling problem, they are looking in
the wrong place.


### 10.3 Open: profiles, and several people sharing one phone

**Moot (settled by not building it):** no `profile_id` claim and no per-session profile. The
containment this section starts from was not adopted either (§2.3): several usernames sharing a
WhatsApp-confirmed phone all attach to the **same** contact, so a shared handset is one contact
with several web identities. Per-person flow state on a shared phone remains unsupported.

§2.3 containment #2 means that when several people legitimately share one number, all but the first
are unlinked. For the population this API is aimed at — students using a parent's handset, or a
shared classroom device — that is the common case, not the edge case.

**Glific already has the mechanism.** `profiles` is live and maintained (commits through #5460), and
`lib/glific/clients/bandhu.ex` runs exactly this flow in production: `fetch_user_profiles` builds a
numbered menu of the people on a phone, the user picks one, `set_contact_profile` → `switch_profile`.
It is not a name label — `Profiles.switch_profile/2` swaps `contact.fields` to `profile.fields` and
sets `language_id`, and both `messages.profile_id` and `flow_results.profile_id` exist. Per-person
flow variables, language, history and results are all already modelled.

Three things must be settled before wiring the web channel into it:

1. **Does it apply at all?** Profiles switch *inside a flow*, via a menu — a WhatsApp-shaped
   interaction. On the web it only makes sense if an adult manages several people and switches
   between them without signing out: a parent with several children, or a teacher with a classroom
   device. **Asked as an open question in the NGO doc (§8 q4).** If the answer is no, one login per
   student stands and this section closes.
2. **`active_profile_id` is a single column on the contact — the model assumes one active person at
   a time.** True for WhatsApp; false for the web, where two students on two devices can be connected
   at once. Whoever connects last wins, and the other's flow reads the wrong `fields`. Making this
   work means resolving the profile **per session**, not per contact — a real change to how
   `FlowContext` picks up fields, not a doc edit.
3. **Profile rows are created lazily.** `maybe_setup_default_profile/2` is a `defp` reached only from
   `handle_flow_action(:create_profile, …)`, so a contact in an org that never uses profiles has no
   profile row at all. This is why changelog #8 is still open: `profile.name` has nowhere to land
   today. The NGO doc states the *property* (the name is scoped to the web login and never overwrites
   the contact's WhatsApp-facing name) without naming a table, so it stays correct either way — but
   the storage decision, identity row vs `profile.name`, has to be made before implementation.
