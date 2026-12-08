/**
 * Reading and rewriting a still image's container, without decoding it.
 *
 * Two questions `compress.ts` cannot answer from a canvas, and both decide
 * whether a picture is safe to send as-is:
 *
 *   Is this an animation? A canvas keeps one frame, so re-encoding an animated
 *   file destroys it. GIF was excluded from the compressor by MIME for exactly
 *   that reason — but animated WebP and APNG arrive under `image/webp` and
 *   `image/png`, which are the two types it re-encodes most eagerly. The flag
 *   is in the container, so it can be read without a decoder.
 *
 *   What is the camera still saying about this photo? EXIF carries GPS
 *   coordinates, the device's serial and the capture time. A re-encode drops
 *   all of it as a side effect of drawing pixels onto a canvas — but every path
 *   that sends the *original* file (an animation, a format with no encoder, a
 *   re-encode that was not worth keeping) sends that metadata to the recipient
 *   with it. End-to-end encryption keeps it from the server; it does nothing to
 *   keep it from the person on the other end.
 *
 * Everything here works on bytes and returns bytes, so the node suite can
 * exercise it against real container shapes.
 */

/** EXIF orientation meaning "as stored" — no rotation to preserve. */
const UPRIGHT = 1;

function ascii(bytes: Uint8Array, at: number, length: number): string {
  let out = '';
  for (let i = at; i < at + length; i += 1) {
    if (i >= bytes.length) return '';
    out += String.fromCharCode(bytes[i]);
  }
  return out;
}

/** Big-endian u32. Built by multiplication rather than `<<`, which is signed
 *  and turns any size over 2 GB negative. */
function u32be(bytes: Uint8Array, at: number): number {
  return (
    bytes[at] * 0x1000000 + (bytes[at + 1] << 16) + (bytes[at + 2] << 8) + bytes[at + 3]
  );
}

function u32le(bytes: Uint8Array, at: number): number {
  return (
    bytes[at] + (bytes[at + 1] << 8) + (bytes[at + 2] << 16) + bytes[at + 3] * 0x1000000
  );
}

function writeU32le(bytes: Uint8Array, at: number, value: number): void {
  bytes[at] = value & 0xff;
  bytes[at + 1] = (value >>> 8) & 0xff;
  bytes[at + 2] = (value >>> 16) & 0xff;
  bytes[at + 3] = (value >>> 24) & 0xff;
}

// ---------------------------------------------------------------------------
// PNG
// ---------------------------------------------------------------------------

const PNG_MAGIC = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

function isPng(bytes: Uint8Array): boolean {
  return PNG_MAGIC.every((byte, i) => bytes[i] === byte);
}

interface Chunk {
  type: string;
  /** Offset of the chunk's first byte, and one past its last. */
  start: number;
  end: number;
  dataStart: number;
  dataEnd: number;
}

/**
 * The PNG chunk sequence. Stops at IEND, and stops silently on a truncated or
 * malformed chunk rather than throwing: every caller here treats "could not
 * read the structure" as "leave this file alone".
 */
function* pngChunks(bytes: Uint8Array): Generator<Chunk> {
  let at = 8;
  while (at + 8 <= bytes.length) {
    const length = u32be(bytes, at);
    const type = ascii(bytes, at + 4, 4);
    // length + type + payload + crc
    const end = at + 12 + length;
    if (!type || end > bytes.length) return;
    yield { type, start: at, end, dataStart: at + 8, dataEnd: at + 8 + length };
    if (type === 'IEND') return;
    at = end;
  }
}

// ---------------------------------------------------------------------------
// RIFF / WebP
// ---------------------------------------------------------------------------

function isWebp(bytes: Uint8Array): boolean {
  return ascii(bytes, 0, 4) === 'RIFF' && ascii(bytes, 8, 4) === 'WEBP';
}

/**
 * RIFF chunks after the 12-byte file header. Payloads are padded to an even
 * length and the pad byte is not counted in the chunk's own size, which is the
 * detail that makes a hand-rolled walk get this wrong.
 */
function* riffChunks(bytes: Uint8Array): Generator<Chunk> {
  let at = 12;
  while (at + 8 <= bytes.length) {
    const type = ascii(bytes, at, 4);
    const size = u32le(bytes, at + 4);
    const padded = size + (size & 1);
    const end = at + 8 + padded;
    if (!type || end > bytes.length) return;
    yield { type, start: at, end, dataStart: at + 8, dataEnd: at + 8 + size };
    at = end;
  }
}

