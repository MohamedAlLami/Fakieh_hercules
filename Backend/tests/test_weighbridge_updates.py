"""Unit and route tests for the Fakieh weighbridge updates."""

import unittest
from flask import Flask
from sqlalchemy import BigInteger
from sqlalchemy.ext.compiler import compiles

from models import db
from models.truck import Driver, Truck
from models.truck_weigh_order import TruckWeighOrder
from routes.truck_entry_routes import _apply_memo_details, _parse_loading_point, truck_entry_bp
from routes.truck_routes import truck_bp
from utils.baykon_scales import SCALES


@compiles(BigInteger, "sqlite")
def _compile_big_int_sqlite(type_, compiler, **kw):
    return "INTEGER"


def _make_app():
    app = Flask(__name__)
    app.config["SQLALCHEMY_DATABASE_URI"] = "sqlite:///:memory:"
    app.config["SQLALCHEMY_TRACK_MODIFICATIONS"] = False
    db.init_app(app)
    app.register_blueprint(truck_bp)
    app.register_blueprint(truck_entry_bp)
    with app.app_context():
        db.create_all()
    return app


class ScaleFlipTests(unittest.TestCase):
    def test_scale_1_and_scale_2_wiring_is_flipped(self):
        self.assertEqual("192.168.1.220", SCALES[1]["ip"])
        self.assertEqual("44:6F:D8:20:34:D1", SCALES[1]["mac"])
        self.assertEqual("192.168.1.200", SCALES[2]["ip"])
        self.assertEqual("44-6F-D8-20-13-85", SCALES[2]["mac"])

    def test_scales_endpoint_returns_flipped_ips(self):
        app = _make_app()
        res = app.test_client().get("/api/truck-entry/scales")
        self.assertEqual(200, res.status_code)
        by_id = {s["scale"]: s for s in res.get_json()["scales"]}
        self.assertEqual("192.168.1.220", by_id[1]["ip"])
        self.assertEqual("192.168.1.200", by_id[2]["ip"])


class LoadingPointTests(unittest.TestCase):
    def test_valid_loading_points_normalise(self):
        cases = [
            (None, None),
            ("", None),
            ("   ", None),
            (1, "1"),
            ("1", "1"),
            ("Loading point 1", "1"),
            ("2", "2"),
            ("3", "3"),
            ("Intake 1", "Intake 1"),
            ("intake 1", "Intake 1"),
            ("intake1", "Intake 1"),
            ("Intake 2", "Intake 2"),
            ("INTAKE  2", "Intake 2"),
            ("intake2", "Intake 2"),
        ]
        for raw, expected in cases:
            val, err = _parse_loading_point(raw)
            self.assertIsNone(err, f"Unexpected error for {raw!r}: {err}")
            self.assertEqual(expected, val)

    def test_invalid_loading_points_are_rejected(self):
        for bad in ("4", 0, "Intake 3", True, False, "bad"):
            val, err = _parse_loading_point(bad)
            self.assertIsNone(val)
            self.assertIsNotNone(err)


class QuickTruckAndMemoRoutesTests(unittest.TestCase):
    def setUp(self):
        self.app = _make_app()
        self.client = self.app.test_client()

    def test_quick_save_truck_creates_dedupes_and_validates(self):
        res_bad = self.client.post("/api/trucks/", json={"license": "   ", "quick": True})
        self.assertEqual(400, res_bad.status_code)

        res1 = self.client.post("/api/trucks/", json={"license": "  KSA   7788 ", "quick": True})
        self.assertEqual(201, res1.status_code)
        body1 = res1.get_json()
        self.assertEqual("KSA 7788", body1["license"])

        res2 = self.client.post("/api/trucks/", json={"license": "ksa 7788", "quick": True})
        self.assertEqual(200, res2.status_code)
        body2 = res2.get_json()
        self.assertEqual(body1["id"], body2["id"])
        self.assertTrue(body2["existing"])

        with self.app.app_context():
            self.assertEqual(1, Truck.query.count())

    def test_memo_details_allow_optional_po_and_production_ref(self):
        with self.app.app_context():
            truck = Truck(license="ABC-123", model="", year="", capacity="", company="", status="active", contact="")
            db.session.add(truck)
            db.session.commit()
            order = TruckWeighOrder(
                ticket="TE-TEST01",
                truck_id=truck.id,
                material_code="100",
                material_name="Maize",
                loading_point="Intake 1",
                status="completed",
            )
            db.session.add(order)
            db.session.commit()
            oid = order.id

        # Empty update leaves them optional (None)
        r_empty = self.client.put(f"/api/truck-entry/orders/{oid}/memo", json={})
        self.assertEqual(200, r_empty.status_code)
        self.assertIsNone(r_empty.get_json()["po_number"])
        self.assertIsNone(r_empty.get_json()["production_ref"])
        self.assertEqual("Intake 1", r_empty.get_json()["loading_point"])

        # Populating saves and renders in memo.html
        r_set = self.client.put(
            f"/api/truck-entry/orders/{oid}/memo",
            json={"po_number": "PO-2026-884", "production_ref": "PR-9910"},
        )
        self.assertEqual(200, r_set.status_code)
        self.assertEqual("PO-2026-884", r_set.get_json()["po_number"])
        self.assertEqual("PR-9910", r_set.get_json()["production_ref"])

        html = self.client.get(f"/api/truck-entry/orders/{oid}/memo.html").get_data(as_text=True)
        self.assertIn('data-memo="poNumber">PO-2026-884<', html)
        self.assertIn('data-memo="productionReference">PR-9910<', html)

        # Clearing with empty strings resets to None cleanly
        r_clear = self.client.put(
            f"/api/truck-entry/orders/{oid}/memo",
            json={"po_number": "  ", "production_ref": ""},
        )
        self.assertEqual(200, r_clear.status_code)
        self.assertIsNone(r_clear.get_json()["po_number"])
        self.assertIsNone(r_clear.get_json()["production_ref"])

    def test_apply_memo_details_helper(self):
        o = TruckWeighOrder(ticket="TE-1", truck_id=1, material_code="100")
        self.assertIsNone(_apply_memo_details(o, {"po_number": " PO-1 ", "production_ref": " PR-2 "}))
        self.assertEqual("PO-1", o.po_number)
        self.assertEqual("PR-2", o.production_ref)
        self.assertIsNone(_apply_memo_details(o, {"po_number": "", "production_ref": None}))
        self.assertIsNone(o.po_number)
        self.assertIsNone(o.production_ref)


if __name__ == "__main__":
    unittest.main()
