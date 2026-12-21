# Account composer v1

[Motley #2783](https://app.motley.io/i/work_item/2783) tracks the personal
composer integration in [AgencyOS PR 3097](https://github.com/jimmydenero/agencyos/pull/3097).

Use the owner token or a linked Motley connection and a monitored chat. Ordinary
app grants cannot read unsent text or change a draft or schedule. The gateway
checks the live Telegram login and chat rights on each call. It never queues a
local job.

`POST /v1/accounts/{account_id}/chats/{chat_id}/composer/{action}`

There is no primary-account shorthand. For example, the command-line equivalent
of a capabilities request is

```sh
tgw composer capabilities '{"login_user_id":"11","topic_id":"42"}' --account selected --chat -1009876543210
```

For small requests the second argument is the complete JSON body. For albums
or private content use `--stdin` to keep the body out of process arguments.
Redirect a JSON document or pipe it to the command and close the stream.

```sh
tgw composer album --stdin --account selected --chat -1009876543210 < album.json
```

The command reads one object up to the HTTP body limit (64 KiB for actions
other than albums). Writes ask for confirmation unless given `--yes`. With
`--stdin` the confirmation comes from the controlling terminal. Without a
terminal the prompt fails closed. The preview shows album metadata and the
SHA-256 digest of each encoded item in place of its base64 contents.

Every body includes the expected Telegram user ID as a
decimal string. Use the same `topic_id` string as the message event for every
operation on a forum topic. Omit it elsewhere. A `reply_to` is the public message
ID string in the same chat and topic.

All successes return HTTP 200 with the following common fields. The example is
the complete response for `capabilities`. The other examples show just the
additional response fields. Check version, action, account, login, chat and
topic before using a result.

```json
{"version":1,"account_id":"selected","login_user_id":"11","chat_id":"-1009876543210","topic_id":"42","action":"capabilities","actions":["list","schedule","update","cancel","draft","save_draft","send","album"]}
```

Only advertise returned actions. Private conversations with other users and
active basic groups and supergroups are eligible. Channels, protected chats,
secret chats, alternate sending identities, paid messages, closed or hidden
topics and implicit forum destinations are excluded. Member permissions
determine what can be sent. Each album item and each schedule change has
additional checks. An empty action list means no supported controls here.

## Motley agent access

Agents use the [registered reads](https://github.com/jimmydenero/agencyos/pull/3097/files#diff-f8e6e419e644bb4cd4dbadf34859d3c526300a1c998cc0325fcd482f930aca98)
and [registered writes](https://github.com/jimmydenero/agencyos/pull/3097/files#diff-dfc9561ec39dc5282fc8f6005f56a562ddd53534a0a9d3b4570f0c6a35a0ec8a)
in AgencyOS. The owner CLI and its confirmation flag grant agents no authority.
The Mac app packages the gateway revision in `apple/app.json` under
`telegram_gateway.commit`. Verify this pin on the same AgencyOS revision as
the registry and its approval tests. The [paired package](https://github.com/jimmydenero/agencyos/blob/333192a0b8d4eabb8406ff20f4cfe3e4d7ab6aae/apple/app.json#L35-L40)
and [integration tests](https://github.com/jimmydenero/agencyos/blob/333192a0b8d4eabb8406ff20f4cfe3e4d7ab6aae/server/test/agencyos/messages/mac_reads_test.exs#L726-L858)
show how these ship together.

| Gateway action | Motley tool | Approval |
| --- | --- | --- |
| `capabilities`, `list`, `draft` | `list_scheduled_messages` with the corresponding `view` | No Ask under existing read access |
| `schedule` | `schedule_unified_message` | Ask |
| `update` | `update_scheduled_message` | Ask |
| `cancel` | `cancel_scheduled_message` | Ask |
| `save_draft` | `save_message_draft` | Ask for replacement or clearing |
| `album`, `send` | `send_personal_telegram_message` | Ask |

AgencyOS checks the signed action session and binds each approval to the
machine, account, login, chat, topic, reply and exact payload, including the
scheduled time or revision when present. Changing the target or content needs
a new approval. See the [agent access and approval tests](https://github.com/jimmydenero/agencyos/pull/3097/files#diff-061dce3c9534f3764f29029a305ec6a70597a6ef303fdc64188a62aa9fb55eb7).

Under [Motley #1132](https://app.motley.io/i/work_item/1132), AgencyOS handles
uploads through `/api/uploads`. Agents supply Drive `file_ids`. AgencyOS must
authorize and resolve each file before handing the album to the local gateway.
Missing or inaccessible files stop the whole request. Only the local transport
uses the inline format below. The gateway accepts no paths, URLs or unresolved
file references in an album. It stages temporary private files for TDLib and
removes them on confirmation. Unconfirmed files can remain until stale upload
cleanup. See the [CLI and router tests](../Tests/GatewayServerTests/ComposerCommandTests.swift)
and [album access tests](../Tests/GatewayServerTests/ComposerRouteTests.swift).

## Native scheduling

Send Unix seconds (UTC). The date must be at least `01:00` ahead of both clocks
and within Telegram's 367-day window. Telegram can send very near dates
immediately. The gateway checks the time just before dispatch and never retries
as an ordinary send. A delay after dispatch is outside gateway control.

`schedule` accepts plain text, an optional reply and optional `silent` boolean.
The following examples use a non-forum chat. Choose a future time when composing.

```json
{"login_user_id":"11","idempotency_key":"a1","text":"Later","send_at":1790000120,"silent":true}
```
```json
{"message":{"id":"opaque","revision":"r1","text":"Later","send_at":1790000120}}
```

`list` reads Telegram's scheduled messages for the destination.

```json
{"login_user_id":"11"}
```
```json
{"messages":[{"id":"opaque","revision":"r1","text":"Later","send_at":1790000120}]}
```

Use the opaque ID and revision unchanged. They are bound to the account,
login, chat and topic. An ID here cannot address a delivered message.
`update` changes only the time and returns the refreshed message.

```json
{"login_user_id":"11","idempotency_key":"a2","id":"opaque","revision":"r1","send_at":1790000240}
```
```json
{"message":{"id":"opaque","revision":"r2","text":"Later","send_at":1790000240}}
```

`cancel` removes the selected scheduled copy.

```json
{"login_user_id":"11","idempotency_key":"a3","id":"opaque","revision":"r2"}
```
```json
{"cancelled_id":"opaque"}
```

Only confirmed, outgoing, one-time text schedules are supported. A list
containing unsupported content in that destination fails explicitly. You can
still update or cancel a known text schedule by ID and revision when other
entries have unsupported content. Manage
forwarded messages, media, repeats and send-when-online in Telegram.

## Cloud drafts

`draft` reads the selected chat or topic. Even an empty draft has a revision.

```json
{"login_user_id":"11","topic_id":"42"}
```
```json
{"draft":{"text":"","revision":"d1"}}
```

`save_draft` replaces the draft. Empty text without a reply clears it.

```json
{"login_user_id":"11","topic_id":"42","idempotency_key":"b1","revision":"d1","text":"Thanks","reply_to":"71"}
```
```json
{"draft":{"text":"Thanks","revision":"d2","reply_to":"71"}}
```

Only plain text with an optional same-destination reply can round-trip.
Formatted, quoted, media and custom preview drafts require Telegram. The
gateway compares revisions against fresh TDLib state and checks the result
after saving. TDLib syncs drafts to Telegram asynchronously. Neither drafts
nor scheduling have a server-side atomic revision check across devices.

## Topic sends and albums

`send` requires an explicit forum topic. Both actions accept `silent` and
`reply_to`. Their results contain confirmed public message IDs in input order.

```json
{"login_user_id":"11","topic_id":"42","idempotency_key":"c1","text":"Thanks","reply_to":"71","silent":true}
```
```json
{"message_ids":["72"]}
```

`album` accepts 2–10 inline photos and videos in one request, with a caption
only on the first. Use the [send media fields and upload body limit](api.md#sending-messages).
The base64 below is abbreviated. A link can have a smaller frame limit.

```json
{"login_user_id":"11","idempotency_key":"c2","media":[{"kind":"photo","file_name":"one.jpg","mime_type":"image/jpeg","data_base64":"...","caption":"Trip"},{"kind":"video","file_name":"two.mp4","mime_type":"video/mp4","data_base64":"..."}]}
```
```json
{"message_ids":["73","74"]}
```

## Retries and failures

For each write use a new `idempotency_key` (1–256 printable ASCII bytes without
spaces) or the HTTP `Idempotency-Key` header. If both are present they must
match. Retry the same operation with identical fields and key. The account
database retains a fingerprint and receipt without text or media. A replay
of an update needs the same revision still in Telegram. Conflicting reuse
returns `409 idempotency_conflict`. A reserved key without a receipt returns
`409 composer_pending`, including after interruption. Check Telegram before
issuing another write.

An album can partially succeed after the 30-second confirmation window.
After `504 send_timeout`, retry the identical request with the **same key**.
The gateway checks for late Telegram confirmations without sending again.
Only a complete set of distinct IDs from one album with the original login,
chat, topic and reply can become a saved receipt. The IDs follow input order.
Missing, failed or inconsistent confirmations leave the key pending.
Recovery requires the running sender's in-memory records (up to 128 timed-out
albums and 1,024 buffered verdicts). After restart or eviction, a pending key
remains reserved. Check Telegram before considering any new send.

Refresh on `409 stale_revision` or `login_changed`. Wait for another write in
the same chat on `409 composer_busy`. Unsupported content returns 422,
forbidden operations 403 and invalid input 400. A refusal, timeout or
unconfirmed result never triggers a different action.