/** The VP8X feature-flag byte, or null when the file has no VP8X chunk — which
 *  is every simple (lossy or lossless, single frame, no metadata) WebP. */
function vp8xFlags(bytes: Uint8Array): number | null {
  if (ascii(bytes, 12, 4) !== 'VP8X') return null;
  return bytes.length > 20 ? bytes[20] : null;
}

/** VP8X feature bits, MSB first: `Rsv Rsv ICC Alpha EXIF XMP Anim Rsv`. */
const VP8X_EXIF = 0x08;
const VP8X_XMP = 0x04;
const VP8X_ANIMATION = 0x02;

// ---------------------------------------------------------------------------
// JPEG
// ---------------------------------------------------------------------------

interface Segment {
  marker: number;
  start: number;
  end: number;
  dataStart: number;
}

/**
 * JPEG marker segments, up to and including the start of scan.
 *
 * Compressed image data follows SOS and is not marker-structured, so the walk
 * reports SOS and stops; a caller rewriting the file copies from there to the
 * end verbatim.
 */
function* jpegSegments(bytes: Uint8Array): Generator<Segment> {
  if (bytes[0] !== 0xff || bytes[1] !== 0xd8) return;
  let at = 2;
  while (at + 2 <= bytes.length) {
    if (bytes[at] !== 0xff) return;
    // A run of 0xFF is legal padding before a marker.
    let markerAt = at + 1;
    while (bytes[markerAt] === 0xff) markerAt += 1;
    const marker = bytes[markerAt];
    if (marker === undefined) return;

    // Standalone markers: no length, no payload. Still reported, so that a
    // caller rebuilding the file copies them rather than leaving a hole where
    // they were.
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) {
      yield { marker, start: at, end: markerAt + 1, dataStart: markerAt + 1 };
      at = markerAt + 1;
      continue;
    }
    // SOS (start of scan) and EOI end the structured part of the file.
    if (marker === 0xda || marker === 0xd9) {
      yield { marker, start: at, end: bytes.length, dataStart: markerAt + 3 };
      return;
    }

    if (markerAt + 3 > bytes.length) return;
    const length = (bytes[markerAt + 1] << 8) | bytes[markerAt + 2];
    if (length < 2) return;
    const end = markerAt + 1 + length;
    if (end > bytes.length) return;
    yield { marker, start: at, end, dataStart: markerAt + 3 };
    at = end;
  }
}

/** The EXIF payload inside an APP1 segment starts with this and two nulls. */
function isExifApp1(bytes: Uint8Array, segment: Segment): boolean {
  return segment.marker === 0xe1 && ascii(bytes, segment.dataStart, 4) === 'Exif';
}

// ---------------------------------------------------------------------------
// TIFF (the container EXIF itself is written in)
// ---------------------------------------------------------------------------

/**
 * The Orientation tag from a TIFF header spanning `[start, end)`, or 1 when
 * there is none and when anything about the structure does not read.
 *
 * Only IFD0 is walked. Orientation is defined there; a copy in the Exif
 * sub-IFD is not what a decoder honours.
 */
function tiffOrientation(bytes: Uint8Array, start: number, end: number): number {
  if (end - start < 8) return UPRIGHT;
  const little = bytes[start] === 0x49 && bytes[start + 1] === 0x49;
  const big = bytes[start] === 0x4d && bytes[start + 1] === 0x4d;
  if (!little && !big) return UPRIGHT;

  const u16 = (at: number) =>
    little ? bytes[at] + (bytes[at + 1] << 8) : (bytes[at] << 8) + bytes[at + 1];
  const u32 = (at: number) => (little ? u32le(bytes, at) : u32be(bytes, at));

  if (u16(start + 2) !== 42) return UPRIGHT;
  const ifd = start + u32(start + 4);
  if (ifd + 2 > end || ifd < start) return UPRIGHT;

  const entries = u16(ifd);
  for (let i = 0; i < entries; i += 1) {
    const entry = ifd + 2 + i * 12;
    if (entry + 12 > end) break;
    if (u16(entry) === 0x0112) {
      const value = u16(entry + 8);
      return value >= 1 && value <= 8 ? value : UPRIGHT;
    }
  }
  return UPRIGHT;
}

// ---------------------------------------------------------------------------
// The three questions
// ---------------------------------------------------------------------------

