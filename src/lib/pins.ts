// Keeping an attachment forever, on this phone, for free.
//
// Server-side pruning exists because Supabase storage is finite, not because
// storage is a product. Nothing is sold back to the user here: a pin takes the
// bytes the bubble already decrypted, seals them under a fresh key of its own,
// and writes them into app-private storage. The server copy then prunes on the
// ordinary schedule and the pinned copy outlives it at no cost.
//
// Sealed because the sandbox is only as private as the phone. The message text
// beside it sits in a SQLCipher file, and a pinned photo written as plaintext
// was the one decrypted thing on disk outside it. The key is kept in the pin's
// row inside that store, so reaching the file is no longer reaching the picture.
//
// App-private rather than the gallery. `Directory.Data` sits inside the app's
// sandbox, which no other app and no media scanner can read. Saving to the
// gallery is a separate action the user takes in the viewer: a pin keeps
// something in Nearside without publishing it to the phone.
import { Directory, Filesystem } from '@capacitor/filesystem';
import {
  allPins,
  localDbOwner,
  autoKeptPins,
  cachedPin,
  openLocalDb,
  pinnedIds,
  putPin,
  removePin,
  type PinnedMedia,
} from './localdb';
import { mimeForPath } from './media';
import { openFile, sealFileParts } from './media-crypto';
import type { MediaType } from './types';
import { isMobileNative } from './platform';

/** Where sealed pins live inside the sandbox. A folder of its own rather than
 *  `pins/`, where builds before sealing wrote plaintext: converting one of
 *  those writes the sealed copy beside it before the row moves, so the two
 *  names must never be the same file. */
const PIN_DIR = 'pins/sealed';

export { pinnedIds };

/*
 * The pins this account holds, in memory, so the thread can ask about every
 * message it renders without a query per bubble.
 *
 * It exists for `lib/pin-restore.ts`: a row the sender has trimmed arrives from
 * the server with no media columns at all, so "is there a pin for this id"
 * has to be answerable while rendering, synchronously, for rows that look like
 * ordinary text. Kept as a whole `Map` replaced on every change rather than
 * mutated, because `useSyncExternalStore` compares snapshots by identity.
 */
const EMPTY: ReadonlyMap<string, PinnedMedia> = new Map();
let snapshot: ReadonlyMap<string, PinnedMedia> = EMPTY;
let loaded = false;
const listeners = new Set<() => void>();

function publish(next: ReadonlyMap<string, PinnedMedia>): void {
  snapshot = next;
  for (const fn of listeners) fn();
}

function withPin(row: PinnedMedia): void {
  publish(new Map(snapshot).set(row.message_id, row));
}

function withoutPin(messageId: string): void {
  if (!snapshot.has(messageId)) return;
  const next = new Map(snapshot);
  next.delete(messageId);
  publish(next);
}

/** Fill the index from this account's store. Cheap and idempotent — there is
 *  one row per pinned attachment — so every reader may call it on mount. */
export async function loadPins(): Promise<void> {
  const rows = await allPins();
  loaded = true;
  publish(new Map(rows.map((row) => [row.message_id, row])));
  if (isMobileNative()) void sealLegacyPins().catch(() => {});
}

/** True once the store has answered. Until then the snapshot is empty for the
 *  ordinary reason (no pins) and for the misleading one (not read yet), and a
 *  caller that must not act on the difference can tell them apart. */
export function pinsLoaded(): boolean {
  return loaded;
}

export function pinsSnapshot(): ReadonlyMap<string, PinnedMedia> {
  return snapshot;
}

