# Migrations

Applied **by hand in the Supabase SQL editor**, one file at a time, in the
order given by [`apply-order.txt`](apply-order.txt). There is no
`supabase db push` here and no migration history table this repository owns.

Three things to know before running anything:

1. **Apply order is not numeric order.** `0022b` was authored beside `0022` but
   could not be applied until the connect-code flow that replaces the directory
   worked on a device, so it lands after `0025`. The number records authorship;
   `apply-order.txt` records application.
2. **Later files supersede parts of earlier ones.** Re-running an early file
   can revert a later one: `0001` recreates the pre-invite `handle_new_user`,
   and `0014` recreates the push trigger without `0017`'s self-chat guard. Every
   file that is dangerous to re-run says so in its header banner. Read it.
3. **There is no undo.** These run against a live project with real accounts.
   `npm run db:verify` replays the whole folder into a throwaway Postgres
   container; dry-run a new file there before pasting it into the SQL editor.

To add one: write the file, add it to `apply-order.txt`, fold the same change
into [`../schema.sql`](../schema.sql), then run `npm run db:verify`.

## What is live

Everything below is applied to the project named in `.env`, except where the
last column says otherwise. `SETUP.md` is authoritative on that project's
current state; this table is about what each file *does*.

| # | File | Effect |
|---|------|--------|
| 1 | `0001_init.sql` | `profiles`, `friendships`, `messages`, the signup trigger, realtime on messages |
| 2 | `0002_push_subscriptions.sql` | Web Push endpoints — **table dropped by `0028`** |
| 3 | `0003_reactions_replies.sql` | `message_reactions`, `messages.reply_to_id` |
| 4 | `0004_friendships_realtime.sql` | `REPLICA IDENTITY FULL` + publication for friendships |
| 5 | `0005_messages_immutable_participants.sql` | Trigger freezing `user_id` / `receiver_id` — closes an unsolicited-DM vector RLS cannot |
| 6 | `0006_message_receipts.sql` | `message_receipts`, monotonic watermarks, `unread_counts()` |
| 7 | `0007_conversation_list.sql` | First `conversation_list()` — **superseded four times; do not re-run** |
| 8 | `0008_invite_codes.sql` | Invite-gated signup, narrowed profiles SELECT, `search_profiles()` |
| 9 | `0009_rate_limits.sql` | Message and friend-request flood guards |
| 10 | `0010_message_search.sql` | pg_trgm + `search_messages()` — **index and function dropped by `0023`, the extension by `0042`** |
| 11 | `0011_last_seen.sql` | `profiles.last_seen_at`; rebuilds `conversation_list()` |
| 12 | `0012_chat_backgrounds.sql` | Per-conversation background — **table replaced by `0013`** |
| 13 | `0013_chat_backgrounds_per_user.sql` | Backgrounds become per-user; carries the old rows over |
| 14 | `0014_server_side_push.sql` | `message_pushes`, `push_config`, pg_net trigger. Inert until `push_config` has a row |
| 15 | `0015_voice_messages.sql` | `audio` media type + `media_duration_ms` |
| 16 | `0016_friend_nicknames.sql` | Private per-user nicknames |
| 17 | `0017_self_chat.sql` | The conversation with yourself, across five gates at once |
| 18 | `0018_forwarded_messages.sql` | `messages.forwarded`, frozen alongside the participants |
| 19 | `0019_open_signup.sql` | Drops the invite gate and `invite_codes` |
| 20 | `0019a_revoke_trigger_function_execute.sql` | Revokes client EXECUTE on two trigger functions |
| 21 | `0020_identity_keys.sql` | `profiles.public_key` / `signing_key` / `key_updated_at` |
| 22 | `0021_encrypted_bodies.sql` | `messages.ciphertext` / `nonce`; widens `has_body` |
| 23 | `0022_display_name.sql` | `username` → `display_name`; UNIQUE and format constraints dropped |
| 24 | `0023_server_stops_reading_bodies.sql` | **Drops `messages.content` and `search_messages()`.** Irreversible |
| 25 | `0024_encrypted_media.sql` | `media_key_ciphertext` / `media_key_nonce` |
| 26 | `0025_sealed_media_mime.sql` | `chat-media` accepts `application/octet-stream` |
| 27 | `0022b_no_directory.sql` | **Drops `search_profiles()`**; adds `connect_tokens` and the mint/redeem RPCs |
| 28 | `0026_rooms.sql` | Group rooms: sealed room keys, signed messages, `rooms_for_me()` |
| 29 | `0027_transparency.sql` | `public_table_names()`, so the transparency screen can catch itself going stale |
| 30 | `0028_drop_web_push.sql` | Drops `push_subscriptions` |
| 31 | `0029_disappearing.sql` | `conversation_timers`, trigger-stamped `expires_at`, `pg_cron` sweep |
| 32 | `0030_theme_grants.sql` | `theme_grants` + grant/revoke helpers, readable by its owner and writable by nobody |
| 33 | `0031_grant_hygiene.sql` | Re-revokes `conversation_list()` from `anon`; renames `chat_backgrounds_pkey1` |
| 34 | `0032_sealed_exchange.sql` | `sealed_answers` and `messages.sealed_prompt`: answers released only once both exist |
| 35 | `0033_stickers.sql` | `stickers`, and `'sticker'` added to `messages_media_type_check`. The bucket comes from `storage/setup.sql` |
| 36 | `0034_write_guards.sql` | Triggers for what a row-level policy cannot see: a friendship cannot be repointed at a stranger, tombstones are final, `edited_at` is stamped server-side, `DELETE` on `messages` is gone |
| 37 | `0035_push_alerts.sql` | `push_alerts`: one sound per conversation rather than one per message |
| 38 | `0036_room_parity.sql` | Rooms get attachments, replies, reactions, edits, deletes and read state; the file key is sealed under the room key, and `sig_v` widens what the signature covers |
| 39 | `0037_room_push.sql` | Room messages send a push: `room_message_pushes` claims the send, `room_push_alerts` throttles it. **Redeploy `send-push` after this** |
| 40 | `0038_alert_ladder.sql` | One integer column on each alert table: two or three sounds while a conversation is live |
| 41 | `0039_sealed_backgrounds.sql` | Chat backgrounds sealed under the owner's vault key. Pre-existing rows keep null keys and stay plaintext |
| 42 | `0040_profile_bio.sql` | `profiles.bio`, plaintext by decision: there is no key every friend already holds |
| 43 | `0041_sealed_nicknames.sql` | `friend_nicknames.nickname` sealed under the owner's vault key; old rows re-sealed as each device meets them |
| 44 | `0042_token_hygiene.sql` | Drops `connect_tokens.used_by` and the unused `pg_trgm`; spent connect codes now expire away |
| 45 | `0043_table_columns.sql` | `public_table_columns()`, so the transparency screen can check its column lists as well as its table list |
| 46 | `0044_media_thumbnails.sql` | `media_thumb_path` on both message tables: a small sealed copy under the same per-file key, so a thread of photographs stops costing the full-size ones |
| 47 | `0045_receipt_privacy.sql` | Read receipts become a setting each side can decline, and declining hides your own as well |
| 48 | `0046_room_forwarded.sql` | `room_messages.forwarded`, so a message passed on into a group says so |
| 49 | `0047_room_backgrounds.sql` | Group backgrounds, sealed under the setter's vault key like the 1:1 ones |
| 50 | `0048_pinned_messages.sql` | `conversation_pins` and `room_pins`: one message held at the top, stored as a pointer. **Its 1:1 function is broken — see `0049`** |
| 51 | `0049_pin_sender_column.sql` | Repairs `set_conversation_pin()`, which asked `messages` for `room_messages`' `sender_id` column and so failed on every call |
| 52 | `0050_pin_realtime.sql` | Puts the two pin tables in the realtime publication, with `REPLICA IDENTITY FULL` so an unpin reaches the other side. 0048 subscribed to changes it never published |
| 53 | `0051_expiry_sweeps_the_thumbnail.sql` | The expiry sweep deletes an attachment's thumbnail as well as the full-size object |
| 54 | `0052_grant_hygiene.sql` | Narrows the privileges on the oldest tables to what their policies allow |
| 55 | `0053_blocks_and_reports.sql` | `blocks`, enforced on every write into a 1:1 conversation; `reports`, the ticket log for `report-user`. `set_conversation_timer()` now requires a contact. **Deploy `report-user` and redeploy `call-ring` after this** |
| 56 | `0054_expiry_past_the_storage_guard.sql` | `expire_messages()` sets the flag Supabase's storage delete guard requires. Without it every sweep with an attachment to collect rolled back, and expired messages stayed on the server |
| 57 | `0055_consent_and_media_folders.sql` | Friend requests are inserted pending only; room owners add only themselves or unblocked contacts; a message's media must sit in its own conversation's (or room's) folder; `has_answered()` answers only about the caller |
| 58 | `0056_shares_read_answers_peers.sql` | `shares_read()` answers only about someone whose watermark row is addressed to the caller. It was also `/rpc/shares_read`, and told any account who had switched read receipts off |
| 59 | `0057_group_membership.sql` | A group member reads `room_messages` from the moment they joined; `joined_at` and a room message's `created_at` are stamped by the server on insert; `set_room_title()` renames a group and records who did it |
| 60 | `0058_view_once.sql` | `messages.view_once` and `viewed_at`; `consume_view_once()` clears the key and deletes the object on the recipient's one opening. **Not yet applied** |
| 61 | `0059_sealed_reactions.sql` | Reaction emoji sealed like a body (`emoji_ciphertext`/`emoji_nonce`); `emoji` kept for older rows. **Not yet applied** |
| 62 | `0060_sealed_room_titles.sql` | A group's name sealed under the room key; `set_room_title_sealed()`, the no-notice reseal `seal_room_title()`, and `rooms_for_me()` returning the sealed columns. **Not yet applied** |
| 63 | `0061_sealed_profiles.sql` | Name, bio and picture sealed under a per-account profile key; `profile_keys` grants it to connected readers; signup no longer derives a name from the email; avatars bucket takes octet-stream. **Not yet applied; redeploy `send-push` and `call-ring` after it** |
| 64 | `0062_write_integrity.sql` | `created_at` stamped on insert wherever a rate limit counts it; a sealed question cannot be re-sealed; a message's objects are deleted with it (sender's uploads only); a 1:1 participant deletes only their own uploads. **Not yet applied; apply before shipping 1.22.0, which stops deleting attachments from the client** |
| 65 | `0063_ownership_and_topics.sql` | The expiry sweep and view-once opening delete only the sender's own uploads; `has_friendship()` answers only about the caller; a pending request shows its sender to the addressee and nothing the other way (`requested_public_key()` for the one key the sender needs); a new group's attribution columns stamped by the server; `sig_v` 5; presence, typing and group channels admitted by `may_join_topic()` on `realtime.messages`. **Not yet applied; apply before shipping 1.23.1, whose private channels are refused until it is** |
| 66 | `0064_retention.sql` | The expiry sweep also deletes notification alert anchors older than an hour (send-push ignores any older than five minutes) and report records older than a year. **Not yet applied; no app change depends on it** |

## The two files that do not follow the numbering

`0019a` is lexically between `0019` and `0020` on purpose. `0020_identity_keys`
was already written when the revoke was found, and renumbering a file someone
may have already applied is worse than an odd name.

`0022b` is the second half of a migration whose first half (`0022`) was applied
early, while the database still held no accounts to migrate. Its own header
explains why it had to wait.