/**
 * Whether `bytes` holds more than one frame.
 *
 * Answered from the container, never from a decoder: `createImageBitmap`
 * happily returns frame one of an animation and reports nothing about the rest,
 * which is exactly how an animated file gets flattened by a re-encode that
 * believed it was a still.
 *
 * GIF is not asked about — it never reaches the compressor — and a format this
 * does not recognise is reported as a still, which only ever means "the
 * ordinary path applies".
 */
export function isAnimatedImage(bytes: Uint8Array, type: string): boolean {
  const mime = type.toLowerCase();

  if (mime === 'image/webp' && isWebp(bytes)) {
    // An animated WebP is required to be the extended (VP8X) form, so the flag
    // is the whole answer — no need to hunt for ANMF chunks.
    const flags = vp8xFlags(bytes);
    return flags !== null && (flags & VP8X_ANIMATION) !== 0;
  }

  if (mime === 'image/png' && isPng(bytes)) {
    // APNG: an animation control chunk, which the spec requires before the
    // first IDAT. Anything at or past IDAT means an ordinary PNG.
    for (const chunk of pngChunks(bytes)) {
      if (chunk.type === 'acTL') return true;
      if (chunk.type === 'IDAT') return false;
    }
    return false;
  }

  if (mime === 'image/gif') {
    // Not on the compressor's path, but answered honestly for any other caller:
    // more than one image descriptor (0x2C) means more than one frame.
    let frames = 0;
    for (let i = 0; i < bytes.length && frames < 2; i += 1) {
      if (bytes[i] === 0x2c) frames += 1;
    }
    return frames > 1;
  }

  return false;
}

/**
 * The EXIF orientation `bytes` carries, or 1 when it carries none.
 *
 * Read so that metadata can be removed without silently rotating somebody's
 * photo: the tag is metadata, but a viewer applies it, so stripping it from a
 * file whose pixels are *not* being re-encoded lands the picture on its side.
 */
export function imageOrientation(bytes: Uint8Array, type: string): number {
  const mime = type.toLowerCase();

  if (mime === 'image/jpeg') {
    for (const segment of jpegSegments(bytes)) {
      if (segment.marker === 0xda) break;
      if (isExifApp1(bytes, segment)) {
        // "Exif\0\0" precedes the TIFF header.
        return tiffOrientation(bytes, segment.dataStart + 6, segment.end);
      }
    }
    return UPRIGHT;
  }

  if (mime === 'image/png' && isPng(bytes)) {
    for (const chunk of pngChunks(bytes)) {
      if (chunk.type === 'eXIf') return tiffOrientation(bytes, chunk.dataStart, chunk.dataEnd);
      if (chunk.type === 'IDAT') break;
    }
    return UPRIGHT;
  }

  if (mime === 'image/webp' && isWebp(bytes)) {
    for (const chunk of riffChunks(bytes)) {
      if (chunk.type === 'EXIF') return tiffOrientation(bytes, chunk.dataStart, chunk.dataEnd);
    }
    return UPRIGHT;
  }

  return UPRIGHT;
}

/**
 * `bytes` with the camera's metadata removed, or `bytes` itself when there is
 * nothing to remove or removing it would not be safe.
 *
 * The identity return is deliberate and load-bearing: a caller compares by
 * reference to decide whether it has to rebuild a `File` at all.
 *
 * What comes out, per format:
 *
 *   JPEG — every APPn except APP0 (JFIF), APP2 carrying an ICC profile, and
 *   APP14 (the Adobe colour transform, without which a CMYK file inverts), plus
 *   COM. That takes EXIF and XMP, IPTC and vendor blocks. And everything after
 *   the first image's EOI: the MPF segment is only an index, and the second
 *   complete copy of the photo it points at — with its own EXIF — sits after
 *   the first image, as does the video a motion photo appends. Nothing that
 *   affects how the first image decodes is touched. A rotated photo keeps one
 *   thing: a fresh EXIF block holding the Orientation tag and nothing else,
 *   because on this path the tag is the only thing keeping it upright.
 *
 *   PNG — eXIf and the text chunks. APNG control chunks are kept, so an
 *   animation survives.
 *
 *   WebP — the EXIF and XMP chunks, with the VP8X feature bits and the RIFF
 *   length rewritten to match. A WebP this app encoded has neither; one that
 *   arrived as an animation and is being sent untouched may.
 *
 * A PNG or WebP that declares an orientation other than upright gets the same
 * treatment as a JPEG: its EXIF is swapped for one holding Orientation alone.
 * Returning it untouched, as this once did, sent the camera's whole block (GPS
 * included) with any rotated picture that was not a JPEG.
 */
