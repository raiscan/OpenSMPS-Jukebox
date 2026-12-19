# SPDX-License-Identifier: MIT
"""Read Deck's self-contained S3K package, without extracting the archive."""

from base64 import b64decode
from dataclasses import dataclass, field
from hashlib import sha256
import json
from pathlib import Path
from zipfile import BadZipFile, ZipFile


class MusicError(ValueError):
    """A song cannot be represented by this version of the player."""


@dataclass(frozen=True)
class Sample:
    pcm: bytes
    rate: int


@dataclass(frozen=True)
class Song:
    name: str
    data: bytes
    voice_count: int = 0
    volume: dict[int, bytes] = field(default_factory=dict)
    modulation: dict[int, bytes] = field(default_factory=dict)
    samples: dict[int, Sample] = field(default_factory=dict)
    base: int = 0
    header: int = 0
    global_voices: bytes = b""
    rom_derived: bool = False


def number(value, lo=0, hi=255):
    if type(value) is not int or not lo <= value <= hi:
        raise MusicError(f"Expected a number in {lo}..{hi}, got {value!r}")
    return value


def insert(table, key, value):
    if key in table:
        raise MusicError(f"Duplicate asset or binding {key!r}")
    table[key] = value


def rom_derived(document):
    origin = document.get("provenance") or {}
    return bool(origin.get("containsRomDerivedData") or origin.get("containsRetailSongData"))


def check_envelope(data, modulation):
    """Prove that every step emits a value or ends, even after a rewind."""
    pos = 0
    visited = set()
    while pos not in visited:
        visited.add(pos)
        for _ in range(8):
            if pos >= len(data):
                raise MusicError("Envelope has no terminator or jumps out of bounds")
            value = data[pos]
            pos += 1
            if value in (0x81, 0x83):
                return
            if value == 0x80:
                pos = 0
            elif value == 0x82 or (modulation and value == 0x84):
                if pos >= len(data):
                    raise MusicError("Missing envelope operand")
                pos = data[pos] if value == 0x82 else pos + 1
            elif value < 0x10 or (modulation and (value < 0x80 or value >= 0x85)):
                break
            else:
                raise MusicError(f"Unsupported envelope byte {value:02X}")
        else:
            raise MusicError("Envelope loops or runs too many commands without a value")


def _global_voices(m, asset):
    bank = m.get("globalVoices")
    if not bank:
        return b""
    data = asset(bank, 128 * 25)
    if len(data) % 25 or ("voices" in bank and len(bank["voices"]) * 25 != len(data)):
        raise MusicError("Invalid global voice bank")
    return data


def _portable(m, asset):
    """A portable archive is usable directly only if all the bytes are present."""
    bank = m["bank"]
    if (m["profile"] != "portable" or m["driver"] != "s3k" or m["driverOptions"]
            or m["requires"]["stockAssets"] or bank["form"] != "embedded"
            or bank["fills"]):
        raise MusicError("Expected an embedded S3K bank with no dependencies")
    data = asset(bank)
    if bank["sha256"] != bank["assembledSha256"]:
        raise MusicError("Bank still requires materialisation")
    title = m["package"]["name"]
    if not isinstance(title, str) or not title.strip():
        raise MusicError("Missing song name")
    volume, modulation, samples, assets = {}, {}, {}, {}
    for item in m["assets"]:
        insert(assets, item["key"], item)
    for binding in m["envelopeBindings"]:
        item = assets[binding["asset"]]
        table = {"PSG_VOLUME": volume, "MODULATION": modulation}[item["kind"]]
        env = asset(item, 256)
        check_envelope(env, table is modulation)
        insert(table, number(binding["slot"], 1), env)
    for binding in m["dacBindings"]:
        item = assets[binding["asset"]]
        if item["kind"] != "DAC_SAMPLE":
            raise MusicError("Expected PCM data for the DAC")
        sample = Sample(asset(item), number(binding["rate"]))
        insert(samples, number(binding["note"], 0x81, 0xDF), sample)
    return Song(title, data, number(bank["localVoiceCount"], 0, 128),
                volume, modulation, samples, number(bank["base"], 0, 65536 - len(data)),
                number(bank["headerOffset"], 0, len(data) - 1),
                _global_voices(m, asset), rom_derived(m))


