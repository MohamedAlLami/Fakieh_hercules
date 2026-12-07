"""Live PLC material code, name and tank level reader for the 500, 600 and 900 silo groups.

Why this exists
---------------
DB1, DB2 and DB3 cover material codes only for the 100/200/300/400/800 silo groups. On site
(S7-400 CPU 410-5H at 192.168.0.100, Rack 0 Slot 3):
  - The 500-series liquid tanks (501-505) keep their material codes in three 186-byte routing
    blocks (STRING[16] at byte 92): DB8859 (501-502), DB8857 (503-504), and DB8854 (505). Their
    quantities live in five 80-byte silo blocks (DB9616, DB9618, DB9624, DB9628, DB9630) whose
    INT@16 header still carries 605 from PLC copy-paste, so auto-discovery skips them.
  - The 600-series pellet buffer bins (601-605) keep their material codes in each pellet press
    line's 606-byte block (DB2510, DB2515, DB3504; identical STRING[16] table at bytes 2..91).
  - The 900-series micro-ingredient bins (901-930) keep their material codes in three 90-byte
    slot lookup tables: DB8500 (BIN901-BIN910), DB8498 (BIN911-BIN922), and DB8502 (BIN923-BIN930).
  - The second bank of micro-ingredient bins (931-960) keep their material codes in 30 dedicated
    186-byte routing blocks (DB9654..DB9784, mapped in FC3243; same layout as the 500-series
    routing blocks), and their quantities in 30 80-byte silo blocks (DB7972, DB9391..DB9416,
    DB9486, DB9609, DB9610) whose INT@16 headers still carry 901-930 from PLC copy-paste.

Nothing here imports snap7 or a database driver at module import time so all parsing and resolution
can be unit-tested deterministically offline.
"""
from __future__ import annotations

import re
import struct
from typing import Any, Callable, Dict, List, Optional, Tuple

from services import silo_blocks

SILO_500_MAT_LEN = 186
SILO_500_MAT_STR_OFFSETS: Tuple[int, ...] = (6, 28, 50, 72, 92, 112, 130, 150, 168)
SILO_500_MAT_OUT_OFF = 92
SILO_500_MAT_DBS: Tuple[Tuple[int, Tuple[int, ...]], ...] = (
    (8859, (501, 502)),
    (8857, (503, 504)),
    (8854, (505,)),
)
SILO_500_QTY_DBS: Tuple[Tuple[int, int], ...] = (
    (501, 9616),
    (502, 9618),
    (503, 9624),
    (504, 9628),
    (505, 9630),
)
SILO_500_ALLOWED_HEADER_NOS = frozenset({501, 502, 503, 504, 505, 605})

SILO_600_DBS: Tuple[int, ...] = (2510, 2515, 3504)
SILO_600_READ_LEN = 96
SILO_600_OFFSETS: Tuple[Tuple[int, int], ...] = (
    (601, 2),
    (602, 20),
    (603, 38),
    (604, 56),
    (605, 74),
)
SILO_600_ACTIVE_STR_OFF = 92

SILO_900_SLOT_LEN = 90
SILO_900_CODE_OFF = 0
SILO_900_CODE_MAX = 16
SILO_900_BIN_OFF = 18
SILO_900_BIN_MAX = 24
SILO_900_TABLES: Tuple[Tuple[int, int], ...] = (
    (8500, 10),
    (8498, 12),
    (8502, 8),
)

# Micro-ingredient second bank (931-960): CFC-numbered 186-byte routing blocks from FC3243.
SILO_931_960_MAT_DBS: Tuple[Tuple[int, int], ...] = (
    (931, 9700), (932, 9654), (933, 9675), (934, 9689), (935, 9686),
    (936, 9668), (937, 9676), (938, 9703), (939, 9721), (940, 9688),
    (941, 9693), (942, 9720), (943, 9718), (944, 9667), (945, 9756),
    (946, 9735), (947, 9739), (948, 9722), (949, 9656), (950, 9706),
    (951, 9727), (952, 9750), (953, 9762), (954, 9784), (955, 9781),
    (956, 9771), (957, 9768), (958, 9774), (959, 9773), (960, 9664),
)
SILO_931_960_QTY_DBS: Tuple[Tuple[int, int], ...] = (
    (931, 7972), (932, 9391), (933, 9392), (934, 9393), (935, 9394),
    (936, 9395), (937, 9396), (938, 9397), (939, 9398), (940, 9399),
    (941, 9400), (942, 9401), (943, 9402), (944, 9403), (945, 9404),
    (946, 9405), (947, 9406), (948, 9407), (949, 9408), (950, 9409),
    (951, 9410), (952, 9411), (953, 9412), (954, 9413), (955, 9414),
    (956, 9415), (957, 9416), (958, 9486), (959, 9609), (960, 9610),
)
SILO_931_960_ALLOWED_HEADER_NOS = frozenset(range(901, 961))