export function stripImageMetadata(bytes: Uint8Array, type: string): Uint8Array {
  const mime = type.toLowerCase();
  const orientation = imageOrientation(bytes, mime);

  if (mime === 'image/jpeg') return stripJpeg(bytes, orientation);
  if (mime === 'image/png' && isPng(bytes)) return stripPng(bytes, orientation);
  if (mime === 'image/webp' && isWebp(bytes)) return stripWebp(bytes, orientation);
  return bytes;
}

/**
 * EXIF with the Orientation tag and nothing else: a little-endian TIFF header,
 * one IFD with one SHORT entry, and no next IFD. What a rotated picture keeps
 * in place of the camera's block. PNG's eXIf and WebP's EXIF hold it bare; a
 * JPEG wraps it in an APP1 segment (`orientationApp1`).
 */
function orientationTiff(orientation: number): number[] {
  return [
    0x49, 0x49, 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00, // II*, IFD0 at 8
    0x01, 0x00, // one entry
    0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, // Orientation, SHORT, count 1
    orientation, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, // no next IFD
  ];
}

function orientationApp1(orientation: number): Uint8Array {
  const body = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00, ...orientationTiff(orientation)]; // Exif\0\0
  const length = body.length + 2;
  return Uint8Array.from([0xff, 0xe1, length >> 8, length & 0xff, ...body]);
}

/**
 * One past the EOI that ends the first image, or null when the file ends
 * before one.
 *
 * Walked rather than searched for: `FF D9` can sit inside a quantisation or
 * Huffman table between progressive scans, and cutting there would truncate
 * the picture. Inside entropy-coded data a literal 0xFF is always followed by
 * 0x00, a restart marker or more fill, so any other marker is structure — a
 * segment with a length to skip, or the EOI.
 */
function firstImageEnd(bytes: Uint8Array, scan: Segment): number | null {
  // `dataStart` is three past the marker byte, as `jpegSegments` reports it.
  const markerAt = scan.dataStart - 3;
  if (scan.marker === 0xd9) return markerAt + 1;
  let at = markerAt + 1 + ((bytes[markerAt + 1] << 8) | bytes[markerAt + 2]);
  while (at + 1 < bytes.length) {
    if (bytes[at] !== 0xff) {
      at += 1;
      continue;
    }
    const marker = bytes[at + 1];
    if (marker === 0xff) at += 1;
    else if (marker === 0x00 || marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) at += 2;
    else if (marker === 0xd9) return at + 2;
    else {
      if (at + 4 > bytes.length) return null;
      const length = (bytes[at + 2] << 8) | bytes[at + 3];
      if (length < 2) return null;
      at += 2 + length;
    }
  }
  return null;
}

/** APPn segments worth keeping, by marker. */
function jpegSegmentSurvives(bytes: Uint8Array, segment: Segment): boolean {
  const { marker } = segment;
  if (marker === 0xfe) return false; // COM
  if (marker < 0xe0 || marker > 0xef) return true; // not an APPn: structural
  if (marker === 0xe0) return true; // APP0, JFIF
  if (marker === 0xee) return true; // APP14, Adobe colour transform
  // APP2 is ICC (keep) or MPF, which carries an embedded second image (drop).
  if (marker === 0xe2) return ascii(bytes, segment.dataStart, 11) === 'ICC_PROFILE';
  return false;
}

function stripJpeg(bytes: Uint8Array, orientation: number): Uint8Array {
  const keep: Uint8Array[] = [bytes.subarray(0, 2)]; // SOI
  let scan: Segment | null = null;
  let dropped = false;
  let rotated = orientation !== UPRIGHT;

  for (const segment of jpegSegments(bytes)) {
    if (segment.marker === 0xda || segment.marker === 0xd9) {
      scan = segment;
      break;
    }
    if (jpegSegmentSurvives(bytes, segment)) {
      keep.push(bytes.subarray(segment.start, segment.end));
      continue;
    }
    dropped = true;
    // The camera's block goes; the one tag the viewer needs takes its place.
    if (rotated && isExifApp1(bytes, segment)) {
      keep.push(orientationApp1(orientation));
      rotated = false;
    }
  }
  // No scan found means the walk desynced before the end of the file. Rebuilding
  // from a partial read would truncate the image.
  if (!scan) return bytes;

  // A file with no EOI is cut short or not one this understands; everything
  // from the scan is copied as before rather than guessed at.
  const end = firstImageEnd(bytes, scan) ?? bytes.length;
  if (!dropped && end === bytes.length) return bytes;

  // The entropy-coded data and anything structural between progressive scans,
  // up to and including the first image's EOI.
  keep.push(bytes.subarray(scan.start, end));
  const out = new Uint8Array(keep.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of keep) {
    out.set(part, at);
    at += part.length;
  }
  return out;
}

