/*
  Nearside — the sweep forgets what nothing reads any more

  Applied after 0063. One function replaced. Safe to re-run. No app change
  depends on it, in either order.

  `expire_messages()`, already run every minute by pg_cron, now also deletes:

  1. `push_alerts` and `room_push_alerts` rows older than an hour. send-push
     treats an anchor older than `ALERT_IDLE_RESET_MS` (five minutes) exactly
     as it treats a missing one: ring, streak one. Past that the row changes no
     decision and records one thing, when this person's phone last rang for
     that person or group, kept for every pair that ever exchanged a message.
     That is a contact log with timestamps, and nothing is lost by not having
     it.

  2. `reports` older than a year. The only reader is the report function's
     daily rate limit, which looks back 24 hours. The complaint itself was
     never stored here; the record of who reported whom no longer outlives any
     use anyone has for it.

  Messages, receipts, `message_pushes` and tombstones are deliberately left
  alone. A deleted message reaches the other person's local copy only when
  their device reads the tombstone, so sweeping tombstones would strand the
  plaintext on a phone that was offline; and the push claim is what stops a
  late retry announcing a message twice.
*/

CREATE OR REPLACE FUNCTION public.expire_messages()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  doomed_paths   text[];
  doomed_senders uuid[];
BEGIN
  -- Both objects per row (0051), each with the account that sent the row: the
  -- delete below takes an object only if that account uploaded it (0063).
  SELECT coalesce(array_agg(path), '{}'), coalesce(array_agg(sender), '{}')
    INTO doomed_paths, doomed_senders
    FROM (
      SELECT unnest(ARRAY[media_path, media_thumb_path]) AS path, user_id AS sender
        FROM public.messages
       WHERE expires_at IS NOT NULL AND expires_at <= now() AND media_path IS NOT NULL
      UNION ALL
      SELECT unnest(ARRAY[media_path, media_thumb_path]), sender_id
        FROM public.room_messages
       WHERE expires_at IS NOT NULL AND expires_at <= now() AND media_path IS NOT NULL
    ) expiring
   -- Null on a voice note and on every row written before 0044.
   WHERE expiring.path IS NOT NULL;

  DELETE FROM public.messages      WHERE expires_at IS NOT NULL AND expires_at <= now();
  DELETE FROM public.room_messages WHERE expires_at IS NOT NULL AND expires_at <= now();

  -- Spent and expired connect codes (0042). Expiry, not tidying: a token past
  -- `expires_at` is one `redeem_connect_code` already refuses, so nothing is
  -- taken away. Used codes are reachable only through this condition, which is
  -- what stops a redeemed code being minted again while it is still live.
  DELETE FROM public.connect_tokens WHERE expires_at < now();

  -- Records that have stopped doing anything (0064). An alert anchor older
  -- than `ALERT_IDLE_RESET_MS` (five minutes, in send-push) rings exactly as a
  -- missing one does, so past an hour all a row still says is when this
  -- person's phone last rang for that one: a who-contacts-whom log, for every
  -- pair that ever spoke. A report is counted against its reporter for a day
  -- and read by nobody after a year.
  DELETE FROM public.push_alerts      WHERE alerted_at < now() - interval '1 hour';
  DELETE FROM public.room_push_alerts WHERE alerted_at < now() - interval '1 hour';
  DELETE FROM public.reports          WHERE created_at < now() - interval '1 year';

  -- Best effort. The rows above held the only copies of these files' keys, so
  -- the bytes are already unopenable; this reclaims the listing.
  --
  -- The flag is what the Storage API sets for itself (0054). Without it the
  -- platform's `protect_delete` trigger raises, and the raise rolls back every
  -- delete above: expired messages stayed on the server, retried every minute.
  -- Transaction-local, so it opens nothing beyond this call.
  --
  -- The sender's uploads only, for the reason `drop_replaced_media()` gives: a
  -- row naming somebody else's file on a short timer was a way to delete it.
  IF array_length(doomed_paths, 1) > 0 THEN
    PERFORM set_config('storage.allow_delete_query', 'true', true);
    DELETE FROM storage.objects o
     USING unnest(doomed_paths, doomed_senders) AS d(path, sender)
     WHERE o.bucket_id = 'chat-media'
       AND o.name = d.path
       AND (o.owner = d.sender OR o.owner_id = d.sender::text);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_messages() FROM PUBLIC, anon, authenticated;
