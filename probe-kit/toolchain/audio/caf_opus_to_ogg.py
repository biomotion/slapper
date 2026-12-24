#!/usr/bin/env python3
"""Re-mux the Opus packets of a CAF file (made by `afconvert -f caff -d opus@48000`) into an
Ogg Opus (.opus) file, because afconvert/ExtAudioFile cannot WRITE the Ogg container on macOS 27.0.1
('fmt?'). Used only to test whether AVAudioFile can READ .opus/.ogg. Standard library only.

Usage: caf_opus_to_ogg.py in.caf out.opus
"""
import struct
import sys


def ogg_crc(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b << 24
        for _ in range(8):
            crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF if crc & 0x80000000 else (crc << 1) & 0xFFFFFFFF
    return crc


def read_caf(path):
    buf = open(path, "rb").read()
    assert buf[:4] == b"caff", "not a CAF file"
    pos, chunks = 8, {}
    while pos + 12 <= len(buf):
        ctype = buf[pos:pos + 4]
        (size,) = struct.unpack(">q", buf[pos + 4:pos + 12])
        body_start = pos + 12
        if size == -1:  # data chunk of unknown size runs to EOF
            size = len(buf) - body_start
        chunks[ctype] = buf[body_start:body_start + size]
        pos = body_start + size
    desc = chunks[b"desc"]
    sr, fmt, _flags, bpp, fpp, ch, _bits = struct.unpack(">d4sIIIII", desc)
    assert fmt == b"opus", f"format is {fmt!r}, expected opus"
    pakt = chunks[b"pakt"]
    npk, nvalid, priming, remainder = struct.unpack(">qqii", pakt[:24])
    sizes, p = [], 24
    for _ in range(npk):
        v = 0
        while True:
            b = pakt[p]
            p += 1
            v = (v << 7) | (b & 0x7F)
            if not b & 0x80:
                break
        sizes.append(v)
    data = chunks[b"data"][4:]  # skip mEditCount
    packets, off = [], 0
    for s in sizes:
        packets.append(data[off:off + s])
        off += s
    return dict(sr=sr, channels=ch, fpp=fpp, priming=priming, nvalid=nvalid, packets=packets)


def page(serial, seq, granule, header_type, packets):
    segs = []
    for pk in packets:
        n = len(pk)
        segs += [255] * (n // 255) + [n % 255]
    assert len(segs) <= 255
    hdr = struct.pack("<4sBBqIIIB", b"OggS", 0, header_type, granule, serial, seq, 0, len(segs)) + bytes(segs)
    body = b"".join(packets)
    crc = ogg_crc(hdr + body)
    hdr = hdr[:22] + struct.pack("<I", crc) + hdr[26:]
    return hdr + body


def main():
    src, dst = sys.argv[1], sys.argv[2]
    caf = read_caf(src)
    serial = 0x534C4150  # 'SLAP'
    pre_skip = caf["priming"] or 312
    head = struct.pack("<8sBBHIhB", b"OpusHead", 1, caf["channels"], pre_skip, int(caf["sr"]), 0, 0)
    vendor = b"slapper-probe"
    tags = b"OpusTags" + struct.pack("<I", len(vendor)) + vendor + struct.pack("<I", 0)
    out = [page(serial, 0, 0, 0x02, [head]), page(serial, 1, 0, 0x00, [tags])]
    seq, granule = 2, 0
    pk = caf["packets"]
    for i in range(0, len(pk), 50):
        group = pk[i:i + 50]
        granule += caf["fpp"] * len(group)
        last = i + 50 >= len(pk)
        g = (pre_skip + caf["nvalid"]) if last and caf["nvalid"] > 0 else granule
        out.append(page(serial, seq, g, 0x04 if last else 0x00, group))
        seq += 1
    open(dst, "wb").write(b"".join(out))
    print(f"wrote {dst}: {len(pk)} packets, channels={caf['channels']}, pre_skip={pre_skip}, "
          f"valid_frames={caf['nvalid']}, pages={seq}")


if __name__ == "__main__":
    main()
