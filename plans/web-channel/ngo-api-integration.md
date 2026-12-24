# Glific Web Channel — API Integration Guide

**Status: SHIPPED, with changes from the proposal.** This document was first circulated to partner
NGOs as a proposal. The web channel is now on Glific `master`, and the text below has been corrected
to describe what was actually built. The **contract** is the Bruno collection's **Web Channel**
folder in the backend repo, `api.docs/glific_api/web-channel/` (the folder docs in `folder.yml`
cover tokens and the chat socket; the request files cover the REST endpoints). It replaced the
earlier `api.docs/includes/_web_channel.md`. Where this document and the collection disagree, the
collection wins. This file is kept as the record of the proposal and of what changed.

**Audience:** engineers integrating a web or mobile application with Glific messaging.

### What changed from the original proposal

| Topic | Proposed | Shipped | Why |
|---|---|---|---|
| Signing keys | Up to 5 keys per organization, each with a `kid`, secret shown once, revoked per key | One secret per organization, kept in its `web_channel` credential, generated when the channel is switched on, visible in Settings; no `kid` | Glific's own OTP-login tokens use the same secret, so there is one verification path and nothing to look up by key id |
| Rotation | Two keys overlap, nobody signed out | Replace the one secret; every token of the organization stops verifying | One secret has no overlap window; accepted for a simpler model |
| Token lifetime | `exp - iat` at most 1 hour | At most 7 days, 60 s clock leeway | Same ceiling as Glific's own sessions (48 h token, renewable up to 7 days after sign-in) |
| `sub` | Any opaque string up to 255 characters | 1 to 255 characters of `a-z`, `0-9`, `_`, `@`, `.`; lowercased; never a phone number | `sub` becomes the contact's web identity, which shares a namespace with OTP-login phones |
| `optin` claim | Not in the proposal | Optional boolean; `true` records web opt-in | Glific only sends to a contact who has opted in on the web channel |
| `email` claim | Stored on the contact | Ignored | Not built |
| `name` claim | Scoped to the web login, never overwrites the contact name | Used only as the name of a contact the token creates | Names are per contact, not per identity |
| `phone` linking | Links to any contact with that phone; ignored if the contact already has another web identity | Links only to a contact WhatsApp has confirmed (WhatsApp identity, or has messaged); a contact may hold several web identities | Linking to an unconfirmed contact would let a typed-in number claim it |
| Socket URL | `/web_channel_socket` | `/web_socket/websocket` on the organization's API host | Naming |
| Joining | Fetch `contact_id` from `GET /me`, join `web_channel:<contact_id>` | Join `web_channel:conversation`; the join reply carries `contact_id` and history | The contact always comes from the token, so no id needs to be fetched or checked |
| `GET /me`, `POST /logout` | Proposed | Not built | Deferred |
| Session revocation / one session per person | Logout invalidates every token issued before it and drops the socket | Not built; several tabs and devices coexist | Deferred |
| Idempotent sends (`web_message_id`) | Proposed | Not built; `new_message` replies a bare `ok` | Deferred |
| Reply payloads | `new_message` replies `{id, inserted_at}`, `renew_token` replies `{expires_at}` | Both reply a bare `ok` | Not needed by the widget |
| Server events | `contact_updated`, `token_expiring {expires_at}`, `session_expired {reason}` | `new_message`, `token_expiring {}`, `session_expired {}`, `web_channel_disabled {}` | `contact_updated` not built; switching the channel off needed its own event |
| Media upload | `POST /api/v1/web_channel/upload` | `POST /api/v1/web_channel/upload-url` returns a signed Google Cloud Storage URL; the browser `PUT`s the file there | File bytes never pass through Glific |
| Rate limits | Socket unlimited | 20 events per 10 s per contact; per-IP and per-node connect budgets; upload budgets | Abuse protection on public sites |
| Connect refusals | Unspecified | `403` with no reason for every refusal, `503` when the server is busy | No probing of why a token failed |
| Flows on web | Implied: the same flows as WhatsApp | Only flows authored for the web channel run, started by their keyword; default flows do not run on web | Flows have one channel; WhatsApp-only features are refused at publish |

---

## 0. What this is

Glific is a two-way messaging platform. Conversations reach a person over WhatsApp. The **web
channel** adds a second route: your own application — a web app, a portal, a mobile app — talks to
Glific directly over a WebSocket, and Glific's staff inbox, contact records and web flows serve it.

You get:

- a **WebSocket API** carrying messages in both directions in real time
- **conversation history** on join, with paging further back
- an **authentication model where you sign your own tokens**, so your users never enter a second
  password and Glific never sees yours

Glific also ships its own login (phone number plus a one-time code sent over WhatsApp) and its own
chat widget. This document covers the case where **your** backend signs the tokens. The OTP login
endpoints are documented in the Bruno collection.

