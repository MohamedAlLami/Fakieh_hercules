"""Offline unit tests for live PLC 500, 600 and 900 silo material/quantity readers."""
import importlib
import os
import struct
import sys
import types
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from services import silo_blocks as sb  # noqa: E402
from services import silo_materials_plc as smp  # noqa: E402


def _pack_s7_str(buf: bytearray, offset: int, max_len: int, text: str) -> None:
    raw = text.encode("latin-1")[:max_len]
    buf[offset] = max_len
    buf[offset + 1] = len(raw)
    buf[offset + 2 : offset + 2 + len(raw)] = raw


def _make_500_mat_block(out_code: str, in_code: str = "", tail1: str = "", tail2: str = "") -> bytes:
    buf = bytearray(smp.SILO_500_MAT_LEN)
    values = {
        6: "",
        28: "",
        50: "",
        72: "",
        92: out_code,
        112: out_code,
        130: tail1 or in_code,
        150: out_code,
        168: tail2 or tail1 or in_code,
    }
    for off, txt in values.items():
        _pack_s7_str(buf, off, 16, txt)
    return bytes(buf)


def _make_80_block(silo_hdr: int, qty: float, upper: float = 1_000_000.0, lower: float = -5000.0, len_bytes: int = 80) -> bytes:
    buf = bytearray(len_bytes)
    struct.pack_into(">h", buf, 8, silo_hdr)
    struct.pack_into(">h", buf, sb.OFF_SILO, silo_hdr)
    struct.pack_into(">f", buf, sb.OFF_UPPER, upper)
    struct.pack_into(">f", buf, sb.OFF_LOWER, lower)
    struct.pack_into(">f", buf, sb.OFF_QTY, qty)
    return bytes(buf)


def _make_600_block(active: int = 601, codes=("102030002", "102030002", "102030001", "102030001", "102030003")) -> bytes:
    buf = bytearray(606)
    struct.pack_into(">h", buf, 0, active)
    for (_, off), code in zip(smp.SILO_600_OFFSETS, codes):
        _pack_s7_str(buf, off, 16, code)
    # Match production DB2510 quirk on silo 605: leftover "02" bytes after act_len=9.
    buf[85] = 0x30
    buf[86] = 0x32
    active_code = codes[max(0, active - 601)] if 601 <= active <= 605 else codes[0]
    _pack_s7_str(buf, 92, 254, active_code)
    return bytes(buf[: smp.SILO_600_READ_LEN])


def _make_900_table(entries) -> bytes:
    buf = bytearray(len(entries) * smp.SILO_900_SLOT_LEN)
    for idx, (label, code) in enumerate(entries):
        off = idx * smp.SILO_900_SLOT_LEN
        _pack_s7_str(buf, off + smp.SILO_900_CODE_OFF, smp.SILO_900_CODE_MAX, code)
        _pack_s7_str(buf, off + smp.SILO_900_BIN_OFF, smp.SILO_900_BIN_MAX, label)
    return bytes(buf)


DB8500_ENTRIES = [
    ("BIN901", "00"), ("BIN902", "00"), ("BIN903", "130"), ("BIN904", "00"), ("BIN905", "00"),
    ("BIN906", "73"), ("BIN907", "21"), ("BIN908", "75"), ("BIN909", "140"), ("BIN910", "00"),
]
DB8498_ENTRIES = [
    ("BIN911", "74"), ("BIN912", "17"), ("BIN913", "30"), ("BIN914", "72"), ("BIN915", "999"),
    ("BIN916", "00"), ("BIN917", "00"), ("BIN918", "142"), ("BIN919", "26"), ("BIN920", "0"),
    ("BIN921", "0"), ("BIN922", "999"),
]
DB8502_ENTRIES = [
    ("BIN923", "31"), ("BIN924", "111"), ("BIN925", "8"), ("BIN926", "69"),
    ("BIN927", "159"), ("BIN928", "124"), ("BIN929", "144"), ("BIN930", "60"),
]


