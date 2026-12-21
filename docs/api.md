# API

The gateway serves an HTTP and WebSocket API on the loopback interface of the Mac it runs on:

```
http://127.0.0.1:41414
```

This document specifies that API. It is written for the developer of an **app**: a program
that reads Telegram messages through the gateway and, if the user allows it, sends messages
as the user. **The user** is the person
who runs the gateway: the Telegram account it is signed in to is theirs, and they choose what
each app may read. Example identities, credentials, and request IDs are fictional.

Related documents: the event objects the API carries are defined in [events.md](events.md);
the access model (what an app can and cannot see) in [grants.md](grants.md); a step-by-step
guide to building an app in [integrating.md](integrating.md); how the gateway is built in
[architecture.md](architecture.md).

Durations are written `mm:ss` (or `h:mm:ss` past an hour); values under a minute are written
in seconds, for example `10s`.

## Contents

- [Conventions](#conventions)
- [Accounts](#accounts): managing multiple Telegram accounts
- [Authentication](#authentication)
- [Errors](#errors)
- [Access requests](#access-requests): how an app obtains a token
- [Grants](#grants): the grant object, `/v1/me`, webhook management
- [Chats](#chats): chats, folders, the monitored set
- [Events](#events): paged backlog and WebSocket stream
- [History](#history)
- [Search](#search): full-text message search across chats or within one chat
- [Sending messages](#sending-messages)
- [Message and chat actions](#message-and-chat-actions): forward, edit, delete, react, vote, chat settings, new chats
- [Marking as read](#marking-as-read): when a person read a chat
- [Media](#media)
- [Webhooks](#webhooks)
- [Health](#health)
- [Admin: login](#admin-login)
- [Admin: reload](#admin-reload)
- [Admin: links to Volgenic](#admin-links-to-volgenic)
- [Admin: pruning](#admin-pruning)
- [Rate limits](#rate-limits)
- [Not supported](#not-supported)
- [Endpoint index](#endpoint-index)

Endpoints under `/v1/admin/` are used by the gateway's own menu bar app and its `tgw`
command-line tool on the user's behalf. An app never calls them; they are specified here
because they are part of the same API.

---

## Conventions

### Port and configuration

The default port is **41414**. It is set in the gateway's configuration file:

```
~/Library/Application Support/TelegramGateway/config.json
```

```json
{
  "port": 41414,
  "events_retention_days": null,
  "media_cache_max_bytes": 2147483648,
  "secrets": "file",
  "api_id": 12345,
  "api_hash": "0123abcd…",
  "daemon_path": "/Applications/Telegram Gateway.app/Contents/MacOS/GatewayDaemon",
  "links": [{ "base_url": "https://volgenic.com" }]
}
```

| Key | Meaning |
|---|---|
| `port` | The TCP port the API listens on. |
| `events_retention_days` | How long events are kept. `null` keeps them forever. See [Retention](#retention). |
| `media_cache_max_bytes` | Size limit of the media cache. See [Cache](#cache). |
| `secrets` | Where the admin token and the key of TDLib's database are kept: `"file"` (default: `secrets.json` next to `config.json`, mode 0600) or `"keychain"` (the macOS login Keychain, for a signed build of the menu bar app). See [development.md](development.md#secrets). |
| `api_id`, `api_hash` | The gateway's identity with Telegram, which the user registers once at https://my.telegram.org. |
| `daemon_path` | Written by the menu bar app for its own launcher. The gateway ignores it. |
| `links` | The Volgenic servers the gateway links to ([link.md](link.md)), written by `tgw link add` and `tgw link remove`. Each link's token is in the secret store, not here. |

Unknown keys are ignored, so tools may add their own. Changes to `api_id`, `api_hash` and
`links` take effect on `POST /v1/admin/reload` ([Admin: reload](#admin-reload)); changes to
the other keys take effect when the gateway restarts.

**TDLib** is Telegram's official client library; the gateway embeds it to speak to Telegram.
It appears in this document only where its behaviour shows through.

The environment variable `TGW_PORT` overrides `port` for the process it is set on, which is
how a second gateway is run during development. `TGW_HOME` overrides the data directory
(default `~/Library/Application Support/TelegramGateway`). The `tgw` command-line tool and the
menu bar app read the same file, so they always find the gateway.

The gateway binds `127.0.0.1` only, never `0.0.0.0`. There is no TLS, because nothing leaves
the machine except webhooks and the outbound links to Volgenic ([link.md](link.md)), which
the gateway dials itself.

### JSON

- Requests and responses are `application/json; charset=utf-8`. Send `Content-Type` on every
  request that has a body.
- **Ignore fields you do not know.** The gateway adds fields without notice
  (see [Versioning](events.md#versioning)).
- Absent optional values are `null`, never omitted, so a field's presence is stable.
- Every response carries `X-TGW-Request-Id`. Quote it when reporting a problem.

### Identifiers are strings

Every identifier that originates in Telegram (chat id, message id, user id, folder id) is
encoded as a **JSON string**, for example `"chat_id": "-1001234567890"`. Telegram defines
these as 64-bit signed integers, and JavaScript, like any JSON parser that maps numbers to
IEEE doubles, silently loses precision above 2^53. Strings remove the hazard. Compare ids as
strings; never parse them or do arithmetic on them.

The gateway's own counters (`seq`, `limit`, sizes, counts) are JSON numbers. They are small,
and arithmetic on them is expected (`seq + 1`).

The gateway's own opaque identifiers are strings with a prefix that names their kind:
`req_…` (access request), `grant_…` (grant), `dlv_…` (webhook delivery), `med_…` (media).

### Chat ids

A **chat** is anything in Telegram that has a message timeline: a private conversation with
one person, a group, or a channel. A **chat id** is Telegram's number for it. Its sign and
magnitude encode the kind:

| Chat type (`type` field) | What it is | Chat id looks like |
|---|---|---|
| `private` | One-to-one chat with a person or a bot | positive: `"123456789"` (equals that user's id) |
| `basic_group` | Small group (up to 200 members, an older kind) | negative: `"-987654321"` |
| `supergroup` | Large group where every member can post | `"-100…"`: `"-1001987654321"` |
| `channel` | Broadcast channel: only admins post, everyone else reads | `"-100…"`: `"-1001234567890"` |

Telegram treats supergroups and channels as one kind internally and distinguishes them with
a flag. The gateway exposes them as two `type` values because the difference matters to an
app: a channel has no conversation, a supergroup does.

**Secret chats** (end-to-end encrypted private chats) cannot be monitored and never appear in
this API.

### Message ids

A **message id** identifies a message within its chat. It is not globally unique: message
`"1523"` exists in many chats. The gateway uses Telegram's public message id, the number that
appears in `https://t.me/<username>/<message id>` links and in Telegram's Bot API. (TDLib's
own message id is this number shifted left by 20 bits. The gateway converts at its boundary
and never exposes that form.)

### Timestamps

RFC 3339 in UTC with a `Z` suffix: `"2026-09-29T14:03:07Z"`. Values that originate in
Telegram have whole-second precision. Values the gateway generates may carry up to three
fractional digits: `"2026-09-29T14:03:07.412Z"`. Accept both.

### Pagination

List endpoints take `limit` (a number, capped per endpoint) and return `has_more` (boolean)
plus a cursor field named for the endpoint: `next_since` for events, `next_before` for
history, `next_cursor` for the admin chat list. When `has_more` is false the cursor field is
still present and still valid: it is where a later call continues from.

### CORS

None. The API is for local processes, not web pages. The gateway sends no CORS headers and
answers preflight requests with `404`.

---

## Authentication

Every endpoint except `GET /v1/health`, `POST /v1/access-requests` and
`GET /v1/access-requests/{id}` requires:

```
Authorization: Bearer tgw_Kq8sT2xvY9bLm4nR7wZ1aC3dE5fG6hJ0iU2oP4rS8tV
```

A **token** is `tgw_` followed by 43 characters of base64url (32 random bytes from the
system's cryptographic random generator). The gateway keeps only the SHA-256 hash of each
token, with one exception: an app token is held in plain form inside its access request for
the `10:00` hand-out window after approval, and erased with the request. A lost token cannot
be recovered, only replaced.

There are two kinds of token. They look identical; the gateway tells them apart by lookup.

| Kind | Who holds it | Can call | How it is issued |
|---|---|---|---|
| **App token** | One app | Non-admin endpoints, limited by the app's grant (its scopes and chats) | Issued when the user approves an [access request](#access-requests). One per grant. |
| **Admin token** | The menu bar app and the `tgw` command-line tool | Everything, including `/v1/admin/*` | Generated by the gateway on first start and kept in its secret store: `~/Library/Application Support/TelegramGateway/secrets.json` (key `admin-token`, base64 of the UTF-8 token) by default, or the login Keychain (service `TelegramGateway`, account `admin-token`) when `config.json` has `"secrets": "keychain"`. There is exactly one. `tgw secrets regenerate-admin-token` replaces it; the old one stops working when the gateway next restarts. |

The admin token on a non-admin endpoint (for example `GET /v1/chats`) sees everything the
gateway holds, as if it had every scope over every monitored chat. That includes sending: the
`tgw send` command sends the user's own messages with it
([Sending messages](#sending-messages)). `GET /v1/me` with the
admin token returns a synthetic grant with `"id": "grant_admin"`. The admin token has no
webhook.

### Authentication errors

| HTTP | `error.code` | When |
|---|---|---|
| 401 | `missing_token` | No `Authorization` header, or not `Bearer`. |
| 401 | `invalid_token` | Malformed, or not a token the gateway issued. |
| 401 | `token_revoked` | The grant behind this token was revoked. The body carries `details.revoked_at`. |
| 403 | `admin_only` | App token on an `/v1/admin/*` endpoint. |
| 403 | `insufficient_scope` | The grant lacks the scope. `details.required` names it (`"history:read"`). |
| 403 | `chat_not_granted` | The chat is outside the grant, is no longer monitored, or does not exist. The three cases are deliberately indistinguishable to an app token, so a token cannot discover chats it may not see. |

Example:

```json
{
  "error": {
    "code": "insufficient_scope",
    "message": "This endpoint requires the history:read scope.",
    "details": { "required": "history:read", "granted": ["messages:read", "chats:read"] }
  }
}
```

The WebSocket endpoint reports authentication failures differently, because a refused
upgrade cannot carry a JSON body: see [Close codes](#close-codes).

---

## Errors

Every non-2xx response has this body:

```json
{
  "error": {
    "code": "rate_limited",
    "message": "Human-readable explanation, safe to log.",
    "details": {}
  }
}
```

`code` is stable: branch on it. `message` is free text. `details` is an object, possibly
empty, whose keys are listed per code below.

| HTTP | `error.code` | Meaning | `details` |
|---|---|---|---|
| 400 | `invalid_request` | Body or query fails validation. | `field`, `reason` |
| 400 | `scope_not_requested` | An approval tries to grant a scope the app did not ask for. | `scope` |
| 400 | `chat_not_monitored` | An approval names a chat that is not monitored. | `chat_id` |
| 400 | `folder_not_monitored` | An approval names a folder that is not monitored. | `folder_id` |
| 400 | `chat_not_monitorable` | An attempt to monitor a secret chat or an unknown chat. | `chat_id` |
| 401 | see [Authentication errors](#authentication-errors) | | |
| 403 | see [Authentication errors](#authentication-errors) | | |
| 404 | `not_found` | Unknown route or id, or an access request that has been purged. | |
| 404 | `webhook_not_configured` | `GET /v1/me/webhook` on a grant with no webhook. | |
| 404 | `reply_target_not_found` | A send's `reply_to_message_id` names a message that is not in the chat (deleted or never existed). Nothing was sent ([Sending messages](#sending-messages)). | `chat_id`, `message_id` |
| 409 | `webhook_not_configured` | Any other webhook operation on a grant with no webhook. The admin token has no webhook, so `PUT /v1/me/webhook` with it answers this too. | |
| 409 | `already_resolved` | Approve or deny on a request that is no longer pending. | `status` |
| 409 | `webhook_not_paused` | Resume on a webhook that is not paused. | `state` |
| 409 | `cursor_behind` | A prune would delete events a webhook has not delivered yet ([Admin: pruning](#admin-pruning)). | `grant_id` |
| 409 | `reload_in_progress` | A reload was requested while another one is still running ([Admin: reload](#admin-reload)). | |
| 410 | `history_pruned` | `since` points below the oldest retained event ([Retention](#retention)). | `oldest_seq` |
| 410 | `media_gone` | Telegram can no longer supply the file (the message was deleted, or Telegram expired the file). | `media_id` |
| 413 | `payload_too_large` | Request body over 64 KiB, or over 28,027,564 bytes for a send with a file ([Sending files](#sending-files)). | |
| 429 | `rate_limited` | See [Rate limits](#rate-limits). The `Retry-After` header is set, in seconds. | `retry_after` |
| 500 | `internal` | A bug in the gateway. Report it with the `X-TGW-Request-Id`. | |
| 502 | `send_failed` | Telegram refused to send a message or carry out an action ([Sending messages](#sending-messages), [Message and chat actions](#message-and-chat-actions)). | `reason`, `telegram_code` |
| 503 | `not_logged_in` | The gateway has no Telegram session: the user has not signed in. | `auth_state` |
| 503 | `telegram_unavailable` | The endpoint needs a live connection to Telegram (history, sending, media, folders) and the connection is down. Endpoints served from the gateway's own store (events, chats, grants) keep working. | `connection_state` |
| 504 | `send_timeout` | Telegram did not confirm a message within `30s`. It may still be sent ([Sending messages](#sending-messages)). | `chat_id` |

One more code, `slow_consumer`, appears only in a WebSocket error frame
([Close codes](#close-codes)).

---

## Access requests

An app obtains a token through a device-code style flow: the app asks, the user approves in
the gateway's menu bar app, and the app, polling, receives the token. There is no browser
and no redirect, and the app never sees the user's Telegram credentials.

![The app posts an access request and receives a request id and poll URL. The gateway shows the request to the user in the menu bar app. The app polls every 3s and sees pending until the user approves, choosing chats and scopes; the next poll returns approved with the token and grant.](images/access-request.png)

### `POST /v1/access-requests`

Unauthenticated. Creates a pending request. The `request_id` is a 32-byte random value and is
the only credential needed to poll, so treat it as a secret until the flow completes.

Request:

```json
{
  "name": "Community Analytics",
  "description": "Classifies messages in product channels and counts topics per day.",
  "scopes": ["messages:read", "history:read", "chats:read"],
  "requested_chats": ["-1001234567890", "-1001987654321"],
  "webhook": { "url": "https://analytics.example.com/tgw/events" }
}
```

| Field | Required | Rules |
|---|---|---|
| `name` | yes | 1–64 characters. Shown to the user. |
| `description` | yes | 1–280 characters. Shown to the user: say what the app does with the messages. |
| `scopes` | yes | Non-empty array of scope names from [grants.md](grants.md#scopes). Ask for `messages:send`, `chats:manage` or `messages:mark_read` only if the app acts on the account that way: the user sees that the app may act as them. |
| `requested_chats` | no | An array of chat ids, or the string `"any"`. Default `"any"`. This is a suggestion: the user chooses the actual set. Requested chats that are not monitored are shown as such, and the user can start monitoring them as part of approving. |
| `webhook` | no | `{ "url": "https://…" }`. `https` is required unless the host is `127.0.0.1`, `localhost` or `::1`. Omit it to use the WebSocket only; a webhook can be added later with `PUT /v1/me/webhook`. |

Response `201 Created`:

```json
{
  "request_id": "req_7Hs2kQm9vL4pX1nB8cR3tY6wZ0aD5eF2gJ4iK7lM9oP",
  "poll_url": "http://127.0.0.1:41414/v1/access-requests/req_7Hs2kQm9vL4pX1nB8cR3tY6wZ0aD5eF2gJ4iK7lM9oP",
  "status": "pending",
  "expires_at": "2026-09-29T14:18:07Z"
}
```

A pending request expires `15:00` after creation. The endpoint accepts 10 requests per
minute in total.

### `GET /v1/access-requests/{request_id}`

Unauthenticated. Poll every 3s. Polling faster than once per 2s is answered with `429`.

The response depends on `status`.

`pending`:

```json
{ "request_id": "req_7Hs2…", "status": "pending", "expires_at": "2026-09-29T14:18:07Z" }
```

`approved`:

```json
{
  "request_id": "req_7Hs2…",
  "status": "approved",
  "approved_at": "2026-09-29T14:05:40Z",
  "token": "tgw_Kq8sT2xvY9bLm4nR7wZ1aC3dE5fG6hJ0iU2oP4rS8tV",
  "webhook": {
    "url": "https://analytics.example.com/tgw/events",
    "secret": "whsec_9fA3kLm2Qp7Rt5Vx8Zy1Bc4De6Fg0Hj3Kl5Mn7Op9Qs"
  },
  "grant": {
    "id": "grant_Ab3dE5fG7hJ9kL1m",
    "app": { "name": "Community Analytics", "description": "Classifies messages in product channels and counts topics per day." },
    "scopes": ["messages:read", "history:read", "chats:read"],
    "chats": { "mode": "list", "chat_ids": ["-1001234567890"] },
    "effective_chat_ids": ["-1001234567890"],
    "created_at": "2026-09-29T14:05:40Z",
    "last_seen_at": null,
    "revoked_at": null
  }
}
```

- The token is included on every poll for `10:00` after approval. Then the request is purged
  and this URL answers `404 not_found`. Store the token the moment you see it
  ([Storing the token](grants.md#storing-the-token)).
- `webhook` is `null` when no webhook was requested. `webhook.secret` (`whsec_` followed by
  43 base64url characters) signs every delivery ([Webhooks](#webhooks)). It is shown here
  and nowhere else.
- The user may have granted fewer scopes and different chats than you asked for. Read
  `grant` rather than assuming.

`denied`:

```json
{ "request_id": "req_7Hs2…", "status": "denied", "denied_at": "2026-09-29T14:05:40Z", "reason": "Not now." }
```

`expired`:

```json
{ "request_id": "req_7Hs2…", "status": "expired", "expires_at": "2026-09-29T14:18:07Z" }
```

Denied and expired requests are also purged `10:00` after they resolve (`404` afterwards).
An app may create a new request at any time.

### Admin side

`GET /v1/admin/access-requests` lists pending requests. Add `?all=true` to include resolved
ones that have not been purged yet.

```json
{
  "access_requests": [
    {
      "request_id": "req_7Hs2…",
      "status": "pending",
      "name": "Community Analytics",
      "description": "Classifies messages in product channels and counts topics per day.",
      "scopes": ["messages:read", "history:read", "chats:read"],
      "requested_chats": ["-1001234567890", "-1001987654321"],
      "requested_chats_status": [
        { "chat_id": "-1001234567890", "title": "Acme Product Updates", "is_monitored": true },
        { "chat_id": "-1001987654321", "title": "Acme Support", "is_monitored": false }
      ],
      "webhook_url": "https://analytics.example.com/tgw/events",
      "created_at": "2026-09-29T14:03:07Z",
      "expires_at": "2026-09-29T14:18:07Z"
    }
  ]
}
```

`requested_chats_status` is `null` when `requested_chats` was `"any"`.

`POST /v1/admin/access-requests/{request_id}/approve` names the chats, or one folder, and
optionally narrows the scopes:

```json
{ "chat_ids": ["-1001234567890"], "scopes": ["messages:read", "chats:read"] }
```

or

```json
{ "folder_id": "3" }
```

| Field | Rules |
|---|---|
| `chat_ids` or `folder_id` | Exactly one of the two. Every chat must be monitored (`400 chat_not_monitored`); the folder must be monitored (`400 folder_not_monitored`). The menu bar app starts monitoring a requested chat before it approves, so the user makes one decision. |
| `scopes` | Required for requests containing [deletion permissions](grants.md#deletion-permissions), otherwise defaults to the requested scopes. Must be a subset of them (`400 scope_not_requested`). |
| `confirm_deletion_scopes` | Must be `true` when approving any deletion scope. Older clients that echo unknown scopes cannot grant them accidentally. |

The response is `200` with the grant object. It contains no token: the token goes only to
the app, through polling. A request that is no longer pending answers `409 already_resolved`.

`POST /v1/admin/access-requests/{request_id}/deny` takes `{ "reason": "…" }`. `reason` is
optional and is shown to the app. The response is `200 { "status": "denied" }`.

---

## Grants

A **grant** is one app's access: a token, a set of **scopes** (which kinds of data) and a set
of chats (from where). [grants.md](grants.md) explains the model. The grant object:

```json
{
  "id": "grant_Ab3dE5fG7hJ9kL1m",
  "app": { "name": "Community Analytics", "description": "…" },
  "scopes": ["messages:read", "history:read", "chats:read"],
  "chats": { "mode": "folder", "folder_id": "3", "folder_title": "Product" },
  "effective_chat_ids": ["-1001234567890", "-1001987654321"],
  "webhook": {
    "url": "https://analytics.example.com/tgw/events",
    "state": "active",
    "cursor_seq": 4812,
    "pending_events": 0,
    "last_delivery_at": "2026-09-29T14:03:09Z",
    "last_error": null,
    "paused_at": null
  },
  "created_at": "2026-09-29T14:05:40Z",
  "last_seen_at": "2026-09-29T14:07:12Z",
  "revoked_at": null
}
```

| Field | Meaning |
|---|---|
| `chats.mode` | `"list"` (with `chat_ids`) or `"folder"` (with `folder_id` and `folder_title`). |
| `effective_chat_ids` | What the grant can see right now: the granted chats intersected with the monitored set. It changes when the user changes what is monitored or when the folder's contents change. Rely on this list. |
| `webhook` | `null` if the grant has none. `state` is `active`, `retrying` or `paused` ([Webhooks](#webhooks)). The secret is never included. |
| `last_seen_at` | The last authenticated request or WebSocket frame from this token. `null` until the token is first used. |

### `GET /v1/me`

Any app token. Returns `{ "grant": { … } }` for the calling token. Call it after connecting
and after any `monitoring.*` event to learn what you currently cover.

### `PUT /v1/me/webhook`

Sets or replaces the webhook URL. Body `{ "url": "https://…" }`. Response `200`:

```json
{ "url": "https://…", "secret": "whsec_…", "state": "active", "cursor_seq": 4812 }
```

A new secret is generated on every call, and the previous one stops working. If the webhook
was `paused` it becomes `active` and delivery continues from `cursor_seq`. When a grant gets
its first webhook, `cursor_seq` starts at the current head of the log: the webhook carries
new events only, and earlier ones are read with `GET /v1/events`.

| Call | Result |
|---|---|
| `GET /v1/me/webhook` | The `webhook` part of the grant object, or `404 webhook_not_configured`. |
| `DELETE /v1/me/webhook` | `204`. Pending deliveries are dropped and the cursor is discarded. |
| `POST /v1/me/webhook/resume` | `200` with the same body as `PUT`, without `secret`. Valid only when `state` is `paused`, otherwise `409 webhook_not_paused`. |

### Admin

| Call | Result |
|---|---|
| `GET /v1/admin/grants` | `{ "grants": [ … ] }`. Add `?include_revoked=true` to include revoked grants, which are kept for 30 days and then deleted. |
| `GET /v1/admin/grants/{grant_id}` | `{ "grant": { … }, "stats": { "events_delivered_24h": 812, "websocket_connections": 1 } }` |
| `DELETE /v1/admin/grants/{grant_id}` | `204`. Revokes the grant: its token answers `401 token_revoked`, its open WebSockets close with code `4499`, and its pending webhook deliveries are dropped. Immediate and permanent; the app must request access again. |
| `POST /v1/admin/grants/{grant_id}/webhook/resume` | The same as the app's own resume. |
| `GET /v1/admin/grants/{grant_id}/deliveries?limit=50` | Recent webhook deliveries, newest first (below). |

```json
{
  "deliveries": [
    {
      "delivery_id": "dlv_8Kp2mQ9xR4tV7wY1",
      "first_seq": 4810,
      "last_seq": 4812,
      "event_count": 2,
      "attempt": 1,
      "status": "succeeded",
      "http_status": 200,
      "error": null,
      "sent_at": "2026-09-29T14:03:09.117Z",
      "completed_at": "2026-09-29T14:03:09.245Z"
    }
  ],
  "has_more": false
}
```

`status` is `succeeded`, `failed` or `in_flight`.

---

## Chats

### The chat object

```json
{
  "id": "-1001234567890",
  "type": "channel",
  "title": "Acme Product Updates",
  "username": "acmeupdates",
  "member_count": 12840,
  "is_monitored": true,
  "unread_count": 3,
  "unread_mention_count": 0,
  "last_read_inbox_message_id": "408",
  "last_read_outbox_message_id": null,
  "is_marked_as_unread": false,
  "is_pinned": true,
  "order": "9221294780217032704",
  "is_archived": false,
  "is_muted": false,
  "photo": { "media_id": "med_3fK9…", "width": 640, "height": 640 }
}
```

| Field | Notes |
|---|---|
| `type` | `private`, `basic_group`, `supergroup` or `channel` ([Chat ids](#chat-ids)). |
| `username` | The public handle without `@`. `null` for private chats and for groups without one. A chat with a username is reachable at `https://t.me/<username>`. |
| `member_count` | `null` when Telegram does not report it: private chats, and channels whose count the account cannot read. |
| `is_monitored` | Whether the gateway currently watches this chat. For an app this is `false` only for a granted chat that the user has since stopped monitoring. The chat stays in the app's list so the app knows it lost coverage. |
| `photo` | The chat's profile photo as a reduced [media object](events.md#media-object), fetchable with `media:read`. `null` if the chat has none. |
| `unread_count` | Integer count of unread incoming messages. |
| `unread_mention_count` | Integer count of unread mentions. |
| `last_read_inbox_message_id` | Public message id as a string, or `null` if no incoming message has been read. |
| `last_read_outbox_message_id` | Public message id as a string, or `null` if no outgoing message has been read by the recipient. |
| `is_marked_as_unread` | Boolean manual unread marker, independent of the counts. |
| `is_pinned` | Boolean; pinned in the main chat list. Archive and folder pins are not represented. |
| `order` | Main-list position as a decimal string; higher comes first, `"0"` means absent from the main list. |
| `is_archived` | Boolean; present in the archive list. |
| `is_muted` | Boolean; chat notifications muted, including inherited notification-scope settings. |
| `user` | Private chats only, and only for a grant holding `contacts:read` (or the admin token): the other person, as `{id, phone_number, status}`, plus `bio` and `groups_in_common` on a single read (below). Left out for groups and channels, for an app without `contacts:read`, and while TDLib has no record of the person. |

**The other person of a private chat.** Only an app holding the `contacts:read` scope ("Contact details") receives `user`, in chat objects and in events; an app with `chats:read` alone sees the chat exactly as before, and the `chat.updated` events that only report the person changing are not sent to it. `user.phone_number` is `+` and digits, or `null` when
they hide it from this account. `user.status` is what Telegram shows of when they were last
online, or `null` when it shows nothing (they were never seen, or a bot):

| `status.type` | Meaning |
|---|---|
| `online` | Online now. `expires_at`, when present, is when Telegram will count them offline unless they stay active. |
| `offline` | Last seen at `was_online_at`. |
| `recently`, `last_week`, `last_month` | The rounded answers Telegram gives for someone who hides the exact time. |

Both come from TDLib's own cache (`getUser`), so listing chats asks Telegram nothing, and after a gateway restart the list still carries them: the gateway reads the person from that cache when the chat object is built. A single
read of a private chat, `GET /v1/chats/{chat_id}`, also carries `user.bio` (the empty string when
they have none) and `user.groups_in_common` (how many groups this account shares with them): that
read asks TDLib for the person's full profile (`getUserFullInfo`), which may be one request to
Telegram, so the lists never include them. After a single read, later chat objects for the same
chat carry them too, until the gateway restarts. A single read by an app without `contacts:read` makes no `getUserFullInfo` request. Status changes arrive as `chat.updated` with
`changes: ["user"]` ([events.md](events.md#chatupdated)). Reading a status never makes the
account appear online.

All chat endpoints (including `/v1/admin/chats`) return these fields. Older cached chats
can carry `null` until TDLib supplies state. Read ids use the public message-id convention.
Clients sort main-list chats numerically by `order` descending; array order on the monitored
and granted lists is not a Telegram ordering guarantee. See [chat events](events.md#chatread-and-chatposition)
for live changes and coalescing.

### `GET /v1/chats`

Requires `chats:read`. Returns the chats in the grant (list or folder), each with
`is_monitored`. The response is never paginated.

```json
{ "chats": [ { …chat object… } ] }
```

`GET /v1/chats/{chat_id}` returns `{ "chat": { … } }`, or `403 chat_not_granted`.

### Admin: chat list, folders, monitored set

`GET /v1/admin/chats` returns the monitored chats.
`GET /v1/admin/chats?all=true&limit=200&cursor=…` returns every chat in the account's main
chat list, in Telegram's order (most recent activity first), paginated with `next_cursor`
(an opaque string). `limit` is 1–500, default 200. Secret chats are omitted. The full list
needs a signed-in gateway (`503 not_logged_in` otherwise). Add `list=archive` to discover
archived chats in Telegram’s archive order; the default is `list=main`. Paginate each list
separately. The `order` field still describes only the main list (so is `"0"` for an
archived-only chat). This does not automatically monitor or grant any chat.

```json
{ "chats": [ … ], "has_more": true, "next_cursor": "c_MTcyNzYxNDU4Nw" }
```

`GET /v1/admin/folders` returns the account's **chat folders**. A folder is a named tab in
Telegram's own apps ("Work", "Product") that groups chats; the user edits it on their phone
or desktop. The gateway exposes folders so that a grant, or the monitored set, can follow
one.

```json
{
  "folders": [
    { "id": "3", "title": "Product", "chat_ids": ["-1001234567890", "-1001987654321"], "is_monitored": true }
  ]
}
```

Folder ids are Telegram's and are strings like every id. A folder defined by a filter (for
example "all unread") is listed with the chats it currently contains, and the gateway
re-evaluates its membership whenever Telegram reports a change.

`GET /v1/admin/monitored-chats`:

```json
{
  "chat_ids": ["-1001234567890"],
  "folder_ids": ["3"],
  "effective_chat_ids": ["-1001234567890", "-1001987654321"]
}
```

`PUT /v1/admin/monitored-chats` with `{ "chat_ids": [ … ], "folder_ids": [ … ] }` replaces
the whole monitored set. Both arrays are required; empty arrays clear the set. The effective
set is the union of the listed chats and every chat in the listed folders. The response is
`200` with the same shape as `GET`.

The gateway checks new chat IDs with Telegram. An explicitly monitored chat can stay on the
list while unavailable, so it cannot prevent other chats from being added. Selecting a chat
directly for the first time still requires validation even if a folder already includes it.

| Condition | Response |
|---|---|
| A newly selected unknown or secret chat | `400 chat_not_monitorable` |
| A folder id the gateway has not seen from Telegram | `400 invalid_request` with `field: "folder_ids"` |
| The gateway is not signed in (it needs Telegram to validate a chat) | `503 not_logged_in` |

Each chat that enters or leaves the effective set produces a `monitoring.started` or
`monitoring.stopped` event ([events.md](events.md#monitoringstarted-and-monitoringstopped)).
When one `PUT` both removes and adds chats, the `stopped` events are recorded before the
`started` ones. The gateway begins watching a new chat within a few seconds. Events start at
the moment of the change: messages sent before a chat was monitored are available only
through [History](#history).

---

## Events

The gateway appends every event to one **event log** and gives each a **sequence number**
(`seq`): a positive integer that increases strictly across the whole log and is never reused.
There is one log per gateway, so an app sees gaps in the numbers where events for chats
outside its grant are skipped. Within what one app sees, order is by `seq` and never changes.
The event object is defined in [events.md](events.md).

An app keeps a **cursor**: the `seq` of the last event successfully processed. Passing that
cursor as `since` resumes later retained events. Persist the cursor after processing and
deduplicate by `seq` if a crash causes an event to be processed again.

Both endpoints below apply the grant at the time of reading. An app receives events for the
chats in its current `effective_chat_ids`, and only the event types its scopes allow:

| Event types | Scope needed |
|---|---|
| `message.new`, `message.edited`, `message.deleted`, `history.cleared` | `messages:read` |
| `group.changed` | `groups:read` |
| `chat.updated`, `monitoring.started`, `monitoring.stopped` | `chats:read` (a `chat.updated` with `changes: ["user"]`, and the `user` object inside any `chat.updated`, also need `contacts:read`) |

A chat that joins a grant (through its folder) brings its stored events with it; a chat that
leaves takes them out of view.

### `since` semantics

`since=<seq>` is **exclusive**: the response starts at the first event with `seq > since`.
`since=0` means from the beginning of retained history. Store the `seq` of the last event you
processed and pass it back unchanged.

### Retention

By default the gateway keeps every event forever (`events_retention_days: null`). The user
can prune old events ([Admin: pruning](#admin-pruning)) or set a retention period.

If a read starting after `since` would silently skip pruned events, that is if `since + 1`
is lower than the oldest retained `seq`, the request fails with `410 history_pruned` and
`details.oldest_seq`. `since=0` is exempt: it always means "from the beginning of retained
history". To continue after this error, resume with `since = oldest_seq - 1`, which delivers
the oldest retained event first. The events below it are gone from the log;
[History](#history) can fill the gap for messages.

### `GET /v1/events`

```
GET /v1/events?since=4700&limit=100&types=message.new,message.edited&chat_id=-1001234567890
```

| Query | Default | Rules |
|---|---|---|
| `since` | `0` | Exclusive lower bound on `seq`. |
| `limit` | `100` | 1–1000. |
| `types` | all | Comma-separated event types to include. |
| `chat_id` | all | One chat id. Repeat the parameter for several. |

Response `200`:

```json
{
  "events": [ { "v": 1, "seq": 4701, "type": "message.new", … }, … ],
  "has_more": true,
  "next_since": 4800,
  "head_seq": 4812
}
```

Events are in ascending `seq`. `next_since` is the `seq` of the last event returned, or
`since` when `events` is empty. `head_seq` is the newest `seq` in the whole log, so
`head_seq - next_since` bounds how far behind you are. The endpoint returns a page and never
waits: an empty `events` array means there is nothing new yet.

### `GET /v1/events/stream` (WebSocket)

A **WebSocket** is a persistent two-way connection opened with an HTTP upgrade request. Send
the same `Authorization` header on the upgrade. Query parameters are `since`, `types` and
`chat_id`, as above.

```
GET /v1/events/stream?since=4700 HTTP/1.1
Upgrade: websocket
Authorization: Bearer tgw_…
```

- With `since`, the gateway sends the backlog in order, then a `caught_up` frame, then live
  events as they are recorded.
- Without `since`, the stream is live only: there is no backlog, and the first frame is
  `caught_up` with the current head.

Every frame is a text frame holding one JSON object with a `type`:

| Frame | Shape | When |
|---|---|---|
| Event | `{ "type": "event", "event": { …event object… } }` | One per event, in `seq` order. |
| Caught up | `{ "type": "caught_up", "seq": 4812 }` | Once, after the backlog, or immediately if there is none. `seq` is the head of the log at that moment. The stream is now live. |
| Heartbeat | `{ "type": "heartbeat", "seq": 4812, "time": "2026-09-29T14:03:37.001Z" }` | Every 30s in which no event was sent. `seq` is the head of the whole log, so it may exceed the last event this app saw. |
| Error | `{ "type": "error", "code": "history_pruned", "message": "…", "details": { "oldest_seq": 4000 } }` | Immediately before the gateway closes the socket. Codes are the HTTP `error.code` values, plus `slow_consumer`. |

The gateway answers standard WebSocket ping frames with pong.

**Liveness.** Treat the connection as dead if no frame of any kind arrives for `01:30`, and
reconnect with the last `seq` you processed.

**The app owns the cursor.** There is no acknowledgement from the client. Reconnecting always
replays from `since`, so an app that processed `seq` 4810 and reconnected before storing it
receives 4810 again. Deduplicate on `seq` ([integrating.md](integrating.md#deduplicate-on-seq)).

**Slow consumers.** The gateway sends as fast as the socket accepts. If a connection falls
more than 10 000 events behind the head of the log (the socket is not draining while events
keep arriving), the gateway sends an error frame with code `slow_consumer` and closes with
`1008`. Reconnect with `since`; the backlog is replayed at whatever pace you read.

**Connections.** Up to 4 concurrent WebSocket connections per token, each with its own
`since`.

#### Close codes

The upgrade always succeeds, because a refused upgrade cannot carry a JSON body. Problems are
reported after it, as an error frame where the table says so, followed by a close with one of
these codes:

| Code | Meaning | Error frame first | Reconnect? |
|---|---|---|---|
| `1001` | The gateway is shutting down (restart or upgrade). | no | Yes, with backoff. |
| `1008` | `slow_consumer`: more than 10 000 events behind. | yes | Yes, with `since`. |
| `4400` | The query string is invalid (`since`, `types` or `chat_id`). | yes, `invalid_request` | No: fix the request. |
| `4401` | The token is missing, invalid or revoked. | yes: `missing_token`, `invalid_token` or `token_revoked` | No. |
| `4403` | The grant has no event permission (`messages:read`, `chats:read` or `groups:read`), so there is nothing to stream. | no | No. |
| `4409` | Too many connections for this token (the limit is 4). | no | Only after closing another connection. |
| `4410` | `history_pruned` ([Retention](#retention)). | yes, with `details.oldest_seq` | Yes, with `since = oldest_seq - 1`. |
| `4429` | The token's request budget (600 per minute) is used up. | yes, `rate_limited` | Yes, after `details.retry_after` seconds. |
| `4499` | The grant was revoked while connected. | no | No. |

---

## History

`GET /v1/chats/{chat_id}/messages` requires `history:read`, and the chat must be in the
grant's `effective_chat_ids` (for the admin token: monitored).

It reads the chat's timeline **from Telegram**, not from the event log, so it reaches back
before the chat was monitored and before the grant existed, as far as the user's account can
see. It is slower than the event endpoints and has a tighter rate limit, because Telegram
limits history reads.

```
GET /v1/chats/-1001234567890/messages?before=1523&limit=50
```

| Query | Default | Rules |
|---|---|---|
| `before` | newest | Exclusive: return messages with an id lower than this. Omit it for the newest messages. Cannot be combined with `around`. |
| `around` | none | A positive message id in the chat: return a window centered around this message (newer messages, the target message, and older messages). Cannot be combined with `before` (`400 invalid_request`). |
| `limit` | `50` | 1–100 (`before` rejects out-of-range values with `400`; `around` clamps to `1–100`). |

Response `200`, **newest first** (same chronological convention for both `before` and `around`):

```json
{
  "messages": [ { "id": "1522", "chat_id": "-1001234567890", … }, { "id": "1519", … } ],
  "has_more": true,
  "next_before": "1519"
}
```

Each item is a [message object](events.md#message-object), the same shape as in
`message.new`. Message ids are not contiguous: deleted messages leave holes. `next_before`
is the id of the oldest message returned; pass it as `before` to continue backwards.

History, search, and new and edited message events include `protected_content`.
Only an explicit `false` means Telegram allowed saving when the gateway read the
message. Treat `true`, a missing field from an older gateway, or any other value as
protected. Keep clipboard and external copies disabled in those cases. Telegram
checks native forwarding separately, including when asked to forward as a copy.
Never work around a refusal by sending the content again.

`tgw search`, `tgw events page` and `tgw events tail` show `protected_content=true`
or `protected_content=false` in message summaries. With `--json` they return the
API response or stream frame, including the same boolean on each message.

`has_more` is `true` whenever a full page came back. The last full page before the beginning
of the chat is therefore followed by one empty page with `has_more: false`.

When `around` is supplied, the gateway asks Telegram for a window around that message (up to
`limit / 2` newer messages, the target message, and the remainder older, performing at most
one bounded follow-up read if TDLib returns a short page at a cache boundary). The response
stays **newest first** and adds `has_older` and `has_newer` booleans alongside `has_more` and
`next_before`:

```json
{
  "messages": [ { "id": "1525", … }, { "id": "1523", … }, { "id": "1521", … } ],
  "has_more": true,
  "next_before": "1521",
  "has_older": true,
  "has_newer": true
}
```

Any media or sender profile photos on returned messages are indexed so they can be fetched
through `GET /v1/media/{media_id}`.

`429 rate_limited` (with `Retry-After`) when the per-token budget is exceeded or Telegram
returns a flood wait. `503 telegram_unavailable` when the connection to Telegram is down.

---

## Search

`GET /v1/messages/search` searches messages **through Telegram** (TDLib's local message
database merged with server search) across visible chats or within a single chat. It requires
`history:read` (app or admin token), never opens chats or marks messages read, and keeps the
account offline.

```
GET /v1/messages/search?q=invoice&limit=25
GET /v1/messages/search?q=invoice&chat_id=-1001234567890&limit=25&cursor=…
```

| Query | Default | Rules |
|---|---|---|
| `q` | required | Non-empty search query after trimming whitespace (`400 invalid_request` if blank). |
| `chat_id` | omitted | Optional chat id. When provided, the chat must be visible to the caller (in `effective_chat_ids` for an app token, or monitored for the admin token; otherwise `403 chat_not_granted`), and the gateway runs a per-chat search (`searchChatMessages`). When omitted, the gateway runs a global search (`searchMessages`) strictly filtered to visible chats. |
| `limit` | `25` | Integer, clamped to `1–100` (`400 invalid_request` if not an integer). |
| `cursor` | omitted | Opaque cursor from a previous `next_cursor`. Global search passes TDLib's `next_offset`; per-chat search encodes TDLib's `next_from_message_id` (`400 invalid_request` if malformed). |

**Visibility boundary on global search.** TDLib's account-wide `searchMessages` can return
matches from unmonitored or ungranted chats. The gateway discards every hit outside the
caller's visible chat set (`effective_chat_ids` for app tokens, monitored chats for the admin
token) **before** translating chat metadata or indexing media. If filtering leaves fewer than
`limit` hits while TDLib reports more results, the gateway fetches up to 5 bounded TDLib
pages and returns the latest cursor as `next_cursor`.

Response `200`, newest first:

```json
{
  "messages": [
    {
      "id": "1522",
      "chat_id": "-1001234567890",
      "chat_title": "Acme Product Updates",
      "sender": { "type": "chat", "id": "-1001234567890", "display_name": "Acme Product Updates", "username": "acmeupdates" },
      "date": "2026-09-29T14:03:07Z",
      "protected_content": true,
      "text": "Invoice #42 attached",
      "media": [ … ]
    }
  ],
  "total_count": 12,
  "next_cursor": "…",
  "has_more": true
}
```

- Each item in `messages` is a [message object](events.md#message-object) with an additional
  `chat_title` field (`string` or `null`) populated from chat metadata so callers can render
  chat names immediately.
- Media attachments and sender profile photos on returned hits are recorded in the media
  index so they resolve through `GET /v1/media/{media_id}`.
- `total_count` is an integer approximate total, or `null` when Telegram reports `-1`
  (unknown) or when global filtering withholds an account-wide count.
- `next_cursor` is an opaque string when `has_more` is `true`, and `null` when there are no
  more results.
- `429 rate_limited` (with `Retry-After`) when the per-token search limit (`30` per minute)
  is exceeded or Telegram returns a flood wait. `503 telegram_unavailable` when the
  connection to Telegram is down.

The CLI equivalent is `tgw search <query> [--chat <chat_id>] [--limit <n>] [--cursor <cursor>] [--json]`.

---

## Sending messages

`POST /v1/chats/{chat_id}/messages` sends a text or media message to a chat **as the user**: it goes
out from the user's Telegram account, and everyone in the chat sees it as written by them. It
requires `messages:send`, and the chat must be in the grant's `effective_chat_ids` (for the
admin token: monitored). The gateway sends only to chats it monitors.

```
POST /v1/chats/-1001987654321/messages
Authorization: Bearer tgw_…
Content-Type: application/json

{ "text": "Thanks, this is fixed in 2.4.1.", "reply_to_message_id": 1522 }
```

| Field | Required | Rules |
|---|---|---|
| `text` | unless media | Text, sent as written; formatting uses `entities`, not Markdown. Not empty or only whitespace. At most 4096 characters as Telegram counts them, in UTF-16 code units, so an emoji outside the Basic Multilingual Plane counts as two. |
| `reply_to_message_id` | no | The id of a message in the same chat, as a JSON integer (`1522`) or an id string (`"1522"`). The new message is sent as a native Telegram reply to it, whether it is text or [media](#sending-files). The gateway first checks that the message exists; if it does not (it was deleted, never existed, or is in another chat), nothing is sent and the answer is `404 reply_target_not_found`. A reply is never sent as an ordinary message instead. |
| `reply_to` | no | The older name of `reply_to_message_id`, which takes only an id string. Send one of the two, not both. |
| `entities` | no | Formatting: bold, links, mentions and so on, as an array of [formatting entities](events.md#entities) over `text` (or over the caption when sending media). At most 100. |
| `media` | no | A file to send: a photo, video, round video note, document, voice note, audio file, animation or sticker. See [Sending files](#sending-files). |
| `silent` | no | `true` sends the message without a notification sound for the people in the chat. Default `false`. |

The gateway hands the message to Telegram and waits for Telegram to confirm that its servers
stored it, up to `30s`. Response `201 Created` with the message as Telegram stored it, with
its final id, in the [message object](events.md#message-object) format:

```json
{
  "message": {
    "id": "1530",
    "chat_id": "-1001987654321",
    "sender": { "type": "user", "id": "987654321", "display_name": "Ada Lovelace", "username": "ada", "is_bot": false },
    "date": "2026-09-29T14:05:12Z",
    "edit_date": null,
    "is_outgoing": true,
    "protected_content": false,
    "text": "Thanks, this is fixed in 2.4.1.",
    "entities": [],
    "reply_to": { "chat_id": "-1001987654321", "message_id": "1522", "quote": null },
    "forward_from": null,
    "media": [],
    "media_group_id": null,
    "link": null,
    "raw_content_type": "messageText"
  }
}
```

The message also enters the event log as an ordinary `message.new` with `is_outgoing: true`,
exactly once, before the response is sent ([events.md](events.md#messagenew)). Apps that
hold `messages:read` for the chat receive it like any message the user sends from their
phone, including the app that sent it: deduplicate on the message id if that matters to you.

| Condition | Response |
|---|---|
| The grant lacks `messages:send` | `403 insufficient_scope` |
| The chat is outside the grant, not monitored, or does not exist | `403 chat_not_granted` |
| `text` missing (and no `media`) or not a string; `reply_to` not a message id string; `reply_to_message_id` not a positive integer or id string; both `reply_to` and `reply_to_message_id`; an entity outside the text | `400 invalid_request` with `details.field` |
| The message named by `reply_to_message_id` (or `reply_to`) is not in the chat: deleted, never sent, or in another chat | `404 reply_target_not_found`, with `details.chat_id` and `details.message_id`. Nothing is sent. |
| `media` invalid: unknown kind, bad base64, a file name with a path in it | `400 invalid_request` with `details.field` |
| The file is over 20 MiB (2000 MiB by `file_path`), or the request body over its limit | `413 payload_too_large` |
| `media.file_path` outside `outbox/`, a link, a folder or empty | `400 invalid_request` with `details.field: "media.file_path"` |
| `text` empty or only whitespace | `400 invalid_request` with `details.field: "text"`, `details.reason: "empty"` |
| `text` over 4096 characters | `400 invalid_request` with `details.field: "text"`, `details.reason: "too_long"`, `details.max_length: 4096` |
| More than 20 sends in a minute from this token | `429 rate_limited` |
| Telegram asks the account to slow down (a flood wait) | `429 rate_limited`, with Telegram's wait in `retry_after` |
| The gateway is not signed in, or the connection to Telegram is down | `503 not_logged_in`, `503 telegram_unavailable` |
| Telegram refuses the message: the account may not write in the chat, is restricted, the message cannot be replied to | `502 send_failed`; `details.reason` is Telegram's text (for example `CHAT_WRITE_FORBIDDEN`) and `details.telegram_code` its number |
| Telegram does not confirm within `30s` (longer for a file sent by path) | `504 send_timeout` |

**After a timeout the message may still go out.** The gateway has handed it to Telegram and
cannot take it back. If it is sent later, it appears in the event stream as `message.new`.
Before sending again, check the stream for it, or you may post the same text twice.

The gateway does not retry a send, never marks the chat as read, and never makes the account
appear online to send. Telegram itself counts sending as activity of the account; how it
reflects that on the user's other devices has not been verified
([status.md](status.md)).

---

## Group actions

[Group actions v1](groups.md) defines the account-specific routes, permissions, request
fields, retry rules and [sample fixtures](fixtures/groups-v1.json). The names are
`createGroup`, `getGroup`, `updateGroup`, `inviteMember`, `removeMember`, `setMemberRole`
and `leaveGroup`. Creation uses its own route. `POST /v1/chats` keeps its existing behavior.

## Message and chat actions

Besides sending, an app can do most of what a person does with their own messages in the
Telegram app: forward messages, edit what it sent, [delete with confirmation](#delete), react, vote in polls, and
(with a second scope) pin, archive and mute chats or start a new one. Everything here acts
**as the user**, on their real account, and the people in the chat see it as theirs.

Except for the [deletion protocol](#delete), every action goes through the same checks as [sending](#sending-messages), in this order:
the scope (`403 insufficient_scope`); that the grant has not been revoked
(`401 token_revoked`); that each chat involved is in the grant's `effective_chat_ids` and
monitored, or for the admin token monitored (`403 chat_not_granted`); the request body
(`400 invalid_request`); the rate limit (`429 rate_limited`); and a live Telegram session
(`503 not_logged_in`, `503 telegram_unavailable`). The rate limit is the one sending uses:
20 requests per minute per token, shared by sending and all the actions below. When
Telegram refuses an action the answer is `502 send_failed`, with Telegram's text in
`details.reason`; when Telegram asks the account to slow down (a **flood wait**), it is
`429 rate_limited` with Telegram's wait in `retry_after`. The gateway never retries an
action on its own.

No action marks a message as read (only [marking as read](#marking-as-read) does), opens a
chat, shows "typing…" or makes the account appear online. Reacting and voting work on a chat that is not open in the Telegram sense.

| Action | Method and path | Scope | Success |
|---|---|---|---|
| Send text or a file | `POST /v1/chats/{chat_id}/messages` | `messages:send` | `201 {"message": …}` |
| Forward | `POST /v1/chats/{chat_id}/forward` | `messages:send`, for both chats | `201 {"messages": […]}` |
| Edit | `PATCH /v1/chats/{chat_id}/messages/{message_id}` | `messages:send` | `200 {"message": …}` |
| [Deletion](#delete) | `POST /v1/accounts/{account_id}/chats/{chat_id}/deletion/{operation}` | [Separate permissions](grants.md#deletion-permissions) | `200` |
| Add a reaction | `PUT /v1/chats/{chat_id}/messages/{message_id}/reactions` | `messages:send` | `204` |
| Remove a reaction | `DELETE /v1/chats/{chat_id}/messages/{message_id}/reactions` | `messages:send` | `204` |
| Vote in a poll | `POST /v1/chats/{chat_id}/messages/{message_id}/poll` | `messages:send` | `204` |
| Pin, archive, mute | `PATCH /v1/chats/{chat_id}` | `chats:manage` | `200 {"chat": …}` |
| Start a chat | `POST /v1/chats` | `chats:manage` | `201 {"chat": …}` |

Messages and chats come back in the [message object](events.md#message-object) and
[chat object](#the-chat-object) formats. Ids are strings, as everywhere in the API.

**Event delivery.** Confirmed deletions use the [reconciliation rules below](#delete). Other changes arrive as Telegram updates. A forwarded
message is a `message.new`, an edit `message.edited`, a reaction
`message.reactions`, a vote `poll.updated`, and a pin, archive or mute `chat.position` or
`chat.updated` ([events.md](events.md)). Telegram may send the same change twice; the gateway
records it once.

### Forward

```json
{ "from_chat_id": "-1001987654321", "message_ids": ["1522", "1523"], "send_copy": false }
```

Forwards messages from `from_chat_id` into `{chat_id}`. Both chats must pass the chat check.
`message_ids` holds 1 to 100 distinct ids; they are forwarded oldest first. With
`send_copy: true` the messages arrive as new messages, without the "Forwarded from" header.
Like a send, the gateway waits up to `30s` for Telegram to confirm each forwarded message,
and returns them with their final ids. Telegram may forward some messages and refuse others,
and nothing already forwarded is taken back: after an error or `504 send_timeout`, check the
event stream before forwarding again.

### Edit

```json
{ "text": "Fixed in 2.4.2, not 2.4.1.", "entities": [] }
```

Replaces the text of one of the account's own messages; for a photo, video or other file it
replaces the caption (which may be empty). Any message not sent by the account is refused
with `400 invalid_request`, `details.field: "message_id"`, also for the admin token.
`entities` works as in a send. The response is the edited message.

### Delete

**Migration** — The former `DELETE /v1/chats/{chat_id}/messages` and its account-scoped
alias are retired. A send grant and `for_everyone` alone cannot confirm a deletion.
Use the account-specific version 1 contract below. For an old gateway (404, 405 or
a missing or unknown version), disable these controls. Never fall back to the old route.

Each operation is a POST under `/v1/accounts/{account_id}/chats/{chat_id}/deletion/`.
Both path identifiers are required. Each request uses the same bearer token, effective
chat check and action rate limit as sending. The admin token also requires monitoring.
App tokens need [explicit deletion grants](grants.md#deletion-permissions).

| Operation | Path suffix | Purpose |
| --- | --- | --- |
| getDeletionOptions | `options` | Check one proposed action with `history:read` and obtain a one-use confirmation if allowed |
| clearHistory | `clearHistory` | Erase history and keep the chat, with `history:clear` |
| deleteChat | `deleteChat` | Erase history and remove the private conversation from the list, with `chats:delete` |
| deleteMessages | `deleteMessages` | Delete just the named IDs, with `messages:delete_incoming` or `messages:delete_outgoing` for each direction present, plus `messages:delete_multiple` for several |

**Preview** — POST one of these example bodies to `options`. Both `operation` and
`scope` are mandatory. Use `message_ids` only for deleteMessages, with 1–100 unique
positive public ID strings. An unknown or conflicting field fails the request.

```json
{"operation":"clearHistory","scope":"self"}
```
```json
{"operation":"deleteChat","scope":"both"}
```
```json
{"operation":"deleteMessages","scope":"self","message_ids":["11","13"]}
```

`self` affects the signed-in account across Telegram devices. `both` additionally needs
`deletion:both` and an eligible one-to-one private chat with another user. These are
Telegram operations, separate from hiding a row in an app. A basic group may allow
self-only history clearing or selected deletion. Supergroups can allow self-only
clearing. TDLib always revokes selected supergroup and channel messages for everyone,
so the gateway rejects that selection. No request removes a group, leaves it, changes
membership, blocks a user or alters monitoring.

A synthetic `200` preview for chat `123456789` follows. `history_rights` and per-message
`rights` report Telegram flags. Use **allowed** to enable the exact proposed operation.
It combines those rights with gateway safeguards and the current grant. A denied preview
lists any `missing_scopes`, reports `allowed: false` and omits confirmation and expiry.
There is no partial submission when any selected message is ineligible.

```json
{
  "version":1,"account_id":"default","chat_id":"123456789","chat_type":"private",
  "operation":"deleteMessages","scope":"self","message_ids":["11","13"],
  "last_message_id":"14","history_rights":{"self":true,"both":true},
  "messages":[
    {"id":"11","outgoing":false,"rights":{"self":true,"both":true}},
    {"id":"13","outgoing":true,"rights":{"self":true,"both":false}}
  ],
  "missing_scopes":[],"allowed":true,
  "confirmation":"req_example","expires_at":"2026-12-19T22:01:00.000Z"
}
```

**Confirm** — Verify the chat and latest message match what the person sees. Show the
account, conversation, selection or whole-history consequence, whether the row goes
away and whose copies are affected. Only after the person confirms, POST the same body
plus the returned `confirmation` to the matching operation path. For example, POST to
`/v1/accounts/default/chats/123456789/deletion/deleteMessages` with

```json
{"operation":"deleteMessages","scope":"self","message_ids":["11","13"],"confirmation":"req_example"}
```

The token lasts at most 01:00. It binds the account runtime, Telegram login and user,
grant, chat, operation, parties, selection, permissions and observed history. The gateway rechecks
these, including the latest message and intervening message updates, before submitting
one request to Telegram. It refuses an unknown or pending last message. Telegram offers
no atomic version condition on whole-history deletion. A message arriving after the
final check may race the request. Never refresh the confirmation automatically.

For an agent integration, keep the bearer token and `confirmation` inside the trusted
client. The agent can request a grant-checked preview without approval. Show the
person the exact preview above for each destructive action. Only the approval handler
may redeem it. On cancellation, expiry or a changed target, discard the confirmation.

**Result** — Example `200` after Telegram acknowledges the request

```json
{"version":1,"account_id":"default","chat_id":"123456789","operation":"deleteMessages","scope":"self","message_ids":["11","13"],"last_message_id":"14","acknowledged":true,"outcome":"acknowledged"}
```

Whole-history results omit `message_ids`. The latest ID is the preview boundary. Apply
[deletion events](events.md#historycleared) and refresh the chat. TDLib acknowledges
a batch as a unit and provides no per-device or per-ID receipt. `outcome: "partial"`
means Telegram acknowledged but local event recording or chat refresh failed. Reload
history and chat state. Never resubmit to repair caches.

| Failure | Handling |
| --- | --- |
| 400 invalid_request, 401 or 403 | Correct the inputs or access. Never widen the grant automatically. |
| 403 deletion_grant_mismatch | The deletion grant lacks a matching Telegram user ID. Request new approval for the current login. |
| 409 stale_confirmation | A token expired, was consumed, was lost on restart or eviction, conflicts with another operation, or no longer matches the chat or account. Refresh and ask the person again. |
| 501 deletion_unsupported | The client cannot establish the required rights. Disable the action. |
| 502 deletion_refused, 429 rate_limited or 503 | Show the refusal or unavailable state. No automatic retry. |
| 502 deletion_unknown, lost reply or timeout | The outcome may be unknown. Refresh first. Replaying a consumed token cannot execute again. |

### Reactions

```json
{ "emoji": "👍", "big": false }
```

`PUT` adds the account's reaction to a message; `DELETE` on the same path, with the same
body, removes it. Give exactly one of `emoji` (a standard emoji reaction) or
`custom_emoji_id` (a Premium custom emoji, as an id string). `big: true` plays the large
animation. Which reactions a chat allows is up to the chat; Telegram's refusal comes back as
`502 send_failed`. Paid reactions are not supported.

### Vote in a poll

```json
{ "option_ids": [0, 2] }
```

`option_ids` are positions in the poll's `options` array as the event shows it, counting
from 0. More than one only if the poll allows several answers. An empty array takes the
account's vote back. The new counts arrive as `poll.updated`.

### Chat settings

```json
{ "is_pinned": true, "is_archived": false, "is_muted": true, "mute_until": 1793000000 }
```

Any of the fields, at least one:

| Field | Effect |
|---|---|
| `is_pinned` | Pins the chat to the top of the main chat list, or unpins it. |
| `is_archived` | Moves the chat to the Archive, or back to the main list. |
| `is_muted` | `true` turns off notifications for the chat, `false` turns them back on. Other notification settings stay as they were. |
| `mute_until` | With `is_muted: true` only: when to unmute by itself, as a Unix time in seconds. Without it a mute lasts until undone. A time in the past unmutes. |

The settings are applied one after another, so if Telegram refuses one, the ones before it
stay applied. The response is the chat as it stands afterwards.

### Start a chat

```json
{ "username": "acme_support" }
```
```json
{ "phone": "+15551234567" }
```

Finds a chat by public username, or a person by phone number (who must allow being found
that way, or be in the account's contacts), and returns the chat with them. This does not
join a group or channel and sends nothing; it only makes the chat known to the account. For
the admin token the chat is then added to the monitored set. An app cannot widen its own
access this way: the chat it finds must already be in its grant, or the answer is
`403 chat_not_granted`.

### Sending files

`media` in a send is an object:

| Field | Required | Rules |
|---|---|---|
| `kind` | yes | `photo`, `video`, `video_note` (a round video note), `document`, `voice` (a voice note), `audio`, `animation` (a GIF or silent video) or `sticker`. |
| `data_base64` | one of these two | The file, base64-encoded. At most 20 MiB (20,971,520 bytes) before encoding. |
| `file_path` | one of these two | Instead of `data_base64`: the absolute path of a file the app already put in the gateway's `outbox/` folder, up to 2000 MiB. See [Sending a file by path](#sending-a-file-by-path). |
| `file_name` | yes | A plain file name, without any directory, for example `report.pdf`. |
| `mime_type` | yes | The file's type, for example `image/jpeg`. A voice note must be Ogg/Opus: `audio/ogg`, `audio/opus` or `application/ogg`; a video note must be `video/mp4`. Telegram judges the file by its contents; the type does not make it accept a file of another kind. |
| `caption` | no | Text shown with the file, at most 1024 characters as Telegram counts them. `text` in the request body works as the caption too; give one or the other. Stickers and video notes have no caption. |
| `duration` | no | Seconds, for `video`, `video_note` (at most 60), `animation`, `audio` and `voice`. |
| `width`, `height` | no | Pixels, for `photo`, `video`, `animation` and `sticker`. |
| `length` | no | For `video_note` only: the side of the square video in pixels, 1 to 640. |
| `waveform` | no | For `voice` only: the waveform drawn in the message, base64 of Telegram's 5-bit samples, at most 1024 bytes. |

Metadata given for a kind that does not have it is refused with `400 invalid_request`. When
`duration` or `waveform` are left out, Telegram's client library works out what it can from
the file; how well it does for voice notes has not been verified against a live account, so
send them if you have them.

A **video note** is Telegram's round video message: a short square video, shown clipped to a
circle and played in place, without a caption. Send it as `video_note` with an MP4 file
(H.264, as Telegram's apps record them). TDLib does not measure a video note itself, so when
`duration` or `length` is left out the gateway reads it from the file with AVFoundation
(Apple's media framework): the duration rounded to whole seconds, and the shorter side of
the picture as `length`, at most 640. It refuses with `400 invalid_request`:

| `field` | When |
|---|---|
| `caption` | A caption, in `media.caption` or `text`, that is not empty. |
| `mime_type` | A `mime_type` other than `video/mp4`. |
| `media.data_base64` | A file that is not MP4 (it does not start with an `ftyp` box), or that has no video track AVFoundation can read. |
| `media.duration` | A `duration`, given or measured, over 60 seconds. |
| `media.length` | A `length` outside 1 to 640. |
| `media.width`, `media.height`, `media.waveform` | Metadata a video note does not have. |

An app that would rather send the file anyway can send it again as a plain `video` after any
of these. A gateway built before video notes refuses the kind with field `media.kind`.

A request with a file may be up to 28,027,564 bytes: the base64 of 20 MiB plus 64 KiB for
the rest. Every other request body is limited to 64 KiB.

The gateway writes the file to `uploads/` inside its data directory, readable only by the
user, and gives Telegram its path. The file is deleted as soon as Telegram confirms or
refuses the message. After a `504 send_timeout` it stays until Telegram's late answer, since
the upload may still be under way. If the gateway stops before then, the next start deletes
upload files older than `24:00:00` (24 hours).

#### Sending a file by path

A file over 20 MiB, such as a two-minute phone video, is too big for base64 in a request.
An app on the same Mac as the gateway writes the file into `outbox/` inside the gateway's
data directory (`~/Library/Application Support/TelegramGateway/outbox/`, or `$TGW_HOME/outbox/`;
create it with mode `0700` if it is missing) and names it in `media.file_path` instead of
`data_base64`:

```json
{ "media": { "kind": "video", "file_name": "clip.mov", "mime_type": "video/quicktime", "file_path": "/Users/ada/Library/Application Support/TelegramGateway/outbox/3F2A…/clip.mov" } }
```

- The path must be absolute and lead, with no symbolic link anywhere on the way, to a
  regular file inside `outbox/` (in a folder of its own there is fine). Any other path is
  refused with `400 invalid_request`, field `media.file_path`, and nothing is sent, so an
  app can only ever send what it put there itself. An empty file is refused the same way.
- At most 2000 MiB (2,097,152,000 bytes), Telegram's own limit for an account without
  Premium; over it `413 payload_too_large` with `details.max_bytes`.
- `data_base64` and `file_path` together are refused (`400`, field `media.file_path`).
- The gateway moves the file into `uploads/` (a rename: both are in the data directory) and
  from then on it is the gateway's, deleted as described above. A file the checks refuse
  stays where it was, for the app to delete; files left in `outbox/` for more than
  `24:00:00` are deleted when the gateway starts.
- Telegram confirms a big file only once TDLib has uploaded it, so a send by path waits
  longer before `504 send_timeout`: `30s` plus one second for every 250 KB of the file, at
  most `30:00` (a 300 MB video waits `20:30`). Give your HTTP client at least as long.

A gateway built before this refuses `file_path` with `400 invalid_request` (field
`data_base64`): send a file of up to 20 MiB as base64 there, and tell the person to update
it for anything bigger.

---

## Marking as read

`POST /v1/chats/{chat_id}/read` marks a chat's messages as read **as the user**, the way the
Telegram app does when a person opens a chat. Use it when a person using your app has read
the chat, and only then: Telegram then sends **read receipts** to the people who wrote the
messages (the second tick in a private chat), and clears the unread badge on the user's
other devices. It requires `messages:mark_read`, which an app holds only if it asked for it
and the user approved it, and the chat must be in the grant's `effective_chat_ids` (for the
admin token: monitored).

```
POST /v1/chats/-1001987654321/read
Authorization: Bearer tgw_…
Content-Type: application/json

{ "up_to_message_id": "1530", "mentions": true }
```

| Field | Required | Rules |
|---|---|---|
| `up_to_message_id` | no | Marks the chat read up to and including this message, as a string. Without it, up to the newest message. |
| `mentions` | no | `true` also clears the chat's unread mentions and replies to the user (`unread_mention_count`). Default `false`. |

An empty body is allowed. Response `200` with the chat, in the format of
[the chat object](#the-chat-object), with its new `unread_count`, `unread_mention_count` and
`last_read_inbox_message_id`:

```json
{ "chat": { "id": "-1001987654321", "type": "supergroup", "title": "Acme Support", "unread_count": 0, "unread_mention_count": 0, "last_read_inbox_message_id": "1530", "…": "…" } }
```

The change also arrives in the event stream as an ordinary `chat.read`, once, like a read on
the user's phone ([events.md](events.md#chatread-and-chatposition)).

| Condition | Response |
|---|---|
| The grant lacks `messages:mark_read` | `403 insufficient_scope` |
| The grant was revoked | `401 token_revoked` |
| The chat is outside the grant, not monitored, or does not exist | `403 chat_not_granted` |
| `up_to_message_id` not a message id string, `mentions` not a boolean | `400 invalid_request` with `details.field` |
| More than 60 reads in a minute from this token | `429 rate_limited` |
| Telegram asks the account to slow down (a flood wait) | `429 rate_limited`, with Telegram's wait in `retry_after` |
| The gateway is not signed in, or the connection to Telegram is down | `503 not_logged_in`, `503 telegram_unavailable` |
| Telegram refuses | `502 send_failed`, with Telegram's text in `details.reason` |

**It never makes the account appear online.** The gateway does not open the chat in
Telegram's sense (TDLib's `openChat`); it asks TDLib to mark the messages read in a closed
chat (`viewMessages` with `force_read`). It never shows "typing…" and keeps the account
offline. Whether Telegram, seeing the read, shows the account as recently online to others
has not been verified against a live account ([status.md](status.md)).

---

## Media

A message with a photo, video or file carries a **media object** with a `media_id`
([events.md](events.md#media-object)). The bytes are fetched from the gateway, which
downloads the file from Telegram on first request and caches it. Media ids are stable: the
same Telegram file referenced by two messages has the same `media_id`.

### `GET /v1/media/{media_id}`

Requires `media:read`. The media must belong to a message, or be the profile photo of a chat,
in the grant's `effective_chat_ids`.

| Situation | Response |
|---|---|
| The file is cached | `200` with the bytes. `Range` requests are honoured (`206`), so a large video can be streamed. |
| Not cached, and the download finishes within 30s | `200` as above. |
| Not cached, and the download takes longer | `202 Accepted` with `Retry-After: 5` and the body below. Request again; each request waits up to 30s. |
| Telegram can no longer supply the file | `410 media_gone` |
| Not cached, and the connection to Telegram is down | `503 telegram_unavailable` |
| A fifth concurrent uncached download for one token | `429 rate_limited` with `Retry-After: 5` |
| The media is outside the grant, or the id is unknown | `403 chat_not_granted` (never `404`) |

```json
{ "status": "downloading", "media_id": "med_…", "bytes_downloaded": 3145728, "size": 20971520 }
```

Headers on `200` and `206`:

| Header | Value |
|---|---|
| `Content-Type` | The media object's `mime`, or `application/octet-stream`. |
| `Content-Length` | The size in bytes. |
| `Content-Disposition` | `inline; filename="<file_name>"`, when the name is known. |
| `ETag` | `"<media_id>"` |
| `Cache-Control` | `private, max-age=31536000, immutable` |

`HEAD /v1/media/{media_id}` returns the headers without the body and does not start a
download. `Content-Length` is the size from the media object when known, and `X-TGW-Cached`
is `true` or `false`.

A chat's profile photo is served as `image/jpeg` at Telegram's "big" size, which the gateway
reports as 640×640 (Telegram does not supply the dimensions of chat photos).

### Cache

Cached files live inside the gateway's data directory. When the cache exceeds
`media_cache_max_bytes` (default 2 GiB), the gateway evicts the files served least recently.
An evicted file is downloaded again on the next request. Only the bytes are evicted; the
media object in the event log stays.

---

## Webhooks

A **webhook** is an HTTPS endpoint that an app runs. The gateway `POST`s events to it, so the
app needs no open connection to the gateway and can run on another machine. An app registers
a webhook in its access request (`webhook.url`) or later with `PUT /v1/me/webhook`.

For a webhook the gateway keeps the cursor: `cursor_seq` on the grant is the last `seq` the
app acknowledged.

### What the gateway sends

Deliveries are **batches** of events in `seq` order:

```
POST /tgw/events HTTP/1.1
Host: analytics.example.com
Content-Type: application/json; charset=utf-8
User-Agent: TelegramGateway/1
X-TGW-Delivery-Id: dlv_8Kp2mQ9xR4tV7wY1
X-TGW-Seq: 4812
X-TGW-Attempt: 1
X-TGW-Signature: sha256=5f1a9c…e3b0

{
  "v": 1,
  "delivery_id": "dlv_8Kp2mQ9xR4tV7wY1",
  "grant_id": "grant_Ab3dE5fG7hJ9kL1m",
  "sent_at": "2026-09-29T14:03:09.117Z",
  "events": [
    { "v": 1, "seq": 4810, "type": "message.new", … },
    { "v": 1, "seq": 4812, "type": "message.edited", … }
  ]
}
```

| Header | Meaning |
|---|---|
| `X-TGW-Delivery-Id` | Unique per delivery, and the same on every retry of that delivery. |
| `X-TGW-Seq` | The highest `seq` in the batch. |
| `X-TGW-Attempt` | `1` for the first try, incremented on each retry. |
| `X-TGW-Signature` | `sha256=` followed by the lowercase hex of HMAC-SHA256, keyed with the webhook secret, over the raw request body bytes exactly as sent. Verify it before parsing ([integrating.md](integrating.md#verify-webhook-signatures)). |

**Batching.** The gateway sends a delivery as soon as at least one event is pending and
either 100 events are pending or 500 ms have passed since the first pending event. A batch
never exceeds 100 events or 4 MiB of JSON. Media bytes are never in a webhook, only media
objects. Batches of one event are normal for quiet chats.

**The secret.** The gateway stores the webhook secret itself, since it needs it to sign.
This differs from tokens, of which it keeps only a hash.

### Success and failure

A delivery **succeeds** when the app answers any `2xx` within `10s` of the request being
sent. The response body is ignored. Everything else is a failure: a non-2xx status (redirects
are not followed and count as failures), a refused connection, a TLS error, a timeout.

Only one delivery is in flight per grant at a time, and the next batch is sent only after the
previous one succeeded. That is what guarantees order.

### Retry schedule

A failed delivery is retried with the same `delivery_id` and the same events, an incremented
`X-TGW-Attempt`, and `sent_at` set to the time of the new attempt:

| Attempt | Delay before it | Elapsed since first failure (approx.) |
|---|---|---|
| 2 | `10s` | `10s` |
| 3 | `30s` | `40s` |
| 4 | `01:00` | `01:40` |
| 5 | `02:00` | `03:40` |
| 6 | `05:00` | `08:40` |
| 7 | `10:00` | `18:40` |
| 8 | `30:00` | `48:40` |
| 9 | `1:00:00` | `1:48:40` |
| 10 … 31 | `1:00:00` each | up to `24:00:00` |

If, after a failed attempt, the next attempt would land more than `24:00:00` after the first
failure, the webhook enters state **`paused`** instead. Attempt 31 is the last one in the
table. A paused webhook makes no more attempts; its cursor is kept and events keep
accumulating in the log.

A paused webhook is resumed by the user in the menu bar app, or by the app itself with
`POST /v1/me/webhook/resume` or by replacing the URL with `PUT /v1/me/webhook`. Delivery
continues from the cursor, and no event is lost.

While a webhook is `retrying` or `paused`, new events queue behind the failing delivery. Once
it succeeds, the following batches drain the queue back to back, up to 100 events each.

State survives a restart of the gateway. A delivery whose result was unknown at the time of
the restart is sent again, which is one source of duplicates.

### Guarantees

- **In order**, per grant: an app never receives a `seq` lower than one it has already
  acknowledged with a `2xx`.
- **At least once**: if a `2xx` never reaches the gateway (the network drops after the app
  processed the batch), the same delivery is sent again. Deduplicate on `seq`
  ([integrating.md](integrating.md#deduplicate-on-seq)).
- **Independent of the WebSocket**: a grant may use both at once. They have separate cursors,
  and the same events appear on both.

### Consumer-side pause

An app that wants deliveries to stop (maintenance, a migration) answers `410 Gone`. The
gateway pauses the webhook at once instead of retrying for a day. It resumes as described
above.

---

## Health

### `GET /v1/health`

Unauthenticated and not rate-limited. It never reveals chat or grant data.

```json
{
  "status": "ok",
  "version": "0.1.0",
  "started_at": "2026-09-29T09:00:12.004Z",
  "time": "2026-09-29T14:03:37.001Z",
  "tdlib": {
    "auth_state": "ready",
    "connection_state": "ready"
  },
  "head_seq": 4812
}
```

The HTTP status is `200` for both values of `status`: the endpoint answers "is the gateway
running". Read the body for the rest.

| Field | Values |
|---|---|
| `status` | `ok`: signed in and connected. `degraded`: running, but `auth_state` or `connection_state` is not `ready`. |
| `tdlib.auth_state` | The state of the Telegram sign-in, below. |
| `tdlib.connection_state` | `waiting_for_network`, `connecting`, `updating` (connected and catching up on what was missed), `ready`. |
| `head_seq` | The newest `seq` in the event log. |

| `auth_state` | Meaning |
|---|---|
| `wait_phone_number` | Not signed in: never signed in, or signed out. |
| `wait_qr_confirmation` | A QR code is displayed and waiting to be scanned. |
| `wait_code` | Telegram sent a sign-in code by SMS or in-app message. |
| `wait_password` | The account's two-step verification password is needed. |
| `wait_email_address`, `wait_email_code` | The account signs in with a code sent by e-mail. |
| `wait_registration` | The phone number has no Telegram account. The gateway never creates one. |
| `ready` | Signed in. |
| `logging_out`, `closed` | The session is ending or has ended. |
| `unknown` | No `api_id` / `api_hash` is configured, or TDLib has not started. |

### `GET /v1/admin/status`

Admin. Everything in `/v1/health`, plus:

| Field | Meaning |
|---|---|
| `account` | `{ "user_id": "987654321", "display_name": "Ada Lovelace", "username": "ada", "phone_last4": "4567" }` when signed in, otherwise `null`. |
| `monitored_chat_count`, `grant_count` | Counts. |
| `webhooks` | `{ "active": 2, "retrying": 0, "paused": 1 }`: counts by state. |
| `events_last_hour`, `events_today` | Events recorded in the last hour, and since local midnight. |
| `oldest_seq` | The oldest retained `seq`, or `null` when the log is empty. |
| `media_cache_bytes` | Current size of the media cache. |
| `backfill` | `{ "in_progress": false, "chats_pending": 0 }`: whether the gateway is fetching messages it missed while offline. |
| `links` | The links to Volgenic and their state, as in [Admin: links to Volgenic](#admin-links-to-volgenic). An empty array when there are none. Absent when the request comes over a link. |

---

## Admin: login

The menu bar app and `tgw` sign the gateway in to Telegram through these endpoints. The
states are those of `tdlib.auth_state` above.

`GET /v1/admin/auth` returns the current state:

```json
{
  "auth_state": "wait_qr_confirmation",
  "qr_link": "tg://login?token=…",
  "phone_hint": null,
  "code_type": null,
  "password_hint": null
}
```

| Field | Present when | Meaning |
|---|---|---|
| `qr_link` | `wait_qr_confirmation` | Render it as a QR code for the user to scan with a phone that is already signed in to Telegram. The link changes about every 30s, so poll this endpoint every 2s while displaying it. |
| `phone_hint` | `wait_code` | The number the code was sent to. |
| `code_type` | `wait_code` | How the code was sent: `sms`, `call`, `telegram_message`, `flash_call`, `missed_call`, `fragment`, `firebase` or `unknown`. |
| `password_hint` | `wait_password` | The hint the user set for their password. |

Every `POST` below answers with this same object, describing the state after the step.

| Method and path | Body | Effect |
|---|---|---|
| `POST /v1/admin/auth/qr` | | Requests or refreshes a QR sign-in. Moves to `wait_qr_confirmation`. |
| `POST /v1/admin/auth/phone` | `{ "phone_number": "+15551234567" }` | Starts a sign-in by phone number. Moves to `wait_code`. |
| `POST /v1/admin/auth/code` | `{ "code": "12345" }` | Submits the code Telegram sent. Moves to `ready` or `wait_password`. |
| `POST /v1/admin/auth/password` | `{ "password": "…" }` | Submits the two-step verification password. Moves to `ready`. |
| `POST /v1/admin/auth/email` | `{ "email_address": "ada@example.com" }` | For accounts Telegram asks for an e-mail address (`wait_email_address`). Moves to `wait_email_code`. |
| `POST /v1/admin/auth/email_code` | `{ "code": "…" }` | Submits the code from the e-mail. Moves to `wait_password` or `ready`. |
| `POST /v1/admin/auth/logout` | | Ends the Telegram session on this Mac. The event log, grants and monitored set are kept; nothing new arrives until the next sign-in. |

| Failure | Response |
|---|---|
| Wrong code (SMS, in-app or e-mail) | `400 invalid_request` with `details.reason: "wrong_code"` |
| Wrong password | `400 invalid_request` with `details.reason: "wrong_password"` and `details.password_hint` |
| No `api_id` / `api_hash` configured | `503 not_logged_in` with `auth_state: "unknown"`, on every endpoint in this section |

The gateway passes the phone number, codes and password to TDLib and stores none of them.

---

## Admin: reload

`POST /v1/admin/reload` makes the gateway re-read `config.json` and bring its Telegram session
and its links to Volgenic in line with it, without a restart. The event log, grants, webhook cursors and open WebSocket
connections are untouched. The menu bar app calls it after saving `api_id` and `api_hash`;
`tgw daemon reload` calls it from the command line. There is no request body.

Response `200`:

```json
{
  "reloaded": true,
  "telegram": "started",
  "restart_required": [],
  "links": { "started": ["https://volgenic.com"], "restarted": [], "stopped": [], "unchanged": [] }
}
```

| Field | Meaning |
|---|---|
| `telegram` | What happened to the Telegram session, below. |
| `restart_required` | Keys that changed in `config.json` but take effect only when the gateway restarts: any of `port`, `secrets`, `events_retention_days` and `media_cache_max_bytes`. Empty when none changed. |
| `links` | What happened to the links, by base URL: `started` (new), `restarted` (a new token, or a link Volgenic had refused, tried again), `stopped` (removed, or its token is gone), `unchanged`. Each link's token is read from the secret store at this moment. |

| `telegram` | Meaning |
|---|---|
| `started` | There were no credentials and now there are. A session was created, and the sign-in flow is available: `GET /v1/admin/auth` reflects it at once. |
| `restarted` | The credentials changed. The old session was closed, and confirmed closed, before a new one was created; the gateway never runs two TDLib clients on its directory. |
| `unchanged` | The same credentials as before. Nothing was touched. |
| `disabled` | The file has no credentials. A session that existed was closed. |

A reload while signed in with unchanged credentials does nothing (`unchanged`), so it is safe
to call after every save.

| Failure | Response |
|---|---|
| The file cannot be read as configuration | `400 invalid_request` with `details.field: "config.json"` and the parse error in `details.reason`. The running session is left alone. |
| Another reload is still running | `409 reload_in_progress` |
| The old session did not confirm that it closed | `500 internal`. No new session is created; the gateway must be restarted. |
| App token | `403 admin_only` |

---

## Admin: links to Volgenic

A **link** is an outbound WebSocket from the gateway to a Volgenic server, over which that
Volgenic account drives the gateway with the admin token's powers, except anything to do
with secrets. [link.md](link.md) specifies the protocol. Links are added and removed with
`tgw link add` and `tgw link remove`, which edit `config.json` and the secret store and then
call `POST /v1/admin/reload`.

`GET /v1/admin/links` returns every configured link and its state:

```json
{
  "links": [
    {
      "base_url": "https://volgenic.com",
      "state": "connected",
      "connected": true,
      "since": "2026-10-26T14:03:07.412Z",
      "last_error": null,
      "last_error_at": null,
      "retry_at": null
    }
  ]
}
```

`state` is `connecting`, `connected`, `waiting` (to retry at `retry_at`), `unauthorized`
(Volgenic refused the token; no more attempts until the link is added again or the gateway
reloads), `no_token` (no token in the secret store) or `stopped`. `since` is when the link
entered that state; `last_error` is the most recent failure and stays after the link
recovers. A link cannot call this endpoint.

---

## Admin: pruning

`POST /v1/admin/events/prune` deletes events below a boundary, given as one of:

```json
{ "before_seq": 4000 }
```

```json
{ "older_than": "2026-06-01T00:00:00Z" }
```

Response `200`:

```json
{ "deleted": 3999, "oldest_seq": 4000 }
```

If a webhook has not yet delivered events below the boundary, the prune is refused with
`409 cursor_behind` and `details.grant_id`. Adding `"force": true` prunes anyway: that
webhook's cursor moves forward so that its next delivery starts at the oldest retained event,
and the gap is recorded in the webhook's `last_error`.

Setting `events_retention_days` in `config.json` makes the gateway run the equivalent of
`older_than` once an hour, without `force`.

An app whose cursor is below the boundary learns of the gap through `410 history_pruned`
([Retention](#retention)).

---

## Rate limits

Limits are per token and per account (per source address for the unauthenticated endpoints)
and generous, since the API is local. They protect Telegram's own limits (history and media
are read from Telegram) and the gateway's database.

| What is limited | Limit |
|---|---|
| All requests, per token | 600 per minute |
| `GET /v1/chats/{chat_id}/messages` | 60 per minute per account |
| `GET /v1/messages/search` | 30 per minute per account |
| `POST /v1/chats/{chat_id}/messages` and every [action](#message-and-chat-actions), together | 20 per minute per account |
| `POST /v1/chats/{chat_id}/read` | 60 per minute per account |
| `GET /v1/media/{media_id}`, uncached | 4 concurrent downloads per token and account |
| `POST /v1/access-requests` | 10 per minute in total |
| `GET /v1/access-requests/{id}` | 1 per 2s per request id |
| WebSocket connections | 4 per token and account |

Exceeding a limit returns `429 rate_limited` with a `Retry-After` header (seconds) and
`details.retry_after`. Every authenticated response carries `X-RateLimit-Limit` and
`X-RateLimit-Remaining` for the per-token budget. The unauthenticated endpoints have no
per-token budget and carry neither header.

---

## Accounts

One gateway process can hold **multiple Telegram accounts** simultaneously. Each account has
an isolated TDLib client, encrypted database, SQLite store, monitored set, grants, event log,
media cache, and rate-limit buckets.

### Account identifiers

- Grammar: `^[a-z][a-z0-9_-]{0,63}$` (lowercase ASCII only, unambiguous from numeric Telegram
  chat IDs).
- Existing single-account installs are migrated automatically with zero data loss and zero
  re-login to `account_id = "default"`.
- Newly created account slots receive `acc_<12 lowercase hex>` (for example `acc_a1b2c3d4e5f6`).
- At most 5 accounts may be pending sign-in at once (`409 too_many_pending_accounts`).
- Signing into the same Telegram user in two slots is rejected with `409 duplicate_account`
  (carrying `details.existing_account_id`), and the duplicate slot is signed out without
  affecting the existing session. QR login passes `other_user_ids` of all already-ready
  accounts to TDLib.

### Account lifecycle endpoints (admin token)

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/v1/accounts` | List all accounts and `primary_account_id` |
| `POST` | `/v1/accounts` | Create a new account slot (`{ "label": "Work" }`) and start its TDLib client (`201`) |
| `GET` | `/v1/accounts/{account_id}` | Summary and full status of one account |
| `PATCH` | `/v1/accounts/{account_id}` | Update `label` (string or `null`) and/or set `"primary": true` |
| `DELETE` | `/v1/accounts/{account_id}` | Sign out, close TDLib, remove `accounts/{account_id}/`, delete its DB key, and promote the next account to primary if needed |

`GET /v1/accounts`:

```json
{
  "primary_account_id": "default",
  "accounts": [
    {
      "id": "default",
      "label": "Personal",
      "is_primary": true,
      "state": "ready",
      "tdlib": { "auth_state": "ready", "connection_state": "ready" },
      "account": { "user_id": "123456789", "display_name": "Ada Lovelace", "username": "ada", "phone_last4": "4567" },
      "chats": 3,
      "chats_read": 3,
      "can_send": true,
      "monitored_chat_count": 3,
      "grant_count": 1,
      "head_seq": 4812,
      "created_at": "2026-09-29T09:00:12.004Z"
    }
  ]
}
```

### Account-scoped routes & backwards compatibility

Every existing `/v1/*` and `/v1/admin/*` route has an identical account-scoped form under
`/v1/accounts/{account_id}/*` and `/v1/accounts/{account_id}/admin/*` (plus
`/v1/accounts/{account_id}/auth/*` as an alias for `/v1/accounts/{account_id}/admin/auth/*`):

- An **app grant token** is bound to a single account. Calling a scoped route for a different
  account answers `401 invalid_token` (or WebSocket close `4401`). Calling an unscoped
  `/v1/*` route automatically resolves to the grant's owning account, even if
  `primary_account_id` changes.
- The **admin token** calling an unscoped `/v1/*` or `/v1/admin/*` route targets
  `primary_account_id` (lazily creating `"default"` if zero accounts exist).
- Events, grants, access requests, webhook deliveries, and status payloads carry an additive
  `account_id` field. `GET /v1/health` adds `accounts_count` and `ready_accounts_count`;
  unscoped `GET /v1/admin/status` adds `primary_account_id` and `accounts`.

---

## Not supported

| Not supported | What happens instead |
|---|---|
| Showing "typing…", joining existing groups or joining or leaving channels, appearing online | Not possible. Marking as read is possible only [on request](#marking-as-read), with `messages:mark_read`. |
| Albums, scheduling, drafts and forum sends | Available through the [account composer](composer.md) for the owner. |
| Editing another person’s message | Only the account’s own messages can be edited. See [Delete](#delete) for received-message permissions. |
| Reaching the API from another machine | The gateway listens on `127.0.0.1` only. An app on another machine receives events through a [webhook](#webhooks); the WebSocket, history and media endpoints are reachable only from the Mac that runs the gateway. The one exception is a Volgenic server the user linked with `tgw link add`: the gateway dials it and carries its requests ([link.md](link.md)). |
| Calling the API from a web page | No CORS headers, and the WebSocket needs an `Authorization` header, which browsers cannot set. |
| Secret chats | They cannot be monitored and never appear. |
| Changing a grant's scopes or chat list in place | The user revokes the grant and the app requests access again. A folder-based grant does follow its folder ([grants.md](grants.md#folder-based-grants)). |
| Expiring or rotating an app token | Tokens do not expire. Access ends when the user revokes the grant. |
| Paid reactions | Not supported. |
| Operating systems other than macOS | The gateway runs on macOS only. Apps can run anywhere a webhook can reach. |

---

## Endpoint index

| Auth | Method | Path | Scope | Purpose |
|---|---|---|---|---|
| none | GET | `/v1/health` | | Is the gateway running, and its Telegram state |
| none | POST | `/v1/access-requests` | | Ask for access |
| none | GET | `/v1/access-requests/{id}` | | Poll for approval |
| app | GET | `/v1/me` | any | The calling token's grant |
| app | GET | `/v1/me/webhook` | any | Webhook state |
| app | PUT | `/v1/me/webhook` | any | Set or replace the webhook URL (new secret) |
| app | DELETE | `/v1/me/webhook` | any | Remove the webhook |
| app | POST | `/v1/me/webhook/resume` | any | Resume a paused webhook |
| app | GET | `/v1/chats` | `chats:read` | Granted chats |
| app | GET | `/v1/chats/{chat_id}` | `chats:read` | One chat |
| app | GET | `/v1/events` | `messages:read`, `chats:read` or `groups:read` | Paged backlog |
| app | GET | `/v1/events/stream` | `messages:read`, `chats:read` or `groups:read` | WebSocket stream |
| app | GET | `/v1/chats/{chat_id}/messages` | `history:read` | History from Telegram (backward paging or `around` context) |
| app | GET | `/v1/messages/search` | `history:read` | Full-text message search (global across visible chats or per chat) |
| app | POST | `/v1/chats/{chat_id}/messages` | `messages:send` | Send text or a file as the user |
| app | POST | `/v1/chats/{chat_id}/forward` | `messages:send` | Forward messages |
| app | PATCH | `/v1/chats/{chat_id}/messages/{message_id}` | `messages:send` | Edit the account's own message |
| app | POST | `/v1/accounts/{account_id}/chats/{chat_id}/deletion/{operation}` | [Deletion permissions](grants.md#deletion-permissions) | [Preview and confirm deletion](#delete) |
| app | PUT, DELETE | `/v1/chats/{chat_id}/messages/{message_id}/reactions` | `messages:send` | Add or remove the account's reaction |
| app | POST | `/v1/chats/{chat_id}/messages/{message_id}/poll` | `messages:send` | Vote in a poll, or take the vote back |
| app | PATCH | `/v1/chats/{chat_id}` | `chats:manage` | Pin, archive or mute a chat |
| app | POST | `/v1/chats/{chat_id}/read` | `messages:mark_read` | Mark the chat read as the user |
| admin | POST | `/v1/accounts/{account_id}/chats/{chat_id}/composer/{action}` | admin | [Account composer v1](composer.md) |
| app | GET | `/v1/accounts/{account_id}/groups/capabilities` | authenticated | Discover [group actions v1](groups.md) |
| app | POST | `/v1/accounts/{account_id}/groups/{action}` | [action-specific](groups.md) | Create, inspect, manage or leave a group |
| app | POST | `/v1/chats` | `chats:manage` | Find a chat by username or phone number |
| app | GET, HEAD | `/v1/media/{media_id}` | `media:read` | File bytes |
| admin | GET, POST | `/v1/accounts` | | List accounts or create a new account slot |
| admin | GET, PATCH, DELETE | `/v1/accounts/{account_id}` | | Inspect, update label/primary, or permanently remove an account |
| admin | GET | `/v1/admin/status` | | Full status (also `/v1/accounts/{account_id}/admin/status`) |
| admin | GET | `/v1/admin/auth` | | Sign-in state (also `/v1/accounts/{account_id}/admin/auth` and `/auth`) |
| admin | POST | `/v1/admin/auth/{qr,phone,code,password,email,email_code,logout}` | | Drive the sign-in (also under `/v1/accounts/{account_id}/admin/auth/*` and `/auth/*`) |
| admin | POST | `/v1/admin/reload` | | Re-read `config.json`; apply a new `api_id` / `api_hash` and the links in place |
| admin | GET | `/v1/admin/links` | | Links to Volgenic and their state |
| admin | GET | `/v1/admin/access-requests` | | Pending requests |
| admin | POST | `/v1/admin/access-requests/{id}/approve` | | Approve, optionally narrowed |
| admin | POST | `/v1/admin/access-requests/{id}/deny` | | Deny |
| admin | GET | `/v1/admin/grants` | | All grants |
| admin | GET | `/v1/admin/grants/{id}` | | One grant with stats |
| admin | DELETE | `/v1/admin/grants/{id}` | | Revoke |
| admin | POST | `/v1/admin/grants/{id}/webhook/resume` | | Resume a paused webhook |
| admin | GET | `/v1/admin/grants/{id}/deliveries` | | Delivery log |
| admin | GET | `/v1/admin/chats` | | Monitored chats, or the whole chat list with `?all=true` |
| admin | GET | `/v1/admin/folders` | | Chat folders |
| admin | GET, PUT | `/v1/admin/monitored-chats` | | The monitored set |
| admin | POST | `/v1/admin/events/prune` | | Delete old events |

Rows marked "app" also accept the admin token, which behaves as a grant with every scope over
every monitored chat. Every app and admin route under `/v1/*` and `/v1/admin/*` (except
`/v1/health`, `/v1/admin/reload`, `/v1/admin/links`, and `/v1/accounts*`) is also mounted under
`/v1/accounts/{account_id}/`.