What this document does *not* cover: the staff-facing GraphQL API, WhatsApp template management, or
flow authoring.

### Before and after

| | Before the web channel | Shipped |
|---|---|---|
| End-user auth | WhatsApp only | Glific phone + OTP login, **or a JWT your backend signs** |
| Credential | — | HS256 JWT, at most 7 days, signed with your organization's web channel secret |
| Key management | — | one secret per organization, replaceable |
| Contact identity | phone number only | phone (WhatsApp) **and/or** your own username (web) |
| Session renewal | — | in-place renewal over the live socket |

---

## 1. Authentication

### 1.1 The model: you sign, we verify

Your server already knows who your users are. Rather than making them prove that a second time to
Glific, **you sign a short-lived token asserting who they are, and Glific verifies your signature.**

```
  ┌──────────┐   already logged in    ┌─────────────┐
  │ End user │ ─────────────────────► │  Your app   │
  └──────────┘                        └──────┬──────┘
                                             │ "give me a Glific token"
                                             ▼
                                      ┌─────────────┐
                                      │ Your server │  ← holds the web channel secret
                                      └──────┬──────┘
                                             │ signed JWT
                                             ▼
                                      ┌─────────────┐
                                      │   Glific    │  ← holds the same secret, verifies
                                      └─────────────┘
```

Glific never sees your user database, and you never see a Glific password. The only thing shared is
the secret. Your token is used **directly** on the WebSocket; there is no Glific login call or token
exchange in between.

### 1.2 The web channel secret

| Property | Value |
|---|---|
| Algorithm | **HS256** (HMAC-SHA256, symmetric) |
| Secrets per organization | exactly **one** |
| Key identifier | none — do not send a `kid` header |
| Where it lives | the organization's `web_channel` credential in Glific Settings, encrypted at rest |
| Created | generated automatically (32 random bytes) when the organization switches the web channel on |
| Length | at least 32 characters |
| Changes | can be **replaced**, never removed |

The organization's Glific admin copies the secret from the web channel settings and gives it to
your backend. The same secret signs the tokens Glific issues after its own OTP login.

**Why symmetric and not RSA.** A shared secret means Glific *could* technically mint a token for one
of your users. That is already true — Glific hosts the conversation data. Asymmetric signing would
add PEM handling in every language you deploy and a much higher verification cost on every
reconnect, in exchange for a property the trust relationship doesn't need.

**Rotation signs everyone out.** There is one secret, so there is no overlap window. Replacing it
makes every token already issued for the organization — yours and Glific's own OTP sessions — stop
verifying. Plan a replacement as a forced sign-out: update your backend with the new secret at the
same time, and expect every user to reconnect with a freshly signed token. See §1.6 for how quickly
the change reaches every Glific server.

**Storing the secret.** Environment variable or secret manager. Never in source control, never in
anything shipped to a browser or a mobile binary.

### 1.3 The token

```
Header
{
  "alg": "HS256",
  "typ": "JWT"
}

Payload
{
  "sub":     "member_4471",
  "channel": "web",
  "iat":     1755590400,
  "exp":     1755591300,
  "name":    "Asha Kumari",
  "phone":   "919876543210",
  "optin":   true
}
```

| Claim | Required | Meaning |
|---|---|---|
| `sub` | **yes** | Your stable identifier for this person: 1 to 255 characters from `a-z`, `0-9`, `_`, `@` and `.`. Lowercased by Glific. Becomes the contact's web identity. See §2.2. |
| `channel` | **yes** | Always `"web"`. Any other value is rejected. |
| `iat` | **yes** | Issued-at, Unix seconds. |
| `exp` | **yes** | Expiry, Unix seconds. At most **7 days** after `iat`. |
| `name` | no | Up to 255 characters. The contact's name **when this token creates the contact**; without it the name is `sub`. Never renames an existing contact. See §2.4. |
| `phone` | no | Links this person to an existing WhatsApp contact, on the first connect only. Country code included, digits only (for example `919876543210`); a leading `+`, spaces and dashes are stripped, and an invalid number is ignored. **Read §2.3 before sending it.** |
| `optin` | no | `true` records that this person agreed to be messaged on the web channel. Any non-boolean value makes the token invalid. **Without a web opt-in, Glific will not send to this person** — see §1.7. |

**Do not send** `jti` or `sst`. They mark Glific's own OTP-session tokens: a token carrying both is
treated as a Glific session (which never creates a contact), and a token carrying only one of them
is refused. Any other claim (for example `email`) is ignored.

**You do not send an organization id.** The organization is the one the request **host** belongs
to, and the token is verified against that organization's secret only. A token signed for one
organization fails against another organization's host because the secrets differ.

`iat` and `exp` are optional in the JWT specification and **mandatory here.**

**Recommended lifetime: 15 to 60 minutes.** Glific accepts up to 7 days, but nothing lets you
revoke a single token before it expires (§1.6), so the lifetime is your only bound on a leaked
token. Glific warns the client 10 minutes before expiry (§5), so do not go much below 15 minutes.

