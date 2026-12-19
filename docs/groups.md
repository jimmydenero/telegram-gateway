# Telegram groups v1

A **basic group** is Telegram's small group with up to 200 other people. A **supergroup**
can have more people, hidden members and individual administrator rights. This version
creates a basic group. It can also manage existing supergroups. It excludes channels,
broadcast groups, channel inboxes, private chats, secret chats and inactive groups.

## Discover before showing controls

Use the gateway account id from `GET /v1/accounts`. All paths below start with
`/v1/accounts/{account_id}/groups/`. There is no fallback to the primary login.

1. Call `GET capabilities`. Check `version: 1` and the individual names in `actions`.
   A missing route, unsupported version or missing name means the control is unavailable.
   The list reflects the token. It never promises access to a particular chat.
2. For an existing chat call `POST getGroup`. Use its narrower `actions`, `can_create_link`
   and member controls. A caller with only management permission cannot list the roster.
3. Show the affected account, chat, person and requested change. For each mutation obtain
   the person's approval, then add `"confirm": "<exact action name>"` and
   `"telegram_user_id": "<id from capabilities>"` to that JSON body. Do not refresh and
   resubmit a stale confirmation under a different identity.

All POSTs accept one JSON object. Telegram identifiers are decimal strings. Each successful
action returns the version, gateway `account_id`, signed-in `telegram_user_id`, `chat_id`
and `outcome`. Use the pair of account and chat ids for one thread. Successful changes
other than creation include `refresh_pending`. If true, refresh details without repeating
the change. [Sample requests and replies](fixtures/groups-v1.json) use fictional data.

## Actions

| POST action | Additional fields | Result |
|---|---|---|
| `createGroup` | `request_id` (UUID), `title`, `user_ids` (0–200 distinct other user ids) | `created`, one monitored `chat`, `members` and `invitation_outcome` |
| `getGroup` | `chat_id`, optional integer `offset` (default 0) and `limit` (1–200, default 50) | `details` including chat, role, rights and a member page |
| `updateGroup` | `chat_id` and one of `title` or `photo_base64` | `updated`. Titles have 1–128 characters. Supply a base64 JPEG up to 20 MiB, or JSON null to remove the photo |
| `inviteMember` | `chat_id` and `user_id` | Direct add without forwarding history. Returns `added`, `failed` or `unknown` and one member outcome |
| `inviteMember` | `chat_id` and `create_link: true` | `link_created` with a private `invite_link` for an admin with invitation rights. One simultaneous member, no expiry. The gateway sends it to nobody |
| `removeMember` | `chat_id`, `user_id` | `removed`. Requests left status. Telegram can temporarily restrict rejoining a supergroup while processing the removal |
| `setMemberRole` | `chat_id`, `user_id`, `role: "admin"` and `rights`, or `role: "member"` without rights | `role_changed` with user and new role |
| `leaveGroup` | `chat_id` | `left`. Only leaves as the current member. Preserves local subscriptions, grants and history. No owner transfer, deletion or dissolution |

Only the admin token can create. Existing groups must be monitored. Apps also need the chat
in their grant and [the corresponding new scope](grants.md#groups). The gateway rechecks
authorization before writing. Telegram can still refuse. Mutations share the sending budget.

## Creation and retries

Generate one UUID per confirmed creation and save it before the first request. Retry a lost
response with the same account, user, ordered invitees, title and UUID. The gateway reserves
the UUID in that account's SQLite store before sending one Telegram creation request.
A confirmed result persists with its subscription, including across daemon restarts.
A replay returns HTTP 200 with `replayed: true`. The first success returns 201. Replaying
does not restore monitoring the owner subsequently removed. If `refresh_pending` is true,
the gateway still monitors the confirmed chat using its cached or requested title.
Retry with that UUID to refresh it. A Telegram flood wait (HTTP 429) leaves the UUID bound
to the same inputs. Retry with that UUID after the `Retry-After` delay. Earlier retries
return the remaining delay without issuing another creation request.

Check `invitation_outcome` separately. It can be `none`, `added`, `partial`, `failed` or
`unknown`. The group exists even when nobody could be added. Each requested user has
`user_id` and `outcome`. Failed rows carry Telegram's `premium_would_allow_invite` and
`premium_required_to_send_messages` hints. Missing or inconsistent failure lists leave
unconfirmed entries unknown. Never create a replacement group to retry an invitation.

HTTP 409 `group_request_conflict` means the UUID was used for different input.
`group_creation_pending` means the request is running or has no recorded verdict.
Telegram has no client-provided creation key. If the process stopped after submission, the
gateway cannot safely infer the result from a title or a new chat event. Check Telegram
before deciding to start a new request. Reservations and receipts last for the account store's
lifetime. No raw Telegram responses, photos or invite links are stored in them.

## Members, rights and reconciliation

Check `is_member` separately from `role`. A departed owner or restricted user can retain a role.
A roster page gives `members_visible`, `members` and `next_offset` (null at the end).
An inaccessible roster or departed login gets no list. With `members_limited: true`,
Telegram hides ordinary people from the listing and shows only admins and bots.
Even without that restriction Telegram may reveal only recent members.
Rows carry a user id and display name or a chat id, a role, applicable group rights,
`can_remove` and `can_change_role`. No private contact fields are included.
Owners cannot leave here. Removal targets ordinary or restricted members. Demote an editable
admin first. A person cannot target themselves with an invitation, removal or role change.

Promote an ordinary member in a basic group only with `rights: ["all"]`. Telegram gives
basic group admins the whole set of applicable privileges. Only the owner promotes or demotes
there. In supergroups supply a nonempty subset of the caller's own rights from
`can_manage_chat`, `can_change_info`, `can_delete_messages`, `can_invite_users`,
`can_restrict_members`, `can_pin_messages`, `can_promote_members`,
`can_manage_video_chats`, `can_manage_topics` and `can_manage_tags`.
Management access is implicit in an admin role. `["all"]` on the owner describes authority,
not a supergroup promotion input. Rights here describe group administration only.

Merge `monitoring.started` and `chat.updated` by account and chat id, including events arriving
before HTTP completion. Invalidate the roster on [group.changed](events.md#groupchanged).
Recheck details after a change and when reopening. Never infer membership from a cached count.
HTTP 400 covers invalid input or `unsupported_group`, 403 covers insufficient access or
`group_forbidden`, 409 `group_account_changed` requires new confirmation, 429 means wait,
502 indicates a Telegram refusal or malformed reply and 503 indicates an unavailable login.
Only creation supports automatic retry with an identical request id.

## tgw

Use the same action names and JSON fields. Supply an exact gateway account id. The command
looks up the signed-in user and asks before changing anything unless given `--yes`.
It supplies the confirmation and user id itself. For `updateGroup` the option
`--photo /path/to/photo.jpg` supplies the JPEG instead of including its bytes in the argument.

```sh
tgw group capabilities --account default
tgw group getGroup '{"chat_id":"-987654321","limit":25}' --account default
tgw group createGroup '{"request_id":"f92dd6fc-bbab-4057-83e2-b2ad0ae5d073","title":"Family","user_ids":["123456789","22"]}' --account default
```
