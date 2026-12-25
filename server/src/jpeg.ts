/**
 * Avatars are the only photos the server sees in the clear, so it strips what a
 * camera adds to a JPEG before storing it: EXIF (with any location), XMP, IPTC
 * and comments. Only the picture itself is kept.
 */

const SOI = 0xffd8
const SOS = 0xda
const EOI = 0xd9
const COM = 0xfe
const APP0 = 0xe0
const APP15 = 0xef
/** Adobe's marker says how the colours are stored: without it some photos come out inverted. */
const APP14 = 0xee

/** The same JPEG without metadata, or null if these bytes are not a JPEG we can walk. */
export function stripJpegMetadata(bytes: Uint8Array): Uint8Array | null {
  if (bytes.length < 4 || ((bytes[0]! << 8) | bytes[1]!) !== SOI) return null
  const kept: Uint8Array[] = [bytes.subarray(0, 2)]
  let offset = 2
  while (offset + 4 <= bytes.length) {
    if (bytes[offset] !== 0xff) return null
    const marker = bytes[offset + 1]!
    // Fill bytes before a marker.
    if (marker === 0xff) {
      offset += 1
      continue
    }
    if (marker === EOI) return null
    const length = (bytes[offset + 2]! << 8) | bytes[offset + 3]!
    if (length < 2 || offset + 2 + length > bytes.length) return null
    if (marker === SOS) {
      // From here on it is the picture, up to the end of the file.
      kept.push(bytes.subarray(offset))
      return concat(kept)
    }
    const app = marker >= APP0 && marker <= APP15
    // The colour profile travels in APP2: without it a wide-gamut photo looks washed out.
    const colour = marker === APP0 || marker === APP14 || (marker === 0xe2 && startsWith(bytes, offset + 4, 'ICC_PROFILE'))
    const metadata = marker === COM || (app && !colour)
    if (!metadata) kept.push(bytes.subarray(offset, offset + 2 + length))
    offset += 2 + length
  }
  return null
}

function startsWith(bytes: Uint8Array, at: number, text: string): boolean {
  for (let i = 0; i < text.length; i++) if (bytes[at + i] !== text.charCodeAt(i)) return false
  return true
}

function concat(parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0))
  let at = 0
  for (const part of parts) {
    out.set(part, at)
    at += part.length
  }
  return out
}