_BIN900_RE = re.compile(r"BIN(9\d\d)")
_EMPTY_CODES = frozenset({"", "00", "000"})

ReadRaw = Callable[[int, int, int], Optional[bytes]]
NameResolver = Callable[[str], Optional[str]]


def _s7_string(data: bytes, offset: int, expected_max: int) -> Optional[str]:
    """Decode one S7 STRING[expected_max] at offset, or None when layout does not match."""
    if offset < 0 or offset + 2 > len(data):
        return None
    max_len = data[offset]
    act_len = data[offset + 1]
    if max_len != expected_max or act_len > expected_max:
        return None
    if offset + 2 + act_len > len(data):
        return None
    raw = bytes(data[offset + 2 : offset + 2 + act_len])
    return raw.decode("latin-1", errors="ignore").rstrip("\x00").strip()


def parse_500_material_block(data: Optional[bytes]) -> Optional[str]:
    """Decode the active STRING[16] material code at byte 92 from a 186-byte routing block."""
    if data is None or len(data) < SILO_500_MAT_LEN:
        return None
    for off in SILO_500_MAT_STR_OFFSETS:
        if _s7_string(data, off, 16) is None:
            return None
    return _s7_string(data, SILO_500_MAT_OUT_OFF, 16)


def _parse_qty_block(data: Optional[bytes], allowed_headers: frozenset[int]) -> Optional[float]:
    """Decode REAL@74 quantity from one 80-byte silo block if its INT@16 header is in allowed_headers."""
    blk = silo_blocks.parse_block(data)
    if blk is None or blk["silo_no"] not in allowed_headers:
        return None
    return round(float(blk["quantity_kg"]), 3)


def _read_qty_map(
    read_raw: ReadRaw,
    db_pairs: Tuple[Tuple[int, int], ...],
    allowed_headers: frozenset[int],
) -> Dict[int, float]:
    """Read live quantities for a sequence of (silo_no, db_no) pairs, skipping failed DBs."""
    out: Dict[int, float] = {}
    for silo_no, db_no in db_pairs:
        try:
            raw = read_raw(db_no, 0, silo_blocks.BLOCK_LEN)
        except Exception:
            continue
        qty = _parse_qty_block(raw, allowed_headers)
        if qty is not None:
            out[silo_no] = qty
    return out


def parse_500_qty_block(data: Optional[bytes]) -> Optional[float]:
    """Decode REAL@74 quantity from one 500-series 80-byte silo block (header may read 605 or 501..505)."""
    return _parse_qty_block(data, SILO_500_ALLOWED_HEADER_NOS)


def read_500_silo_quantities(read_raw: ReadRaw) -> Dict[int, float]:
    """Read live 501-505 liquid tank quantities from their dedicated PLC DBs."""
    return _read_qty_map(read_raw, SILO_500_QTY_DBS, SILO_500_ALLOWED_HEADER_NOS)


def parse_931_960_qty_block(data: Optional[bytes]) -> Optional[float]:
    """Decode REAL@74 quantity from one 931-960 80-byte silo block (header may read 901..960)."""
    return _parse_qty_block(data, SILO_931_960_ALLOWED_HEADER_NOS)


def read_931_960_silo_quantities(read_raw: ReadRaw) -> Dict[int, float]:
    """Read live 931-960 micro-ingredient bin quantities from their dedicated PLC DBs."""
    return _read_qty_map(read_raw, SILO_931_960_QTY_DBS, SILO_931_960_ALLOWED_HEADER_NOS)


def read_extra_silo_quantities(read_raw: ReadRaw) -> Dict[int, float]:
    """Read live quantities for both 501-505 and 931-960 extra silo groups."""
    out = read_500_silo_quantities(read_raw)
    out.update(read_931_960_silo_quantities(read_raw))
    return out


