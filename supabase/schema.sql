/*
  ===========================================================================
  Nearside — the whole schema, as it stands
  ===========================================================================

  What this file is:
    Everything `migrations/` adds up to, in one readable pass. Run it once on
    a fresh Supabase project and you get the database this app talks to, with
    no dead columns and nothing to replay in the right order. It is the answer
    to "what does the server actually hold?" — the question the migration
    folder can only answer by being read end to end.

  What this file is NOT:
    A migration. It creates the current shape directly and knows nothing about
    the shapes that came before, so it must never be run against a database
    that already has data. `migrations/` is the only safe path for the live
    project, and remains the record of what was applied to it.

  It cannot drift:
    `npm run db:verify` builds one database by replaying every migration in
    `migrations/apply-order.txt` and another from this file, then compares the
    two catalogs — tables, columns, constraints, indexes, policies, function
    bodies, triggers, grants, realtime membership and bucket configuration.
    Editing one without the other fails.

  Storage lives in `storage/setup.sql` and is not repeated here. Buckets and
  their policies are the one part of this schema that a second copy would be
  free to contradict, so there is only ever one.

  Reading order below follows the app: who you are, who you are connected to,
  what you send, where it is kept, and what the server is allowed to compute
  over it. Section 0 is the summary of what all of it amounts to.

  ---------------------------------------------------------------------------
  0. The point of the design

  The server stores no message body. `messages` and `room_messages` hold a
  ciphertext, a nonce and metadata; there is no column a plaintext could
  arrive in and no function that reads one. Conversation previews and search
  run against a per-device SQLite mirror (`src/lib/localdb.ts`), which is why
  `conversation_list()` returns a timestamp and a sender and no text.

  Attachments are sealed with a random per-file key before upload. The key
  travels sealed on the message row (`media_key_ciphertext`), so deleting the
  row destroys the only copy of it and the bytes left in Storage become
  unopenable rather than merely unlisted.

  Every table has RLS on. Several tables also have privileges revoked, which
  is a separate gate and deliberately so: `theme_grants` is protected by a
  missing INSERT privilege as much as by a missing policy, because a policy
  added carelessly later should not be enough to open the till.
  ---------------------------------------------------------------------------
*/

-- ===========================================================================
-- 1. Extensions
-- ===========================================================================

-- pg_net issues the push trigger's HTTP call off the inserting transaction.
-- It creates and owns the `net` schema, so there is no WITH SCHEMA clause.
CREATE EXTENSION IF NOT EXISTS pg_net;

-- pgcrypto backs `mint_connect_code()`'s gen_random_bytes(). It is
-- pre-installed on a Supabase project, in the `extensions` schema, which is
-- why the call has always worked and why this line is new (0034). Declared so
-- the dependency is stated by this file rather than assumed of the host.
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

-- ===========================================================================
-- 2. Shared helper
-- ===========================================================================

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- A trigger function is fired by the executor and never called by name, but
-- PostgREST exposes every executable function in `public` at
-- /rest/v1/rpc/<name>. Revoked for surface reduction, not because a call
-- would succeed — Postgres refuses to run a trigger function outside a
-- trigger context.
REVOKE ALL ON FUNCTION public.set_updated_at() FROM PUBLIC, anon, authenticated;

/*
  `created_at` is the server's on every table a rate limit counts (0062).
  Each flood guard counts rows with `created_at > now() - interval`, so a
  client that could date its own inserts to 2000 was never counted. On
  `messages` and `room_messages` it is also what read receipts, the thread's
  order and a group's join boundary compare. Attached BEFORE INSERT beside each
  table below.
*/
CREATE OR REPLACE FUNCTION public.stamp_created_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.created_at := now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.stamp_created_at() FROM PUBLIC, anon, authenticated;

-- ===========================================================================
-- 3. Identity
-- ===========================================================================

/*
  One row per account, created by the signup trigger.

  `display_name` is not unique. A unique handle is a namespace and a namespace
  is enumerable; display names are allowed to collide, and that is what stops
  them being addresses. People are found by connect code (section 4), never by
  name.

  It is bounded and single-line, for the reason `friend_nicknames.nickname` is:
  both are rendered inline in the sidebar and the chat header, and a newline or
  a two-thousand-character name breaks that line for everyone who has connected
  with the person who chose it. The client has always enforced this (32
  characters, trimmed); the CHECKs are for the callers that are not the client.

  `bio` is a short note people write about themselves, shown on the profile card
  behind the chat header's avatar. Plaintext, deliberately (0040): there is no
  key every friend already holds, so sealing it would mean one box of the text
  per friendship, re-sealed on every edit and every new friendship — bought for
  a paragraph that sits beside a display name and an avatar the server reads
  anyway, the avatar being an object in a public bucket. It is listed in the
  readable columns on the transparency screen instead. Multi-line on purpose,
  which is why it has a length CHECK and no control-character one: it renders in
  a block of its own, never inline.

  `public_key` / `signing_key` are the PUBLIC halves of the device identity —
  X25519 for sealing to this user, Ed25519 for verifying room messages from
  them. The seed they derive from never reaches this database and there is no
  column here for it to arrive in. They are nullable because an account can
  exist before its device has finished generating one.

  `key_updated_at` makes a key change observable. A rotated key is a security
  event rather than an edit, and this is what lets a peer notice and force
  re-verification.
*/
CREATE TABLE IF NOT EXISTS public.profiles (
  id             uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  -- Plaintext only until the owner's app seals the profile (0061) and clears
  -- it; `display_name`, `bio` and `avatar_url` are all legacy columns now.
  display_name   text,
  bio            text,
  avatar_url     text,
  last_seen_at   timestamptz,
  public_key     text,
  signing_key    text,
  key_updated_at timestamptz,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now(),

  -- Measured after trimming, so "   " cannot pass as a name and leave a row
  -- that renders blank everywhere it appears.
  CONSTRAINT display_name_length CHECK (char_length(btrim(display_name)) BETWEEN 1 AND 32),
  CONSTRAINT display_name_single_line CHECK (display_name ~ '^[^[:cntrl:]]+$'),

  -- Null when nothing has been written. The CHECK is what keeps "never wrote
  -- one" and "wrote a space" from being different states in the database.
  CONSTRAINT bio_length CHECK (bio IS NULL OR char_length(btrim(bio)) BETWEEN 1 AND 200),

  -- The profile key, sealed under the owner's vault key, and the profile —
  -- name, bio, picture key — sealed under it (0061). See `profile_keys`.
  profile_key_ciphertext text,
  profile_key_nonce      text,
  profile_ciphertext     text,
  profile_nonce          text,
  CONSTRAINT profile_key_pair CHECK ((profile_key_ciphertext IS NULL) = (profile_key_nonce IS NULL)),
  CONSTRAINT profile_sealed_pair CHECK ((profile_ciphertext IS NULL) = (profile_nonce IS NULL)),
  CONSTRAINT profile_sealed_length
    CHECK ((profile_ciphertext IS NULL OR char_length(profile_ciphertext) <= 4096)
           AND (profile_key_ciphertext IS NULL OR char_length(profile_key_ciphertext) <= 256))
);

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

DROP TRIGGER IF EXISTS profiles_set_updated_at ON public.profiles;
CREATE TRIGGER profiles_set_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Declared here, out of section order, because the profiles SELECT policy
-- below reads it and a policy cannot name a table that does not exist yet.
-- Its indexes, policies and rate limit are in section 4 with the rest of it.
CREATE TABLE IF NOT EXISTS public.friendships (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  requester_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  addressee_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status       text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'accepted')),
  created_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (requester_id, addressee_id),
  CONSTRAINT no_self_friend CHECK (requester_id <> addressee_id)
);

/*
  Blocks. Declared here for the same reason as `friendships`: the profiles
  policy below reads it. One row per direction — A blocking B is (A, B), and
  B blocking A back is a second row — so when both have blocked and one of
  them unblocks, the other row still stands and the conversation stays shut.

  The friendship is left in place by a block. It keeps the conversation in
  both lists and the history readable; the gates are on the writes, through
  `is_blocked_pair` (0053). The row is visible to both people: the blocked
  person is told, by design, rather than left retrying into silence.
*/
CREATE TABLE IF NOT EXISTS public.blocks (
  blocker_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  blocked_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (blocker_id, blocked_id),
  CONSTRAINT no_self_block CHECK (blocker_id <> blocked_id)
);

-- The PK leads with blocker_id; this covers the other direction and the FK.
CREATE INDEX IF NOT EXISTS blocks_blocked_idx ON public.blocks (blocked_id);

/*
  Whether either of two people has blocked the other.

  SECURITY INVOKER, deliberately. Every caller in a policy is one of the two
  people, and the SELECT policy below already shows them both directions, so
  no elevated rights are needed — and a definer version would answer the
  question for any two accounts, to anyone who asked.
*/
CREATE OR REPLACE FUNCTION public.is_blocked_pair(a uuid, b uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.blocks bl
    WHERE (bl.blocker_id = a AND bl.blocked_id = b)
       OR (bl.blocker_id = b AND bl.blocked_id = a)
  );
$$;

REVOKE ALL ON FUNCTION public.is_blocked_pair(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_blocked_pair(uuid, uuid) TO authenticated;

ALTER TABLE public.blocks ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "blocks_select_party" ON public.blocks;
CREATE POLICY "blocks_select_party" ON public.blocks
  FOR SELECT TO authenticated
  USING ((select auth.uid()) IN (blocker_id, blocked_id));

DROP POLICY IF EXISTS "blocks_insert_own" ON public.blocks;
CREATE POLICY "blocks_insert_own" ON public.blocks
  FOR INSERT TO authenticated
  WITH CHECK ((select auth.uid()) = blocker_id);

DROP POLICY IF EXISTS "blocks_delete_own" ON public.blocks;
CREATE POLICY "blocks_delete_own" ON public.blocks
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = blocker_id);

-- A block is placed or lifted, never edited.
REVOKE ALL ON public.blocks FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.blocks TO authenticated;

/*
  There is no directory. SELECT reaches yourself, anyone you have an accepted
  friendship with, anyone who has sent you a request — so the request can show
  who sent it — and anyone you have blocked, so Settings can still name them
  after the chat was deleted. A window with no SELECT policy fails closed,
  which is the correct direction to fail.

  Not somebody you have sent a request to (0063). Sending one takes nothing but
  an id, no connect code, so a pending row in that direction let a stranger
  read the target's `last_seen_at`, keys and any profile column still in
  plaintext before the target had said anything at all.

  The single UPDATE policy covers the key columns too: RLS is per row, not per
  column. A second permissive UPDATE policy would be OR'd with this one and
  grant nothing, while adding a second place a future narrowing has to be
  remembered.
*/
DROP POLICY IF EXISTS "profiles_select_connected" ON public.profiles;
CREATE POLICY "profiles_select_connected" ON public.profiles
  FOR SELECT TO authenticated
  USING (
    id = (select auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.friendships f
      -- Asked by me and accepted, or asked of me at any status: the person who
      -- received a request sees who sent it; the sender sees nobody until the
      -- answer is yes.
      WHERE (f.requester_id = (select auth.uid()) AND f.addressee_id = profiles.id
             AND f.status = 'accepted')
         OR (f.addressee_id = (select auth.uid()) AND f.requester_id = profiles.id)
    )
    OR EXISTS (
      SELECT 1 FROM public.blocks bl
      WHERE bl.blocker_id = (select auth.uid()) AND bl.blocked_id = profiles.id
    )
  );

DROP POLICY IF EXISTS "profiles_insert_own" ON public.profiles;
CREATE POLICY "profiles_insert_own" ON public.profiles
  FOR INSERT TO authenticated WITH CHECK ((select auth.uid()) = id);

DROP POLICY IF EXISTS "profiles_update_own" ON public.profiles;
CREATE POLICY "profiles_update_own" ON public.profiles
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = id)
  WITH CHECK ((select auth.uid()) = id);

DROP POLICY IF EXISTS "profiles_delete_own" ON public.profiles;
CREATE POLICY "profiles_delete_own" ON public.profiles
  FOR DELETE TO authenticated USING ((select auth.uid()) = id);

/*
  The one thing a pending request's sender still needs: the addressee's public
  key, to seal their own profile key to them so the request shows who it is
  from. A connect code scanned off a screen carries it already; one typed in by
  hand does not, and the profile row is no longer theirs to read. A public key
  and nothing beside it — no `last_seen_at`, no profile column.
*/
CREATE OR REPLACE FUNCTION public.requested_public_key(peer uuid)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.public_key
    FROM public.profiles p
   WHERE p.id = peer
     AND EXISTS (
       SELECT 1 FROM public.friendships f
        WHERE f.requester_id = (SELECT auth.uid())
          AND f.addressee_id = peer
          AND f.status = 'pending'
     );
$$;

REVOKE ALL ON FUNCTION public.requested_public_key(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.requested_public_key(uuid) TO authenticated;

-- Exactly the verbs there are policies for (0052). A grant wider than the
-- policies beneath it is a second gate that has stopped describing the first.
REVOKE ALL ON public.profiles FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.profiles TO authenticated;

-- ---------------------------------------------------------------------------
-- Profile keys (0061)
-- ---------------------------------------------------------------------------

/*
  Whether `a` and `b` have a friendship row in either direction, at any
  status, as a function so the grant policy below can ask it about somebody
  other than the caller.

  Only when one of the two is the caller (0063). Definer rights and a grant put
  it at /rpc/has_friendship, and it answered for any pair: who is friends with
  whom, to anyone who asked. The grant policy passes the caller as `owner_id`.
*/
CREATE OR REPLACE FUNCTION public.has_friendship(a uuid, b uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT (SELECT auth.uid()) IN (a, b) AND EXISTS (
    SELECT 1 FROM public.friendships f
     WHERE (f.requester_id = a AND f.addressee_id = b)
        OR (f.requester_id = b AND f.addressee_id = a)
  );
$$;

REVOKE ALL ON FUNCTION public.has_friendship(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_friendship(uuid, uuid) TO authenticated;

CREATE TABLE IF NOT EXISTS public.profile_keys (
  owner_id       uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reader_id      uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  key_ciphertext text NOT NULL,
  key_nonce      text NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_id, reader_id),
  CONSTRAINT profile_keys_not_self CHECK (owner_id <> reader_id),
  CONSTRAINT profile_keys_length CHECK (char_length(key_ciphertext) <= 256)
);

-- The reader's side of the primary key, for "every key granted to me".
CREATE INDEX IF NOT EXISTS profile_keys_reader_idx ON public.profile_keys (reader_id);

ALTER TABLE public.profile_keys ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS profile_keys_select_party ON public.profile_keys;
CREATE POLICY profile_keys_select_party ON public.profile_keys
  FOR SELECT TO authenticated
  USING ((select auth.uid()) IN (owner_id, reader_id));

-- Only to somebody who can already read the row the key opens: a grant to a
-- stranger would be a profile handed to someone the server would not show it to.
DROP POLICY IF EXISTS profile_keys_insert_owner ON public.profile_keys;
CREATE POLICY profile_keys_insert_owner ON public.profile_keys
  FOR INSERT TO authenticated
  WITH CHECK (
    (select auth.uid()) = owner_id
    AND public.has_friendship(owner_id, reader_id)
  );

-- Upserted on rotation: the same reader, a new key.
DROP POLICY IF EXISTS profile_keys_update_owner ON public.profile_keys;
CREATE POLICY profile_keys_update_owner ON public.profile_keys
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = owner_id)
  WITH CHECK (
    (select auth.uid()) = owner_id
    AND public.has_friendship(owner_id, reader_id)
  );

DROP POLICY IF EXISTS profile_keys_delete_owner ON public.profile_keys;
CREATE POLICY profile_keys_delete_owner ON public.profile_keys
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = owner_id);

REVOKE ALL ON public.profile_keys FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.profile_keys TO authenticated;

/*
  Signup. Open since 0019 — the invite gate was right for a private chat among
  friends and wrong for a store listing.

  No lower(): a display name is shown as the person typed it. The metadata key
  `username` is still read as a fallback so a client mid-upgrade signs up
  successfully.

  The name is repaired rather than rejected. GoTrue collapses any error raised
  in here to "Database error saving new user" and logs the cause where the
  person signing up cannot see it, so a name that trips a CHECK — or metadata
  carrying no name at all — would reach them as "this app is broken".

  SECURITY DEFINER because it writes public.profiles from a trigger on
  auth.users, and REVOKEd from every client role.
*/
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  proposed text;
BEGIN
  -- Only an app from before 0061 sends a name at signup. The email address is
  -- no longer mined for one: the local part of an address is a name too, and
  -- the server is not to hold one.
  proposed := coalesce(
    NEW.raw_user_meta_data->>'display_name',
    NEW.raw_user_meta_data->>'username',
    ''
  );
  proposed := btrim(left(btrim(regexp_replace(proposed, '[[:cntrl:]]+', ' ', 'g')), 32));

  INSERT INTO public.profiles (id, display_name)
  VALUES (NEW.id, nullif(proposed, ''));
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- ===========================================================================
-- 4. Connections
-- ===========================================================================

-- The table itself is in section 3 — see the note there.

-- Covering index for the addressee_id FK (pending-requests lookup).
CREATE INDEX IF NOT EXISTS friendships_addressee_idx
  ON public.friendships (addressee_id);

/*
  One row per pair, whichever way round it was made.

  The table's `UNIQUE (requester_id, addressee_id)` dedupes an ordered pair,
  and a friendship is not ordered: A→B and B→A are two rows describing one
  relationship, which is what two people who add each other in the same minute
  produce. The client checks for the reverse row first, but check-then-insert
  is not atomic. Two rows is not cosmetic — removing a friend deletes the row
  the client knows about and leaves the other one accepted, so the friendship
  the user just ended still satisfies every policy that gates on it.
  `conversation_list()`'s DISTINCT ON hides the symptom in the sidebar.

  Normalized the same way `conversation_timers` is, as an index rather than a
  CHECK because the columns keep their meaning — who asked and who accepted.
  The ordered UNIQUE stays: it is the only index leading with requester_id, and
  `profiles_select_connected` looks a friendship up by exactly that column for
  every profile row anyone reads.
*/
CREATE UNIQUE INDEX IF NOT EXISTS friendships_unique_pair
  ON public.friendships (least(requester_id, addressee_id), greatest(requester_id, addressee_id));

