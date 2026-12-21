# SPDX-License-Identifier: MIT
"""4-bit DPCM codec matching standalone/spec/dpcm.md."""

from dataclasses import dataclass
from math import inf, log10

# 16-entry signed delta table (modulo 256), high nibble plays first.
STEPS = (
    0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40,
    0x80, 0xFF, 0xFE, 0xFC, 0xF8, 0xF0, 0xE0, 0xC0,
)
_STEP_TO_CODE = {step: code for code, step in enumerate(STEPS)}
_SQUARED_ERR = tuple(tuple((v - t) * (v - t) for v in range(256)) for t in range(256))

MODES = ("exact", "all", "off")


@dataclass(frozen=True)
class EncodedSample:
    data: bytes
    dpcm: bool
    pcm_len: int
    lossy: bool
    snr_db: float | None

    @property
    def saved(self) -> int:
        return self.pcm_len - len(self.data)


def decode(data: bytes) -> bytes:
    """Decode packed 4-bit DPCM bytes to unsigned 8-bit PCM (2 bytes per input byte)."""
    acc = 0x80
    out = bytearray(len(data) * 2)
    pos = 0
    steps = STEPS
    for byte in data:
        acc = (acc + steps[byte >> 4]) & 0xFF
        out[pos] = acc
        acc = (acc + steps[byte & 0x0F]) & 0xFF
        out[pos + 1] = acc
        pos += 2
    return bytes(out)


def _pack_codes(codes: bytes | bytearray) -> bytes:
    """Pack 4-bit codes high-nibble-first, padding an odd length with code 0."""
    n = len(codes)
    out = bytearray((n + 1) // 2)
    pairs = n // 2
    for i in range(pairs):
        out[i] = (codes[2 * i] << 4) | codes[2 * i + 1]
    if n & 1:
        out[pairs] = codes[-1] << 4
    return bytes(out)


def _exact_codes(pcm: bytes) -> bytearray | None:
    """Return exact 4-bit codes reproducing every byte of pcm, or None if impossible."""
    acc = 0x80
    step_map = _STEP_TO_CODE
    codes = bytearray(len(pcm))
    for i, target in enumerate(pcm):
        code = step_map.get((target - acc) & 0xFF)
        if code is None:
            return None
        codes[i] = code
        acc = target
    return codes


def encode_exact(pcm: bytes) -> bytes | None:
    """Encode pcm losslessly as DPCM if decode(result) == pcm; else return None."""
    if len(pcm) & 1:
        return None
    codes = _exact_codes(pcm)
    return None if codes is None else _pack_codes(codes)


def encode_dpcm(pcm: bytes) -> bytes:
    """Encode pcm as 4-bit DPCM with minimum total squared error over all 256 states.

    Uses the O(N) exact encoder when every sample step is representable.
    Otherwise runs backward dynamic programming over all 256 running values,
    breaking ties to the lowest code (lexicographically smallest optimal sequence).
    An odd-length sample is padded with a final code 0.
    """
    n = len(pcm)
    if n == 0:
        return b""
    exact = _exact_codes(pcm)
    if exact is not None:
        return _pack_codes(exact)

    back = bytearray(n * 256)
    cost = [0] * 256
    sq_table = _SQUARED_ERR
    for t in range(n - 1, -1, -1):
        sq = sq_table[pcm[t]]
        base = [(s + c) << 4 for s, c in zip(sq, cost)]
        dbl = base + base
        best = list(map(
            min,
            dbl[0:256],
            [x | 1 for x in dbl[1:257]],
            [x | 2 for x in dbl[2:258]],
            [x | 3 for x in dbl[4:260]],
            [x | 4 for x in dbl[8:264]],
            [x | 5 for x in dbl[16:272]],
            [x | 6 for x in dbl[32:288]],
            [x | 7 for x in dbl[64:320]],
            [x | 8 for x in dbl[128:384]],
            [x | 9 for x in dbl[255:511]],
            [x | 10 for x in dbl[254:510]],
            [x | 11 for x in dbl[252:508]],
            [x | 12 for x in dbl[248:504]],
            [x | 13 for x in dbl[240:496]],
            [x | 14 for x in dbl[224:480]],
            [x | 15 for x in dbl[192:448]],
        ))
        off = t * 256
        cost = [x >> 4 for x in best]
        back[off:off + 256] = bytes(x & 15 for x in best)

    acc = 0x80
    codes = bytearray(n)
    steps = STEPS
    for t in range(n):
        code = back[t * 256 + acc]
        codes[t] = code
        acc = (acc + steps[code]) & 0xFF
    return _pack_codes(codes)


def snr_db(pcm: bytes, decoded: bytes) -> float:
    """Signal-to-noise ratio in dB of decoded[:len(pcm)] against unsigned 8-bit pcm."""
    signal = sum((b - 128) * (b - 128) for b in pcm)
    noise = sum((a - b) * (a - b) for a, b in zip(pcm, decoded))
    if noise == 0:
        return inf
    if signal == 0:
        return -inf
    return 10.0 * log10(signal / noise)


def choose_encoding(pcm: bytes, mode: str = "exact") -> EncodedSample:
    """Choose PCM or DPCM storage for one sample according to mode."""
    if mode not in MODES:
        raise ValueError(f"Unsupported DPCM mode {mode!r}; expected one of {MODES}")
    if mode == "off":
        return EncodedSample(pcm, False, len(pcm), False, None)
    if mode == "exact":
        packed = encode_exact(pcm)
        if packed is not None:
            return EncodedSample(packed, True, len(pcm), False, None)
        return EncodedSample(pcm, False, len(pcm), False, None)
    # mode == "all"
    packed = encode_dpcm(pcm)
    decoded = decode(packed)
    exact_match = decoded[:len(pcm)] == pcm
    lossy = not exact_match
    snr = snr_db(pcm, decoded) if lossy else None
    return EncodedSample(packed, True, len(pcm), lossy, snr)