### 1.4 What Glific rejects

| # | Rule | Closes |
|---|---|---|
| 1 | Algorithm must be `HS256`. The token's own `alg` never *selects* the algorithm | `alg: none`, algorithm confusion |
| 2 | The token is verified only against the secret of the organization resolved from the request host. An organization with no secret refuses every token | a token replayed against another organization's host |
| 3 | `sub`, `channel`, `iat`, `exp` must all be present; `sub` 1 to 255 characters; `channel` must be `"web"` | — |
| 4 | `exp - iat` greater than 7 days is rejected, as is an `iat` more than 60 s in the future. A token past `exp` (60 s leeway) is expired | very long-lived tokens shipped by accident |
| 5 | `name` must be a string of at most 255 characters; `optin` must be a boolean | — |
| 6 | Exactly one of `jti` / `sst` present is rejected | forging half a Glific session |
| 7 | A `sub` outside `a-z 0-9 _ @ .` (after lowercasing) cannot become a web identity, so the connection is refused | — |

A rejected token fails the connection with HTTP `403` and no reason (§3.1). There is no partial or
degraded session.

### 1.5 Minting a token — Python

Requires `PyJWT >= 2.8`.

```python
import os
import time
import jwt

# The web channel secret from the organization's Glific Settings. There is one, and no key id.
GLIFIC_WEB_CHANNEL_SECRET = os.environ["GLIFIC_WEB_CHANNEL_SECRET"]

TOKEN_TTL_SECONDS = 15 * 60   # Glific refuses exp - iat over 7 days; keep it short


def mint_glific_token(request) -> dict:
    # -----------------------------------------------------------------------
    #  The single most important line in this file.
    #
    #  `sub` MUST come from your own authenticated server-side session.
    #  If it comes from a request parameter, then anyone who can call this
    #  endpoint can mint a token for anyone else, and read that person's
    #  entire conversation history.
    # -----------------------------------------------------------------------
    member_id = request.session["member_id"]        # server-side session: correct
    # member_id = request.args.get("member_id")     # NEVER do this

    now = int(time.time())
    expires_at = now + TOKEN_TTL_SECONDS

    claims = {
        # Only a-z, 0-9, _, @ and . are allowed. A UUID's dashes are not:
        # strip them (uuid.hex) or prefix a numeric id as here.
        "sub":     f"member_{member_id}",
        "channel": "web",
        "iat":     now,
        "exp":     expires_at,
    }

    # Used only when this token creates the contact.
    name = lookup_display_name(member_id)
    if name:
        claims["name"] = name[:255]

    # Required before Glific will send this person anything on the web.
    # Only send it if the person actually agreed, e.g. a consent checkbox you record.
    if has_web_messaging_consent(member_id):
        claims["optin"] = True

    # Optional. Only include this if the number is VERIFIED on your side —
    # see §2.3. Country code, digits only, e.g. "919876543210".
    phone = lookup_verified_phone(member_id)
    if phone:
        claims["phone"] = phone

    # No `kid` header, no `jti`, no `sst`.
    token = jwt.encode(claims, GLIFIC_WEB_CHANNEL_SECRET, algorithm="HS256")

    # Return expires_at so the browser can renew before it lapses (§5).
    return {"token": token, "expires_at": expires_at}
```

Expose this behind your own authentication, on your own domain. It is an ordinary authenticated
endpoint in your app — treat it exactly as you would "fetch my profile".

### 1.6 Revocation

| To revoke | Do this | Effect |
|---|---|---|
| Every token of the organization | replace the web channel secret in Glific Settings | New connections and renewals with old tokens fail. Immediate on the server that saved the change; other Glific servers pick it up when their cached organization data expires (up to 24 hours). Sockets already open stay open until their token expires (plus about a minute) |
| Everyone, immediately | switch the web channel off for the organization | Every open conversation receives `web_channel_disabled` and closes; new connections are refused |
| One person | **Not built.** There is no per-token, per-person or per-session revocation | Blocking the contact in Glific stops their messages being accepted (`contact_blocked`) and stops Glific sending to them, but does not disconnect them |

Because a single token cannot be revoked, keep lifetimes short (§1.3).

### 1.7 Web opt-in

Glific sends a message to a web contact — a flow reply, a staff reply from the inbox, a message
sent through the API — only if the contact is **not blocked** and **has opted in on the web
channel**. Otherwise the send fails with "Contact has not opted in on the web channel." The person
can still send messages to you; they simply get no reply.

Web opt-in is separate from WhatsApp opt-in; neither changes the other. It can be recorded by:

| Source | How |
|---|---|
| Your token | `"optin": true` (recorded with method `NGO`; safe to send on every token, the first opt-in time is kept) |
| Glific's GraphQL API | `optinContact(channel: WEB, identifier: "<sub>")` by a manager-level staff user (method `API`; creates the contact if it does not exist yet) |
| A web flow | an Update Contact node that opts the contact in (method `flow`) |
| Glific's OTP login | `verify-otp` with `optin: true` (method `OTP`) |

Web opt-out is not built yet.

---

## 2. Contact identity

### 2.1 One human, one contact

A person who reaches you on WhatsApp and later logs into your portal should be **one contact** in
Glific — one conversation history, one set of flow results — not two records that staff have to
mentally join.

Glific does this by letting a contact carry **identities per channel**: a phone number for WhatsApp,
and one or more usernames (your `sub`) for the web.

```
             Contact #1183  ("Asha Kumari")
                    │
      ┌─────────────┴─────────────┐
      │                           │
 channel: whatsapp          channel: web
 identifier: 919876543210   identifier: member_4471
```

What happens when a token connects:

| Token carries | Existing contact? | Result |
|---|---|---|
| `sub`, first time ever | — | new contact with one `web` identity, named `name` or `sub`, no phone |
| `sub`, returning user | matched on `sub` | the same contact, every time |
| `sub` + `phone`, first time | a contact has that phone **and** has a WhatsApp identity or has messaged before | **web identity added to that contact** — history available immediately |
| `sub` + `phone`, first time | a contact has that phone but WhatsApp never confirmed it | new web contact **without** a phone; the existing contact is left alone |
| `sub` + `phone`, first time | no contact has that phone | new contact carrying the phone and the web identity |
| `sub` + `phone`, returning user | matched on `sub` | phone ignored — see §2.3 |

Matching is always on `sub` first. A returning user is found by their web identity, never by their
phone number. The organization's own contact and simulator contacts are never linked. Two first
connects racing on the same `sub` or the same phone end on one contact.

Linking is an **insert**, not a rewrite: attaching a web login to Asha's existing contact touches
neither her WhatsApp identity nor a single historical message.

### 2.2 Choosing `sub`

`sub` is **your** identifier: a member id, a hex UUID without dashes, a hashed email — whatever is
stable in your system. It must be 1 to 255 characters of `a-z`, `0-9`, `_`, `@` and `.`; Glific
lowercases it, so `Member_4471` and `member_4471` are the same person. The pair `(organization,
sub)` identifies one person within your organization, permanently.

**Choose it carefully — it is effectively permanent.** If you later change what `sub` means, every
affected user becomes a new contact with an empty history. Pick your most stable internal
identifier, not an email address or a username the user can edit.

**Never use a phone number as `sub`.** Glific's own OTP login stores the phone as the web username,
in the same namespace. A `sub` equal to someone's phone number reaches that person's contact.

### 2.3 Linking a web login to an existing WhatsApp contact

If someone already talks to you on WhatsApp and then logs into your app, you probably want one
conversation rather than two. Include their phone number in the token and Glific attaches the web
identity to the existing contact.

```
"sub":   "member_4471",
"phone": "919876543210"
```

**Do you actually need this?** Only if the same people reach you on both WhatsApp and the web. If
your web users are a separate population, or you don't message them on WhatsApp at all, **omit the
claim.** It is optional, and leaving it out carries none of what follows.

**Glific does not verify the number.** Including it in a signed token is you telling us, on your
signature, that this person owns this number — and we act on that. Glific only links to a contact
whose number WhatsApp has already confirmed (it has a WhatsApp identity or has sent a message), which
limits but does not remove the risk.

**The risk, stated plainly.** A phone number identifies a contact that may hold a long WhatsApp
history. If the number in your token can be influenced by the user — a self-editable profile field,
an unverified signup form, a request parameter reaching your minting code — then anyone who enters
someone else's number receives that person's conversation history.

> **Send `phone` only if you verified it.** If your users type their number into a profile page and
> nothing checks it, do not send it.

Behaviours to know:

| Situation | What Glific does |
|---|---|
| Phone matches a WhatsApp-confirmed contact | attaches the web identity to it — history carries over |
| Phone matches a contact WhatsApp never confirmed | creates a separate web contact without a phone |
| Phone matches no contact | creates a new contact carrying the phone |
| Phone matches a contact that already has a *different* web identity | **attaches this `sub` too.** A contact may hold several web identities; both logins then share one conversation (§2.4) |
| Phone changes on a later token for the same `sub` | **ignored.** Once a web identity is attached to a contact, it stays there |

Re-pointing an established web identity at a different contact would move someone's live session
onto another person's history, so a token never does it. A genuine re-link is a support operation.

### 2.4 Shared numbers and display names

The `name` claim only names a contact the token **creates**. It never renames an existing contact,
and it is not stored per login.

