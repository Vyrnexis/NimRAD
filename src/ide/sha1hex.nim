## SHA-1 as lowercase hex, without the deprecated `std/sha1` and without a
## dependency. Used for terminal history file names and build stamps.

func sha1Hex*(data: string): string =
  ## Lowercase hex SHA-1 digest (FIPS 180-4).
  template rotl(x: uint32, n: static[int]): uint32 =
    (x shl n) or (x shr (32 - n))

  let bitLen = uint64(data.len) * 8'u64
  var padLen = 64 - ((data.len + 9) mod 64)
  if padLen == 64: padLen = 0
  var msg = newSeq[uint8](data.len + 1 + padLen + 8)
  for i, ch in data: msg[i] = uint8(ord(ch))
  msg[data.len] = 0x80'u8
  let lenOff = msg.len - 8
  for i in 0 .. 7:
    msg[lenOff + i] = uint8((bitLen shr ((7 - i) * 8)) and 0xff'u64)

  var
    h0 = 0x67452301'u32
    h1 = 0xEFCDAB89'u32
    h2 = 0x98BADCFE'u32
    h3 = 0x10325476'u32
    h4 = 0xC3D2E1F0'u32
    w: array[80, uint32]

  var off = 0
  while off < msg.len:
    for i in 0 .. 15:
      let j = off + i * 4
      w[i] = (uint32(msg[j]) shl 24) or (uint32(msg[j + 1]) shl 16) or
             (uint32(msg[j + 2]) shl 8) or uint32(msg[j + 3])
    for i in 16 .. 79:
      w[i] = rotl(w[i - 3] xor w[i - 8] xor w[i - 14] xor w[i - 16], 1)

    var
      a = h0
      b = h1
      c = h2
      d = h3
      e = h4
    for i in 0 .. 79:
      var f, k: uint32
      if i < 20:
        f = (b and c) or ((not b) and d)
        k = 0x5A827999'u32
      elif i < 40:
        f = b xor c xor d
        k = 0x6ED9EBA1'u32
      elif i < 60:
        f = (b and c) or (b and d) or (c and d)
        k = 0x8F1BBCDC'u32
      else:
        f = b xor c xor d
        k = 0xCA62C1D6'u32
      let tmp = rotl(a, 5) + f + e + k + w[i]
      e = d
      d = c
      c = rotl(b, 30)
      b = a
      a = tmp
    h0 += a
    h1 += b
    h2 += c
    h3 += d
    h4 += e
    off += 64

  const Hex = "0123456789abcdef"
  result = newString(40)
  for idx, h in [h0, h1, h2, h3, h4]:
    for n in 0 .. 7:
      result[idx * 8 + n] = Hex[int((h shr ((7 - n) * 4)) and 0x0f'u32)]