ALTER TABLE public.friendships ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "friendships_select_own" ON public.friendships;
CREATE POLICY "friendships_select_own" ON public.friendships
  FOR SELECT TO authenticated
  USING ((select auth.uid()) IN (requester_id, addressee_id));

DROP POLICY IF EXISTS "friendships_insert_own" ON public.friendships;
-- A block is not undone by removing the contact and asking again.
--
-- And an insert is a request, never an answer (0055). `status` is a column
-- like any other: inserted as 'accepted' it was a friendship with somebody who
-- had never been asked, and every policy below that gates on one trusted it.
-- Only the addressee turns a request into a friendship, through the UPDATE
-- policy.
CREATE POLICY "friendships_insert_own" ON public.friendships
  FOR INSERT TO authenticated
  WITH CHECK (
    (select auth.uid()) = requester_id
    AND status = 'pending'
    AND NOT public.is_blocked_pair(requester_id, addressee_id)
  );

DROP POLICY IF EXISTS "friendships_update_addressee" ON public.friendships;
CREATE POLICY "friendships_update_addressee" ON public.friendships
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = addressee_id)
  WITH CHECK (
    (select auth.uid()) = addressee_id
    AND NOT public.is_blocked_pair(requester_id, addressee_id)
  );

DROP POLICY IF EXISTS "friendships_delete_own" ON public.friendships;
CREATE POLICY "friendships_delete_own" ON public.friendships
  FOR DELETE TO authenticated
  USING ((select auth.uid()) IN (requester_id, addressee_id));

REVOKE ALL ON public.friendships FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.friendships TO authenticated;

/*
  `friendships_update_addressee` is checked before and after the write, so the
  addressee stays the addressee — and `requester_id` is left free, because a
  policy sees one row at a time and cannot compare the new version with the
  old. That was a hole the size of the whole trust boundary: be the addressee
  of a row you control (have a second account of your own send you a request),
  point `requester_id` at someone else, set 'accepted', and the policy re-checks
  the one thing that did not change. The result is an accepted friendship with
  a person who was never asked, which is what `messages_insert_sender` and
  `profiles_select_connected` both read.

  So the pair is frozen here, exactly as `messages_prevent_reassign` freezes
  its own. `created_at` goes with them: the rate limit counts rows by it, and a
  row that can be back-dated is a row that can be moved out of the window it
  was counted in.
*/
CREATE OR REPLACE FUNCTION public.friendships_prevent_reassign()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.requester_id IS DISTINCT FROM OLD.requester_id
     OR NEW.addressee_id IS DISTINCT FROM OLD.addressee_id THEN
    RAISE EXCEPTION 'friendships.requester_id and friendships.addressee_id are immutable';
  END IF;
  IF NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'friendships.created_at is immutable';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.friendships_prevent_reassign() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS friendships_prevent_reassign ON public.friendships;
CREATE TRIGGER friendships_prevent_reassign
  BEFORE UPDATE ON public.friendships
  FOR EACH ROW EXECUTE FUNCTION public.friendships_prevent_reassign();

/*
  A runaway guard, not an anti-abuse perimeter. A looping client or a buggy
  retry must not be able to fill the table. Twenty outbound requests an hour
  is far above anything a person does by hand.
*/
CREATE OR REPLACE FUNCTION public.enforce_friendship_rate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  recent int;
BEGIN
  SELECT count(*) INTO recent
  FROM public.friendships f
  WHERE f.requester_id = NEW.requester_id
    AND f.created_at > now() - interval '1 hour';

  IF recent >= 20 THEN
    RAISE EXCEPTION 'rate_limited_requests';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_friendship_rate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS friendships_rate_limit ON public.friendships;
CREATE TRIGGER friendships_rate_limit
  BEFORE INSERT ON public.friendships
  FOR EACH ROW EXECUTE FUNCTION public.enforce_friendship_rate();

-- What the count above reads, so it cannot be dated out of the window (0062).
DROP TRIGGER IF EXISTS friendships_stamp_created ON public.friendships;
CREATE TRIGGER friendships_stamp_created
  BEFORE INSERT ON public.friendships
  FOR EACH ROW EXECUTE FUNCTION public.stamp_created_at();

/*
  Connect codes — how two people find each other now that there is no
  directory. Short-lived, single-use, and reachable only through the two
  functions below.

  No RLS policy at all, on purpose: a client that could read this table could
  enumerate live codes. RLS with no policy fails closed, and the definer
  functions run as the owner, so they are unaffected.
*/
CREATE TABLE IF NOT EXISTS public.connect_tokens (
  code       text PRIMARY KEY,
  user_id    uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  expires_at timestamptz NOT NULL,
  -- Single-use is `used_at IS NULL` and nothing more. There was a `used_by`
  -- beside it until 0042: written on every redemption, read by nothing, and
  -- therefore a timestamped list of who added whom, kept for whoever
  -- eventually asked. `friendships` records the connection; the minute it
  -- happened is not needed to do so.
  used_at    timestamptz
);

ALTER TABLE public.connect_tokens ENABLE ROW LEVEL SECURITY;

-- No policy and no grant (0052). The two definer functions below are the only
-- way in, and they are unaffected by either.
REVOKE ALL ON public.connect_tokens FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mint_connect_code()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- Crockford-style: no O, no I, no L, no U, no 0/1. These codes are read
  -- aloud down a phone line and typed by hand, so the alphabet is chosen for
  -- the ear and the thumb, not for density. 30^8 is ~6.5e11 -- ample for a
  -- token that dies in ten minutes.
  alphabet CONSTANT text := '23456789ABCDEFGHJKMNPQRSTVWXYZ';
  new_code text;
  raw      bytea;
  attempt  int := 0;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;

  DELETE FROM public.connect_tokens WHERE user_id = auth.uid() AND used_at IS NULL;

  -- Retry on the astronomically unlikely primary-key collision rather than
  -- letting it surface as a raw 23505 to someone trying to add a friend.
  LOOP
    -- gen_random_bytes, not random(): random() is a session-seeded PRNG, and a
    -- predictable connect code is an invitation an attacker can redeem before
    -- its owner does. The modulo bias across 30 symbols is a fraction of a bit
    -- and irrelevant for a single-use token with a ten-minute life.
    -- Schema-qualified: pgcrypto is installed in `extensions` on this project,
    -- and SET search_path = '' means an unqualified call does not resolve.
    raw := extensions.gen_random_bytes(8);
    new_code := '';
    FOR i IN 0..7 LOOP
      new_code := new_code || substr(alphabet, 1 + (get_byte(raw, i) % length(alphabet)), 1);
    END LOOP;

    BEGIN
      INSERT INTO public.connect_tokens (code, user_id, expires_at)
      VALUES (new_code, auth.uid(), now() + interval '10 minutes');
      RETURN new_code;
    EXCEPTION WHEN unique_violation THEN
      attempt := attempt + 1;
      IF attempt >= 5 THEN RAISE EXCEPTION 'code_mint_failed'; END IF;
    END;
  END LOOP;
END;
$$;

-- Marks the token spent and returns its owner in one statement, so two people
-- cannot redeem the same code.
CREATE OR REPLACE FUNCTION public.redeem_connect_code(code text)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  owner uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'not_authenticated'; END IF;
  UPDATE public.connect_tokens t
     SET used_at = now()
   WHERE t.code = upper(redeem_connect_code.code)
     AND t.used_at IS NULL
     AND t.expires_at > now()
     AND t.user_id <> auth.uid()
  RETURNING t.user_id INTO owner;

  IF owner IS NULL THEN RAISE EXCEPTION 'code_invalid'; END IF;
  RETURN owner;
END;
$$;