class Silo500Tests(unittest.TestCase):
    def test_parses_site_500_material_blocks(self):
        self.assertEqual(smp.parse_500_material_block(_make_500_mat_block("210", tail1="1301")), "210")
        self.assertEqual(smp.parse_500_material_block(_make_500_mat_block("210", tail1="210")), "210")
        self.assertEqual(smp.parse_500_material_block(_make_500_mat_block("33", tail1="210")), "33")
        # Sparse DB5617 style (only @92 populated, rest empty strings with valid max_len=16).
        self.assertEqual(smp.parse_500_material_block(_make_500_mat_block("210")), "210")
        self.assertEqual(smp.parse_500_material_block(_make_500_mat_block("")), "")

    def test_rejects_corrupt_500_material_block(self):
        self.assertIsNone(smp.parse_500_material_block(None))
        self.assertIsNone(smp.parse_500_material_block(bytes(185)))
        bad = bytearray(_make_500_mat_block("210"))
        bad[72] = 0  # invalid S7 max_len (expected 16)
        self.assertIsNone(smp.parse_500_material_block(bytes(bad)))

    def test_parses_500_quantity_blocks_with_site_605_header_or_fixed_50x(self):
        # Site quirk: DB9616..9630 carry INT@16=605 instead of 501..505.
        self.assertEqual(smp.parse_500_qty_block(_make_80_block(605, 12500.5)), 12500.5)
        self.assertEqual(smp.parse_500_qty_block(_make_80_block(501, 9876.125)), 9876.125)
        # Unrelated or corrupt blocks are rejected.
        self.assertIsNone(smp.parse_500_qty_block(_make_80_block(101, 5000.0)))
        self.assertIsNone(smp.parse_500_qty_block(_make_80_block(605, 500.0, upper=0.0)))
        self.assertIsNone(smp.parse_500_qty_block(_make_80_block(605, 500.0, lower=10.0)))
        self.assertIsNone(smp.parse_500_qty_block(_make_80_block(605, float("nan"))))
        self.assertIsNone(smp.parse_500_qty_block(bytes(40)))

    def test_read_500_silo_quantities_handles_partial_errors(self):
        blocks = {
            9616: _make_80_block(605, 12500.5),
            9618: _make_80_block(605, 0.0),
            # 9624 raises transient error
            9628: _make_80_block(605, 18000.0),
            9630: _make_80_block(505, 9200.75),
        }

        def read_raw(db, start, size):
            if db == 9624:
                raise sb.PlcUnavailable("link hiccup")
            return blocks.get(db)[start : start + size] if db in blocks else None

        self.assertEqual(
            smp.read_500_silo_quantities(read_raw),
            {501: 12500.5, 502: 0.0, 504: 18000.0, 505: 9200.75},
        )


class Silo600And900Tests(unittest.TestCase):
    def test_parses_production_600_block_and_ignores_tail_garbage(self):
        parsed = smp.parse_600_block(_make_600_block(active=601))
        self.assertEqual(
            parsed,
            {
                601: "102030002",
                602: "102030002",
                603: "102030001",
                604: "102030001",
                605: "102030003",
            },
        )
        # Active silo 0 is also valid when no silo is selected on that press line.
        self.assertIsNotNone(smp.parse_600_block(_make_600_block(active=0)))

    def test_rejects_invalid_600_blocks(self):
        self.assertIsNone(smp.parse_600_block(None))
        self.assertIsNone(smp.parse_600_block(bytes(95)))
        self.assertIsNone(smp.parse_600_block(_make_600_block(active=101)))
        self.assertIsNone(smp.parse_600_block(_make_600_block(active=999)))

        no_fe = bytearray(_make_600_block())
        no_fe[92] = 16
        self.assertIsNone(smp.parse_600_block(bytes(no_fe)))

        bad_slot = bytearray(_make_600_block())
        bad_slot[38] = 32  # expected STRING[16]
        self.assertIsNone(smp.parse_600_block(bytes(bad_slot)))

    def test_600_falls_back_to_second_press_db(self):
        good_2515 = _make_600_block(active=605)

        def read_raw(db, start, size):
            if db == 2510:
                raise RuntimeError("timeout")
            if db == 2515:
                return good_2515
            return None

        res = smp.read_extra_silo_materials(read_raw)
        self.assertEqual(res[601]["material_code"], "102030002")
        self.assertEqual(res[603]["material_code"], "102030001")
        self.assertEqual(res[605]["material_code"], "102030003")

    def test_parses_all_30_900_bins_and_rejects_other_tables(self):
        self.assertEqual(len(smp.parse_900_table(_make_900_table(DB8500_ENTRIES), 10)), 10)
        self.assertEqual(len(smp.parse_900_table(_make_900_table(DB8498_ENTRIES), 12)), 12)
        self.assertEqual(len(smp.parse_900_table(_make_900_table(DB8502_ENTRIES), 8)), 8)

        self.assertEqual(
            smp.parse_900_table(_make_900_table([("BIN401", "12"), ("BIN301_SG", "00"), ("BIN999", "100")])),
            {},
        )
        bad = bytearray(_make_900_table([("BIN901", "74")]))
        bad[18] = 16  # expected STRING[24] for BIN label
        self.assertEqual(smp.parse_900_table(bytes(bad)), {})