On a shared number this matters. If two students in a family each sign in with their own `sub` and
you send the parent's verified phone in both tokens, **both web identities attach to the parent's
contact.** They share one conversation, one name and one set of flow results, with each other and
with the parent's WhatsApp chat. If they need separate conversations, **do not send `phone`** for
them: each `sub` then gets its own contact.

Your app stays the authority on how a person is displayed. Render your own UI from your own records.

---

## 3. APIs

The WebSocket is the API. The only HTTP endpoint a token-signing integration uses is the media
upload URL (§4.1, §7.3).

### 3.1 Connecting the WebSocket

```
wss://<your organization's Glific API host>/web_socket/websocket?token=<jwt>&vsn=2.0.0
```

The API host is the one your organization's Glific API is served on, for example
`api.<your-org>.glific.com`. The organization is resolved from the host, never from the token. The
web channel must be on for the organization (enabled by Glific, plus an active `web_channel`
credential).

```js
import { Socket } from "phoenix"

const socket = new Socket("wss://api.your-org.glific.com/web_socket", {
  // MUST be a function, not an object.
  //
  // phoenix.js calls params() on *every* connection attempt, including
  // automatic reconnects. Passing a plain object freezes the token at
  // construction time, so every reconnect after the first expiry replays
  // a dead credential — forever.
  params: () => ({ token: tokenStore.current() }),
})

socket.connect()
```

`phoenix.js` appends `/websocket` and `vsn=2.0.0`, and sends the `heartbeat` the server needs (at
least every 30 seconds, or the server closes the connection after 60).

A refused connection gets HTTP **`403` with no reason** — whether the token is bad or expired, the
web channel is off, or your address is over its connect limit — so a failing token cannot be
probed. **`503`** means the Glific server is accepting too many connections overall; retry later
with backoff.

> **Browser origin.** The socket also checks the page's `Origin` against the origins the Glific
> deployment allows, and refuses others with `403`. If your app runs in a browser on your own
> domain, confirm with Glific that the domain is allowed before you build on it.

### 3.2 Joining the conversation

Join the constant topic **`web_channel:conversation`**. It always means the token's own contact, so
you never need Glific's `contact_id` up front.

```js
const channel = socket.channel("web_channel:conversation", {})

channel.join()
  .receive("ok", ({ contact_id, messages }) => {
    rememberContactId(contact_id)   // useful when raising a support ticket
    render(messages)                // oldest first, ready to render top-to-bottom
  })
  .receive("error", ({ reason }) => console.error(reason))
```

Any other topic — including `web_channel:<contact_id>` — is refused with reason `unauthorized`, and
so is a join whose token has already expired.

The join reply carries the contact's id and the **most recent 100 web-channel messages**, ordered
oldest-first. Messages sent while the browser was closed arrive here; there is no separate offline
queue.

> **Reconnection replays this.** `phoenix.js` rejoins automatically after any network interruption,
> and every rejoin returns the last 100 messages again. Reconcile by message `id` rather than
> appending blindly — see §4.3.

### 3.3 Loading older messages

```js
channel.push("load_more", { offset: 100 })
  .receive("ok", ({ messages }) => prepend(messages))
```

Returns the next 100 older messages, oldest first. `offset` is the number of messages you already
hold. Paging is by offset; if new messages arrive between pages, an older page can repeat a message
you already have, so deduplicate by `id`.

### 3.4 Calls from your backend

The socket API is scoped to **one contact**: a token for `member_4471` can read and write only that
person's conversation. There is no way to read another contact's messages with it, by design.

If your backend needs organization-wide access — bulk export, reporting, recording web opt-in
(`optinContact`), starting a web flow for a contact (`startContactFlow` with `channel: WEB`) — that
is the existing Glific **GraphQL API**, authenticated with staff credentials. Create a **dedicated
service user** with the narrowest role that works, rather than reusing a person's login.

### 3.5 Ending a session

**Not built.** There is no `logout` endpoint, and no `GET /me`.

To sign someone out of your app:

1. Stop issuing them tokens.
2. On the client, call `socket.disconnect()`, then clear the stored token and every message already
   rendered.

The token itself stays valid until its `exp`; nothing on the Glific side can cancel it early except
replacing the organization's secret (§1.6), which signs everyone out.

> **Shared devices.** Clear the previous person's token and messages **before** the next person
> signs in. A stale token still inside its lifetime would otherwise connect successfully and load the
> previous person's conversation. Short token lifetimes limit this window.

Several tabs or devices for the same person may be connected at once; each receives the messages
Glific sends to that contact. Glific does not limit a person to one session.

---

## 4. WebSocket message catalogue

### 4.1 Client → server

Push these on the joined `web_channel:conversation` topic. Each gets a reply of `ok` (no payload,
except `load_more`), or `error` with `{ "reason": "..." }`.