REVOKE ALL ON FUNCTION public.mint_connect_code() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.redeem_connect_code(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mint_connect_code() TO authenticated;
GRANT EXECUTE ON FUNCTION public.redeem_connect_code(text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 4a. Reports
-- ---------------------------------------------------------------------------

/*
  The ticket log for `report-user`, and nothing else. The complaint and the
  quoted messages go out by email; they are never written here, so this
  database still holds no message body anywhere. What is kept is who reported
  whom and when — enough to see a pattern against one account and to rate-limit
  the function. No policy and no client grant: only the service role reads or
  writes it.
*/
CREATE TABLE IF NOT EXISTS public.reports (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reporter_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reported_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT no_self_report CHECK (reporter_id <> reported_id)
);

CREATE INDEX IF NOT EXISTS reports_reporter_time ON public.reports (reporter_id, created_at);
CREATE INDEX IF NOT EXISTS reports_reported_idx  ON public.reports (reported_id);

ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.reports FROM PUBLIC, anon, authenticated;

-- ===========================================================================
-- 5. Messages
-- ===========================================================================

/*
  One row per 1:1 message. There is no `content` column and no way to add one
  without this file saying so.

  `ciphertext` / `nonce` — a secretbox (self-chat, under the device's vault
  key) or a box (to the peer's published public_key). Opaque to the database
  and to anyone holding a database credential. The authentication tag is
  inside the ciphertext, so a row edited in the database fails to open on the
  device rather than decrypting to something chosen by whoever edited it.

  `media_key_ciphertext` / `media_key_nonce` — the attachment's per-file key,
  sealed to the recipient. Sealing a 32-byte key is cheap; sealing a 50 MB
  video per recipient is not, which is why the file itself gets one random key
  and a secretbox.

  `forwarded` is a flag and deliberately not a pointer. A `forwarded_from_id`
  would name a message in a conversation the new recipient is not part of, and
  a `forwarded_from_user` would tell them who the sender was talking to — a
  disclosure neither of those people agreed to.

  `expires_at` is stamped by trigger from the conversation's timer and never
  trusted from the client (section 8).

  The self-chat is an ordinary row with `user_id = receiver_id`. No friendship
  backs it — `no_self_friend` forbids one — so the self case is named
  explicitly in each policy that gates on it, rather than by inventing a
  friendship row that every "people you can talk to" query would then have to
  exclude.
*/
CREATE TABLE IF NOT EXISTS public.messages (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id              uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  receiver_id          uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reply_to_id          uuid REFERENCES public.messages(id) ON DELETE SET NULL,
  ciphertext           text,
  nonce                text,
  media_path           text,
  media_type           text,
  media_duration_ms    integer,
  media_key_ciphertext text,
  media_key_nonce      text,

  -- A small sealed copy of the attachment — the same picture at a 360px long
  -- edge, or one frame of the video — under the SAME per-file key as the
  -- object above. It is what the bubble in the thread draws, so scrolling a
  -- conversation of photographs stops costing the full-size ones. Null on
  -- every row written before 0044, and null still means "draw the full
  -- object"; there is nothing to backfill.
  media_thumb_path     text,
  forwarded            boolean NOT NULL DEFAULT false,
  -- This row is a sealed exchange's question (section 5c). Immutable in both
  -- directions: a row flipped into a prompt after the fact, or out of one,
  -- would change what the answers beneath it were answering.
  sealed_prompt        boolean NOT NULL DEFAULT false,
  -- View-once (0058): shown once by the recipient's app, then the key is
  -- cleared and the object deleted by consume_view_once(). Frozen after
  -- insert; `viewed_at` is written by that function and nothing else.
  view_once            boolean NOT NULL DEFAULT false,
  viewed_at            timestamptz,
  edited_at            timestamptz,
  deleted_at           timestamptz,
  expires_at           timestamptz,
  created_at           timestamptz NOT NULL DEFAULT now(),

  -- 'sticker' is a rendering hint and nothing else: it draws without a bubble,
  -- without a caption box and at a fixed size, which the client cannot infer
  -- from an image row. The row itself is an ordinary sealed attachment — see
  -- section 5d for why a sticker deliberately does not get a cheaper path.
  CONSTRAINT messages_media_type_check CHECK (media_type IN ('image', 'video', 'audio', 'sticker')),

  -- A row must carry something. Tombstones are exempt and must be:
  -- deleteMessage strips the body, the ciphertext and the media path, and
  -- having nothing left is the entire point of a deletion.
  CONSTRAINT has_body CHECK (deleted_at IS NOT NULL
                          OR ciphertext IS NOT NULL
                          OR media_path IS NOT NULL),

  -- Half of a sealed pair is unopenable — a state no code path intends and
  -- every reader would otherwise have to defend against.
  CONSTRAINT sealed_pair    CHECK ((ciphertext IS NULL) = (nonce IS NULL)),
  CONSTRAINT media_pair     CHECK ((media_path IS NULL) = (media_type IS NULL)),
  CONSTRAINT media_key_pair CHECK ((media_key_ciphertext IS NULL) = (media_key_nonce IS NULL)),

  -- A thumbnail of nothing is a dangling object: the bucket would hold bytes
  -- no attachment points at, and the trim that collects them walks media_path.
  CONSTRAINT media_thumb_needs_media
    CHECK (media_thumb_path IS NULL OR media_path IS NOT NULL),
  CONSTRAINT media_thumb_path_length
    CHECK (media_thumb_path IS NULL OR char_length(media_thumb_path) BETWEEN 1 AND 512),

  -- Only a voice note carries a duration, and only one inside the recording
  -- cap. Bound matches MAX_VOICE_MS in src/lib/audio.ts: the client refuses to
  -- record past it, and this refuses to store past it.
  CONSTRAINT media_duration_range CHECK (
    media_duration_ms IS NULL
    OR (media_type = 'audio' AND media_duration_ms > 0 AND media_duration_ms <= 120000)
  ),

  -- A question is text and only text. The file key rides in the row, so an
  -- attachment would open the moment the prompt did — a prompt that reveals
  -- half of itself early is worse than no prompt. The self-chat is excluded
  -- for the obvious reason: an exchange with yourself withholds nothing.
  -- A tombstone is exempt (0062): withdrawing a question is the ordinary
  -- delete, which strips the body, and without this every cancel was refused.
  CONSTRAINT sealed_prompt_shape CHECK (
    NOT sealed_prompt
    OR deleted_at IS NOT NULL
    OR (ciphertext IS NOT NULL AND media_path IS NULL AND user_id <> receiver_id)
  ),

  -- What a view-once row may be (0058): a picture or a video, with no
  -- thumbnail to outlive the deletion, no caption to keep, never forwarded,
  -- never a prompt, never the self-chat. A tombstone is exempt.
  CONSTRAINT view_once_shape CHECK (
    NOT view_once
    OR deleted_at IS NOT NULL
    OR (media_type IN ('image', 'video')
        AND media_thumb_path IS NULL
        AND ciphertext IS NULL
        AND NOT forwarded
        AND NOT sealed_prompt
        AND user_id <> receiver_id)
  ),
  CONSTRAINT viewed_needs_view_once CHECK (viewed_at IS NULL OR view_once),

  -- A row names objects in its own conversation's folder and nowhere else
  -- (0055). `expire_messages()` deletes what an expiring row names, as the
  -- owner, so a path that was only the client's word let a self-note on a
  -- short timer delete any object whose name was known — a group's included.
  -- The folder is the sorted pair, `mediaPath` in src/lib/conversation.ts.
  CONSTRAINT messages_media_in_conversation CHECK (
    (media_path IS NULL
      OR split_part(media_path, '/', 1)
         = least(user_id, receiver_id)::text || '_' || greatest(user_id, receiver_id)::text)
    AND (media_thumb_path IS NULL
      OR split_part(media_thumb_path, '/', 1)
         = least(user_id, receiver_id)::text || '_' || greatest(user_id, receiver_id)::text)
  )
);

CREATE INDEX IF NOT EXISTS messages_conversation_idx
  ON public.messages (user_id, receiver_id, created_at);
CREATE INDEX IF NOT EXISTS messages_conversation_rev_idx
  ON public.messages (receiver_id, user_id, created_at);
CREATE INDEX IF NOT EXISTS messages_reply_to_idx
  ON public.messages (reply_to_id);

-- Partial: the overwhelming majority of rows never expire, and a full index on
-- a mostly-null column costs writes to answer a question about a minority.
CREATE INDEX IF NOT EXISTS messages_expiring
  ON public.messages (expires_at) WHERE expires_at IS NOT NULL;

ALTER TABLE public.messages ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "messages_select_participant" ON public.messages;
CREATE POLICY "messages_select_participant" ON public.messages
  FOR SELECT TO authenticated
  USING ((select auth.uid()) IN (user_id, receiver_id));

-- The self branch widens *who you may address* by exactly one person —
-- yourself — and cannot reach anyone else: `receiver_id = user_id` and
-- `user_id = auth.uid()` together leave one possible receiver.
DROP POLICY IF EXISTS "messages_insert_sender" ON public.messages;
CREATE POLICY "messages_insert_sender" ON public.messages
  FOR INSERT TO authenticated
  WITH CHECK (
    (select auth.uid()) = user_id
    AND receiver_id IS NOT NULL
    AND (
      -- The self-chat. No friendship exists or can exist for this pair.
      receiver_id = user_id
      OR (
        EXISTS (
          SELECT 1 FROM public.friendships f
          WHERE f.status = 'accepted'
            AND (
              (f.requester_id = (select auth.uid()) AND f.addressee_id = receiver_id)
              OR (f.requester_id = receiver_id AND f.addressee_id = (select auth.uid()))
            )
        )
        AND NOT public.is_blocked_pair((select auth.uid()), receiver_id)
      )
    )
  );

-- An edit is a new body in front of the other person, so it is refused while
-- either side has blocked (0053); a tombstone is not, and stays allowed.
DROP POLICY IF EXISTS "messages_update_sender" ON public.messages;
CREATE POLICY "messages_update_sender" ON public.messages
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK (
    (select auth.uid()) = user_id
    AND (deleted_at IS NOT NULL OR NOT public.is_blocked_pair(user_id, receiver_id))
  );

/*
  No DELETE policy, and no DELETE privilege either.

  Deleting a message is a tombstone (`tombstonePatch` in lib/conversation.ts),
  which lands as an UPDATE: the row keeps its place in the thread and loses
  everything that was in it. A client that could remove the row outright would
  be doing something different — the transparency screen lists rows keyed to
  you, receipts and reactions cascade off them, and the attachment in Storage
  would be orphaned, since only `expire_messages()` deletes objects and only
  for rows it expires.

  Revoked as a privilege as well as absent as a policy, on the same reasoning
  as `theme_grants`. The two paths that legitimately remove rows are
  unaffected: `expire_messages()` runs as the owner, and account deletion
  cascades from auth.users under the service role.
*/
DROP POLICY IF EXISTS "messages_delete_sender" ON public.messages;
-- DELETE is absent from the GRANT below and that absence is the revocation
-- (0052 replaced 0034's narrower `REVOKE DELETE` with the absolute form).
REVOKE ALL ON public.messages FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.messages TO authenticated;

/*
  An RLS policy cannot compare the NEW row against the OLD one, so the UPDATE
  policy above can only check who is writing — not what they are changing.
  Without this trigger a sender could edit an existing message and repoint
  `receiver_id` at an arbitrary user, delivering an unsolicited DM that
  bypasses the friendship gate entirely. It is also what keeps a self-note from
  later being repointed at a stranger.

  `forwarded` is frozen alongside them: provenance that can be edited
  afterwards is not provenance. `sealed_prompt` too — see section 5c — and
  `reply_to_id`, which is the same kind of claim: a reply that can be repointed
  later makes the quoted message something the sender gets to revisit, in a
  thread the other person has already read.
*/
CREATE OR REPLACE FUNCTION public.messages_prevent_reassign()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.receiver_id IS DISTINCT FROM OLD.receiver_id THEN
    RAISE EXCEPTION 'messages.user_id and messages.receiver_id are immutable';
  END IF;
  IF NEW.forwarded IS DISTINCT FROM OLD.forwarded THEN
    RAISE EXCEPTION 'messages.forwarded is immutable';
  END IF;
  IF NEW.sealed_prompt IS DISTINCT FROM OLD.sealed_prompt THEN
    RAISE EXCEPTION 'messages.sealed_prompt is immutable';
  END IF;
  -- The answers beneath a question answer the text it had. Withdrawing it is a
  -- tombstone, and stays allowed.
  IF OLD.sealed_prompt
     AND NEW.deleted_at IS NULL
     AND (NEW.ciphertext IS DISTINCT FROM OLD.ciphertext
          OR NEW.nonce IS DISTINCT FROM OLD.nonce) THEN
    RAISE EXCEPTION 'a sealed question cannot be edited';
  END IF;
  IF NEW.reply_to_id IS DISTINCT FROM OLD.reply_to_id THEN
    RAISE EXCEPTION 'messages.reply_to_id is immutable';
  END IF;
  IF NEW.view_once IS DISTINCT FROM OLD.view_once THEN
    RAISE EXCEPTION 'messages.view_once is immutable';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.messages_prevent_reassign() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS messages_prevent_reassign ON public.messages;
CREATE TRIGGER messages_prevent_reassign
  BEFORE UPDATE ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.messages_prevent_reassign();

/*
  The body, and the three timestamps the server owns.

  A tombstone is only worth something if it is final. `messages_update_sender`
  and `has_body` between them would let a sender clear `deleted_at` and write a
  fresh ciphertext in one statement: the message the recipient watched turn
  into "deleted" comes back saying something else, with nothing on the row to
  show it ever went away. Re-writing the same tombstone stays legal — delete is
  retried on a lost response and pressed twice by people.

  `edited_at` is the mirror image: nothing required it to be stamped, so a
  re-sealed body with a null marker read to the recipient as the original text.
  It is assigned here rather than checked, which makes what the client sends
  irrelevant — the same move `stamp_message_expiry` makes for `expires_at`. The
  media trim in useMediaSend replaces a body with a "media removed" placeholder
  and so marks those rows edited, which is what happened to them.

  `expires_at` and `created_at` are frozen for the reason the server stamps
  them at all. A disappearing message whose sender can null its expiry
  afterwards does not disappear, and `created_at` is what every read-receipt
  watermark is compared against.
*/
CREATE OR REPLACE FUNCTION public.messages_body_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.deleted_at IS NOT NULL THEN
    IF NEW.deleted_at IS NULL THEN
      RAISE EXCEPTION 'a deleted message cannot be restored';
    END IF;
    IF NEW.ciphertext IS NOT NULL
       OR NEW.media_path IS NOT NULL
       OR NEW.media_thumb_path IS NOT NULL THEN
      RAISE EXCEPTION 'a deleted message cannot be given a new body';
    END IF;
  END IF;

  IF NEW.deleted_at IS NULL
     AND (NEW.ciphertext IS DISTINCT FROM OLD.ciphertext
          OR NEW.media_path IS DISTINCT FROM OLD.media_path
          OR NEW.media_thumb_path IS DISTINCT FROM OLD.media_thumb_path) THEN
    NEW.edited_at := now();
  END IF;

  -- Opened is final, and only consume_view_once() may say so. It sets the
  -- flag below for its own transaction; any other write keeps the old value,
  -- and an opened row cannot be handed a key or an object again.
  IF current_setting('nearside.consume_view_once', true) IS DISTINCT FROM 'on' THEN
    NEW.viewed_at := OLD.viewed_at;
  END IF;
  IF OLD.viewed_at IS NOT NULL
     AND NEW.deleted_at IS NULL
     AND (NEW.media_key_ciphertext IS NOT NULL
          OR NEW.media_path IS DISTINCT FROM OLD.media_path) THEN
    RAISE EXCEPTION 'an opened view-once message cannot be given a new attachment';
  END IF;

  NEW.expires_at := OLD.expires_at;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.messages_body_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS messages_body_guard ON public.messages;
CREATE TRIGGER messages_body_guard
  BEFORE UPDATE ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.messages_body_guard();

/*
  The one opening. Idempotent: a second call, a call for a message that is
  not view-once, or a call from anybody but the recipient changes nothing and
  says nothing — the viewer calls it on close, and a retry after a lost
  response must not raise.
*/
CREATE OR REPLACE FUNCTION public.consume_view_once(target uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  path   text;
  sender uuid;
BEGIN
  SELECT m.media_path, m.user_id INTO path, sender
    FROM public.messages m
   WHERE m.id = target
     AND m.receiver_id = (SELECT auth.uid())
     AND m.view_once
     AND m.viewed_at IS NULL
     AND m.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  PERFORM set_config('nearside.consume_view_once', 'on', true);
  UPDATE public.messages
     SET viewed_at = now(),
         media_key_ciphertext = NULL,
         media_key_nonce = NULL
   WHERE id = target;
  PERFORM set_config('nearside.consume_view_once', 'off', true);

  -- The key is gone from the row above, so the bytes are already unopenable;
  -- this takes them off the server too. Same flag as expire_messages() (0054),
  -- and the same rule (0063): only an object the sender uploaded, or a
  -- view-once naming the recipient's own photo deleted it when they opened it.
  IF path IS NOT NULL THEN
    PERFORM set_config('storage.allow_delete_query', 'true', true);
    DELETE FROM storage.objects o
     WHERE o.bucket_id = 'chat-media'
       AND o.name = path
       AND (o.owner = sender OR o.owner_id = sender::text);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.consume_view_once(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.consume_view_once(uuid) TO authenticated;

-- Sixty a minute is far above human speed; a person typing fast sends perhaps
-- twenty. This stops a loop, not a spammer.
CREATE OR REPLACE FUNCTION public.enforce_message_rate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  recent int;
BEGIN
  SELECT count(*) INTO recent
  FROM public.messages m
  WHERE m.user_id = NEW.user_id
    AND m.created_at > now() - interval '1 minute';

  IF recent >= 60 THEN
    RAISE EXCEPTION 'rate_limited_messages';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_message_rate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS messages_rate_limit ON public.messages;
CREATE TRIGGER messages_rate_limit
  BEFORE INSERT ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.enforce_message_rate();

-- The count above, read receipts and the thread's order all compare this
-- column, and the body guard freezes it on UPDATE; this is the INSERT half
-- (0062).
DROP TRIGGER IF EXISTS messages_stamp_created ON public.messages;
CREATE TRIGGER messages_stamp_created
  BEFORE INSERT ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.stamp_created_at();

-- ---------------------------------------------------------------------------
-- 5a. Reactions
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.message_reactions (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  message_id uuid NOT NULL REFERENCES public.messages(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  -- Plaintext only on rows from before 0059; sealed into the two columns
  -- below since, with the same keys a message body uses.
  emoji      text,
  created_at timestamptz NOT NULL DEFAULT now(),
  emoji_ciphertext text,
  emoji_nonce      text,
  UNIQUE (message_id, user_id, emoji),
  CONSTRAINT emoji_length CHECK (char_length(emoji) <= 32),
  CONSTRAINT reaction_sealed_pair CHECK ((emoji_ciphertext IS NULL) = (emoji_nonce IS NULL)),
  CONSTRAINT reaction_has_emoji CHECK (emoji IS NOT NULL OR (emoji_ciphertext IS NOT NULL
                                                            AND char_length(emoji_ciphertext) <= 256))
);

CREATE INDEX IF NOT EXISTS message_reactions_message_idx
  ON public.message_reactions (message_id);

-- Covers the user_id FK and the rate limit's count below, which without it is
-- a sequential scan on every insert that gets slower as the table grows.
CREATE INDEX IF NOT EXISTS message_reactions_user_time
  ON public.message_reactions (user_id, created_at);

ALTER TABLE public.message_reactions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "reactions_select_participant" ON public.message_reactions;
CREATE POLICY "reactions_select_participant" ON public.message_reactions
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.id = message_id
        AND (select auth.uid()) IN (m.user_id, m.receiver_id)
    )
  );

DROP POLICY IF EXISTS "reactions_insert_own" ON public.message_reactions;
CREATE POLICY "reactions_insert_own" ON public.message_reactions
  FOR INSERT TO authenticated
  WITH CHECK (
    (select auth.uid()) = user_id
    AND EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.id = message_id
        AND (select auth.uid()) IN (m.user_id, m.receiver_id)
        AND NOT public.is_blocked_pair(m.user_id, m.receiver_id)
    )
  );

DROP POLICY IF EXISTS "reactions_delete_own" ON public.message_reactions;
CREATE POLICY "reactions_delete_own" ON public.message_reactions
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = user_id);

-- A reaction is added or taken back, never edited: there has never been an
-- UPDATE policy for one, so there is no UPDATE grant either.
REVOKE ALL ON public.message_reactions FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.message_reactions TO authenticated;

-- The same runaway guard `messages` has. A reaction is a tap, and sixty a
-- minute is well past the pace of one; the UNIQUE above bounds repeats of a
-- single emoji but not a loop cycling through different ones.
CREATE OR REPLACE FUNCTION public.enforce_reaction_rate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  recent int;
BEGIN
  SELECT count(*) INTO recent
  FROM public.message_reactions r
  WHERE r.user_id = NEW.user_id
    AND r.created_at > now() - interval '1 minute';

  IF recent >= 60 THEN
    RAISE EXCEPTION 'rate_limited_reactions';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_reaction_rate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS message_reactions_rate_limit ON public.message_reactions;
CREATE TRIGGER message_reactions_rate_limit
  BEFORE INSERT ON public.message_reactions
  FOR EACH ROW EXECUTE FUNCTION public.enforce_reaction_rate();

DROP TRIGGER IF EXISTS message_reactions_stamp_created ON public.message_reactions;
CREATE TRIGGER message_reactions_stamp_created
  BEFORE INSERT ON public.message_reactions
  FOR EACH ROW EXECUTE FUNCTION public.stamp_created_at();

-- ---------------------------------------------------------------------------
-- 5b. Delivery and read receipts
-- ---------------------------------------------------------------------------

/*
  Two monotonic watermarks per direction. A row is owned by `user_id` — the
  person RECEIVING from `peer_id`. `delivered_at` means every message peer_id
  sent me at or before this instant reached one of my devices; `read_at` means
  I looked at them. Both are compared against messages.created_at, which is
  stamped by the server clock, so clients must only ever write timestamps they
  read off a message row — never their own Date.now().

  SELECT is deliberately wider than the owner: the peer has to read my
  watermarks to draw ticks on their own sent messages. That exposes two
  timestamps about someone you already chat with. INSERT and UPDATE stay
  owner-only, so nobody can forge a receipt claiming you read something.
*/
/*
  Whether this account lets the people it talks to see its read watermarks.

  One row per account, written when the setting changes and never on the hot
  path — the watermark upsert runs on every glance at a conversation, and a
  preference folded into it would make an old client unable to advance its own
  watermark at all.
*/
CREATE TABLE IF NOT EXISTS public.receipt_prefs (
  user_id    uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  share_read boolean NOT NULL DEFAULT true
);

ALTER TABLE public.receipt_prefs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "receipt_prefs_select_own" ON public.receipt_prefs;
CREATE POLICY "receipt_prefs_select_own" ON public.receipt_prefs
  FOR SELECT TO authenticated
  USING ((select auth.uid()) = user_id);

DROP POLICY IF EXISTS "receipt_prefs_insert_own" ON public.receipt_prefs;
CREATE POLICY "receipt_prefs_insert_own" ON public.receipt_prefs
  FOR INSERT TO authenticated
  WITH CHECK ((select auth.uid()) = user_id);

DROP POLICY IF EXISTS "receipt_prefs_update_own" ON public.receipt_prefs;
CREATE POLICY "receipt_prefs_update_own" ON public.receipt_prefs
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

DROP POLICY IF EXISTS "receipt_prefs_delete_own" ON public.receipt_prefs;
CREATE POLICY "receipt_prefs_delete_own" ON public.receipt_prefs
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = user_id);

REVOKE ALL ON TABLE public.receipt_prefs FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.receipt_prefs TO authenticated;

CREATE TABLE IF NOT EXISTS public.message_receipts (
  user_id      uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  peer_id      uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  delivered_at timestamptz,
  read_at      timestamptz,
  updated_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, peer_id),
  CONSTRAINT no_self_receipt CHECK (user_id <> peer_id)
);

-- The sender's tick lookup goes the other way round from the primary key.
CREATE INDEX IF NOT EXISTS message_receipts_peer_idx
  ON public.message_receipts (peer_id, user_id);

/*
  No row means yes: every account that predates 0045 shared its watermarks, and
  a default that turned the feature off for them would be a change nobody asked
  for. SECURITY DEFINER for the reason `has_answered()` is — the policy has to
  ask about somebody else's row, and a policy reading a table the caller cannot
  read returns nothing rather than the truth.

  Being granted and in `public`, it is also /rpc/shares_read, so it answers
  only where the policy would: about someone whose watermark row is addressed
  to the caller. Anyone else gets false whatever their setting (0056). Before,
  any account could ask about any id and learn who had switched receipts off.
*/
CREATE OR REPLACE FUNCTION public.shares_read(uid uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.message_receipts r
    WHERE r.user_id = uid AND r.peer_id = (SELECT auth.uid())
  ) AND coalesce(
    (SELECT p.share_read FROM public.receipt_prefs p WHERE p.user_id = uid),
    true
  );
$$;

REVOKE ALL ON FUNCTION public.shares_read(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.shares_read(uuid) TO authenticated;

ALTER TABLE public.message_receipts ENABLE ROW LEVEL SECURITY;

/*
  A peer sees your watermarks only while you share them (0045). Your own row is
  always visible to you: `unread_counts()` and the thread's "new messages" line
  are built on it, and a setting about what the *other* side can see must not
  blind the account to its own history.

  Withdrawing access takes the whole row, delivery included. "Read" hidden while
  "delivered on their phone at 03:12" still shows is not a privacy setting.
*/
DROP POLICY IF EXISTS "receipts_select_participant" ON public.message_receipts;
CREATE POLICY "receipts_select_participant" ON public.message_receipts
  FOR SELECT TO authenticated
  USING (
    (select auth.uid()) = user_id
    OR ((select auth.uid()) = peer_id AND public.shares_read(user_id))
  );

DROP POLICY IF EXISTS "receipts_insert_own" ON public.message_receipts;
CREATE POLICY "receipts_insert_own" ON public.message_receipts
  FOR INSERT TO authenticated
  WITH CHECK ((select auth.uid()) = user_id);

DROP POLICY IF EXISTS "receipts_update_own" ON public.message_receipts;
CREATE POLICY "receipts_update_own" ON public.message_receipts
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = user_id)
  WITH CHECK ((select auth.uid()) = user_id);

DROP POLICY IF EXISTS "receipts_delete_own" ON public.message_receipts;
CREATE POLICY "receipts_delete_own" ON public.message_receipts
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = user_id);

REVOKE ALL ON public.message_receipts FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.message_receipts TO authenticated;

/*
  Clients race: a realtime handler and a focus handler can write in either
  order, and an offline device flushes stale values on reconnect. Clamping here
  means no client can un-read or un-deliver a message, so the UI never shows a
  tick going backwards.
*/
CREATE OR REPLACE FUNCTION public.receipts_monotonic()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF OLD.delivered_at IS NOT NULL
       AND (NEW.delivered_at IS NULL OR NEW.delivered_at < OLD.delivered_at) THEN
      NEW.delivered_at := OLD.delivered_at;
    END IF;
    IF OLD.read_at IS NOT NULL
       AND (NEW.read_at IS NULL OR NEW.read_at < OLD.read_at) THEN
      NEW.read_at := OLD.read_at;
    END IF;
  END IF;

  -- Reading something implies it reached you, so delivered can never trail
  -- read. Without this a client that only ever advances read_at would leave
  -- delivered_at null and the sender would show a single tick on a read message.
  IF NEW.read_at IS NOT NULL
     AND (NEW.delivered_at IS NULL OR NEW.delivered_at < NEW.read_at) THEN
    NEW.delivered_at := NEW.read_at;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.receipts_monotonic() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS message_receipts_monotonic ON public.message_receipts;
CREATE TRIGGER message_receipts_monotonic
  BEFORE INSERT OR UPDATE ON public.message_receipts
  FOR EACH ROW EXECUTE FUNCTION public.receipts_monotonic();

-- ---------------------------------------------------------------------------
-- 5c. Sealed exchange
-- ---------------------------------------------------------------------------

/*
  A question whose answers stay unreadable to both sides until both sides have
  answered.

  A fair exchange between two parties who do not trust each other is impossible
  without a referee: whoever reads second can always read and then walk away.
  So there is a referee, and it is this database, and the whole design exists so
  that the referee learns nothing. It holds two ciphertexts it cannot open and
  arbitrates one thing — the order in which they are handed out.

  The question itself is an ordinary `messages` row carrying `sealed_prompt`,
  sealed to the peer like any other body: both sides read it immediately, which
  is what makes it a question rather than a puzzle.

  Nothing in the client enforces the withholding. It cannot: this repository is
  public, and a check that lives in the app is a check anyone can delete.

  The limit worth stating plainly, because SECURITY.md states it too: you can
  answer with nonsense to force the reveal. What stops that being free is that
  the nonsense is immutable and stays in the thread under your name.
*/

