#!/usr/bin/env python3
"""Writes the first inputs of the fuzz tests to src/pager/fuzz_corpus.

Usage: python3 scripts/make_fuzz_corpus.py

Run it after a change to the file format or to a fuzz test, then commit the
files. An input that made a fuzz test fail is added by hand instead: copy it
there and list it in the corpus next to the test.

A fuzz test reads its values from std.testing.Smith. In a corpus file every
number and every bool takes 8 bytes (little-endian), Smith.bytes takes the raw
bytes, and Smith.slice takes a 4-byte length and then the bytes.
"""

import os
import struct
import sys

OUT = os.path.join("src", "pager", "fuzz_corpus")

# src/pager/format.zig
PAGE_SIZE = 512
MAX_PAGE_SIZE = 65536
PAGE_HEADER_SIZE = 24
HEADER_FIELDS_SIZE = 48
PROBE_SIZE = PAGE_HEADER_SIZE + HEADER_FIELDS_SIZE
MAGIC = b"Zite database\x00\x00\x01"
FORMAT_VERSION = 1
TYPE_HEADER = 1
TYPE_ENGINE = 16

# src/pager/wal.zig
WAL_HEADER_SIZE = 32
FRAME_SIZE = 24 + PAGE_SIZE

CRC32C_POLYNOMIAL = 0x82F63B78


def crc32c(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (CRC32C_POLYNOMIAL if crc & 1 else 0)
    return crc ^ 0xFFFFFFFF


def number(*values):
    return b"".join(struct.pack("<Q", value) for value in values)


def data_slice(data):
    return struct.pack("<I", len(data)) + data


def page(page_type, page_number, payload, size=PAGE_SIZE):
    body = struct.pack("<BBHIIQ", page_type, 0, 0, page_number, 0, 0) + payload
    body = body.ljust(size - 4, b"\x00")
    return struct.pack("<I", crc32c(body)) + body


def header_page(magic=MAGIC, version=FORMAT_VERSION, page_size=PAGE_SIZE, page_count=9, freelist_head=4,
                freelist_count=2):
    fields = magic + struct.pack("<IIIIIIQ", version, page_size, page_count, freelist_head, freelist_count, 0, 77)
    return page(TYPE_HEADER, 0, fields)


def flip(data, offset):
    return data[:offset] + bytes([data[offset] ^ 1]) + data[offset + 1:]


def wal(frames, noise, offset, salt=0x5EED):
    """A log with the given (page number, fill byte, is commit) frames, damaged at offset."""
    out = number(salt, len(frames))
    for page_number, fill, commit in frames:
        out += number(page_number, fill, int(commit))
    return out + data_slice(noise) + number(offset)


def corpus():
    probe = {
        "valid": header_page(),
        "largest-page": header_page(page_size=MAX_PAGE_SIZE, freelist_head=0, freelist_count=0),
        "bad-magic": header_page(magic=flip(MAGIC, 0)),
        "newer-version": header_page(version=FORMAT_VERSION + 1),
        "bad-page-size": header_page(page_size=PAGE_SIZE + 1),
        "freelist-past-end": header_page(freelist_head=9),
        "freelist-without-head": header_page(freelist_head=0),
    }
    files = {f"header-{name}": data[:PROBE_SIZE] for name, data in probe.items()}

    data_page = page(TYPE_ENGINE, 7, bytes(range(256)))
    files["page-valid"] = data_page + number(7)
    files["page-misdirected"] = data_page + number(8)
    files["page-flipped-bit"] = flip(data_page, PAGE_SIZE - 1) + number(7)
    files["page-zeroed"] = bytes(PAGE_SIZE) + number(0)

    # log2 of the page size, page count, freelist count, freelist head, change counter
    files["round-trip-smallest"] = number(9, 1, 0, 0)
    files["round-trip-largest"] = number(16, 2**32 - 1, 2**32 - 2, 2**32 - 2, 2**64 - 1)

    two_commits = [(1, 0xA1, False), (2, 0xA2, True), (1, 0xB1, True), (3, 0xC3, False)]
    end = WAL_HEADER_SIZE + len(two_commits) * FRAME_SIZE
    files["wal-uncommitted-tail"] = wal(two_commits, b"", 0)
    files["wal-torn-second-commit"] = wal(two_commits, b"\xff" * 64, WAL_HEADER_SIZE + 2 * FRAME_SIZE + 100)
    files["wal-torn-first-frame"] = wal(two_commits, b"\xff", WAL_HEADER_SIZE)
    files["wal-damaged-header"] = wal(two_commits, b"\xff" * 8, 0)
    files["wal-bytes-after-end"] = wal(two_commits, b"\xee" * FRAME_SIZE, end)
    return files


def main():
    os.makedirs(OUT, exist_ok=True)
    for name, data in corpus().items():
        with open(os.path.join(OUT, name + ".bin"), "wb") as f:
            f.write(data)
    return 0


if __name__ == "__main__":
    sys.exit(main())