def _load(archive):
    if len(archive.namelist()) != len(set(archive.namelist())):
        raise MusicError("Duplicate ZIP entries")
    if sum(i.file_size for i in archive.infolist()) > 32 * 1024 * 1024:
        raise MusicError("Package exceeds 32 MiB uncompressed")

    def read(path, limit):
        if archive.getinfo(path).file_size > limit:
            raise MusicError(f"{path} exceeds {limit} bytes")
        return archive.read(path)

    def asset(entry, limit=32768):
        data = read(entry["path"], limit)
        if not data or sha256(data).hexdigest() != entry["sha256"]:
            raise MusicError(f"Empty or damaged asset {entry['path']}")
        return data

    m = json.loads(read("manifest.json", 1024 * 1024))
    schema = number(m["schemaVersion"], 1, 4)
    if schema == 4:
        return _portable(m, asset)
    if m["mode"] != "S3K":
        raise MusicError("Expected an S3K music package")
    track = asset(m["track"])
    source = json.loads(asset(m["source"], 24 * 1024 * 1024))
    title = source["name"]
    if not isinstance(title, str) or not title.strip():
        raise MusicError("Missing song name")
    native = schema == 3
    base = number(m["bankBase"], 0, 65536 - len(track)) if native else number(m["bankBase"], 0, 0)
    header = number(m["headerOffset"], 0, len(track) - 1) if native else 0
    voices = number(m["localVoiceCount"] if native else len(m["voices"]), 0, 128)
    global_voices = _global_voices(m, asset) if native else b""

    volume, modulation, envelopes = {}, {}, {}
    for env in m.get("envelopes", []):
        table = {"PSG_VOLUME": volume, "MODULATION": modulation}[env["kind"]]
        data = asset(env, 256)
        check_envelope(data, table is modulation)
        insert(envelopes, env["id"], (table, data))
        if not native:
            insert(table, number(env["index"], 1), data)
    if native:
        for binding in m.get("envelopeBindings", []):
            table, data = envelopes[binding["assetId"]]
            insert(table, number(binding["slot"], 1), data)

    samples, pcm = {}, {}
    dac = m.get("dac") or {}
    if dac and dac["baseCycles"] != 297:
        raise MusicError("Expected the Type 2 DAC clock")
    for item in dac.get("samples", []):
        insert(pcm, number(item["sampleId"]), asset(item))
    for hit in dac.get("bindings" if native else "samples", []):
        sample = Sample(pcm[number(hit["sampleId"])], number(hit["rate"]))
        insert(samples, number(hit["note"], 0x81, 0xDF), sample)
    return Song(title, track, voices, volume, modulation, samples, base, header, global_voices,
                rom_derived(m) or rom_derived(source))


def read_package(path: Path) -> Song:
    try:
        with ZipFile(path) as archive:
            return _load(archive)
    except (BadZipFile, KeyError, TypeError, ValueError, RuntimeError, AttributeError,
            RecursionError) as exc:
        raise MusicError(f"{path.name}: invalid or unsupported Deck package ({exc})") from exc


def read_native(path: Path) -> Song:
    """A native v5 project already contains the compiled bank and all bindings."""
    try:
        if path.stat().st_size > 24 * 1024 * 1024:
            raise MusicError("Project exceeds 24 MiB")
        doc = json.loads(path.read_bytes())
        if doc.get("formatVersion") != 5 or doc.get("mode") != "S3K" or "nativeProgram" not in doc:
            raise MusicError("Supply --deck path/to/headless.jar for arrangements "
                             "or export a .smps.zip first")
        m = doc["nativeProgram"]
        track = b64decode(m["bankBase64"], validate=True)
        if not 1 <= len(track) <= 32768:
            raise MusicError("Native bank must fit in 32 KiB")
        title = doc["name"]
        if not isinstance(title, str) or not title.strip():
            raise MusicError("Missing song name")
        voices = bytearray()
        for voice in doc["voices"]:
            if len(voice["bytes"]) != 25 or len(voices) == 128 * 25:
                raise MusicError("Invalid global voice bank")
            voices.extend(voice["bytes"])
        volume, modulation, envelopes, samples, pcm = {}, {}, {}, {}, {}
        for env in doc["envelopes"]:
            table = {"PSG_VOLUME": volume, "MODULATION": modulation}[env["type"]]
            number(len(env["bytes"]), 1, 256)
            program = bytes(env["bytes"])
            check_envelope(program, table is modulation)
            insert(envelopes, env["id"], (table, program))
        for binding in m["envelopeSlots"]:
            table, program = envelopes[binding["assetId"]]
            insert(table, number(binding["slot"], 1), program)
        for drum in doc["samples"]:
            data = b64decode(drum["pcmBase64"], validate=True)
            number(len(data), 1, 32768)
            insert(pcm, drum["id"], data)
        for hit in m["dacSlots"]:
            drum = Sample(pcm[hit["sampleId"]], number(hit["rate"]))
            insert(samples, number(hit["note"], 0x81, 0xDF), drum)
        return Song(title, track, number(m["localVoiceCount"], 0, 128),
                    volume, modulation, samples, number(m["bankBase"], 0, 65536 - len(track)),
                    number(m["headerOffset"], 0, len(track) - 1), bytes(voices), rom_derived(doc))
    except (KeyError, TypeError, ValueError, AttributeError, RecursionError) as exc:
        raise MusicError(f"{path.name}: {exc}") from exc
