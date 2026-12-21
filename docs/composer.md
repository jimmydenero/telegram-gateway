# Account composer v1

[Motley #2783](https://app.motley.io/i/work_item/2783) tracks the personal
composer integration, including agent approvals. The Motley caller authorizes
uploaded files and binds write approval to the login, destination and exact
payload before invoking the gateway. The gateway stages inline album bytes
temporarily for TDLib using the same media format as a single send.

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

The second argument is the complete JSON body. Writes ask for confirmation
unless given `--yes`. Every body includes the expected Telegram user ID as a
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
issuing another write. An album can partially succeed even on timeout.

Refresh on `409 stale_revision` or `login_changed`. Wait for another write in
the same chat on `409 composer_busy`. Unsupported content returns 422,
forbidden operations 403 and invalid input 400. A refusal, timeout or
unconfirmed result never triggers a different action.