| Event | Payload | Reply |
|---|---|---|
| `new_message` | `{ "body": "I need help" }` | `ok`. Body trimmed; 1 to 4096 characters. To answer a quick reply or list, send the chosen option's `title` |
| `new_media_message` | `{ "type": "image", "url": "…", "content_type": "image/jpeg", "caption": "…" }` | `ok`. `url` must come from the upload URL endpoint (§7.3); `caption` optional |
| `new_location_message` | `{ "latitude": 12.97, "longitude": 77.59 }` | `ok`. Also the answer to a `location_request_message` |
| `load_more` | `{ "offset": 100 }` | `{ "messages": [ … ] }` |
| `renew_token` | `{ "token": "<jwt>" }` | `ok` (§5) |

`type` for media must be one of `image`, `audio`, `video`, `document`. There are no other client
events.

**Media is uploaded over HTTP first, not over the socket.** `POST /api/v1/web_channel/upload-url`
returns a signed Google Cloud Storage URL; the browser `PUT`s the file there, then references the
returned `url` in `new_media_message`. No file bytes travel over the WebSocket or through Glific.

Error reasons:

| Reason | When |
|---|---|
| `blank_body` | `body` missing, not text, or empty after trimming |
| `body_too_long` | `body` over 4096 characters |
| `invalid_location` | missing or out-of-range coordinates |
| `unsupported media type` | `type` missing or not one of the four media types |
| `invalid_media_url` | `url` not issued for this organization, or the uploaded file does not match `content_type` and `type` |
| `media_too_large` | the uploaded file is over the size limit for `type` |
| `invalid_offset` | `offset` missing, not an integer, or negative |
| `invalid_token` | the renewal token is invalid, expired, or belongs to another contact |
| `rate_limited` | more than 20 events in 10 seconds from this contact, counting `load_more` |
| `contact_blocked` | the contact was blocked; checked on every send |
| `send_failed` | the message could not be saved |

### 4.2 Server → client

| Event | Payload | Meaning |
|---|---|---|
| `new_message` | a message object (§4.3) | a message was sent to this contact. Glific does not wait for a flow's delays, and there is no delivery or read receipt |
| `token_expiring` | `{}` | the token expires within about 10 minutes; renew now (§5) |
| `session_expired` | `{}` | about a minute after the token expired without renewal; the channel closes |
| `web_channel_disabled` | `{}` | the organization switched the web channel off; the channel closes |

`contact_updated` was proposed and is **not built**.

### 4.3 Message shape

The same object appears in `new_message` pushes and in the join and `load_more` replies.

```json
{
  "id": 5012,
  "type": "quick_reply",
  "flow": "outbound",
  "body": "Did this help?",
  "inserted_at": "2026-11-16T09:15:02Z",
  "interactive_content": {
    "type": "quick_reply",
    "content": { "type": "text", "text": "Did this help?" },
    "options": [{ "type": "text", "title": "Yes" }, { "type": "text", "title": "No" }]
  },
  "media": null
}
```

| Field | Notes |
|---|---|
| `id` | Glific's message id. Stable. Use it to deduplicate on rejoin and paging. |
| `flow` | **`"inbound"` means the contact sent it; `"outbound"` means your organization did.** The naming is from Glific's internal perspective and catches people out. Inbound messages appear only in history (join and `load_more`), never as a `new_message` push. |
| `type` | `text`, `image`, `audio`, `video`, `document`, `sticker`, `location`, `quick_reply`, `list`, `location_request_message` |
| `body` | the text, or a media message's caption |
| `media` | `{ "url": "…" }` for media messages, otherwise `null` |
| `interactive_content` | for `quick_reply`, `list` and `location_request_message`, the same JSON as an interactive template's `interactiveContent` in the Glific API; otherwise `{}` |

**Reconciling your own sends.** The reply to `new_message` is a bare `ok` with no id, and your own
messages are not pushed back to you. Render a sent message locally with a temporary id; when you
next receive history (a rejoin or `load_more`), treat the server's list as authoritative for the
range it covers and drop local copies it now contains. Deduplicate everything else by `id`.

### 4.4 Retries and duplicate messages

**Not built:** there is no idempotency key for sends (`web_message_id` was proposed and not built).

On a poor connection the reply to `new_message` can be lost *after* Glific has already accepted the
message. If your client retries, the message arrives twice — and because Glific runs flows, a
duplicate is not merely a repeated bubble. It can advance a flow a second time: a question answered
twice, a quiz scored twice.

Until an idempotency key exists, do not retry a `new_message` automatically after a timeout. Show
the message as unconfirmed and let the person resend it, or check the next history load first.

---

## 5. Session renewal and reconnection

### 5.1 Why this section exists

A token authenticates the socket **once, at connect**. Without something that re-checks a live
connection, a 15-minute token would in practice grant a session lasting as long as the browser tab
stays open — which defeats the point of a short lifetime.

So Glific tracks each connection's expiry, checking about once a minute, and acts on it.

### 5.2 Renewing in place