const PNG_STRIPPED = new Set(['eXIf', 'tEXt', 'zTXt', 'iTXt']);

/** CRC-32 (ISO 3309, as PNG uses it) over a chunk's type and data. Only ever
 *  run on the few dozen bytes of a rebuilt eXIf, so no lookup table. */
function crc32(bytes: Uint8Array): number {
  let crc = 0xffffffff;
  for (const byte of bytes) {
    crc ^= byte;
    for (let k = 0; k < 8; k += 1) crc = crc & 1 ? (crc >>> 1) ^ 0xedb88320 : crc >>> 1;
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function pngExifChunk(orientation: number): Uint8Array {
  const tiff = orientationTiff(orientation);
  const out = new Uint8Array(12 + tiff.length);
  out.set([0, 0, 0, tiff.length, 0x65, 0x58, 0x49, 0x66], 0); // length, "eXIf"
  out.set(tiff, 8);
  const crc = crc32(out.subarray(4, 8 + tiff.length));
  out.set([crc >>> 24, (crc >>> 16) & 0xff, (crc >>> 8) & 0xff, crc & 0xff], 8 + tiff.length);
  return out;
}

function concat(parts: readonly Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let at = 0;
  for (const part of parts) {
    out.set(part, at);
    at += part.length;
  }
  return out;
}

function stripPng(bytes: Uint8Array, orientation: number): Uint8Array {
  const keep: Uint8Array[] = [bytes.subarray(0, 8)];
  let sawEnd = false;
  let changed = false;
  let rotated = orientation !== UPRIGHT;

  for (const chunk of pngChunks(bytes)) {
    if (PNG_STRIPPED.has(chunk.type)) {
      changed = true;
      // Where the camera's block was, so it still precedes IDAT as the spec
      // requires of eXIf.
      if (rotated && chunk.type === 'eXIf') {
        keep.push(pngExifChunk(orientation));
        rotated = false;
      }
      continue;
    }
    keep.push(bytes.subarray(chunk.start, chunk.end));
    if (chunk.type === 'IEND') sawEnd = true;
  }
  return sawEnd && changed ? concat(keep) : bytes;
}

const WEBP_STRIPPED = new Set(['EXIF', 'XMP ']);

function stripWebp(bytes: Uint8Array, orientation: number): Uint8Array {
  const keep: Uint8Array[] = [bytes.subarray(0, 12)];
  let changed = false;
  let read = 12;
  let rotated = orientation !== UPRIGHT;

  for (const chunk of riffChunks(bytes)) {
    read = chunk.end;
    if (WEBP_STRIPPED.has(chunk.type)) {
      changed = true;
      if (rotated && chunk.type === 'EXIF') {
        // 26 bytes of TIFF: even, so no RIFF pad byte follows.
        const tiff = orientationTiff(orientation);
        const header = Uint8Array.from([0x45, 0x58, 0x49, 0x46, 0, 0, 0, 0]); // "EXIF"
        writeU32le(header, 4, tiff.length);
        keep.push(header, Uint8Array.from(tiff));
        rotated = false;
      }
      continue;
    }
    keep.push(bytes.subarray(chunk.start, chunk.end));
  }
  // The walk stopping short of the end means a chunk header did not read.
  // Rebuilding from what was understood would silently truncate the file.
  if (!changed || read !== bytes.length) return bytes;

  const trimmed = concat(keep);
  // The RIFF length counts everything after itself, and the VP8X flags still
  // advertise chunks that are no longer there. A decoder that trusts either
  // reads past the end of the file. The EXIF bit stays only when the
  // Orientation-only block took the camera's place.
  writeU32le(trimmed, 4, trimmed.length - 8);
  const keptExif = orientation !== UPRIGHT && !rotated;
  const flags = vp8xFlags(trimmed);
  if (flags !== null) trimmed[20] = flags & ~VP8X_XMP & (keptExif ? 0xff : ~VP8X_EXIF);
  return trimmed;
}