DB931_960_LIVE_CODES = {
    931: ("73", "8"),
    932: ("0", ""),
    933: ("130", "130"),
    934: ("0", "74"),
    935: ("0", ""),
    936: ("73", "73"),
    937: ("21", "21"),
    938: ("0", ""),
    939: ("140", "140"),
    940: ("0", "69"),
    941: ("74", "74"),
    942: ("17", "17"),
    943: ("30", "30"),
    944: ("72", "72"),
    945: ("0", "72"),
    946: ("999", "00"),
    947: ("1301", ""),
    948: ("142", "142"),
    949: ("26", "26"),
    950: ("0", "111"),
    951: ("0", "142"),
    952: ("0", "21"),
    953: ("31", "31"),
    954: ("111", "111"),
    955: ("8", "8"),
    956: ("69", "69"),
    957: ("159", "159"),
    958: ("124", "124"),
    959: ("144", "144"),
    960: ("60", "60"),
}


class Silo931To960Tests(unittest.TestCase):
    def test_931_960_mapping_tables_cover_exact_bank(self):
        self.assertEqual([s for s, _ in smp.SILO_931_960_MAT_DBS], list(range(931, 961)))
        self.assertEqual(len({db for _, db in smp.SILO_931_960_MAT_DBS}), 30)
        self.assertEqual([s for s, _ in smp.SILO_931_960_QTY_DBS], list(range(931, 961)))
        self.assertEqual(len({db for _, db in smp.SILO_931_960_QTY_DBS}), 30)

        mat_map = dict(smp.SILO_931_960_MAT_DBS)
        qty_map = dict(smp.SILO_931_960_QTY_DBS)
        expected = {
            931: (9700, 7972),
            932: (9654, 9391),
            933: (9675, 9392),
            936: (9668, 9395),
            947: (9739, 9406),
            949: (9656, 9408),
            958: (9774, 9486),
            959: (9773, 9609),
            960: (9664, 9610),
        }
        for silo_no, (exp_mat, exp_qty) in expected.items():
            self.assertEqual((mat_map[silo_no], qty_map[silo_no]), (exp_mat, exp_qty))

    def test_parses_931_960_qty_blocks_with_901_to_960_headers(self):
        # Site quirk: DB7972/DB9391..DB9610 carry INT@16 headers in 901..930 from copy-paste.
        self.assertEqual(smp.parse_931_960_qty_block(_make_80_block(901, 0.0, upper=300.0, lower=-500.0)), 0.0)
        self.assertEqual(smp.parse_931_960_qty_block(_make_80_block(930, 8.25, upper=500.0, lower=-500.0)), 8.25)
        self.assertEqual(smp.parse_931_960_qty_block(_make_80_block(960, 16.0, upper=300.0, lower=-500.0)), 16.0)
        # Reject unrelated headers or corrupt limits/values.
        self.assertIsNone(smp.parse_931_960_qty_block(_make_80_block(101, 5.0)))
        self.assertIsNone(smp.parse_931_960_qty_block(_make_80_block(605, 5.0)))
        self.assertIsNone(smp.parse_931_960_qty_block(_make_80_block(961, 5.0)))
        self.assertIsNone(smp.parse_931_960_qty_block(_make_80_block(901, 5.0, upper=0.0)))
        self.assertIsNone(smp.parse_931_960_qty_block(_make_80_block(901, 5.0, lower=1.0)))
        self.assertIsNone(smp.parse_931_960_qty_block(_make_80_block(901, float("nan"))))
        self.assertIsNone(smp.parse_931_960_qty_block(bytes(40)))

    def test_reads_931_960_and_extra_quantities_surviving_single_db_errors(self):
        blocks = {
            9616: _make_80_block(605, 12500.5),
            7972: _make_80_block(901, 0.0, upper=300.0, lower=-500.0),
            9392: _make_80_block(903, 1.0, upper=300.0, lower=-500.0),
            # 9395 raises transient PLC error
            9414: _make_80_block(918, 46.0, upper=300.0, lower=-500.0),
            9610: _make_80_block(913, 16.0, upper=300.0, lower=-500.0),
        }

        def read_raw(db, start, size):
            if db == 9395:
                raise sb.PlcUnavailable("link hiccup")
            return blocks.get(db)[start : start + size] if db in blocks else None

        q931 = smp.read_931_960_silo_quantities(read_raw)
        self.assertEqual(q931, {931: 0.0, 933: 1.0, 955: 46.0, 960: 16.0})
        self.assertEqual(
            smp.read_extra_silo_quantities(read_raw),
            {501: 12500.5, 931: 0.0, 933: 1.0, 955: 46.0, 960: 16.0},
        )