```
  exp − 10 min  ──►  Glific pushes  token_expiring {}
                     you fetch a fresh token from YOUR server
                     you send        renew_token   { token }
                     Glific replies  ok                     ← session continues, socket never drops

  exp + ~1 min  ──►  no renewal arrived
                     Glific pushes  session_expired {}
                     channel closes; reconnect with a fresh token
```

```js
channel.on("token_expiring", async () => {
  const { token, expires_at } = await fetch("/glific-token").then(r => r.json())
  tokenStore.set(token)
  channel.push("renew_token", { token })
    .receive("ok", () => scheduleRenewal(expires_at))   // the reply carries no expiry; use your own
    .receive("error", () => reconnectWithFreshToken())
})

channel.on("session_expired", async () => {
  const { token } = await fetch("/glific-token").then(r => r.json())
  tokenStore.set(token)
  socket.disconnect(() => socket.connect())   // params() picks up the new token
})
```

A renewal token is verified exactly as strictly as the original — same secret, same claim checks,
same organization — **and it must resolve to the same contact.** A token for a different person is
rejected with `invalid_token` rather than swapped in; renewal exists to extend a session, never to
change who is on it. A successful renewal re-arms the `token_expiring` warning for the new expiry.

Your backend renews its own tokens by signing a new one. Glific's REST `renew-token` endpoint only
renews tokens from Glific's own OTP login.

If your user was offline longer than the token lifetime, nothing special happens: the app signs a
fresh token and connects normally.

> On a shared device, be careful with the `session_expired` handler above: it re-mints and
> reconnects automatically. That is right for one person on their own phone, and wrong when the
> device has changed hands. Gate it on your own app still having a signed-in user — and see §3.5.

### 5.3 Two client requirements

**`params` must be a function** (§3.1). This is the single most common integration bug with
`phoenix.js` and it stays invisible until the first token expires.

**Add jitter to reconnects.** `phoenix.js` retries on a fixed ladder ending at a flat 5000 ms with no
randomisation, and reconnects immediately when a hidden tab becomes visible. If your users share a
network — a school, an office, a training centre — they will retry in lockstep after any outage, and
the per-address connect limit (§7.2) will refuse some of them with `403`. Randomise your reconnect
delay, including the first attempt after coming back online.

---

## 6. End-to-end sequence

```mermaid
sequenceDiagram
    autonumber
    participant U as End user
    participant A as Your app (browser)
    participant S as Your server
    participant G as Glific

    U->>A: logs in to your app
    A->>S: GET /glific-token  (your own session)
    Note over S: sub comes from the server-side<br/>session — never a request parameter
    S->>S: HS256 sign {sub, channel, iat, exp, optin}<br/>with the web channel secret (no kid)
    S-->>A: { token, expires_at }

    A->>G: WS connect /web_socket/websocket?token=…
    G->>G: org from host → its secret → verify signature → check claims<br/>resolve or create contact, record opt-in
    G-->>A: connected

    A->>G: join "web_channel:conversation"
    G-->>A: { contact_id: 1183, messages: [last 100] }

    U->>A: types "I need help"
    A->>G: new_message { body }
    G-->>A: ok
    G->>G: keyword match → web flow, or waits for staff
    G-->>A: new_message { id: 919, flow: "outbound" }

    Note over G,A: token within 10 minutes of expiry
    G-->>A: token_expiring {}
    A->>S: GET /glific-token
    S-->>A: { token }
    A->>G: renew_token { token }
    G->>G: verify, and assert same contact
    G-->>A: ok
```

---

## 7. Notes

### 7.1 Message retention — please read this one

**Glific is not your system of record.** Messages older than roughly **two months** are eligible for
permanent deletion, and:

- deletion runs as a periodic batch, so a message may survive well past two months, and
- it is not on a guaranteed schedule, so **you cannot rely on old messages being present, and you
  cannot rely on them being gone** by any particular date.

If you need conversation history for reporting, audit, or a compliance obligation, **store it on your
side.** Mirror messages into your own database as they arrive over the socket, or export
periodically via the GraphQL API. Do not build a feature that reads year-old messages back out of
Glific.

### 7.2 Rate limiting

Defaults; a Glific deployment can change them.

| Limit | Default | Over the limit |
|---|---|---|
| Socket events per contact (`new_message`, media, location, `load_more`) | 20 per 10 seconds | `rate_limited` error reply |
| Socket connects per client IP address | 120 per minute | connect refused, `403` |
| Socket connects per Glific server, all clients | 1000 per minute | connect refused, `503` |
| Web channel HTTP endpoints per client IP address | 1200 per minute | `429` |
| Upload URLs per contact / per IP address / per organization | 6 / 60 / 120 per minute | `429` `rate_limited` |

The per-address budgets are deliberately loose because schools, offices and mobile carriers put many
people behind one address. Tell us your expected peak if it could approach these.

### 7.3 Media