CREATE TABLE IF NOT EXISTS public.sealed_answers (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  prompt_id  uuid NOT NULL REFERENCES public.messages(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  ciphertext text NOT NULL,
  nonce      text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),

  -- One answer each. Without it the INSERT policy would let a participant
  -- stack answers, and "which one is theirs" has no good answer.
  CONSTRAINT sealed_answers_one_each UNIQUE (prompt_id, user_id)
);

CREATE INDEX IF NOT EXISTS sealed_answers_prompt_idx
  ON public.sealed_answers (prompt_id);

/*
  SECURITY DEFINER because the SELECT policy on `sealed_answers` has to ask a
  question about `sealed_answers`. Written inline as an EXISTS it recurses:
  evaluating the policy runs the subquery, which evaluates the policy. A
  definer-rights function is not subject to RLS and so terminates.

  It answers one bit, and only about the caller (0055). The policy never asks
  about anyone else; asked about the other side, the same bit was "have they
  answered yet?" — the ordering the exchange exists to withhold — and it was
  executable by anyone, for any pair of ids.
*/
CREATE OR REPLACE FUNCTION public.has_answered(prompt uuid, who uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT who = (SELECT auth.uid()) AND EXISTS (
    SELECT 1 FROM public.sealed_answers a
    WHERE a.prompt_id = prompt AND a.user_id = who
  );
$$;

REVOKE ALL ON FUNCTION public.has_answered(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_answered(uuid, uuid) TO authenticated;

ALTER TABLE public.sealed_answers ENABLE ROW LEVEL SECURITY;

/*
  The feature, in four lines.

  Your own answer is always yours: the client needs it to render your side
  while it waits. Anyone else's is released only once you have committed one of
  your own. A non-participant satisfies neither branch — they cannot hold an
  answer row at all, so `has_answered` is false for them.
*/
DROP POLICY IF EXISTS "sealed_answers_select_after_own" ON public.sealed_answers;
CREATE POLICY "sealed_answers_select_after_own" ON public.sealed_answers
  FOR SELECT TO authenticated
  USING (
    user_id = (select auth.uid())
    OR public.has_answered(prompt_id, (select auth.uid()))
  );

/*
  You may answer a live prompt in a conversation you are part of, as yourself.

  `deleted_at IS NULL` is what makes cancelling final. Cancelling goes through
  the ordinary delete path, which tombstones the row; a tombstoned prompt can
  no longer be answered, so the asker's own answer can never be unlocked after
  they withdrew the question.
*/
DROP POLICY IF EXISTS "sealed_answers_insert_participant" ON public.sealed_answers;
CREATE POLICY "sealed_answers_insert_participant" ON public.sealed_answers
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = (select auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.messages m
      WHERE m.id = prompt_id
        AND m.sealed_prompt
        AND m.deleted_at IS NULL
        AND m.user_id <> m.receiver_id
        AND (select auth.uid()) IN (m.user_id, m.receiver_id)
        AND NOT public.is_blocked_pair(m.user_id, m.receiver_id)
    )
  );

/*
  No UPDATE and no DELETE, as policies or as grants. Immutability is half the
  protocol: an answer that can be edited after the reveal was not committed
  before it, and one that can be withdrawn lets the second player read and then
  take the reveal back. Rows still disappear with their prompt — a cascade runs
  as the table owner and is not subject to RLS.
*/
REVOKE ALL ON public.sealed_answers FROM anon;
REVOKE ALL ON public.sealed_answers FROM authenticated;
GRANT SELECT, INSERT ON public.sealed_answers TO authenticated;

/*
  Asking is two inserts, and the gap between them is a real state: the question
  exists and the asker has not answered it. The peer could answer into that gap,
  unlocking nothing and being left with a permanent answer to a question whose
  other half never arrived.

  SECURITY INVOKER, deliberately — every policy above still applies, the rate
  limit still fires, the expiry trigger still stamps. All this buys is that both
  rows land or neither does. The id comes from the client, as the outbox's do,
  so a retry after a lost response collides on the primary key rather than
  asking twice.
*/
CREATE OR REPLACE FUNCTION public.ask_sealed(
  prompt_id         uuid,
  receiver          uuid,
  prompt_ciphertext text,
  prompt_nonce      text,
  answer_ciphertext text,
  answer_nonce      text
)
RETURNS public.messages
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  msg public.messages;
BEGIN
  INSERT INTO public.messages (id, user_id, receiver_id, ciphertext, nonce, sealed_prompt)
  VALUES (prompt_id, (select auth.uid()), receiver, prompt_ciphertext, prompt_nonce, true)
  RETURNING * INTO msg;

  INSERT INTO public.sealed_answers (prompt_id, user_id, ciphertext, nonce)
  VALUES (msg.id, (select auth.uid()), answer_ciphertext, answer_nonce);

  RETURN msg;
END;
$$;

REVOKE ALL ON FUNCTION public.ask_sealed(uuid, uuid, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ask_sealed(uuid, uuid, text, text, text, text) TO authenticated;

-- ===========================================================================
-- 5d. Sticker library
-- ===========================================================================

/*
  The stickers you own. Not the stickers you have sent — those are attachments
  like any other, and the server cannot tell them apart from photos.

  That separation is the design. The cheap build is a public bucket and a
  sticker id on the message row: one upload, free dedup, no decryption. It also
  puts "who sent which picture to whom, and when" back on the server in
  plaintext, for the one message type where the picture is the entire message.
  A server that holds no bodies but does hold that holds the conversation. So a
  sticker send re-uploads a freshly sealed copy every time, and the cost is
  paid deliberately.

  Both the file key and the label are sealed under the owner's vault key — the
  same key self-chat uses. A plaintext label column would be a searchable index
  of everything in your drawer, sitting in Postgres.
*/
CREATE TABLE IF NOT EXISTS public.stickers (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id          uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  -- {user_id}/{uuid} inside the `stickers` bucket. The storage policies key off
  -- the first folder segment, so this shape is load-bearing.
  path             text NOT NULL,
  -- Deleting the row destroys the only copy of the file key, so the bytes left
  -- in the bucket become unopenable rather than merely unlisted.
  key_ciphertext   text NOT NULL,
  key_nonce        text NOT NULL,
  label_ciphertext text NOT NULL,
  label_nonce      text NOT NULL,
  sort             integer NOT NULL DEFAULT 0,
  created_at       timestamptz NOT NULL DEFAULT now(),

  -- One row per object. Two rows pointing at the same bytes would make deletion
  -- ambiguous: dropping one strands the other on an object whose key it holds.
  CONSTRAINT stickers_path_unique UNIQUE (path)
);

CREATE INDEX IF NOT EXISTS stickers_user_idx
  ON public.stickers (user_id, sort, created_at);

ALTER TABLE public.stickers ENABLE ROW LEVEL SECURITY;

/*
  Owner-only on every verb, with no participant branch.

  A sticker's recipient never reads this table: the message row carries its own
  sealed copy of the file key, so the send is self-contained and the library is
  not on the delivery path. That is what lets it stay completely private.

  UPDATE is allowed here, unlike `sealed_answers` — renaming and reordering your
  own drawer is not a protocol step and nothing is committed against it.
*/
DROP POLICY IF EXISTS "stickers_select_own" ON public.stickers;
CREATE POLICY "stickers_select_own" ON public.stickers
  FOR SELECT TO authenticated
  USING (user_id = (select auth.uid()));

DROP POLICY IF EXISTS "stickers_insert_own" ON public.stickers;
CREATE POLICY "stickers_insert_own" ON public.stickers
  FOR INSERT TO authenticated
  WITH CHECK (user_id = (select auth.uid()));

DROP POLICY IF EXISTS "stickers_update_own" ON public.stickers;
CREATE POLICY "stickers_update_own" ON public.stickers
  FOR UPDATE TO authenticated
  USING (user_id = (select auth.uid()))
  WITH CHECK (user_id = (select auth.uid()));

DROP POLICY IF EXISTS "stickers_delete_own" ON public.stickers;
CREATE POLICY "stickers_delete_own" ON public.stickers
  FOR DELETE TO authenticated
  USING (user_id = (select auth.uid()));

REVOKE ALL ON public.stickers FROM anon;
REVOKE ALL ON public.stickers FROM authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.stickers TO authenticated;

-- ===========================================================================
-- 6. Private per-user settings
-- ===========================================================================

/*
  Both tables below follow the same shape: one row per (owner, peer), owner-only
  in every direction, writes gated on an accepted friendship or the self-chat,
  clearing deliberately NOT gated — after a defriend you must still be able to
  drop your own row.

  Privileges are granted explicitly here rather than relying on Supabase's
  historical default of auto-granting every new public table to the client
  roles. That default is moving to opt-in, and a table created today can end up
  reachable by no client role at all — which surfaces as 42501 "permission
  denied", not as an RLS denial.
*/

CREATE TABLE IF NOT EXISTS public.chat_backgrounds (
  owner_id   uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  peer_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  media_path text NOT NULL,

  -- The image's file key, sealed under the owner's *vault* key rather than to a
  -- peer: a background is chosen by one person, stored on their own row, and
  -- shown to nobody else, so there is no second party to seal to.
  --
  -- It matters because the object shares the conversation's `chat-media` folder,
  -- which the storage policy opens to both participants — that policy was
  -- written for attachments the two of them share. Until 0039 the background
  -- went up as a plain image with a real content type, so the server and the
  -- peer could both read it. Now the peer's access buys them ciphertext, and
  -- the key sits on a row their RLS policy has never let them see.
  --
  -- Null on rows written before 0039. Those point at a plaintext object and
  -- keep rendering as one until that person next sets a background.
  key_ciphertext text,
  key_nonce      text,

  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_id, peer_id),
  CONSTRAINT media_path_length CHECK (char_length(media_path) BETWEEN 1 AND 512),

  -- Both or neither. A path whose key is missing is an image nothing can ever
  -- open, drawn as a broken picture forever.
  CONSTRAINT chat_backgrounds_key_complete
    CHECK (num_nonnulls(key_ciphertext, key_nonce) IN (0, 2))
);

-- The PK indexes (owner_id, peer_id); peer_id needs its own for the FK.
CREATE INDEX IF NOT EXISTS chat_backgrounds_peer_idx
  ON public.chat_backgrounds (peer_id);

ALTER TABLE public.chat_backgrounds ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.chat_backgrounds FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.chat_backgrounds TO authenticated;

DROP TRIGGER IF EXISTS chat_backgrounds_set_updated_at ON public.chat_backgrounds;
CREATE TRIGGER chat_backgrounds_set_updated_at
  BEFORE UPDATE ON public.chat_backgrounds
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP POLICY IF EXISTS "chat_backgrounds_select_own" ON public.chat_backgrounds;
CREATE POLICY "chat_backgrounds_select_own" ON public.chat_backgrounds
  FOR SELECT TO authenticated
  USING ((select auth.uid()) = owner_id);

DROP POLICY IF EXISTS "chat_backgrounds_insert_own" ON public.chat_backgrounds;
CREATE POLICY "chat_backgrounds_insert_own" ON public.chat_backgrounds
  FOR INSERT TO authenticated
  WITH CHECK (
    (select auth.uid()) = owner_id
    AND (
      peer_id = owner_id
      OR EXISTS (
        SELECT 1 FROM public.friendships f
        WHERE f.status = 'accepted'
          AND ((f.requester_id = owner_id AND f.addressee_id = peer_id)
            OR (f.requester_id = peer_id AND f.addressee_id = owner_id))
      )
    )
  );

-- Replacing a background is an upsert, so the same gate has to hold on UPDATE.
DROP POLICY IF EXISTS "chat_backgrounds_update_own" ON public.chat_backgrounds;
CREATE POLICY "chat_backgrounds_update_own" ON public.chat_backgrounds
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = owner_id)
  WITH CHECK (
    (select auth.uid()) = owner_id
    AND (
      peer_id = owner_id
      OR EXISTS (
        SELECT 1 FROM public.friendships f
        WHERE f.status = 'accepted'
          AND ((f.requester_id = owner_id AND f.addressee_id = peer_id)
            OR (f.requester_id = peer_id AND f.addressee_id = owner_id))
      )
    )
  );

DROP POLICY IF EXISTS "chat_backgrounds_delete_own" ON public.chat_backgrounds;
CREATE POLICY "chat_backgrounds_delete_own" ON public.chat_backgrounds
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = owner_id);

/*
  A name you give someone, visible only to you. The shared-nickname model —
  both participants see and can change one label — was deliberately not chosen:
  it lets one person relabel the other, which is a harassment vector in a
  two-person app with no moderation.

  Self-nicknames are allowed on purpose (no owner <> peer CHECK): the self-chat
  is addressed as peer_id = owner_id, so this is what lets someone rename
  "Note to self" without a second mechanism.

  Sealed under the owner's vault key since 0041, like a sticker's label. The row
  was owner-only from the start — no policy has ever let the person it names
  read it — so there is no second party to seal to and no key to hand out; the
  vault key is already on the device. Until then the label was private from the
  app and readable by the server, which is the one gap this schema does not
  leave anywhere else.

  `nickname` is the plaintext column it replaces, kept nullable for the rows
  written before that. The client renders them, then re-seals and clears them
  as it meets them, so the column empties itself and can be dropped once
  `WHERE nickname IS NOT NULL` returns nothing.
*/
CREATE TABLE IF NOT EXISTS public.friend_nicknames (
  owner_id            uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  peer_id             uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  -- Pre-0041 rows only. Nullable, and null on everything written since.
  nickname            text,
  nickname_ciphertext text,
  nickname_nonce      text,
  updated_at          timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_id, peer_id),
  -- Measured after trimming, so " " cannot pass as a one-character nickname
  -- and leave a row that renders as a blank name.
  CONSTRAINT nickname_length
    CHECK (nickname IS NULL OR char_length(btrim(nickname)) BETWEEN 1 AND 32),
  -- Displayed inline in the sidebar and the chat header, so a newline or other
  -- control character would break that line. Rejected at the column rather
  -- than trusted to be stripped by whichever client wrote it. The sealed
  -- column gets no such CHECK and cannot: the database cannot read it, which
  -- is the point, so the client's normalizer is the only enforcement left.
  CONSTRAINT nickname_single_line
    CHECK (nickname IS NULL OR nickname ~ '^[^[:cntrl:]]+$'),
  -- Both halves of the seal or neither. A ciphertext without its nonce is a
  -- name that can never be opened again.
  CONSTRAINT nickname_seal_complete
    CHECK (num_nonnulls(nickname_ciphertext, nickname_nonce) IN (0, 2)),
  -- And one of the two ways of holding it. Neither is a blank line.
  CONSTRAINT nickname_plaintext_or_sealed
    CHECK (nickname IS NOT NULL OR nickname_ciphertext IS NOT NULL)
);

CREATE INDEX IF NOT EXISTS friend_nicknames_peer_idx
  ON public.friend_nicknames (peer_id);

ALTER TABLE public.friend_nicknames ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.friend_nicknames FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.friend_nicknames TO authenticated;

DROP TRIGGER IF EXISTS friend_nicknames_set_updated_at ON public.friend_nicknames;
CREATE TRIGGER friend_nicknames_set_updated_at
  BEFORE UPDATE ON public.friend_nicknames
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP POLICY IF EXISTS "friend_nicknames_select_own" ON public.friend_nicknames;
CREATE POLICY "friend_nicknames_select_own" ON public.friend_nicknames
  FOR SELECT TO authenticated
  USING ((select auth.uid()) = owner_id);

DROP POLICY IF EXISTS "friend_nicknames_insert_own" ON public.friend_nicknames;
CREATE POLICY "friend_nicknames_insert_own" ON public.friend_nicknames
  FOR INSERT TO authenticated
  WITH CHECK (
    (select auth.uid()) = owner_id
    AND (
      peer_id = owner_id
      OR EXISTS (
        SELECT 1 FROM public.friendships f
        WHERE f.status = 'accepted'
          AND ((f.requester_id = owner_id AND f.addressee_id = peer_id)
            OR (f.requester_id = peer_id AND f.addressee_id = owner_id))
      )
    )
  );

DROP POLICY IF EXISTS "friend_nicknames_update_own" ON public.friend_nicknames;
CREATE POLICY "friend_nicknames_update_own" ON public.friend_nicknames
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = owner_id)
  WITH CHECK (
    (select auth.uid()) = owner_id
    AND (
      peer_id = owner_id
      OR EXISTS (
        SELECT 1 FROM public.friendships f
        WHERE f.status = 'accepted'
          AND ((f.requester_id = owner_id AND f.addressee_id = peer_id)
            OR (f.requester_id = peer_id AND f.addressee_id = owner_id))
      )
    )
  );

DROP POLICY IF EXISTS "friend_nicknames_delete_own" ON public.friend_nicknames;
CREATE POLICY "friend_nicknames_delete_own" ON public.friend_nicknames
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = owner_id);

-- ===========================================================================
-- 7. Rooms
-- ===========================================================================

/*
  One symmetric key encrypts a room. Each member gets their own copy of it
  sealed to their published public key, so the server distributes a key it
  cannot open, and adding a member is one row rather than re-encrypting the
  history.

  `room_messages.signature` is what makes authorship cryptographic. secretbox
  gives confidentiality, not authorship: every member holds the room key, so
  any of them could write a message and `sender_id` would happily attest to
  whoever they claimed to be. The client verifies the Ed25519 signature over
  the ciphertext BEFORE decrypting.

  Removing a member deletes their participant row and their sealed key. They
  keep whatever they already downloaded, which is unavoidable and which the UI
  says at removal time. Rotating the key for future messages is the client's
  job — only a member can generate one.
*/
CREATE TABLE IF NOT EXISTS public.rooms (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Plaintext only on a group named before 0060 and not yet resealed; since
  -- then the name is sealed under the room key into the two columns below.
  title       text,
  created_by  uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  ttl_seconds integer,
  ttl_set_by  uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  -- When the timer was last changed, so the thread can put its notice in the
  -- right place in the conversation rather than at the top of it. `rooms` has
  -- no general `updated_at`, and adding one would mean a trigger firing on
  -- every title change for a column only this reads. Null on rows whose timer
  -- was set before 0047 recorded the moment.
  ttl_set_at  timestamptz,
  -- Who last renamed the group, and when (0057), for the one line the thread
  -- draws about it. Null on a group still carrying the name it was made with.
  title_set_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  title_set_at timestamptz,
  title_ciphertext text,
  title_nonce      text,

  -- The room picture: an attachment that happens to be an avatar. An object in
  -- `chat-media` and a file key sealed under the room key. Profile avatars are
  -- plaintext; a group photo names the group to the server, and sealing it
  -- costs one reuse of lib/media-crypto.ts. Written through
  -- `set_room_avatar()`, because `rooms` has no UPDATE policy — see below.
  avatar_path           text,
  avatar_key_ciphertext text,
  avatar_key_nonce      text,

  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT rooms_title_length CHECK (char_length(btrim(title)) BETWEEN 1 AND 60),
  CONSTRAINT rooms_title_sealed_pair CHECK ((title_ciphertext IS NULL) = (title_nonce IS NULL)),
  CONSTRAINT rooms_title_present CHECK (title IS NOT NULL OR title_ciphertext IS NOT NULL),
  CONSTRAINT rooms_title_ciphertext_length
    CHECK (title_ciphertext IS NULL OR char_length(title_ciphertext) <= 512),
  CONSTRAINT rooms_ttl_positive CHECK (ttl_seconds IS NULL OR ttl_seconds > 0),

  -- All three or none of them. A path whose key is missing is an image that
  -- can never be opened, and it would be drawn as a broken picture forever.
  CONSTRAINT rooms_avatar_complete
    CHECK (num_nonnulls(avatar_path, avatar_key_ciphertext, avatar_key_nonce) IN (0, 3))
);

