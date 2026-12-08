import { beforeEach, describe, expect, it } from 'vitest';
import { clearLocalDb, openLocalDb } from './localdb';
import {
  clearPinnedMedia,
  clearPinnedMediaFor,
  pinsLoaded,
  forgetPinIndex,
  loadPins,
  pinMedia,
  pinsSnapshot,
  subscribePins,
  unpinMedia,
} from './pins';
import { __base64ForTests } from './pins';
import { openFile, sealFileParts } from './media-crypto';
import { restorePinned } from './pin-restore';
import type { Message } from './types';

const ME = '11111111-1111-1111-1111-111111111111';
const OTHER = '22222222-2222-2222-2222-222222222222';
const PATH = `${ME}_${OTHER}/6f0d.jpg`;

// The web/test driver of `pins.ts` writes no file — `isMobileNative()` is
// false here — but the row it records is the part that has to survive, and it
// is the part a bubble reads to put a trimmed message back together.
const bytes = new Uint8Array([1, 2, 3]);

function trimmedRow(id: string): Message {
  return {
    id,
    user_id: OTHER,
    receiver_id: ME,
    ciphertext: 'c',
    nonce: 'n',
    // What the sender's device seals over the caption when it trims the object.
    text: '📎 media removed',
    media_path: null,
    media_type: null,
    media_thumb_path: null,
    media_key_ciphertext: null,
    media_key_nonce: null,
    media_duration_ms: null,
    reply_to_id: null,
    forwarded: false,
    sealed_prompt: false,
    edited_at: null,
    deleted_at: null,
    expires_at: null,
    created_at: '2026-08-19T10:00:00Z',
  };
}

describe('pins', () => {
  beforeEach(async () => {
    await openLocalDb(ME);
    await clearLocalDb();
    forgetPinIndex();
    await loadPins();
  });

  it('records what the message held, not just where the bytes went', async () => {
    await pinMedia('m1', PATH, bytes, { mediaType: 'image', caption: 'the roof, before' });
    const pin = pinsSnapshot().get('m1');
    expect(pin).toMatchObject({
      media_path: PATH,
      media_type: 'image',
      caption: 'the roof, before',
    });
  });

  // The whole point: the sender's trim empties the row, and this device still
  // has everything it needs to draw the picture and the words under it.
  it('rebuilds a trimmed row from the pin, caption and all', async () => {
    await pinMedia('m1', PATH, bytes, { mediaType: 'image', caption: 'the roof, before' });
    const [restored] = restorePinned([trimmedRow('m1')], pinsSnapshot());
    expect(restored.media_path).toBe(PATH);
    expect(restored.media_type).toBe('image');
    expect(restored.text).toBe('the roof, before');
    expect(restored.media_restored).toBe(true);
  });

  it('survives a reload from the store', async () => {
    await pinMedia('m1', PATH, bytes, { mediaType: 'video', caption: 'the last lap' });
    forgetPinIndex();
    expect(pinsSnapshot().size).toBe(0);
    await loadPins();
    expect(pinsSnapshot().get('m1')).toMatchObject({ media_type: 'video', caption: 'the last lap' });
  });

  it('publishes a fresh map so a subscriber sees the change', async () => {
    let notified = 0;
    const stop = subscribePins(() => (notified += 1));
    const before = pinsSnapshot();
    await pinMedia('m1', PATH, bytes, { mediaType: 'image', caption: '' });
    expect(notified).toBe(1);
    expect(pinsSnapshot()).not.toBe(before);
    stop();
  });

  it('drops the row and the index entry on unpin', async () => {
    await pinMedia('m1', PATH, bytes, { mediaType: 'image', caption: '' });
    await unpinMedia('m1');
    expect(pinsSnapshot().has('m1')).toBe(false);
    await loadPins();
    expect(pinsSnapshot().has('m1')).toBe(false);
  });

  it('empties the index when every pin is cleared', async () => {
    await pinMedia('m1', PATH, bytes, { mediaType: 'image', caption: '' });
    await pinMedia('m2', PATH, bytes, { mediaType: 'image', caption: '' });
    await clearPinnedMedia();
    expect(pinsSnapshot().size).toBe(0);
    await loadPins();
    expect(pinsSnapshot().size).toBe(0);
  });

  // A pin names the message, never the object: two forwards of one picture
  // share a path, and keying the file on the path would make unpinning either
  // one delete the other's bytes.
  it('keeps two pins of the same object apart', async () => {
    await pinMedia('m1', PATH, bytes, { mediaType: 'image', caption: 'first' });
    await pinMedia('m2', PATH, bytes, { mediaType: 'image', caption: 'second' });
    const files = [...pinsSnapshot().values()].map((p) => p.file_path);
    expect(new Set(files).size).toBe(2);
  });
});

