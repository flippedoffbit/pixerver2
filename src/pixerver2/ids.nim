## Job identifiers.
##
## IDs are ULID-style: 48 bits of millisecond timestamp followed by 80 random
## bits, written as 26 characters of lowercase Crockford base32. They sort by
## creation time, contain only `[0-9a-z]` (no i, l, o, u), and are safe as
## file and object names on case-insensitive filesystems.

import std/[sysrand, times]

const Crockford = "0123456789abcdefghjkmnpqrstvwxyz"

proc encodeId(bytes: array[16, uint8]): string =
  ## Encodes 128 bits as 26 base32 characters (2 leading zero pad bits).
  result = newString(26)
  for i in 0 ..< 26:
    var value = 0
    for b in 0 ..< 5:
      let bit = i * 5 + b - 2
      value = value shl 1
      if bit >= 0:
        value = value or ((bytes[bit div 8].int shr (7 - bit mod 8)) and 1)
    result[i] = Crockford[value]

proc newJobId*(): string =
  var bytes: array[16, uint8]
  let ms = uint64(epochTime() * 1000.0)
  for i in 0 ..< 6:
    bytes[i] = uint8((ms shr (8 * (5 - i))) and 0xFF)
  var random: array[10, uint8]
  if not urandom(random):
    raise newException(OSError, "could not read from the system random source")
  for i in 0 ..< 10:
    bytes[6 + i] = random[i]
  encodeId(bytes)

proc isJobId*(value: string): bool =
  if value.len != 26:
    return false
  for c in value:
    if c notin Crockford:
      return false
  true

proc randomToken*(bytes = 24): string =
  ## Random lowercase hex string, e.g. for temporary file names.
  var buf = newSeq[uint8](bytes)
  if not urandom(buf):
    raise newException(OSError, "could not read from the system random source")
  const Hex = "0123456789abcdef"
  result = newStringOfCap(bytes * 2)
  for b in buf:
    result.add Hex[b.int shr 4]
    result.add Hex[b.int and 15]