CREATE TABLE IF NOT EXISTS public.room_participants (
  room_id      uuid NOT NULL REFERENCES public.rooms(id) ON DELETE CASCADE,
  user_id      uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  colour_index smallint NOT NULL DEFAULT 0,
  joined_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (room_id, user_id)
);
CREATE INDEX IF NOT EXISTS room_participants_user ON public.room_participants (user_id);

CREATE TABLE IF NOT EXISTS public.room_keys (
  room_id        uuid NOT NULL REFERENCES public.rooms(id) ON DELETE CASCADE,
  user_id        uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  key_ciphertext text NOT NULL,
  key_nonce      text NOT NULL,
  sealed_by      uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  PRIMARY KEY (room_id, user_id)
);

-- `id` is client-generated, like messages: a retry after a lost response
-- collides on the primary key instead of duplicating the message.
CREATE TABLE IF NOT EXISTS public.room_messages (
  id         uuid PRIMARY KEY,
  room_id    uuid NOT NULL REFERENCES public.rooms(id) ON DELETE CASCADE,
  sender_id  uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  ciphertext text,
  nonce      text,
  signature  text NOT NULL,

  -- The file key is sealed under the ROOM key (secretbox), not to one
  -- recipient (box): every member holds the room key, so one sealed key serves
  -- the room, and a column per member is the alternative.
  media_path           text,
  media_type           text,
  media_duration_ms    integer,
  media_key_ciphertext text,
  media_key_nonce      text,

  -- The small sealed copy the bubble draws; see `messages.media_thumb_path`.
  -- It is inside the signature (version 3) because a media column outside it
  -- is one the server can repoint on somebody else's message.
  media_thumb_path     text,

  reply_to_id uuid REFERENCES public.room_messages(id) ON DELETE SET NULL,
  edited_at   timestamptz,
  deleted_at  timestamptz,

  -- Passed along from somewhere else rather than written here. Inside the
  -- signature (version 4) because it is an attribution claim, and a claim
  -- outside the payload is one the server gets to make on anybody's message.
  forwarded  boolean NOT NULL DEFAULT false,

  /*
    Which payload the signature covers (see `signedPayloadV2` in
    src/lib/crypto/seal.ts):

      1  nonce.ciphertext                      — every row written before 0036
      2  the same, plus the media and reply columns
      3  the same, plus media_thumb_path           — 0044
      4  the same, plus forwarded                  — 0046
      5  the same, plus the row's id and room_id   — 0063

    The signature is the only thing in a room that establishes authorship to a
    *client*. RLS says only the sender may UPDATE a row, but RLS is enforced by
    the server and this app's premise is that the server is not trusted with
    content — so a column outside the signature is a column the server can
    repoint on anybody's message and have every client still draw it as theirs.

    New rows are always the current version, text-only ones included: a version
    chosen per row by what the row contains is a downgrade an attacker gets to
    pick. Each version APPENDS, so every past signature keeps meaning what it
    meant and a row is always verified under the version it names.
  */
  sig_v      smallint NOT NULL DEFAULT 1,

  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT room_messages_media_type_check
    CHECK (media_type IN ('image', 'video', 'audio', 'sticker')),

  -- A media message with no caption has no body to seal, and inventing an
  -- empty one would put a known plaintext under every attachment. Tombstones
  -- carry neither, which is the point of them.
  CONSTRAINT room_messages_has_body CHECK (deleted_at IS NOT NULL
                                        OR ciphertext IS NOT NULL
                                        OR media_path IS NOT NULL),

  CONSTRAINT room_messages_sealed_pair    CHECK ((ciphertext IS NULL) = (nonce IS NULL)),
  CONSTRAINT room_messages_media_pair     CHECK ((media_path IS NULL) = (media_type IS NULL)),
  CONSTRAINT room_messages_media_thumb_needs_media
    CHECK (media_thumb_path IS NULL OR media_path IS NOT NULL),
  CONSTRAINT room_messages_media_thumb_path_length
    CHECK (media_thumb_path IS NULL OR char_length(media_thumb_path) BETWEEN 1 AND 512),
  CONSTRAINT room_messages_media_key_pair
    CHECK ((media_key_ciphertext IS NULL) = (media_key_nonce IS NULL)),

  -- Bound matches MAX_VOICE_MS in src/lib/audio.ts, as on `messages`: the
  -- client refuses to record past it and this refuses to store past it.
  CONSTRAINT room_messages_media_duration_range CHECK (
    media_duration_ms IS NULL
    OR (media_type = 'audio' AND media_duration_ms > 0 AND media_duration_ms <= 120000)
  ),

  -- A row claiming a version no builder exists for would verify against
  -- nothing at all.
  CONSTRAINT room_messages_sig_v_known CHECK (sig_v IN (1, 2, 3, 4, 5)),

  -- The room's own folder only, for the reason `messages_media_in_conversation`
  -- gives (0055): room folders have no DELETE policy so that no member can clear
  -- the group's history, and the sweep must not be a way round that.
  CONSTRAINT room_messages_media_in_room CHECK (
    (media_path IS NULL OR split_part(media_path, '/', 1) = room_id::text)
    AND (media_thumb_path IS NULL OR split_part(media_thumb_path, '/', 1) = room_id::text)
  )
);
CREATE INDEX IF NOT EXISTS room_messages_room_time
  ON public.room_messages (room_id, created_at DESC);
CREATE INDEX IF NOT EXISTS room_messages_reply_to_idx
  ON public.room_messages (reply_to_id);
-- Keyed on the writer, for the rate limit's count below.
CREATE INDEX IF NOT EXISTS room_messages_sender_time
  ON public.room_messages (sender_id, created_at);
CREATE INDEX IF NOT EXISTS room_messages_expiring
  ON public.room_messages (expires_at) WHERE expires_at IS NOT NULL;

ALTER TABLE public.rooms             ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.room_participants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.room_keys         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.room_messages     ENABLE ROW LEVEL SECURITY;

/*
  SECURITY DEFINER because the obvious policy — "you may read a room if a row
  in room_participants says so" — recurses: reading room_participants is itself
  gated on membership. A definer function reads the membership table with RLS
  off and returns a boolean, which leaks nothing beyond the answer the policy
  was about to act on anyway.
*/
CREATE OR REPLACE FUNCTION public.is_room_member(target uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.room_participants p
     WHERE p.room_id = target AND p.user_id = (SELECT auth.uid())
  );
$$;

CREATE OR REPLACE FUNCTION public.is_room_owner(target uuid)
RETURNS boolean
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.rooms r
     WHERE r.id = target AND r.created_by = (SELECT auth.uid())
  );
$$;