// Removing an account from the switcher without ever signing into it. The pin
// files carry no user id — one shared `pins/` folder holds every account's kept
// bytes — so the `pins` table inside that account's own mirror is the only
// record of which files are whose. Dropping the mirror without clearing them
// first leaves decrypted photos and voice notes in the sandbox with nothing
// left that can name them.
describe('clearPinnedMediaFor', () => {
  beforeEach(async () => {
    await openLocalDb(OTHER);
    await clearLocalDb();
    await openLocalDb(ME);
    await clearLocalDb();
    forgetPinIndex();
    await loadPins();
  });

  it("clears the other account's pins and leaves the signed-in one's alone", async () => {
    await openLocalDb(OTHER);
    await pinMedia('theirs', PATH, bytes, { mediaType: 'image', caption: '' });

    await openLocalDb(ME);
    await loadPins();
    await pinMedia('mine', PATH, bytes, { mediaType: 'image', caption: '' });

    await clearPinnedMediaFor(OTHER, ME);

    // Mine survived, and the index — which belongs to whoever is signed in, not
    // to the account being removed — was refilled rather than left empty.
    expect(pinsSnapshot().has('mine')).toBe(true);
    expect(pinsSnapshot().size).toBe(1);

    await openLocalDb(OTHER);
    await loadPins();
    expect(pinsSnapshot().size).toBe(0);
  });

  it('hands ownership back, so the next write lands in the right store', async () => {
    await clearPinnedMediaFor(OTHER, ME);
    await pinMedia('mine', PATH, bytes, { mediaType: 'image', caption: '' });

    await openLocalDb(OTHER);
    await loadPins();
    expect(pinsSnapshot().has('mine')).toBe(false);
  });

  // Nobody signed in: the switcher can remove an account from the sign-in
  // screen, where there is no store to hand ownership back to.
  it('empties the index when there is no account to return to', async () => {
    await openLocalDb(OTHER);
    await pinMedia('theirs', PATH, bytes, { mediaType: 'image', caption: '' });

    await clearPinnedMediaFor(OTHER, null);
    expect(pinsSnapshot().size).toBe(0);
    expect(pinsLoaded()).toBe(false);
  });
});

describe('base64 round trip', () => {
  const { toBase64, fromBase64 } = __base64ForTests;

  // A pinned file crosses the Capacitor bridge as text, so both directions work
  // a piece at a time to keep a video from needing three copies of itself in
  // memory at once. The chunk boundaries and the three padding remainders are
  // where a piecewise encoder goes wrong, so those are the lengths driven here.
  const lengths = [0, 1, 2, 3, 4, 5, 0x8000 * 3 - 1, 0x8000 * 3, 0x8000 * 3 + 1, 0x8000 * 6 + 2];

  it.each(lengths)('survives %i bytes unchanged', (length) => {
    const bytes = new Uint8Array(length);
    for (let i = 0; i < length; i += 1) bytes[i] = (i * 7 + (i % 13)) & 0xff;

    expect([...fromBase64(toBase64(bytes))]).toEqual([...bytes]);
  });

  it('encodes exactly what one unchunked call would have', () => {
    const bytes = new Uint8Array(0x8000 * 3 + 7);
    for (let i = 0; i < bytes.length; i += 1) bytes[i] = (i * 31) & 0xff;

    let binary = '';
    for (let i = 0; i < bytes.length; i += 1) binary += String.fromCharCode(bytes[i]);

    expect(toBase64(bytes)).toBe(btoa(binary));
  });
});

describe('sealed pin file', () => {
  const { toBase64, fromBase64 } = __base64ForTests;

  // `writeSealed` encodes the nonce and the ciphertext separately and joins the
  // text. That is only the encoding of the joined bytes because the nonce ends
  // on a whole base64 quad; if it ever stopped doing so, every pinned file
  // would fail to open and be dropped as missing.
  it.each([0, 1, 2, 3, 0x8000 * 3 + 1])('opens %i bytes written the way a pin is', async (n) => {
    const bytes = new Uint8Array(n).map((_, i) => (i * 13) & 0xff);
    const { nonce, sealed, key } = await sealFileParts(bytes);
    const file = fromBase64(toBase64(nonce) + toBase64(sealed));

    expect(toBase64(nonce)).not.toContain('=');
    expect([...(await openFile(file, fromBase64(toBase64(key))))]).toEqual([...bytes]);
  });

  it('does not open under another pin\'s key', async () => {
    const a = await sealFileParts(new Uint8Array([1, 2, 3]));
    const b = await sealFileParts(new Uint8Array([1, 2, 3]));
    const file = fromBase64(toBase64(a.nonce) + toBase64(a.sealed));

    await expect(openFile(file, b.key)).rejects.toThrow();
  });
});