1. `POST /api/v1/web_channel/upload-url` with `authorization: Bearer <token>` (the same token as the
   socket) and `{ "type": "image", "content_type": "image/jpeg", "size": 245760 }`.
2. The reply carries `upload_url` (valid for 5 minutes) and `url`. `PUT` the file's bytes to
   `upload_url` with exactly that `Content-Type` and no `authorization` header. This request goes
   to Google Cloud Storage, not Glific.
3. Push `new_media_message` with `url`, the same `type` and `content_type`, and an optional
   `caption`. Glific checks the uploaded file's real type and size again.

Size limits: image 5 MB, audio and video 16 MB, document 100 MB. The organization's Google Cloud
Storage bucket needs a CORS policy allowing `PUT` with `Content-Type` from your site's origin; Glific
does not set that up. Error codes are in the Bruno request **Get a media upload URL**.

### 7.4 Flows on the web channel

- Every flow belongs to one channel, chosen when it is created. Only flows created for the **web**
  channel run for web contacts.
- A web flow starts when the contact sends one of its **keywords** as an ordinary `new_message`.
  Keywords are matched only against flows of the message's channel.
- Glific's default flows (opt-in, new contact, out-of-office, default reply, regex) are WhatsApp
  only. A web message that matches no keyword waits for staff in the inbox.
- Staff can also start a web flow for a contact (`startContactFlow` with `channel: WEB`). Triggers
  cannot start web flows.
- WhatsApp-only features (HSM templates, WhatsApp groups, sub-flows into WhatsApp flows) are refused
  when a web flow is published.
- Glific's flow simulator is WhatsApp; test published web flows from a real web client.
- Every reply a flow sends needs the contact's web opt-in (§1.7).

Glific's own widget supports `?start=<keyword>` links, which send the keyword as the contact's
message on arrival. A custom UI can do the same by pushing the keyword as a `new_message`.

### 7.5 Who is responsible for what

| Yours | Ours |
|---|---|
| Keep the web channel secret server-side and out of source control | Verify every token, on every connection and renewal |
| Derive `sub` from an authenticated session, never from user input | Scope every token to exactly one contact |
| **Verify a phone number before putting it in a token** (§2.3) | Link only to contacts WhatsApp has confirmed |
| Send `optin: true` only for people who agreed | Send only to contacts opted in on the web |
| Keep token lifetimes short (nothing revokes a single token) | Enforce the 7-day lifetime ceiling |
| Replace the secret if it leaks, accepting that everyone is signed out | Refuse every token once the secret is replaced |
| Clear tokens and rendered messages on sign-out | Multi-tenant isolation |
| Retain history you need long-term | |

One shared exposure worth naming: the token lives in your page's memory or storage, so **an XSS
vulnerability on your site is a session takeover.** Every embedded chat product shares this property.
Short lifetimes limit the window; they do not close it.

---

## 8. Open questions

Answered since the proposal:

1. **Page-back.** *Answered:* offset paging shipped (`load_more { offset }`, 100 per page). No
   cursor; deduplicate by `id`.
2. **Socket message rate limits.** *Answered:* 20 events per 10 seconds per contact, plus connect
   budgets (§7.2). Still useful to hear your expected peak concurrent users.
3. **Multiple devices.** *Answered:* allowed. Several tabs and devices for one person coexist and
   each receives the contact's messages; there is no one-session rule and no eviction.
4. **Embedded widget.** *Answered:* Glific ships its own chat widget, with the OTP login and
   `?start=` / `?text=` links. Whether it can take a token from your backend instead of the OTP
   login, and which domains may embed it, is still to be agreed per organization.

Still open:

5. **Profiles — several people on one phone.** Glific already supports one contact carrying several
   people, each with their own name, language, flow variables and history. Today a person picks
   between them from a menu inside a WhatsApp conversation. On the web this is **not built**: there
   is no profile claim, and logins that share a linked phone share one contact (§2.4). **Would your
   app need an adult to switch between several students** without signing out and back in? If so we
   would want to design for it deliberately.
6. **Logout, per-person revocation and `GET /me`.** Not built. Do you need to revoke one person's
   access before their token expires, or is a short lifetime enough?
7. **Idempotent sends.** Not built. Do your users' connections make lost replies and retries common
   enough to need a client message id?
8. **Web opt-out.** Not built. Do you need people to be able to stop web messages from inside the
   chat?
9. **Browser origins for your own UI.** If your app connects from a browser on your own domain, the
   Glific deployment must allow that origin (§3.1). Tell us the domains.

---

## Feedback

Send comments against section numbers. The parts most worth your attention are **§1.5** (does the
minting code fit your stack?), **§1.7** (how will you record web opt-in?), **§2.3** and **§2.4** (is
your phone number verified, and do people share numbers?), **§7.1** (does two-month retention break
anything you had assumed?), and **§8**.