REVOKE ALL ON FUNCTION public.is_room_member(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_room_owner(uuid)  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_room_member(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_room_owner(uuid)  TO authenticated;

/*
  When the caller joined a room, or null when they are not in it (0057). The
  read policy on `room_messages` compares against it, so somebody added to a
  group reads from the moment they arrived rather than inheriting everything
  it said to the people who were there before them. That is the server
  withholding rows, not the cryptography: there is one room key and a
  newcomer holds it. SECURITY.md says so beside the same limit on removal.
*/
CREATE OR REPLACE FUNCTION public.room_member_since(target uuid)
RETURNS timestamptz
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT p.joined_at FROM public.room_participants p
   WHERE p.room_id = target AND p.user_id = (SELECT auth.uid());
$$;

REVOKE ALL ON FUNCTION public.room_member_since(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.room_member_since(uuid) TO authenticated;

DROP POLICY IF EXISTS rooms_select_member ON public.rooms;
CREATE POLICY rooms_select_member ON public.rooms
  FOR SELECT TO authenticated USING (public.is_room_member(id));

DROP POLICY IF EXISTS rooms_insert_own ON public.rooms;
CREATE POLICY rooms_insert_own ON public.rooms
  FOR INSERT TO authenticated WITH CHECK (created_by = (SELECT auth.uid()));

DROP POLICY IF EXISTS rooms_delete_creator ON public.rooms;
CREATE POLICY rooms_delete_creator ON public.rooms
  FOR DELETE TO authenticated USING (created_by = (SELECT auth.uid()));

-- No UPDATE grant, because there is no UPDATE policy (0052). The title, the
-- picture and the timer are written by `set_room_title()` (0057),
-- `set_room_avatar()` and `set_room_timer()` — definer functions that name the
-- columns they write, which is the whole reason `rooms` has no UPDATE policy.
REVOKE ALL ON public.rooms FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.rooms TO authenticated;

/*
  A new group's attribution is the server's (0063). `ttl_set_by` and
  `title_set_by` are what the thread names in "X set disappearing messages" and
  "X renamed the group", and on INSERT they were whatever the creator wrote, so
  a group could open blaming somebody else for its timer. `created_at` with
  them, as on every table since 0062.
*/
CREATE OR REPLACE FUNCTION public.rooms_stamp_insert()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.created_at   := now();
  -- A timer set at creation was set by the creator; a group still carrying the
  -- name it was made with has nobody to credit for renaming it.
  NEW.ttl_set_by   := CASE WHEN NEW.ttl_seconds IS NULL THEN NULL ELSE NEW.created_by END;
  NEW.ttl_set_at   := CASE WHEN NEW.ttl_seconds IS NULL THEN NULL ELSE now() END;
  NEW.title_set_by := NULL;
  NEW.title_set_at := NULL;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.rooms_stamp_insert() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS rooms_stamp_insert ON public.rooms;
CREATE TRIGGER rooms_stamp_insert
  BEFORE INSERT ON public.rooms
  FOR EACH ROW EXECUTE FUNCTION public.rooms_stamp_insert();

DROP POLICY IF EXISTS participants_select_member ON public.room_participants;
CREATE POLICY participants_select_member ON public.room_participants
  FOR SELECT TO authenticated USING (public.is_room_member(room_id));

/*
  The owner adds themselves and their own contacts, and nobody on either side
  of a block (0055). Any account at all, before: a room was the way round the
  friendship gate and the block both, since somebody you had blocked could put
  you in a group, write to you there under a title of their choosing, and add
  you back every time you left.
*/
DROP POLICY IF EXISTS participants_insert_creator ON public.room_participants;
CREATE POLICY participants_insert_creator ON public.room_participants
  FOR INSERT TO authenticated
  WITH CHECK (
    public.is_room_owner(room_id)
    AND (
      user_id = (SELECT auth.uid())
      OR (
        EXISTS (
          SELECT 1 FROM public.friendships f
          WHERE f.status = 'accepted'
            AND ((f.requester_id = (SELECT auth.uid()) AND f.addressee_id = user_id)
              OR (f.requester_id = user_id AND f.addressee_id = (SELECT auth.uid())))
        )
        AND NOT public.is_blocked_pair((SELECT auth.uid()), user_id)
      )
    )
  );

/*
  The creator removes members; anyone else may remove themselves. Leaving is
  not a privilege the room owner should be able to withhold.

  The creator cannot leave, and that asymmetry is what keeps ownership and
  membership from separating. `is_room_owner()` reads `rooms.created_by`, which
  is permanent, while everything else about a room is checked against
  `room_participants`, which is not — so a creator who deleted their own
  participant row kept the right to add members, seal and delete keys and drop
  the room, in a room `rooms_select_member` had stopped showing them. With this
  the creator's row can only disappear with the room it belongs to. The client
  already draws it this way: RoomView offers the owner "Delete room" and
  everyone else "Leave room".

  Making `is_room_owner()` require membership would be the other way round, and
  it deadlocks: `participants_insert_creator` calls it to insert the creator's
  own row, which is the first membership there is.
*/
DROP POLICY IF EXISTS participants_delete_owner_or_self ON public.room_participants;
CREATE POLICY participants_delete_owner_or_self ON public.room_participants
  FOR DELETE TO authenticated
  USING (
    CASE WHEN public.is_room_owner(room_id)
         THEN user_id <> (SELECT auth.uid())
         ELSE user_id =  (SELECT auth.uid())
    END
  );

REVOKE ALL ON public.room_participants FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.room_participants TO authenticated;

-- A member may read only their OWN sealed copy. Someone else's would be
-- useless (it is sealed to their key) but there is no reason to hand it over.
DROP POLICY IF EXISTS keys_select_own ON public.room_keys;
CREATE POLICY keys_select_own ON public.room_keys
  FOR SELECT TO authenticated USING (user_id = (SELECT auth.uid()));

-- Sealing is the room owner's job, and `sealed_by` must be the account doing
-- it: without the ownership half, any authenticated user could write a key row
-- into any room and hand a member a key of the attacker's choosing.
DROP POLICY IF EXISTS keys_insert_sealer ON public.room_keys;
CREATE POLICY keys_insert_sealer ON public.room_keys
  FOR INSERT TO authenticated
  WITH CHECK (sealed_by = (SELECT auth.uid()) AND public.is_room_owner(room_id));

DROP POLICY IF EXISTS keys_delete_owner ON public.room_keys;
CREATE POLICY keys_delete_owner ON public.room_keys
  FOR DELETE TO authenticated USING (public.is_room_owner(room_id));

-- Sealed keys are written and dropped, never edited in place.
REVOKE ALL ON public.room_keys FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.room_keys TO authenticated;

/*
  `joined_at` is the server's (0057). It is one side of the comparison the
  read policy on `room_messages` makes, so a client that could write it could
  backdate a member into history they were never part of.
*/
CREATE OR REPLACE FUNCTION public.room_participants_stamp_joined()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.joined_at := now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.room_participants_stamp_joined() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS room_participants_stamp_joined ON public.room_participants;
CREATE TRIGGER room_participants_stamp_joined
  BEFORE INSERT ON public.room_participants
  FOR EACH ROW EXECUTE FUNCTION public.room_participants_stamp_joined();

DROP POLICY IF EXISTS room_messages_select_member ON public.room_messages;
-- A null from `room_member_since()` (not a member) makes the comparison null,
-- and a null USING clause denies the row, so this is the membership check too.
CREATE POLICY room_messages_select_member ON public.room_messages
  FOR SELECT TO authenticated
  USING (created_at >= public.room_member_since(room_id));

DROP POLICY IF EXISTS room_messages_insert_member ON public.room_messages;
CREATE POLICY room_messages_insert_member ON public.room_messages
  FOR INSERT TO authenticated
  WITH CHECK (sender_id = (SELECT auth.uid()) AND public.is_room_member(room_id));

-- Sender-only, like `messages_update_sender`. The two triggers below are what
-- the policy cannot express: a policy sees one row at a time and cannot
-- compare the new version against the old one.
DROP POLICY IF EXISTS room_messages_update_sender ON public.room_messages;
CREATE POLICY room_messages_update_sender ON public.room_messages
  FOR UPDATE TO authenticated
  USING (sender_id = (SELECT auth.uid()))
  WITH CHECK (sender_id = (SELECT auth.uid()));

/*
  Deleting a room message is a tombstone, the same as a 1:1 one: the row keeps
  its place in the thread and loses everything that was in it. Revoked as a
  privilege as well as absent as a policy, on the reasoning `messages` carries
  — reactions and receipts cascade off these rows, and only `expire_messages()`
  removes the attachment in Storage.
*/
-- As on `messages`: DELETE is absent from the GRANT and that is the revocation.
REVOKE ALL ON public.room_messages FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.room_messages TO authenticated;

/*
  `room_id` decides who may read the row and `sender_id` is what the signature
  is checked against. A member of two rooms could otherwise move their own
  message from one to the other after the fact, in front of an audience that
  never saw it sent.

  `reply_to_id` is frozen for the reason it is frozen on `messages`: a reply
  that can be repointed later makes the quoted message something the sender
  gets to revisit, in a thread everyone else has already read.
*/
CREATE OR REPLACE FUNCTION public.room_messages_prevent_reassign()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.room_id IS DISTINCT FROM OLD.room_id
     OR NEW.sender_id IS DISTINCT FROM OLD.sender_id THEN
    RAISE EXCEPTION 'room_messages.room_id and room_messages.sender_id are immutable';
  END IF;
  IF NEW.reply_to_id IS DISTINCT FROM OLD.reply_to_id THEN
    RAISE EXCEPTION 'room_messages.reply_to_id is immutable';
  END IF;
  -- Frozen for the same reason: an editable flag would let the sender of a
  -- forward strip the notice off it after the fact, and it would move under
  -- the edit and delete paths, which both re-sign the whole row shape.
  IF NEW.forwarded IS DISTINCT FROM OLD.forwarded THEN
    RAISE EXCEPTION 'room_messages.forwarded is immutable';
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.room_messages_prevent_reassign() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS room_messages_prevent_reassign ON public.room_messages;
CREATE TRIGGER room_messages_prevent_reassign
  BEFORE UPDATE ON public.room_messages
  FOR EACH ROW EXECUTE FUNCTION public.room_messages_prevent_reassign();

/*
  The body, and the two timestamps the server owns. `messages_body_guard` with
  the room columns: a tombstone that can be un-deleted is not a tombstone, an
  edit that forgets to stamp `edited_at` reads to everyone else as the original
  text, and an expiry the sender can null does not expire.
*/
CREATE OR REPLACE FUNCTION public.room_messages_body_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.deleted_at IS NOT NULL THEN
    IF NEW.deleted_at IS NULL THEN
      RAISE EXCEPTION 'a deleted message cannot be restored';
    END IF;
    IF NEW.ciphertext IS NOT NULL
       OR NEW.media_path IS NOT NULL
       OR NEW.media_thumb_path IS NOT NULL THEN
      RAISE EXCEPTION 'a deleted message cannot be given a new body';
    END IF;
  END IF;

  IF NEW.deleted_at IS NULL
     AND (NEW.ciphertext IS DISTINCT FROM OLD.ciphertext
          OR NEW.media_path IS DISTINCT FROM OLD.media_path
          OR NEW.media_thumb_path IS DISTINCT FROM OLD.media_thumb_path) THEN
    NEW.edited_at := now();
  END IF;

  NEW.expires_at := OLD.expires_at;
  NEW.created_at := OLD.created_at;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.room_messages_body_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS room_messages_body_guard ON public.room_messages;
CREATE TRIGGER room_messages_body_guard
  BEFORE UPDATE ON public.room_messages
  FOR EACH ROW EXECUTE FUNCTION public.room_messages_body_guard();

-- A room body is a client insert like a message body, and gets the same
-- runaway guard for the same reason: a loop, not a person.
CREATE OR REPLACE FUNCTION public.enforce_room_message_rate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  recent int;
BEGIN
  SELECT count(*) INTO recent
  FROM public.room_messages m
  WHERE m.sender_id = NEW.sender_id
    AND m.created_at > now() - interval '1 minute';

  IF recent >= 60 THEN
    RAISE EXCEPTION 'rate_limited_messages';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_room_message_rate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS room_messages_rate_limit ON public.room_messages;
CREATE TRIGGER room_messages_rate_limit
  BEFORE INSERT ON public.room_messages
  FOR EACH ROW EXECUTE FUNCTION public.enforce_room_message_rate();

/*
  Written through an RPC, and `rooms` still has no UPDATE policy.

  This is `set_room_timer` again, for the same reason it is a definer function
  and not a policy: an UPDATE policy on `rooms` can say who may write the row
  but not which columns they wrote, so "a member may set the picture" would
  also read as "a member may rename the room, hand it to themselves by
  rewriting created_by, or clear the disappearing timer everyone agreed on".
  Naming the three columns in the function body is the whole guard.

  Any member, not just the creator — a room has no roles by decision, and the
  timer is already changeable by anyone in it.
*/
CREATE OR REPLACE FUNCTION public.set_room_avatar(
  target       uuid,
  path         text,
  key_ct       text,
  key_nonce    text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
BEGIN
  IF me IS NULL OR NOT public.is_room_member(target) THEN
    RAISE EXCEPTION 'not a member of that room';
  END IF;
  -- Clearing the picture means all three go, together. Half a pointer is a
  -- path whose key nobody holds, which renders as a permanently broken image.
  IF (path IS NULL) <> (key_ct IS NULL) OR (key_ct IS NULL) <> (key_nonce IS NULL) THEN
    RAISE EXCEPTION 'a room picture needs a path and both key halves, or none';
  END IF;

  UPDATE public.rooms
     SET avatar_path           = path,
         avatar_key_ciphertext = key_ct,
         avatar_key_nonce      = key_nonce
   WHERE id = target;
END;
$$;

REVOKE ALL ON FUNCTION public.set_room_avatar(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_room_avatar(uuid, text, text, text) TO authenticated;

/*
  Renaming a group (0057): any member, the rule the picture follows, and
  recorded the way the timer is, so the thread can say who did it. The title
  stays plaintext — notifications name the group with it — and the length
  rule is `rooms_title_length`, which still applies to this UPDATE.
*/
CREATE OR REPLACE FUNCTION public.set_room_title(target uuid, new_title text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  me uuid := auth.uid();
  cleaned text := btrim(coalesce(new_title, ''));
BEGIN
  IF me IS NULL OR NOT public.is_room_member(target) THEN
    RAISE EXCEPTION 'not a member of that room';
  END IF;
  -- Drawn on one line in the list, the header and every notification.
  IF cleaned ~ '[[:cntrl:]]' THEN
    RAISE EXCEPTION 'a group name is one line';
  END IF;

  UPDATE public.rooms
     SET title            = cleaned,
         title_ciphertext = NULL,
         title_nonce      = NULL,
         title_set_by     = me,
         title_set_at     = now()
   WHERE id = target;
END;
$$;

REVOKE ALL ON FUNCTION public.set_room_title(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_room_title(uuid, text) TO authenticated;

/*
  A rename, sealed. The same rule as the plaintext one — any member — and the
  same record of who and when. Length and line breaks are the client's to
  check now: the server holds ciphertext and can only bound its size.
*/
CREATE OR REPLACE FUNCTION public.set_room_title_sealed(target uuid, ciphertext text, nonce text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  me uuid := auth.uid();
BEGIN
  IF me IS NULL OR NOT public.is_room_member(target) THEN
    RAISE EXCEPTION 'not a member of that room';
  END IF;
  IF ciphertext IS NULL OR nonce IS NULL THEN
    RAISE EXCEPTION 'a sealed name needs both halves';
  END IF;

  UPDATE public.rooms
     SET title            = NULL,
         title_ciphertext = ciphertext,
         title_nonce      = nonce,
         title_set_by     = me,
         title_set_at     = now()
   WHERE id = target;
END;
$$;

/* The one-time reseal of a name written before this file. See the header. */
CREATE OR REPLACE FUNCTION public.seal_room_title(target uuid, ciphertext text, nonce text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_room_member(target) THEN
    RAISE EXCEPTION 'not a member of that room';
  END IF;
  IF ciphertext IS NULL OR nonce IS NULL THEN
    RAISE EXCEPTION 'a sealed name needs both halves';
  END IF;

  UPDATE public.rooms
     SET title            = NULL,
         title_ciphertext = ciphertext,
         title_nonce      = nonce
   WHERE id = target AND title IS NOT NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.set_room_title_sealed(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_room_title_sealed(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.seal_room_title(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.seal_room_title(uuid, text, text) TO authenticated;

-- ---------------------------------------------------------------------------
-- 7a. Room reactions
-- ---------------------------------------------------------------------------

/*
  Sealed under the room key since 0059, the same change `message_reactions`
  got in the same file: a 1:1 reaction and a room reaction were kept
  consistent when both were plaintext, and they still are.
*/
CREATE TABLE IF NOT EXISTS public.room_message_reactions (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  message_id uuid NOT NULL REFERENCES public.room_messages(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  emoji      text,
  created_at timestamptz NOT NULL DEFAULT now(),
  emoji_ciphertext text,
  emoji_nonce      text,
  UNIQUE (message_id, user_id, emoji),
  CONSTRAINT room_emoji_length CHECK (char_length(emoji) <= 32),
  CONSTRAINT room_reaction_sealed_pair CHECK ((emoji_ciphertext IS NULL) = (emoji_nonce IS NULL)),
  CONSTRAINT room_reaction_has_emoji CHECK (emoji IS NOT NULL OR (emoji_ciphertext IS NOT NULL
                                                                 AND char_length(emoji_ciphertext) <= 256))
);

CREATE INDEX IF NOT EXISTS room_message_reactions_message_idx
  ON public.room_message_reactions (message_id);
-- Covers the user_id FK and the rate limit's count below.
CREATE INDEX IF NOT EXISTS room_message_reactions_user_time
  ON public.room_message_reactions (user_id, created_at);

ALTER TABLE public.room_message_reactions ENABLE ROW LEVEL SECURITY;

-- Membership of the room the message is in, reached through the message.
-- `is_room_member` is SECURITY DEFINER for the recursion reason above, and
-- using it here keeps this policy one lookup deep.
DROP POLICY IF EXISTS room_reactions_select_member ON public.room_message_reactions;
CREATE POLICY room_reactions_select_member ON public.room_message_reactions
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.room_messages m
     WHERE m.id = message_id AND public.is_room_member(m.room_id)
  ));

DROP POLICY IF EXISTS room_reactions_insert_own ON public.room_message_reactions;
CREATE POLICY room_reactions_insert_own ON public.room_message_reactions
  FOR INSERT TO authenticated
  WITH CHECK (
    user_id = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.room_messages m
       WHERE m.id = message_id AND public.is_room_member(m.room_id)
    )
  );

DROP POLICY IF EXISTS room_reactions_delete_own ON public.room_message_reactions;
CREATE POLICY room_reactions_delete_own ON public.room_message_reactions
  FOR DELETE TO authenticated
  USING (user_id = (SELECT auth.uid()));

REVOKE ALL ON public.room_message_reactions FROM anon;
REVOKE ALL ON public.room_message_reactions FROM authenticated;
GRANT SELECT, INSERT, DELETE ON public.room_message_reactions TO authenticated;

-- The runaway guard `message_reactions` has. The UNIQUE above bounds repeats
-- of one emoji but not a loop cycling through different ones.
CREATE OR REPLACE FUNCTION public.enforce_room_reaction_rate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  recent int;
BEGIN
  SELECT count(*) INTO recent
  FROM public.room_message_reactions r
  WHERE r.user_id = NEW.user_id
    AND r.created_at > now() - interval '1 minute';

  IF recent >= 60 THEN
    RAISE EXCEPTION 'rate_limited_reactions';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_room_reaction_rate() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS room_message_reactions_rate_limit ON public.room_message_reactions;
CREATE TRIGGER room_message_reactions_rate_limit
  BEFORE INSERT ON public.room_message_reactions
  FOR EACH ROW EXECUTE FUNCTION public.enforce_room_reaction_rate();

DROP TRIGGER IF EXISTS room_message_reactions_stamp_created ON public.room_message_reactions;
CREATE TRIGGER room_message_reactions_stamp_created
  BEFORE INSERT ON public.room_message_reactions
  FOR EACH ROW EXECUTE FUNCTION public.stamp_created_at();

-- ---------------------------------------------------------------------------
-- 7b. Room read receipts
-- ---------------------------------------------------------------------------

/*
  One high-water mark per member per room, not a row per message per member: a
  60-person room reading 200 messages is 12,000 rows of the same fact.

  SELECT is every member, because "read by 4" is drawn from other people's
  marks. INSERT and UPDATE stay owner-only, so nobody can forge a claim that
  you read something. Clients must only ever write a timestamp they read off a
  message row — `created_at` is stamped by the server clock, and a device with
  a fast clock would otherwise mark unread messages read.
*/
CREATE TABLE IF NOT EXISTS public.room_receipts (
  room_id    uuid NOT NULL REFERENCES public.rooms(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  read_at    timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (room_id, user_id)
);

ALTER TABLE public.room_receipts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS room_receipts_select_member ON public.room_receipts;
CREATE POLICY room_receipts_select_member ON public.room_receipts
  FOR SELECT TO authenticated
  USING (public.is_room_member(room_id));

DROP POLICY IF EXISTS room_receipts_insert_own ON public.room_receipts;
CREATE POLICY room_receipts_insert_own ON public.room_receipts
  FOR INSERT TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()) AND public.is_room_member(room_id));

DROP POLICY IF EXISTS room_receipts_update_own ON public.room_receipts;
CREATE POLICY room_receipts_update_own ON public.room_receipts
  FOR UPDATE TO authenticated
  USING (user_id = (SELECT auth.uid()))
  WITH CHECK (user_id = (SELECT auth.uid()));

REVOKE ALL ON public.room_receipts FROM anon;
REVOKE ALL ON public.room_receipts FROM authenticated;
GRANT SELECT, INSERT, UPDATE ON public.room_receipts TO authenticated;

-- Clamped like `receipts_monotonic`: a realtime handler and a focus handler
-- can write in either order, and an offline device flushes stale values on
-- reconnect. A read mark that can move backwards is one a client bug un-reads.
CREATE OR REPLACE FUNCTION public.room_receipts_monotonic()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.read_at < OLD.read_at THEN
    NEW.read_at := OLD.read_at;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.room_receipts_monotonic() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS room_receipts_monotonic ON public.room_receipts;
CREATE TRIGGER room_receipts_monotonic
  BEFORE UPDATE ON public.room_receipts
  FOR EACH ROW EXECUTE FUNCTION public.room_receipts_monotonic();

/*
  A group's background, one per member and shown to nobody else.

  A second table rather than a column on `chat_backgrounds` because that one is
  keyed `(owner_id, peer_id)` with `peer_id` a foreign key into `profiles`, and
  a room id is not a profile id. Two tables, each with a real key and a real
  reference, is cheaper to reason about than one whose key can be half-set.

  Sealed for the reason 0039 gives, only more so: the object lives in the
  room's storage folder, which `is_room_member()` opens to every member. That
  policy was written for attachments the group shares; a background is not one.
  The key columns are NOT NULL here — unlike `chat_backgrounds`, no plaintext
  group background has ever existed, so there is nothing to stay compatible
  with.
*/

CREATE TABLE IF NOT EXISTS public.room_backgrounds (
  owner_id   uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  room_id    uuid NOT NULL REFERENCES public.rooms(id)    ON DELETE CASCADE,
  media_path text NOT NULL,

  -- The image's file key, sealed under the owner's vault key. Not null: see
  -- the header — there are no pre-seal rows to be compatible with.
  key_ciphertext text NOT NULL,
  key_nonce      text NOT NULL,

  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_id, room_id),
  CONSTRAINT room_backgrounds_path_length CHECK (char_length(media_path) BETWEEN 1 AND 512)
);

-- The PK indexes (owner_id, room_id); room_id needs its own for the FK.
CREATE INDEX IF NOT EXISTS room_backgrounds_room_idx
  ON public.room_backgrounds (room_id);

ALTER TABLE public.room_backgrounds ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.room_backgrounds FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.room_backgrounds TO authenticated;

DROP TRIGGER IF EXISTS room_backgrounds_set_updated_at ON public.room_backgrounds;
CREATE TRIGGER room_backgrounds_set_updated_at
  BEFORE UPDATE ON public.room_backgrounds
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- Your own row and nobody else's. A background is not shared, so there is no
-- case in which another member should see that one exists, let alone its path.
DROP POLICY IF EXISTS "room_backgrounds_select_own" ON public.room_backgrounds;
CREATE POLICY "room_backgrounds_select_own" ON public.room_backgrounds
  FOR SELECT TO authenticated
  USING ((select auth.uid()) = owner_id);

-- Membership is checked on write as well as ownership: without it a row could
-- be planted for a room the writer has no part in, naming a path in that
-- room's folder.
DROP POLICY IF EXISTS "room_backgrounds_insert_own" ON public.room_backgrounds;
CREATE POLICY "room_backgrounds_insert_own" ON public.room_backgrounds
  FOR INSERT TO authenticated
  WITH CHECK ((select auth.uid()) = owner_id AND public.is_room_member(room_id));

-- Replacing a background is an upsert, so the same gate has to hold on UPDATE.
DROP POLICY IF EXISTS "room_backgrounds_update_own" ON public.room_backgrounds;
CREATE POLICY "room_backgrounds_update_own" ON public.room_backgrounds
  FOR UPDATE TO authenticated
  USING ((select auth.uid()) = owner_id)
  WITH CHECK ((select auth.uid()) = owner_id AND public.is_room_member(room_id));

-- Deliberately ownership only. Somebody removed from a group must still be
-- able to clear the row they left behind.
DROP POLICY IF EXISTS "room_backgrounds_delete_own" ON public.room_backgrounds;
CREATE POLICY "room_backgrounds_delete_own" ON public.room_backgrounds
  FOR DELETE TO authenticated
  USING ((select auth.uid()) = owner_id);
-- ===========================================================================
-- 8. Disappearing messages
-- ===========================================================================

/*
  The row is deleted rather than flagged. A tombstone is a row that still
  exists, and the app's transparency screen lists every row keyed to the user —
  so a flagged-but-present message would have to appear there, and it would be
  right to. Deleting is the only version of this feature that survives the
  app's own claims about itself.

  The pair is normalized with least/greatest so there is exactly one row per
  conversation regardless of who sets it, and the two sides cannot end up
  holding different timers. `normalizePair()` in src/lib/disappearing.ts and
  the `timers_normalized` CHECK below must not drift.

  An attachment's per-file key lives only on the message row, so deleting the
  row destroys the key and the ciphertext left in Storage is unopenable by
  anyone, including the server.
*/
CREATE TABLE IF NOT EXISTS public.conversation_timers (
  user_a      uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  user_b      uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  ttl_seconds integer,
  set_by      uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_a, user_b),
  -- <= rather than <: the self-chat (user_a = user_b) is a conversation like
  -- any other and gets a timer like any other.
  CONSTRAINT timers_normalized CHECK (user_a <= user_b),
  CONSTRAINT timers_positive CHECK (ttl_seconds IS NULL OR ttl_seconds > 0)
);

ALTER TABLE public.conversation_timers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS timers_select_participant ON public.conversation_timers;
CREATE POLICY timers_select_participant ON public.conversation_timers
  FOR SELECT TO authenticated
  USING (auth.uid() IN (user_a, user_b));

-- No INSERT or UPDATE policy: writes go through set_conversation_timer(),
-- which is the only thing that can normalize the pair correctly and record
-- who changed it.
-- Read-only to the client for the same reason (0052).
REVOKE ALL ON public.conversation_timers FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.conversation_timers TO authenticated;

/*
  A timer the sender can decline to honour is not a timer. The trigger reads
  the conversation's own setting and assigns unconditionally, so a modified
  client that supplied its own expires_at has it replaced. That overwrite is
  the whole point of doing this in the database.
*/
CREATE OR REPLACE FUNCTION public.stamp_message_expiry()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  ttl integer;
BEGIN
  SELECT t.ttl_seconds INTO ttl
  FROM public.conversation_timers t
  WHERE t.user_a = least(NEW.user_id, NEW.receiver_id)
    AND t.user_b = greatest(NEW.user_id, NEW.receiver_id);

  -- Assigned unconditionally, so a client that supplied its own value has it
  -- replaced. That overwrite is the whole point of doing this here.
  NEW.expires_at := CASE WHEN ttl IS NULL THEN NULL ELSE now() + make_interval(secs => ttl) END;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS messages_stamp_expiry ON public.messages;
CREATE TRIGGER messages_stamp_expiry
  BEFORE INSERT ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.stamp_message_expiry();

CREATE OR REPLACE FUNCTION public.stamp_room_message_expiry()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  ttl integer;
BEGIN
  SELECT r.ttl_seconds INTO ttl FROM public.rooms r WHERE r.id = NEW.room_id;
  NEW.expires_at := CASE WHEN ttl IS NULL THEN NULL ELSE now() + make_interval(secs => ttl) END;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS room_messages_stamp_expiry ON public.room_messages;
CREATE TRIGGER room_messages_stamp_expiry
  BEFORE INSERT ON public.room_messages
  FOR EACH ROW EXECUTE FUNCTION public.stamp_room_message_expiry();

-- The other side of that comparison (0057). The app never sent `created_at`,
-- but the column was writable on insert, so a member could date a message to
-- before a newer member joined and keep it out of their view.
DROP TRIGGER IF EXISTS room_messages_stamp_created ON public.room_messages;
CREATE TRIGGER room_messages_stamp_created
  BEFORE INSERT ON public.room_messages
  FOR EACH ROW EXECUTE FUNCTION public.stamp_created_at();

CREATE OR REPLACE FUNCTION public.set_conversation_timer(peer uuid, ttl integer)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
BEGIN
  IF me IS NULL THEN
    RAISE EXCEPTION 'not authenticated';
  END IF;
  IF ttl IS NOT NULL AND ttl <= 0 THEN
    RAISE EXCEPTION 'timer must be positive or null';
  END IF;
  -- Only a contact, and only while neither side has blocked (0053). Before,
  -- any account could call this with any peer id, and a contact removed from
  -- the list could go on changing the timer on the old conversation.
  IF peer <> me AND NOT EXISTS (
    SELECT 1 FROM public.friendships f
    WHERE f.status = 'accepted'
      AND ((f.requester_id = me AND f.addressee_id = peer)
        OR (f.requester_id = peer AND f.addressee_id = me))
  ) THEN
    RAISE EXCEPTION 'not a contact';
  END IF;
  IF public.is_blocked_pair(me, peer) THEN
    RAISE EXCEPTION 'conversation is blocked';
  END IF;

  INSERT INTO public.conversation_timers (user_a, user_b, ttl_seconds, set_by, updated_at)
  VALUES (least(me, peer), greatest(me, peer), ttl, me, now())
  ON CONFLICT (user_a, user_b) DO UPDATE
    SET ttl_seconds = EXCLUDED.ttl_seconds,
        set_by      = EXCLUDED.set_by,
        updated_at  = EXCLUDED.updated_at;
END;
$$;

CREATE OR REPLACE FUNCTION public.set_room_timer(target uuid, ttl integer)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
BEGIN
  IF me IS NULL OR NOT public.is_room_member(target) THEN
    RAISE EXCEPTION 'not a member of that room';
  END IF;
  IF ttl IS NOT NULL AND ttl <= 0 THEN
    RAISE EXCEPTION 'timer must be positive or null';
  END IF;

  UPDATE public.rooms
     SET ttl_seconds = ttl, ttl_set_by = me, ttl_set_at = now()
   WHERE id = target;
END;
$$;

REVOKE ALL ON FUNCTION public.set_conversation_timer(uuid, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_room_timer(uuid, integer)         FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_conversation_timer(uuid, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_room_timer(uuid, integer)         TO authenticated;

-- The trigger functions are fired by the executor, never called by name.
REVOKE ALL ON FUNCTION public.stamp_message_expiry()      FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.stamp_room_message_expiry() FROM PUBLIC, anon, authenticated;

/*
  The sweep. Scheduled by pg_cron every minute — see the note at the bottom of
  this file, because cron.schedule cannot live in a re-runnable script.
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

/*
  An attachment leaves with its message (0062). A delete, the media trim and
  any other write that takes `media_path` or `media_thumb_path` off a row
  deletes the object it named, in the same transaction. The 1:1 client used to
  remove the full-size file and forget the preview; a group removed neither,
  and a room folder has no DELETE policy, so every deleted group attachment
  stayed in the bucket for good.

  Only an object the row's sender uploaded. That is what keeps this from being
  a way round the room folder's missing DELETE policy: a member who repoints
  their own row at somebody else's file and then clears it deletes nothing.
  `owner` and `owner_id` are both checked because the platform writes both,
  and which one an old object carries depends on when it was uploaded.
*/
CREATE OR REPLACE FUNCTION public.drop_replaced_media()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  sender uuid;
  doomed text[];
  previous text;
BEGIN
  -- Two statements rather than one expression: plpgsql resolves a record's
  -- field when the statement runs, and `messages` has no `sender_id`.
  IF TG_TABLE_NAME = 'messages' THEN
    sender := OLD.user_id;
  ELSE
    sender := OLD.sender_id;
  END IF;

  doomed := array_remove(ARRAY[
    CASE WHEN NEW.media_path IS DISTINCT FROM OLD.media_path THEN OLD.media_path END,
    CASE WHEN NEW.media_thumb_path IS DISTINCT FROM OLD.media_thumb_path
         THEN OLD.media_thumb_path END
  ], NULL);
  IF cardinality(doomed) = 0 THEN
    RETURN NULL;
  END IF;

  -- The Storage API's own flag (0054), transaction-local, and put back after.
  previous := current_setting('storage.allow_delete_query', true);
  PERFORM set_config('storage.allow_delete_query', 'true', true);
  DELETE FROM storage.objects o
   WHERE o.bucket_id = 'chat-media'
     AND o.name = ANY (doomed)
     AND (o.owner = sender OR o.owner_id = sender::text);
  PERFORM set_config('storage.allow_delete_query', coalesce(previous, 'false'), true);
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.drop_replaced_media() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS messages_drop_replaced_media ON public.messages;
CREATE TRIGGER messages_drop_replaced_media
  AFTER UPDATE OF media_path, media_thumb_path ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.drop_replaced_media();

DROP TRIGGER IF EXISTS room_messages_drop_replaced_media ON public.room_messages;
CREATE TRIGGER room_messages_drop_replaced_media
  AFTER UPDATE OF media_path, media_thumb_path ON public.room_messages
  FOR EACH ROW EXECUTE FUNCTION public.drop_replaced_media();

/*
  One pinned message per conversation.

  The row holds a pointer and nothing else: the message is already in
  `messages` or `room_messages`, already sealed, already readable by exactly
  the right people. A pin carrying a copy of the text would be a second copy of
  a body outside the encrypted column — which is what 0023 exists to prevent —
  and it would go stale the moment the message was edited.

  One per conversation rather than a list: a list of pins is a second thread
  with its own ordering, and it gets long enough to need scrolling, at which
  point it is the conversation again. The primary key is the conversation, so
  pinning a second message replaces the first.

  Writes go through `set_conversation_pin` / `set_room_pin`, which are the only
  things that can normalize the pair, check that the message belongs to the
  conversation it is being pinned in, and record who pinned it truthfully.
  Either participant — any member, in a group — may unpin: it is everybody's
  screen, and a pin one person cannot remove is a lever that does not belong in
  an app with no moderation.
*/

-- ===========================================================================
-- One-to-one
-- ===========================================================================

CREATE TABLE IF NOT EXISTS public.conversation_pins (
  user_a     uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  user_b     uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  message_id uuid NOT NULL REFERENCES public.messages(id) ON DELETE CASCADE,
  pinned_by  uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  pinned_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_a, user_b),
  -- <= rather than <: the self-chat is a conversation like any other and can
  -- pin a note to itself like any other.
  CONSTRAINT pins_normalized CHECK (user_a <= user_b)
);

-- The PK indexes the pair; the message needs its own index for the FK's
-- cascade, which otherwise scans this table on every message delete.
CREATE INDEX IF NOT EXISTS conversation_pins_message_idx
  ON public.conversation_pins (message_id);

ALTER TABLE public.conversation_pins ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.conversation_pins FROM anon;
-- No INSERT or UPDATE grant: writes go through `set_conversation_pin()`, which
-- is the only thing that can normalize the pair and record who pinned it.
-- DELETE is granted because unpinning has nothing to normalize — the row is
-- already found by the pair the reader is a member of.
GRANT SELECT, DELETE ON public.conversation_pins TO authenticated;

DROP POLICY IF EXISTS pins_select_participant ON public.conversation_pins;
CREATE POLICY pins_select_participant ON public.conversation_pins
  FOR SELECT TO authenticated
  USING ((select auth.uid()) IN (user_a, user_b));

-- Either participant may unpin, deliberately. A pin is shown to both of them
-- and takes space at the top of both their screens; one person being able to
-- put something there that the other cannot remove is a small lever that does
-- not belong in a two-person app with no moderation.
DROP POLICY IF EXISTS pins_delete_participant ON public.conversation_pins;
CREATE POLICY pins_delete_participant ON public.conversation_pins
  FOR DELETE TO authenticated
  USING ((select auth.uid()) IN (user_a, user_b));

CREATE OR REPLACE FUNCTION public.set_conversation_pin(peer uuid, target uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
BEGIN
  IF me IS NULL THEN
    RAISE EXCEPTION 'not authenticated';
  END IF;

  -- A pin is a line on the other person's screen; a block closes that too.
  IF public.is_blocked_pair(me, peer) THEN
    RAISE EXCEPTION 'conversation is blocked';
  END IF;

  -- The message must be one of this conversation's, not merely one the caller
  -- can see. Without this a pin could point the peer's client at a row from a
  -- different conversation — which their RLS would refuse to open, leaving a
  -- permanent unreadable banner at the top of their screen.
  IF NOT EXISTS (
    SELECT 1 FROM public.messages m
    WHERE m.id = target
      AND m.deleted_at IS NULL
      -- `user_id`, not `sender_id`: that is `room_messages`' name for the
      -- sender. 0048 shipped with the wrong one here and every 1:1 pin failed
      -- at runtime, because plpgsql does not resolve a body until it runs.
      AND ((m.user_id = me AND m.receiver_id = peer)
        OR (m.user_id = peer AND m.receiver_id = me))
  ) THEN
    RAISE EXCEPTION 'message is not part of that conversation';
  END IF;

  INSERT INTO public.conversation_pins (user_a, user_b, message_id, pinned_by, pinned_at)
  VALUES (least(me, peer), greatest(me, peer), target, me, now())
  ON CONFLICT (user_a, user_b) DO UPDATE
    SET message_id = EXCLUDED.message_id,
        pinned_by  = EXCLUDED.pinned_by,
        pinned_at  = EXCLUDED.pinned_at;
END;
$$;

-- ===========================================================================
-- Groups
-- ===========================================================================

CREATE TABLE IF NOT EXISTS public.room_pins (
  room_id    uuid PRIMARY KEY REFERENCES public.rooms(id) ON DELETE CASCADE,
  message_id uuid NOT NULL REFERENCES public.room_messages(id) ON DELETE CASCADE,
  pinned_by  uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  pinned_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS room_pins_message_idx
  ON public.room_pins (message_id);

ALTER TABLE public.room_pins ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.room_pins FROM anon;
GRANT SELECT, DELETE ON public.room_pins TO authenticated;

DROP POLICY IF EXISTS room_pins_select_member ON public.room_pins;
CREATE POLICY room_pins_select_member ON public.room_pins
  FOR SELECT TO authenticated
  USING (public.is_room_member(room_id));

-- Any member may unpin, not only whoever pinned it and not only the owner.
-- Same reasoning as the 1:1 policy above: it is everybody's screen.
DROP POLICY IF EXISTS room_pins_delete_member ON public.room_pins;
CREATE POLICY room_pins_delete_member ON public.room_pins
  FOR DELETE TO authenticated
  USING (public.is_room_member(room_id));

CREATE OR REPLACE FUNCTION public.set_room_pin(target_room uuid, target uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
BEGIN
  IF me IS NULL OR NOT public.is_room_member(target_room) THEN
    RAISE EXCEPTION 'not a member of that room';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.room_messages rm
    WHERE rm.id = target
      AND rm.room_id = target_room
      AND rm.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'message is not part of that room';
  END IF;

  INSERT INTO public.room_pins (room_id, message_id, pinned_by, pinned_at)
  VALUES (target_room, target, me, now())
  ON CONFLICT (room_id) DO UPDATE
    SET message_id = EXCLUDED.message_id,
        pinned_by  = EXCLUDED.pinned_by,
        pinned_at  = EXCLUDED.pinned_at;
END;
$$;

REVOKE ALL ON FUNCTION public.set_conversation_pin(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_room_pin(uuid, uuid)         FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_conversation_pin(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_room_pin(uuid, uuid)         TO authenticated;
-- ===========================================================================
-- 9. Push infrastructure
-- ===========================================================================

/*
  Every table here is server-side. RLS is on and none has a policy — that
  absence IS the lockdown, since RLS with no policy fails closed. They are
  reached by the service role and by the trigger below, and by nothing else.

  This path is opt-in and inert until `push_config` holds a row: without one
  the trigger returns immediately. The live project has no row, and background
  notifications go through OneSignal (`functions/send-push` is the older Web
  Push transport). It exists so delivery does not depend on the sender's
  browser outliving the request — sending a message and locking the phone
  aborts a client-side invoke mid-flight, and the receiver is never told.
*/

-- One row per message that has been pushed, so the database trigger and a
-- client-side invoke can both fire without the receiver getting two banners.
CREATE TABLE IF NOT EXISTS public.message_pushes (
  message_id uuid PRIMARY KEY REFERENCES public.messages(id) ON DELETE CASCADE,
  sent_at    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.message_pushes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.message_pushes FROM PUBLIC, anon, authenticated;

/*
  When a conversation last made a receiver's phone make a noise, and how many
  times in a row it has done so without being read.

  `send-push` climbs a ladder rather than holding one flat window: the first
  message rings, the next two ring while the burst is still happening, and
  after that it is one sound every forty seconds. A single sound for a whole
  burst was the previous rule and it lost messages — a phone in a pocket
  reported six of them once and then stayed quiet. The anchor is the last
  *alert*, which is why it is stored rather than derived from `messages`:
  derived, a steady stream just inside the window always has a predecessor
  inside it, and that conversation would go quiet permanently.

  `streak` resets to 1 when the receiver catches up — their `message_receipts`
  read watermark passing the message we rang about — or after five minutes of
  silence. That read reset is the part a timer alone cannot do: reading a chat
  and putting the phone down should not buy the reply half a minute of silence.

  It is a coarser shadow of what `messages` already records — one row per pair,
  overwritten in place — which is what makes it preferable to the alternative
  of the client telling the server which chat is open. See `0035_push_alerts`
  and `0038_alert_ladder`.
*/
CREATE TABLE IF NOT EXISTS public.push_alerts (
  receiver_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  sender_id   uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  -- Silent deliveries deliberately do not touch this: they are the ones inside
  -- the window, and moving the anchor for them is what would slide it forever.
  alerted_at  timestamptz NOT NULL DEFAULT now(),
  -- How far up the ladder this conversation has climbed, clamped by the client
  -- to its last rung. An old row starts at the bottom, which is the safe
  -- direction: a conversation that has been quiet gets heard.
  streak      integer NOT NULL DEFAULT 1,
  PRIMARY KEY (receiver_id, sender_id)
);
ALTER TABLE public.push_alerts ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.push_alerts FROM anon;
REVOKE ALL ON public.push_alerts FROM authenticated;

-- A table rather than a database setting: `ALTER DATABASE ... SET` needs
-- privileges the Supabase SQL editor does not hand out, and Vault would tie
-- this schema to a specific project's key ids.
CREATE TABLE IF NOT EXISTS public.push_config (
  id             boolean PRIMARY KEY DEFAULT true CHECK (id),
  function_url   text NOT NULL,
  trigger_secret text NOT NULL,
  updated_at     timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.push_config ENABLE ROW LEVEL SECURITY;
-- The secret that authorizes the database's own call into `send-push`, and so
-- the highest-value row here. Its three sibling push tables have carried this
-- REVOKE since 0035 and 0037; it did not, until 0052.
REVOKE ALL ON public.push_config FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.notify_push_on_message()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cfg public.push_config%ROWTYPE;
BEGIN
  -- Soft-deleted on arrival shouldn't notify; nor should anything before the
  -- function has been configured.
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT * INTO cfg FROM public.push_config LIMIT 1;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  PERFORM net.http_post(
    url     := cfg.function_url,
    headers := jsonb_build_object(
                 'Content-Type', 'application/json',
                 'x-push-secret', cfg.trigger_secret
               ),
    body    := jsonb_build_object('message_id', NEW.id),
    timeout_milliseconds := 5000
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  -- A notification is never worth failing a send over. If the HTTP call can't
  -- be queued the message still stores, and the sender's own invoke (which is
  -- still in place) remains as the second path.
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.notify_push_on_message() FROM PUBLIC, anon, authenticated;

-- The WHEN clause, not the function body, is what stops a note you wrote to
-- yourself arriving on the phone in your pocket as a banner about something
-- you just typed. `send-push` refuses self-addressed messages on its own too,
-- so this is not the only defence.
DROP TRIGGER IF EXISTS notify_push_on_message ON public.messages;
CREATE TRIGGER notify_push_on_message
  AFTER INSERT ON public.messages
  FOR EACH ROW
  WHEN (NEW.user_id <> NEW.receiver_id)
  EXECUTE FUNCTION public.notify_push_on_message();

/*
  The same path for a room, and separate tables rather than the two above,
  because both of those are keyed on something that cannot hold a room:
  `message_pushes.message_id` references `messages`, and `push_alerts` is keyed
  on a *sender*. A room's cooldown has to be per room — a busy group is one
  conversation, and six people talking in it must not each carry their own
  30-second licence to make the same phone ring.
*/
CREATE TABLE IF NOT EXISTS public.room_message_pushes (
  message_id uuid PRIMARY KEY REFERENCES public.room_messages(id) ON DELETE CASCADE,
  sent_at    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.room_message_pushes ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.room_message_pushes FROM anon;
REVOKE ALL ON public.room_message_pushes FROM authenticated;

CREATE TABLE IF NOT EXISTS public.room_push_alerts (
  receiver_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  room_id     uuid NOT NULL REFERENCES public.rooms(id) ON DELETE CASCADE,
  alerted_at  timestamptz NOT NULL DEFAULT now(),
  -- The same ladder as `push_alerts`, reset by `room_receipts.read_at`.
  streak      integer NOT NULL DEFAULT 1,
  PRIMARY KEY (receiver_id, room_id)
);
ALTER TABLE public.room_push_alerts ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.room_push_alerts FROM anon;
REVOKE ALL ON public.room_push_alerts FROM authenticated;

CREATE OR REPLACE FUNCTION public.notify_push_on_room_message()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cfg public.push_config%ROWTYPE;
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT * INTO cfg FROM public.push_config LIMIT 1;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  PERFORM net.http_post(
    url     := cfg.function_url,
    headers := jsonb_build_object(
                 'Content-Type', 'application/json',
                 'x-push-secret', cfg.trigger_secret
               ),
    body    := jsonb_build_object('room_message_id', NEW.id),
    timeout_milliseconds := 5000
  );

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.notify_push_on_room_message() FROM PUBLIC, anon, authenticated;

-- No WHEN clause: there is no self-addressed room message. The fan-out in
-- `send-push` excludes the sender, which is where that exclusion belongs when
-- the audience is a participant list rather than one column.
DROP TRIGGER IF EXISTS notify_push_on_room_message ON public.room_messages;
CREATE TRIGGER notify_push_on_room_message
  AFTER INSERT ON public.room_messages
  FOR EACH ROW
  EXECUTE FUNCTION public.notify_push_on_room_message();

-- ===========================================================================
-- 10. Theme grants
-- ===========================================================================

/*
  A theme pack is normally owned because it was bought, and RevenueCat is the
  only record of that. This table is how a pack reaches an account for a demo,
  a review build, a press screenshot or a refund gesture without either
  charging for it or shipping a debug switch in the client.

  There is no INSERT policy and the privilege is revoked. A grant the client
  could write is not a grant — it is a free unlock for anyone who can read the
  network tab, and the six packs are the only revenue this product has.
*/
CREATE TABLE IF NOT EXISTS public.theme_grants (
  user_id    uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  pack_id    text NOT NULL,
  -- Why this account has it: 'showcase', 'review build', 'refund'. Read by a
  -- human six months from now who is deciding whether it can be removed.
  note       text,
  granted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, pack_id)
);

ALTER TABLE public.theme_grants ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS theme_grants_select_own ON public.theme_grants;
CREATE POLICY theme_grants_select_own ON public.theme_grants
  FOR SELECT TO authenticated
  USING (auth.uid() = user_id);

-- RLS alone would already refuse the write; revoking the privilege means a
-- policy added carelessly later cannot quietly open the till.
REVOKE ALL ON public.theme_grants FROM anon;
REVOKE ALL ON public.theme_grants FROM authenticated;
GRANT SELECT ON public.theme_grants TO authenticated;

-- Must match `PACKS` in src/lib/purchases.ts; theme-grants.test.ts reads
-- 0030_theme_grants.sql and fails if a pack in the client is missing.
CREATE OR REPLACE FUNCTION public.all_theme_packs()
RETURNS text[]
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT ARRAY[
    'pack.midnight',
    'pack.paper',
    'pack.terminal',
    'pack.sunset',
    'pack.sakura',
    'pack.graphite'
  ]::text[];
$$;

/*
  SECURITY DEFINER because auth.users is not readable by anyone else, and an
  email is the only handle a human running this actually has. That makes the
  EXECUTE grant the whole security story, which is why it is revoked from every
  role — including `authenticated`, which would otherwise be able to award
  itself the entire catalogue with one RPC call.
*/
CREATE OR REPLACE FUNCTION public.grant_theme_packs(
  p_email    text,
  p_pack_ids text[] DEFAULT NULL,
  p_note     text DEFAULT 'showcase'
)
RETURNS TABLE (pack_id text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
-- The RETURNS TABLE column is itself a plpgsql variable named pack_id, which
-- makes the ON CONFLICT target below ambiguous and the function fail at call
-- time rather than at creation. Column wins.
#variable_conflict use_column
DECLARE
  v_user_id uuid;
BEGIN
  SELECT id INTO v_user_id FROM auth.users WHERE lower(email) = lower(p_email);
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'no account with email %', p_email;
  END IF;
  -- The foreign key would say this too, but as a constraint violation naming a
  -- uuid nobody typed. An account can exist without a profile row between
  -- signup and the trigger that creates one.
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = v_user_id) THEN
    RAISE EXCEPTION 'account % has no profile row yet', p_email;
  END IF;

  RETURN QUERY
  INSERT INTO public.theme_grants AS g (user_id, pack_id, note)
  SELECT v_user_id, p.id, p_note
    FROM unnest(COALESCE(p_pack_ids, public.all_theme_packs())) AS p(id)
  ON CONFLICT (user_id, pack_id) DO UPDATE SET note = EXCLUDED.note
  RETURNING g.pack_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_theme_grants(
  p_email    text,
  p_pack_ids text[] DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user_id uuid;
  v_removed integer;
BEGIN
  SELECT id INTO v_user_id FROM auth.users WHERE lower(email) = lower(p_email);
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'no account with email %', p_email;
  END IF;

  DELETE FROM public.theme_grants
   WHERE user_id = v_user_id
     AND (p_pack_ids IS NULL OR pack_id = ANY (p_pack_ids));
  GET DIAGNOSTICS v_removed = ROW_COUNT;
  RETURN v_removed;
END;
$$;

REVOKE ALL ON FUNCTION public.all_theme_packs() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.grant_theme_packs(text, text[], text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.revoke_theme_grants(text, text[]) FROM PUBLIC, anon, authenticated;

-- ===========================================================================
-- 11. The RPCs the client calls
-- ===========================================================================

/*
  The sidebar, in one round trip.

  It returns no message text, because there is none the server could return —
  previews come from the device's local mirror. What it does return is
  metadata the server legitimately has: ordering, who spoke last, and whether
  the last thing was an attachment.

  SECURITY INVOKER (the default): the existing RLS on friendships, profiles and
  messages already scopes every row this reads, so no elevated rights are
  needed. A friend you have not accepted produces no row.

  UNION ALL, not UNION: `peers` cannot already contain the caller — no
  friendship names you as your own friend — so deduplicating would only cost a
  sort. The self row is always present, which is how a never-used notes chat
  still appears.
*/
CREATE OR REPLACE FUNCTION public.conversation_list()
RETURNS TABLE(
  peer_id uuid,
  display_name text,
  avatar_url text,
  last_media_type text,
  last_sender_id uuid,
  last_at timestamptz,
  last_seen_at timestamptz
)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH peers AS (
    SELECT CASE
             WHEN f.requester_id = (select auth.uid()) THEN f.addressee_id
             ELSE f.requester_id
           END AS peer_id
    FROM public.friendships f
    WHERE f.status = 'accepted'
      AND (select auth.uid()) IN (f.requester_id, f.addressee_id)
    UNION ALL
    -- The conversation with yourself, always present.
    SELECT (select auth.uid())
  ),
  latest AS (
    SELECT DISTINCT ON (p.peer_id)
           p.peer_id,
           m.media_type AS last_media_type,
           m.user_id    AS last_sender_id,
           m.created_at AS last_at
    FROM peers p
    LEFT JOIN public.messages m
      ON m.deleted_at IS NULL
     AND (
           (m.user_id = (select auth.uid()) AND m.receiver_id = p.peer_id)
           OR (m.user_id = p.peer_id AND m.receiver_id = (select auth.uid()))
         )
    ORDER BY p.peer_id, m.created_at DESC NULLS LAST
  )
  SELECT l.peer_id,
         pr.display_name,
         pr.avatar_url,
         l.last_media_type,
         l.last_sender_id,
         l.last_at,
         pr.last_seen_at
  FROM latest l
  JOIN public.profiles pr ON pr.id = l.peer_id;
$$;

REVOKE ALL ON FUNCTION public.conversation_list() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.conversation_list() TO authenticated;

/*
  Per-peer unread tally.

  Own-sent messages are excluded, which does two things. It stops every
  self-note counting as unread forever — `no_self_receipt` forbids the
  (me, me) watermark row from existing, so `r.read_at IS NULL` would be
  permanently true and the badge would climb with every note and never come
  down. And it hardens the ordinary case: a message you sent could never be
  unread to you either.
*/
CREATE OR REPLACE FUNCTION public.unread_counts()
RETURNS TABLE (peer_id uuid, unread bigint)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT m.user_id AS peer_id, count(*) AS unread
  FROM public.messages m
  LEFT JOIN public.message_receipts r
    ON r.user_id = (select auth.uid())
   AND r.peer_id = m.user_id
  WHERE m.receiver_id = (select auth.uid())
    AND m.user_id <> (select auth.uid())
    AND m.deleted_at IS NULL
    AND (r.read_at IS NULL OR m.created_at > r.read_at)
  GROUP BY m.user_id;
$$;

REVOKE ALL ON FUNCTION public.unread_counts() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.unread_counts() TO authenticated;

/*
  The room list with member counts, in one round trip. Client-side this is one
  query for rooms, one for participants and one for the newest message per
  room, then a join in JavaScript — three requests on every sidebar refresh.
*/
CREATE OR REPLACE FUNCTION public.rooms_for_me()
RETURNS TABLE (
  id               uuid,
  title            text,
  title_ciphertext text,
  title_nonce      text,
  created_by       uuid,
  created_at       timestamptz,
  member_count     bigint,
  last_at          timestamptz
)
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT r.id,
         r.title,
         r.title_ciphertext,
         r.title_nonce,
         r.created_by,
         r.created_at,
         (SELECT count(*) FROM public.room_participants p WHERE p.room_id = r.id),
         (SELECT max(m.created_at) FROM public.room_messages m WHERE m.room_id = r.id)
    FROM public.rooms r
   WHERE EXISTS (
           SELECT 1 FROM public.room_participants me
            WHERE me.room_id = r.id AND me.user_id = (SELECT auth.uid())
         )
   ORDER BY coalesce(
              (SELECT max(m.created_at) FROM public.room_messages m WHERE m.room_id = r.id),
              r.created_at
            ) DESC;
$$;

REVOKE ALL ON FUNCTION public.rooms_for_me() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rooms_for_me() TO authenticated;

/*
  The table names in `public`, for the transparency screen.

  A hard-coded list of "what the server knows" goes stale the moment a
  migration adds a table, and it goes stale silently — the screen would keep
  making a true-sounding claim about a database that had changed underneath it.
  Reading the real list lets the client render "there is a table here nobody
  has described" instead of a confident lie.

  An RPC rather than a view because information_schema is not exposed through
  PostgREST, and exposing it would hand out far more than names. Table names
  are not user data: every one of them is in this repository.
*/
CREATE OR REPLACE FUNCTION public.public_table_names()
RETURNS TABLE (table_name text)
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT c.relname::text
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname = 'public'
     AND c.relkind = 'r'
   ORDER BY c.relname;
$$;

REVOKE ALL ON FUNCTION public.public_table_names() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.public_table_names() TO authenticated;

/*
  And the columns of those tables, for the same screen and the same reason
  (0043).

  The table list above catches a table nobody described. Columns are what the
  cards actually make claims about — "server reads: user_id, receiver_id,
  created_at" is a hand-written list, and a hand-written list drifts. This is
  what lets the screen notice that it has, and say so, rather than going on
  describing a database that has changed underneath it.

  Names only, and only from `public`: no types, no defaults, no contents.
  Dropped columns and Postgres's own system columns are excluded, or the screen
  would report `ctid` and every column ever removed as things the server holds
  about you.
*/
CREATE OR REPLACE FUNCTION public.public_table_columns()
RETURNS TABLE (table_name text, column_name text)
LANGUAGE sql
SECURITY DEFINER
STABLE
SET search_path = ''
AS $$
  SELECT c.relname::text, a.attname::text
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    JOIN pg_attribute a ON a.attrelid = c.oid
   WHERE n.nspname = 'public'
     AND c.relkind = 'r'
     AND a.attnum > 0
     AND NOT a.attisdropped
   ORDER BY c.relname, a.attnum;
$$;

REVOKE ALL ON FUNCTION public.public_table_columns() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.public_table_columns() TO authenticated;

-- ===========================================================================
-- 12. Realtime
-- ===========================================================================

/*
  REPLICA IDENTITY FULL on five of these: without it, a DELETE's or UPDATE's
  old record arrives as bare key columns that realtime cannot evaluate the
  SELECT policy against, and the event never reaches the client. For
  chat_backgrounds and friend_nicknames — which nobody but the owner can see —
  realtime is not what makes the feature work; it keeps one user's own devices
  in step.

  `message_reactions` is the one that was missed (fixed in 0034). The client
  subscribes to its DELETE events, and `reactions_select_participant` reads
  `message_id` — a column a default replica identity does not send — so every
  removed reaction stayed on the other person's screen until they reloaded.

  `messages` is deliberately NOT on this list. Nothing subscribes to DELETE on
  it, an UPDATE is authorized against the new record, which is complete either
  way, and FULL would copy every superseded ciphertext into the WAL on each
  edit to produce an event nobody is listening for.

  ALTER PUBLICATION ... ADD TABLE has no IF NOT EXISTS: a second run raises
  42710 and aborts the whole script. Every add is guarded so this file stays
  re-runnable.
*/
ALTER TABLE public.friendships       REPLICA IDENTITY FULL;
ALTER TABLE public.message_receipts  REPLICA IDENTITY FULL;
ALTER TABLE public.message_reactions REPLICA IDENTITY FULL;
ALTER TABLE public.chat_backgrounds  REPLICA IDENTITY FULL;
ALTER TABLE public.friend_nicknames  REPLICA IDENTITY FULL;
-- Removing a reaction has to reach the other members, and realtime evaluates
-- the SELECT policy against the record carried in the event.
ALTER TABLE public.room_message_reactions REPLICA IDENTITY FULL;

-- FULL for the same reason on both pin tables: unpinning is a DELETE, and the
-- other side's banner stays up pointing at a pin that is gone if the event
-- carries no old row for the SELECT policy to be evaluated against.
ALTER TABLE public.conversation_pins REPLICA IDENTITY FULL;
ALTER TABLE public.room_pins         REPLICA IDENTITY FULL;

-- Unblocking is a DELETE, and the other side has to hear the block lift.
ALTER TABLE public.blocks REPLICA IDENTITY FULL;

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'messages',
    'message_reactions',
    'message_receipts',
    'friendships',
    'chat_backgrounds',
    'friend_nicknames',
    'room_messages',
    'room_participants',
    'room_message_reactions',
    'room_receipts',
    -- INSERT events only, which carry the new record, so the SELECT policy can
    -- be evaluated against it and REPLICA IDENTITY FULL is unnecessary. The
    -- event that matters is the peer's answer landing: both sides open on it.
    'sealed_answers',
    -- A pin is one person putting a line on everybody's screen, so both sides
    -- have to hear it land and hear it go.
    'conversation_pins',
    'room_pins',
    -- Both people's screens change the moment a block is placed or lifted.
    'blocks',
    -- A friend's profile becomes readable the moment their app grants the
    -- key (0061); the list renames "Contact" to them when it hears it.
    'profile_keys'
  ] LOOP
    IF NOT EXISTS (
      SELECT 1 FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = t
    ) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END;
$$;

/*
  Private topics (0063). Presence (`presence:{a}_{b}`), 1:1 typing
  (`dm:{a}_{b}`) and a group's channel (`room:{id}`) are joined with
  `private: true`, so Realtime asks the policies below before it lets anyone
  in. Joined in public they were open to anyone holding the anon key that ships
  in the app: two ids were enough to watch somebody's status, track a fake one
  under their id, or broadcast typing into their conversation.

  Postgres changes on those channels are unaffected — they are authorised per
  row by the table's own SELECT policy, as before. The call topic stays public
  on purpose: its signals are sealed and checked (`openSignal`), and the
  lock-screen answer path joins it before the rest of the app has started.
*/
/*
  Whether the caller may join a private topic, read off its name. A pair topic
  admits the two people it names and a group topic the group's members; a name
  of any other shape admits nobody. The CASE orders the shape check before the
  uuid cast, so a malformed topic is refused rather than raising.
*/
CREATE OR REPLACE FUNCTION public.may_join_topic(topic text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN topic ~ '^(presence|dm):[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      THEN (SELECT auth.uid())::text IN (
             split_part(split_part(topic, ':', 2), '_', 1),
             split_part(split_part(topic, ':', 2), '_', 2))
    WHEN topic ~ '^room:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      THEN public.is_room_member(split_part(topic, ':', 2)::uuid)
    ELSE false
  END;
$$;

REVOKE ALL ON FUNCTION public.may_join_topic(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.may_join_topic(text) TO authenticated;

-- Receiving (SELECT) and sending or tracking (INSERT), for broadcast and
-- presence. Nothing else is carried on these topics.
DROP POLICY IF EXISTS "nearside_topics_receive" ON realtime.messages;
CREATE POLICY "nearside_topics_receive" ON realtime.messages
  FOR SELECT TO authenticated
  USING (
    realtime.messages.extension IN ('broadcast', 'presence')
    AND public.may_join_topic((SELECT realtime.topic()))
  );

DROP POLICY IF EXISTS "nearside_topics_send" ON realtime.messages;
CREATE POLICY "nearside_topics_send" ON realtime.messages
  FOR INSERT TO authenticated
  WITH CHECK (
    realtime.messages.extension IN ('broadcast', 'presence')
    AND public.may_join_topic((SELECT realtime.topic()))
  );

-- ===========================================================================
-- 13. Schema cache
-- ===========================================================================

-- PostgREST answers from a cached view of the schema. It normally picks up DDL
-- on its own, but a table created in the SQL editor can stay invisible to the
-- Data API until it does — requests fail with PGRST205 "Could not find the
-- table in the schema cache" even though the table plainly exists. Ask for the
-- reload rather than waiting for it.
NOTIFY pgrst, 'reload schema';

/*
  ===========================================================================
  Two things this file cannot do
  ===========================================================================

  1. Storage. Run `storage/setup.sql` after this file: it creates the `avatars`,
     `chat-media` and `stickers` buckets and their policies on storage.objects.

  2. The expiry sweep. pg_cron must be enabled on the project first
     (Database → Extensions → pg_cron), and cron.schedule fails with a
     duplicate-jobname error if re-run, which would make this whole file unsafe
     to re-run. Once, in the SQL editor:

       SELECT cron.schedule(
         'nearside-expire',
         '* * * * *',
         $cron$ SELECT public.expire_messages(); $cron$
       );

     Without it the columns and triggers exist and stamp correctly, and nothing
     is ever deleted. To change it later:

       SELECT cron.unschedule('nearside-expire');
*/