export function subscribePins(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** Drop the index on sign-out and on an account switch. The pins themselves
 *  live in the account's own store; what must not survive is this copy, which
 *  would otherwise answer the next account's thread with the last one's
 *  message ids. Every per-account cache belongs in `releaseAccount`. */
export function forgetPinIndex(): void {
  loaded = false;
  publish(EMPTY);
}

function pinPath(messageId: string, objectPath: string, tag = ''): string {
  // Read off the last segment, not the whole path: a dot anywhere in a folder
  // name would otherwise be taken for the extension of a file that has none.
  const name = objectPath.split('/').pop() ?? '';
  const dot = name.lastIndexOf('.');
  const ext = dot > 0 ? name.slice(dot + 1) : '';
  // Named for the message, not the object: two forwards of the same file share
  // an object path, and one being unpinned would delete the other's bytes.
  return `${PIN_DIR}/${messageId}${tag}${ext ? `.${ext}` : ''}`;
}

/*
  Base64 both ways, in pieces rather than in one breath.

  Capacitor's Filesystem takes and returns base64, so a pinned file crosses the
  bridge as text — and text in this engine is two bytes a character. Building
  one whole intermediate string first is what made pinning a video the same
  problem as sending one: a 50 MB file went through a 100 MB binary string on
  its way to a 134 MB base64 one, and the phone had to hold both at once.

  Both loops therefore carry one small piece at a time. The chunk sizes are what
  make that exact: 3 bytes encode to 4 characters, so a chunk that is a multiple
  of 3 produces a whole number of base64 quads with no padding of its own, and
  the pieces concatenate to precisely what one call would have returned. The
  decode chunks in multiples of 4 for the same reason. Padding only ever appears
  at the very end, which is what lets the output be sized up front instead of
  grown.
*/
const B64_ENCODE_CHUNK = 0x8000 * 3;
const B64_DECODE_CHUNK = 0x8000 * 4;

function toBase64(bytes: Uint8Array): string {
  let out = '';
  for (let i = 0; i < bytes.length; i += B64_ENCODE_CHUNK) {
    const part = bytes.subarray(i, i + B64_ENCODE_CHUNK);
    let binary = '';
    // `String.fromCharCode(...bytes)` blows the argument limit on anything
    // larger than a small image, which is most of what gets pinned.
    for (let j = 0; j < part.length; j += 0x8000) {
      binary += String.fromCharCode(...part.subarray(j, j + 0x8000));
    }
    out += btoa(binary);
  }
  return out;
}

function fromBase64(text: string): Uint8Array {
  const padding = text.endsWith('==') ? 2 : text.endsWith('=') ? 1 : 0;
  const out = new Uint8Array(Math.max(0, (text.length / 4) * 3 - padding));
  let at = 0;
  for (let i = 0; i < text.length; i += B64_DECODE_CHUNK) {
    const binary = atob(text.slice(i, i + B64_DECODE_CHUNK));
    for (let j = 0; j < binary.length; j += 1) out[at++] = binary.charCodeAt(j);
  }
  // A file written by anything but `toBase64` above — an unpadded encoder, a
  // truncated read — would leave the tail zeroed rather than announce itself.
  return at === out.length ? out : out.subarray(0, at);
}

/** Exported for the test that proves the two agree over the awkward lengths:
 *  the chunk boundaries, and the three remainders that decide the padding. */
export const __base64ForTests = { toBase64, fromBase64 };

export async function isPinned(messageId: string): Promise<boolean> {
  return (await cachedPin(messageId)) !== null;
}

/** What the message row held when the pin was made, so a row the server has
 *  since emptied can be rendered from the kept bytes. */
export interface PinnedFrom {
  mediaType: MediaType;
  /** The message's body at that moment — '' for a picture sent with nothing
   *  written under it. The trim replaces it with a placeholder, and this is
   *  the only copy left. */
  caption: string;
}

/**
 * Writes already-decrypted bytes to app-private storage and records the pin.
 *
 * Takes plaintext rather than fetching and opening the object itself: every
 * caller is a bubble that has already done both, and doing it twice would mean
 * a second download and a second decrypt of a file that is on screen.
 */
export async function pinMedia(
  messageId: string,
  objectPath: string,
  bytes: Uint8Array,
  from: PinnedFrom,
  /** True when the retention setting kept this rather than a person choosing
   *  to. Only ever downgrades to a hand pin, never the other way — see the
   *  `auto` CASE in `putPin`. */
  auto = false
): Promise<void> {
  // A file already sealed is this same attachment, so a hand pin over an
  // auto-kept one only rewrites the row. Writing it again would also open a
  // window where the file is under a new key and the row still names the old.
  const existing = await cachedPin(messageId);
  let path = existing?.file_key ? existing.file_path : pinPath(messageId, objectPath);
  let fileKey = existing?.file_key ?? null;

  if (isMobileNative() && !fileKey) {
    path = pinPath(messageId, objectPath);
    fileKey = await writeSealed(path, bytes);
  }

  const row: PinnedMedia = {
    message_id: messageId,
    file_path: path,
    file_key: fileKey,
    pinned_at: new Date().toISOString(),
    // Copied off the row rather than looked up later: by the time it matters
    // the server row has been stripped of all three.
    media_path: objectPath,
    media_type: from.mediaType,
    caption: from.caption,
    auto,
  };
  await putPin(row);
  withPin(row);
  // A plaintext pin from an older build, now superseded by the sealed copy.
  if (existing && existing.file_path !== path) await deletePinFile(existing.file_path);
}

/** Seal `bytes` and write them to `path`, returning the key as base64. */
async function writeSealed(path: string, bytes: Uint8Array): Promise<string> {
  const { nonce, sealed, key } = await sealFileParts(bytes);
  await Filesystem.writeFile({
    path,
    // Two encodings joined rather than one over a joined array, which would
    // copy the whole ciphertext to save nothing. Exact because the nonce is
    // 24 bytes, a multiple of 3: its base64 ends on a whole quad with no
    // padding, so the join is precisely the encoding of nonce||sealed.
    data: toBase64(nonce) + toBase64(sealed),
    directory: Directory.Data,
    recursive: true,
  });
  return toBase64(key);
}

async function deletePinFile(path: string): Promise<void> {
  if (!isMobileNative()) return;
  await Filesystem.deleteFile({ path, directory: Directory.Data }).catch(() => {});
}

async function readPinFile(path: string): Promise<Uint8Array> {
  const { data } = await Filesystem.readFile({ path, directory: Directory.Data });
  return fromBase64(typeof data === 'string' ? data : await data.text());
}

/**
 * Seal every pin an older build wrote as plaintext, once per account per
 * session.
 *
 * Ordered so that no crash can strand a picture: the sealed copy is written to
 * its own path first, the row is moved to it second, and the plaintext is
 * deleted last. Stopped short anywhere, the row still names a file it can
 * open, and the next pass picks it up again.
 *
 * Runs against whichever store is open, so it checks the owner before every
 * write: an account switch mid-pass must not record one account's pin in the
 * next one's store. Passes are queued rather than run side by side, because two
 * of them converting the same file would each write it under a different key.
 */
const sealedFor = new Set<string>();
let sealQueue: Promise<void> = Promise.resolve();

export function sealLegacyPins(): Promise<void> {
  sealQueue = sealQueue.then(sealPass, sealPass);
  return sealQueue;
}

async function sealPass(): Promise<void> {
  const who = localDbOwner();
  if (!who || sealedFor.has(who)) return;
  for (const pin of await allPins()) {
    if (pin.file_key) continue;
    if (localDbOwner() !== who) return;
    // Tagged so it can never be the path `pinMedia` writes. A hand pin of this
    // same message landing mid-pass seals to the untagged name, and the
    // cleanup below would otherwise delete the file that pin just recorded.
    const path = pinPath(pin.message_id, pin.file_path, '.converted');
    try {
      const fileKey = await writeSealed(path, await readPinFile(pin.file_path));
      // Re-read: the pin may have been removed, or re-pinned, while this was
      // reading and sealing. Either way the sealed copy is not wanted.
      const current = await cachedPin(pin.message_id);
      if (localDbOwner() !== who || current?.file_path !== pin.file_path) {
        await deletePinFile(path);
        if (localDbOwner() !== who) return;
        continue;
      }
      const row = { ...current, file_path: path, file_key: fileKey };
      await putPin(row);
      withPin(row);
      await deletePinFile(pin.file_path);
    } catch {
      // The plaintext is gone or unreadable. Nothing left to seal, and
      // `pinnedObjectUrl` drops the row the first time someone asks for it.
    }
  }
  sealedFor.add(who);
}

/**
 * Keep an attachment because the retention setting says so.
 *
 * Separate from `pinMedia` only to make the call sites read as what they are,
 * and to hold the one rule that matters: a file already kept is left alone.
 * Rewriting it would restamp `pinned_at` on every scroll past the same photo,
 * and — worse — the auto pass would keep touching files somebody pinned by
 * hand, for no reason.
 */
export async function keepMedia(
  messageId: string,
  objectPath: string,
  bytes: Uint8Array,
  from: PinnedFrom
): Promise<void> {
  if (snapshot.has(messageId)) return;
  await pinMedia(messageId, objectPath, bytes, from, true);
}

/**
 * Throw away everything the retention setting kept, leaving hand-made pins
 * exactly where they are.
 *
 * The distinction is the whole reason the `auto` column exists: "free up space"
 * must never be a button that silently deletes the photograph somebody
 * deliberately kept two years ago.
 */
export async function clearAutoKeptMedia(): Promise<void> {
  const kept = await autoKeptPins();
  for (const pin of kept) {
    await deletePinFile(pin.file_path);
    await removePin(pin.message_id);
    withoutPin(pin.message_id);
  }
}

/**
 * Re-record a pinned attachment's caption after its message was edited.
 *
 * The pin copied the caption off the row precisely because the row will not
 * always have one — once the server trims the message, the pin is the only
 * copy of the words under the picture. That makes it a second place the text
 * lives, and an edit that skipped it would put the old caption back the moment
 * the trim landed.
 */
export async function repinCaption(messageId: string, caption: string): Promise<void> {
  const pin = await cachedPin(messageId);
  if (!pin || pin.caption === caption) return;
  const row = { ...pin, caption };
  await putPin(row);
  withPin(row);
}

/**
 * An object URL for the pinned copy, or null if there is no pin or the file has
 * gone. The caller owns the URL and must revoke it.
 */
export async function pinnedObjectUrl(
  messageId: string,
  kind?: MediaType | null
): Promise<string | null> {
  const pin = await cachedPin(messageId);
  if (!pin || !isMobileNative()) return null;

  try {
    const raw = await readPinFile(pin.file_path);
    const bytes = pin.file_key ? await openFile(raw, fromBase64(pin.file_key)) : raw;
    return URL.createObjectURL(
      new Blob([bytes.slice()], { type: mimeForPath(pin.file_path, kind) })
    );
  } catch {
    // The row outlived the file — a cleared cache, or a restore that did not
    // carry the sandbox, or the file no longer opens under the row's key.
    // Drop the row so the UI stops promising a copy it does not have, and drop
    // it from the index too: left there, `restorePinned` would go on rebuilding
    // a bubble around bytes that are not coming.
    await deletePinFile(pin.file_path);
    await removePin(messageId);
    withoutPin(messageId);
    return null;
  }
}

/**
 * The size of every pinned file, in pin order, for the storage screen.
 *
 * `null` where the file could not be stat'd — the row survived and the bytes
 * did not, which `totalPinBytes` reports as unmeasured rather than as nothing.
 * Nothing is deleted here on a miss: unlike `pinnedObjectUrl`, which is a user
 * asking to open one file, this is a readout of all of them, and a screen that
 * silently prunes rows while showing you a total is not a readout.
 */
export async function pinnedFileSizes(): Promise<(number | null)[]> {
  const pins = await allPins();
  if (!isMobileNative()) return pins.map(() => null);
  return Promise.all(
    pins.map(async (pin) => {
      try {
        const { size } = await Filesystem.stat({ path: pin.file_path, directory: Directory.Data });
        return size;
      } catch {
        return null;
      }
    })
  );
}

/**
 * Delete every pinned file this account kept, and the rows naming them.
 *
 * Called before `clearLocalDb` on sign-out and on account deletion, and the
 * order matters. The rows are the only record of where the files are, so
 * dropping the `pins` table first strands decrypted photos and voice notes in
 * the sandbox, outliving both the sign-out and the deleted account.
 *
 * Best effort per file: one that cannot be removed must not stop the rest, and
 * neither may stop a sign-out.
 */
export async function clearPinnedMedia(): Promise<void> {
  const pins = await allPins();
  publish(EMPTY);
  for (const pin of pins) {
    await deletePinFile(pin.file_path);
    await removePin(pin.message_id);
  }
}

/**
 * The same, for an account this device is *not* signed into.
 *
 * The account switcher can remove an account without ever entering it, and that
 * account's pinned attachments are decrypted bytes sitting in the sandbox. They
 * are not reached by anything else on that path: the file names carry no user
 * id, so one shared `pins/` folder holds every account's kept files, and the
 * only record of which are whose is the `pins` table inside that account's own
 * mirror. Dropping the mirror without this leaves the bytes behind with nothing
 * left that can name them — unreachable, uncountable by the storage screen, and
 * undeletable through the app.
 *
 * There is one connection, so this becomes the other account for the duration
 * and hands ownership back, exactly as `clearLocalDbFor` does. The index
 * `clearPinnedMedia` empties on the way belongs to whoever is signed in rather
 * than to the account being removed, so it is refilled from their store
 * afterwards; left empty, their own thread would stop showing pins it still has.
 */
export async function clearPinnedMediaFor(
  userId: string,
  restoreUserId: string | null
): Promise<void> {
  if (userId === restoreUserId) {
    await clearPinnedMedia();
    return;
  }
  await openLocalDb(userId);
  await clearPinnedMedia();
  if (restoreUserId) {
    await openLocalDb(restoreUserId);
    await loadPins();
  } else {
    forgetPinIndex();
  }
}

export async function unpinMedia(messageId: string): Promise<void> {
  const pin = await cachedPin(messageId);
  await removePin(messageId);
  withoutPin(messageId);
  if (pin) await deletePinFile(pin.file_path);
}