class MaterialResolutionAndCollectTests(unittest.TestCase):
    def test_name_resolution_rules(self):
        self.assertEqual(smp.resolve_material_name_for_code("210"), "Soya Oil")
        self.assertEqual(smp.resolve_material_name_for_code("33"), "TermiN-8")
        self.assertEqual(smp.resolve_material_name_for_code("130"), "Optiphos Plus 10")
        self.assertEqual(smp.resolve_material_name_for_code("999"), "Out Of Service")
        self.assertEqual(smp.resolve_material_name_for_code("00"), "")
        self.assertEqual(smp.resolve_material_name_for_code("000"), "")
        self.assertEqual(smp.resolve_material_name_for_code("0"), "Empty")
        self.assertEqual(smp.resolve_material_name_for_code("999999"), "")
        # Live material_master codes (from Os1 Materials.xml) and leading-zero fallback.
        live = {"102030001": "BR-ST", "102030002": "BR-GR", "102030003": "BR-FN", "12": "Methionine"}
        self.assertEqual(smp.resolve_material_name_for_code("102030001", resolver=live.get), "BR-ST")
        self.assertEqual(smp.resolve_material_name_for_code("012", resolver=live.get), "Methionine")

    def test_full_read_and_build_rows(self):
        blocks = {
            8859: _make_500_mat_block("210", tail1="1301"),
            8857: _make_500_mat_block("210", tail1="210"),
            8854: _make_500_mat_block("33", tail1="210"),
            2510: _make_600_block(active=601),
            8500: _make_900_table(DB8500_ENTRIES),
            8498: _make_900_table(DB8498_ENTRIES),
            8502: _make_900_table(DB8502_ENTRIES),
        }
        live_names = {"102030001": "BR-ST", "102030002": "BR-GR", "102030003": "BR-FN"}

        from services import material_master as mm

        with mock.patch.object(mm, "name_of", side_effect=lambda c: live_names.get(c)):
            mats = smp.read_extra_silo_materials(lambda db, s, n: blocks.get(db)[s : s + n] if db in blocks else None)

        self.assertEqual(len(mats), 40)  # 5 (500s) + 5 (600s) + 30 (900s)
        self.assertEqual(mats[501], {"material_code": "210", "material_name": "Soya Oil"})
        self.assertEqual(mats[505], {"material_code": "33", "material_name": "TermiN-8"})
        self.assertEqual(mats[603], {"material_code": "102030001", "material_name": "BR-ST"})
        self.assertEqual(mats[901], {"material_code": "00", "material_name": ""})
        self.assertEqual(mats[903], {"material_code": "130", "material_name": "Optiphos Plus 10"})
        self.assertEqual(mats[923], {"material_code": "31", "material_name": "Broiler Mineral Mix"})

        qty = {501: 12500.5, 601: 4800.0, 903: 112.0}
        rows = {r["silo_no"]: r for r in smp.build_extra_silo_rows(mats, qty)}
        self.assertEqual(rows[501]["db_no"], 0)
        self.assertEqual(rows[501]["quantity_kg"], 12500.5)
        self.assertEqual(rows[601]["db_no"], 0)
        self.assertEqual(rows[601]["quantity_kg"], 4800.0)
        self.assertFalse(rows[601]["hl_active"])
        self.assertFalse(rows[601]["lock_active"])
        self.assertEqual(rows[903]["material_name"], "Optiphos Plus 10")
        self.assertEqual(rows[903]["quantity_kg"], 112.0)

    def test_full_read_includes_all_70_extra_silos_and_931_960_rows(self):
        blocks = {
            8859: _make_500_mat_block("210", tail1="1301"),
            8857: _make_500_mat_block("210", tail1="210"),
            8854: _make_500_mat_block("33", tail1="210"),
            2510: _make_600_block(active=601),
            8500: _make_900_table(DB8500_ENTRIES),
            8498: _make_900_table(DB8498_ENTRIES),
            8502: _make_900_table(DB8502_ENTRIES),
        }
        for silo_no, db_no in smp.SILO_931_960_MAT_DBS:
            out_code, tail_code = DB931_960_LIVE_CODES[silo_no]
            if out_code in ("0", "1301") and not tail_code:
                # Match sparse DB9654 / DB9739 site layout: only byte 92 populated, @112..@168 empty.
                buf = bytearray(smp.SILO_500_MAT_LEN)
                for off in smp.SILO_500_MAT_STR_OFFSETS:
                    _pack_s7_str(buf, off, 16, out_code if off == 92 else "")
                blocks[db_no] = bytes(buf)
            else:
                blocks[db_no] = _make_500_mat_block(out_code, tail1=tail_code)

        live_names = {"102030001": "BR-ST", "102030002": "BR-GR", "102030003": "BR-FN"}
        from services import material_master as mm

        with mock.patch.object(mm, "name_of", side_effect=lambda c: live_names.get(c)):
            mats = smp.read_extra_silo_materials(lambda db, s, n: blocks.get(db)[s : s + n] if db in blocks else None)

        self.assertEqual(len(mats), 70)  # 5 (500s) + 5 (600s) + 30 (901-930) + 30 (931-960)
        self.assertEqual(mats[931], {"material_code": "73", "material_name": "L Isoleucine"})
        self.assertEqual(mats[932], {"material_code": "0", "material_name": "Empty"})
        self.assertEqual(mats[947], {"material_code": "1301", "material_name": ""})
        self.assertEqual(mats[955], {"material_code": "8", "material_name": "SENITHETIC LYSIN"})
        self.assertEqual(mats[960], {"material_code": "60", "material_name": "L Threonine"})

        qty = {931: 0.0, 933: 1.0, 955: 46.0, 960: 16.0}
        rows = {r["silo_no"]: r for r in smp.build_extra_silo_rows(mats, qty)}
        self.assertEqual(rows[931]["db_no"], 0)
        self.assertEqual(rows[931]["material_code"], "73")
        self.assertEqual(rows[931]["quantity_kg"], 0.0)
        self.assertEqual(rows[955]["db_no"], 0)
        self.assertEqual(rows[955]["material_name"], "SENITHETIC LYSIN")
        self.assertEqual(rows[955]["quantity_kg"], 46.0)
        self.assertEqual(rows[960]["quantity_kg"], 16.0)

    def test_collect_all_silos_includes_500_600_900_with_db_no_zero(self):
        fake_plc_routes = types.ModuleType("routes.plc_routes")
        fake_plc_routes.load_map_from_pg = lambda db_no: {"silo_meta": {}, "hl_map": {}, "max_byte": 0}
        fake_plc_routes.read_db_bytes = lambda db_no, need: b""
        fake_plc_routes.render_silos = lambda b, m, h: []
        fake_plc_routes.fetch_silo_qty_from_plc = lambda: {501: 15000.0, 601: 4200.0, 911: 95.5}
        fake_plc_routes.fetch_extra_silo_materials_from_plc = lambda: {
            501: {"material_code": "210", "material_name": "Soya Oil"},
            601: {"material_code": "102030002", "material_name": "BR-GR"},
            911: {"material_code": "74", "material_name": "Rovabio Advance"},
        }

        persisted_batches = []
        fake_sink = types.ModuleType("routes.silos_sink")
        fake_sink.persist_silo_qty_batch = lambda q: persisted_batches.append(dict(q)) or len(q)

        fake_routes_pkg = types.ModuleType("routes")
        fake_routes_pkg.__path__ = [os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "routes")]

        with mock.patch.dict(
            sys.modules,
            {
                "routes": fake_routes_pkg,
                "routes.plc_routes": fake_plc_routes,
                "routes.silos_sink": fake_sink,
            },
        ):
            sys.modules.pop("routes.silos_collect", None)
            sc = importlib.import_module("routes.silos_collect")
            rows = sc.collect_all_silos(db_list=(1,))

        sys.modules.pop("routes.silos_collect", None)
        by_silo = {r["silo_no"]: r for r in rows}
        self.assertEqual(set(by_silo.keys()), {501, 601, 911})
        self.assertEqual(by_silo[501]["db_no"], 0)
        self.assertEqual(by_silo[501]["material_code"], "210")
        self.assertEqual(by_silo[501]["material_name"], "Soya Oil")
        self.assertEqual(by_silo[501]["quantity_kg"], 15000.0)
        self.assertEqual(by_silo[601]["material_code"], "102030002")
        self.assertEqual(by_silo[911]["material_name"], "Rovabio Advance")
        self.assertEqual(persisted_batches, [{501: 15000.0, 601: 4200.0, 911: 95.5}])


if __name__ == "__main__":
    unittest.main()
