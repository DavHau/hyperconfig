"""What a firmware bundle must fulfil before anyone sends it to a watch (used by workshop.py).

A recovery image never passes, and there is no option to allow one: the running firmware copies it over the only
fallback (PebbleOS, services/prf_update/service.c), and a bad one can brick the sealed watch.
"""

import hashlib
import json
import re
import struct
import zipfile
import zlib
from pathlib import Path

MAGIC = 0x96F3B83D  # pblboot/boot/src/firmware.c
SLOT_SIZE = 3072 * 1024  # partitions_dual_slot.h
PLATFORM = {"obelix_dvt": 17, "obelix_pvt": 18}  # firmware_metadata.h
META = struct.Struct("<I32s8sBBB")  # struct FirmwareMetadata, somewhere in the image
MINUTES = 16  # a self-built image runs that long in the emulator first: some faults come with the 15-minute jobs
RELEASE = re.compile(r"^v\d+(\.\d+)?(\.\d+)?(-(beta|rc)\d+)?$")


def _table():
    out = []
    for i in range(256):
        c = i << 24
        for _ in range(8):
            c = (c << 1 ^ 0x04C11DB7 if c & 0x80000000 else c << 1) & 0xFFFFFFFF
        out.append(c)
    return out


TABLE = _table()


def stm32_crc(data):
    """The checksum of bundle manifests: big-endian CRC over little-endian words, a short last word padded on the left."""
    crc = 0xFFFFFFFF
    for i in range(0, len(data), 4):
        word = data[i:i + 4]
        if len(word) < 4:
            word = word[::-1] + b"\0" * (4 - len(word))
        for b in reversed(word):
            crc = (crc << 8 ^ TABLE[crc >> 24 ^ b]) & 0xFFFFFFFF
    return crc


def stamp(images, ran, minutes):
    """Says in `images` that the copy `ran` ran that long without a crash."""
    digest = hashlib.sha256((Path(ran) / "qemu_micro_flash.bin").read_bytes()).hexdigest()
    (Path(images) / "TESTED").write_text(f"{digest} {minutes:g}\n")


def check(bundle, board, tested=None):
    """What is wrong with it (empty: nothing) and its version. `board` is what the WATCH reports, not a guess.

    `tested`: directory with the emulator images of the same commit and their stamp; None: it claims to be a release.
    """
    bad = []

    def need(ok, what):
        if not ok:
            bad.append(what)

    if board not in PLATFORM:
        return [f"unknown board {board}; known: {', '.join(PLATFORM)}"], ""
    try:
        z = zipfile.ZipFile(bundle)
    except (OSError, zipfile.BadZipFile) as e:
        return [f"no bundle: {e}"], ""
    names = z.namelist()
    need(len(set(names)) == len(names) and all(n.startswith(("slot0/", "slot1/")) for n in names), "doubled or unexpected files")
    manifests = [n for n in z.namelist() if n.endswith("manifest.json")]
    need(sorted(manifests) == ["slot0/manifest.json", "slot1/manifest.json"], f"needs exactly both slots, has {manifests}")
    tags = set()
    for n in manifests:
        d = n[:-len("manifest.json")]
        m = json.loads(z.read(n))
        f, r = m["firmware"], m.get("resources")
        slot = f.get("slot")
        need(f["type"] == "normal", f"{n}: type is {f['type']!r}: NEVER send a recovery image")
        need(f["hwrev"] == board, f"{n}: built for {f['hwrev']}, the watch is {board}")
        need(d == f"slot{slot}/", f"{n}: says slot {slot}")
        b = z.read(d + f["name"])
        need(len(b) == f["size"] and stm32_crc(b) == f["crc"], f"{n}: firmware does not match the manifest")
        if r is None:
            need(False, f"{n}: no resources")
        else:
            rb = z.read(d + r["name"])
            need(len(rb) == r["size"] and stm32_crc(rb) == r["crc"], f"{n}: resources do not match the manifest")
        magic, hlen, prio, start, length, crc = struct.unpack_from("<LLQLLL", b)
        need(magic == MAGIC and hlen == 28, f"{n}: no boot header")
        need(start + length == len(b) and zlib.crc32(b[start:]) == crc, f"{n}: the bootloader would reject the image")
        need(len(b) <= SLOT_SIZE, f"{n}: larger than the slot")
        tag = f["versionTag"]
        tags.add(tag)
        # The tag padded to its field, with the short commit after it, occurs only in the metadata.
        at = [x.start() - 4 for x in re.finditer(re.escape(tag.encode().ljust(32, b"\0")) + rb"[0-9a-f]{7}\0", b)]
        need(len(at) == 1, f"{n}: {len(at)} metadata records for {tag} in the image")
        if len(at) != 1:
            continue
        _, _, _, flags, platform, version = META.unpack_from(b, at[0])
        need(version == 1, f"{n}: unknown metadata version {version}")
        need(not flags & 1, f"{n}: the image itself is a RECOVERY firmware")
        need(flags & 4 and bool(flags & 8) == (slot == 0), f"{n}: slot flags of the image do not match")
        need(platform == PLATFORM[board], f"{n}: image is for platform {platform}")
        need((prio >> 56) == (1 if RELEASE.match(tag) else 0x80), f"{n}: unexpected boot priority {prio:#x}")
    need(len(tags) == 1, f"slots differ in version: {tags}")
    tag = next(iter(tags), "")
    if tested is None:
        need(RELEASE.match(tag), f"{tag} is not a release: give the tested emulator images")
        return bad, tag
    need(not RELEASE.match(tag), f"a self-built image must not carry the release name {tag}: commit the change")
    try:
        data = (Path(tested) / "qemu_micro_flash.bin").read_bytes()
        stamped, minutes = (Path(tested) / "TESTED").read_text().split()
    except (OSError, ValueError):
        data, stamped, minutes = b"", "", 0
    need(tag.encode() + b"\0" in data, f"the emulator images are not of {tag}")
    need(stamped == hashlib.sha256(data).hexdigest(), "no emulator run without a crash for these images")
    need(float(minutes) >= MINUTES, f"the emulator run has to last {MINUTES} minutes: firmware try IMAGES --minutes {MINUTES}")
    return bad, tag