def parse_600_block(data: Optional[bytes]) -> Optional[Dict[int, str]]:
    """Decode {601..605: material_code} from a pellet press block, or None if invalid."""
    if data is None or len(data) < SILO_600_READ_LEN:
        return None
    active = struct.unpack(">h", data[0:2])[0]
    if not (active == 0 or 601 <= active <= 605):
        return None
    if data[SILO_600_ACTIVE_STR_OFF] != 254 or data[SILO_600_ACTIVE_STR_OFF + 1] > 254:
        return None

    out: Dict[int, str] = {}
    for silo_no, off in SILO_600_OFFSETS:
        code = _s7_string(data, off, 16)
        if code is None:
            return None
        out[silo_no] = code
    return out


def parse_900_table(data: Optional[bytes], max_slots: Optional[int] = None) -> Dict[int, str]:
    """Decode {9xx: material_code} from a 90-byte-stride BIN9xx table."""
    if data is None:
        return {}
    slots = len(data) // SILO_900_SLOT_LEN
    if max_slots is not None:
        slots = min(slots, int(max_slots))

    out: Dict[int, str] = {}
    for idx in range(slots):
        off = idx * SILO_900_SLOT_LEN
        code = _s7_string(data, off + SILO_900_CODE_OFF, SILO_900_CODE_MAX)
        label = _s7_string(data, off + SILO_900_BIN_OFF, SILO_900_BIN_MAX)
        if code is None or label is None:
            continue
        match = _BIN900_RE.fullmatch(label)
        if not match:
            continue
        silo_no = int(match.group(1))
        if 901 <= silo_no <= 930:
            out[silo_no] = code
    return out


def resolve_material_name_for_code(code: str, resolver: Optional[NameResolver] = None) -> str:
    """Resolve a PLC material code to its display name, leaving empty placeholders blank."""
    clean = str(code or "").strip()
    if clean in _EMPTY_CODES:
        return ""
    if resolver is None:
        from constants.material_codes import resolve_material_name

        resolver = resolve_material_name
    name = resolver(clean)
    if not name and clean.isdigit():
        trimmed = clean.lstrip("0")
        if trimmed and trimmed != clean:
            name = resolver(trimmed)
    return str(name or "").strip()


def _read_routing_code(read_raw: ReadRaw, db_no: int) -> Optional[str]:
    """Read and decode one 186-byte routing block, returning None on read failure or bad layout."""
    try:
        raw = read_raw(db_no, 0, SILO_500_MAT_LEN)
    except Exception:
        return None
    return parse_500_material_block(raw)


def read_extra_silo_materials(
    read_raw: ReadRaw,
    name_resolver: Optional[NameResolver] = None,
) -> Dict[int, Dict[str, str]]:
    """Read live 501-505, 601-605 and 901-960 material codes and resolve their material names."""
    codes: Dict[int, str] = {}

    for db_no, silos in SILO_500_MAT_DBS:
        code = _read_routing_code(read_raw, db_no)
        if code is not None:
            for silo_no in silos:
                codes[silo_no] = code

    for db_no in SILO_600_DBS:
        try:
            raw = read_raw(db_no, 0, SILO_600_READ_LEN)
        except Exception:
            continue
        parsed = parse_600_block(raw)
        if parsed:
            codes.update(parsed)
            break

    for db_no, slot_count in SILO_900_TABLES:
        try:
            raw = read_raw(db_no, 0, slot_count * SILO_900_SLOT_LEN)
        except Exception:
            continue
        codes.update(parse_900_table(raw, max_slots=slot_count))

    for silo_no, db_no in SILO_931_960_MAT_DBS:
        code = _read_routing_code(read_raw, db_no)
        if code is not None:
            codes[silo_no] = code

    return {
        silo_no: {
            "material_code": codes[silo_no],
            "material_name": resolve_material_name_for_code(codes[silo_no], name_resolver),
        }
        for silo_no in sorted(codes)
    }


def build_extra_silo_rows(
    materials: Dict[int, Dict[str, str]],
    qty_by_silo: Optional[Dict[int, float]] = None,
) -> List[Dict[str, Any]]:
    """Convert resolved extra silo materials into rows compatible with persist_silos()."""
    qty_map = qty_by_silo or {}
    rows: List[Dict[str, Any]] = []
    for silo_no in sorted(materials):
        info = materials[silo_no] or {}
        rows.append(
            {
                "silo_no": int(silo_no),
                "db_no": 0,
                "material_code": info.get("material_code") or "",
                "material_name": info.get("material_name") or "",
                "hl_active": False,
                "lock_active": False,
                "quantity_kg": qty_map.get(int(silo_no)),
            }
        )
    return rows
