"""Unit and route tests for the Fakieh weighbridge updates."""

import sys
import types
import unittest
from unittest import mock
from flask import Flask, jsonify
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


class OrderSiloSelectionRouteTests(unittest.TestCase):
    PLANT_SILOS = [
        {"siloNo": 101, "materialCode": "100", "materialName": "Maize", "quantityKg": 25000.0, "lockActive": False},
        {"siloNo": 102, "materialCode": "105", "materialName": "SOYA", "quantityKg": 18000.0, "lockActive": False},
        {"siloNo": 301, "materialCode": "00", "materialName": "", "quantityKg": 0.0, "lockActive": False},
        {"siloNo": 315, "materialCode": "999", "materialName": "Out Of Service", "quantityKg": 0.0, "lockActive": True},
        {"siloNo": 601, "materialCode": "", "materialName": "", "quantityKg": 0.0, "lockActive": False},
    ]
    TEMP_SILOS = [
        {"siloNo": 1001, "materialCode": "", "materialName": "", "quantityKg": 0.0},
        {"siloNo": 1002, "materialCode": "100", "materialName": "Maize", "quantityKg": 12000.0},
        {"siloNo": 1003, "materialCode": "105", "materialName": "SOYA", "quantityKg": 9000.0},
    ]

    def setUp(self):
        self.app = _make_app()
        self.client = self.app.test_client()
        with self.app.app_context():
            t = Truck(license="ORD-100", model="", year="", capacity="", company="", status="active", contact="")
            db.session.add(t)
            db.session.commit()
            self.truck_id = t.id

    def _route_env(self, wb_order=None):
        plant_by_no = {s["siloNo"]: s for s in self.PLANT_SILOS}
        temp_by_no = {s["siloNo"]: s for s in self.TEMP_SILOS}

        fake_plc_routes = types.ModuleType("routes.plc_routes")
        fake_plc_routes.silos_from_db_under_plc_prefix = lambda: jsonify(self.PLANT_SILOS)
        fake_plc_routes._app_rows = lambda sql, params: (
            [(plant_by_no[params["s"]]["siloNo"], plant_by_no[params["s"]]["materialCode"], plant_by_no[params["s"]]["materialName"])]
            if params["s"] in plant_by_no
            else []
        )

        from services import silo_stock
        fake_temp = types.ModuleType("services.temp_silos")
        fake_temp.is_temp_silo = lambda n: 1001 <= int(n) <= 1200
        fake_temp.list_all = lambda: list(self.TEMP_SILOS)
        fake_temp.get_one = lambda n: temp_by_no.get(int(n))
        fake_temp.same_material = lambda a, b: silo_stock.normalise_code(a) == silo_stock.normalise_code(b)

        def _temp_classify(rows, material_code):
            m, f = [], []
            for r in rows:
                item = {**r, "lockActive": False, "temp": True}
                if not r["materialCode"]:
                    f.append(item)
                elif fake_temp.same_material(r["materialCode"], material_code):
                    m.append(item)
            return {"matching": m, "free": f}

        fake_temp.classify = _temp_classify

        attached = []
        fake_wo = types.ModuleType("services.weighbridge_orders")
        fake_wo.get_by_no = lambda no: wb_order if wb_order and int(wb_order["order_no"]) == int(no) else None
        fake_wo.attach = lambda order_no, trip_id: attached.append((order_no, trip_id))
        return fake_plc_routes, fake_temp, fake_wo, attached

    def test_get_silos_hides_free_when_order_only_and_keeps_them_without_order(self):
        fake_plc_routes, fake_temp, _, _ = self._route_env()
        import routes
        import services
        attr_patches = (
            mock.patch.dict(sys.modules, {"routes.plc_routes": fake_plc_routes, "services.temp_silos": fake_temp}),
            mock.patch.object(routes, "plc_routes", fake_plc_routes, create=True),
            mock.patch.object(services, "temp_silos", fake_temp, create=True),
        )
        with attr_patches[0], attr_patches[1], attr_patches[2]:
            r_free = self.client.get("/api/truck-entry/silos?material_code=100")
            self.assertEqual(200, r_free.status_code)
            d_free = r_free.get_json()
            self.assertEqual([101], [s["siloNo"] for s in d_free["matching"]])
            self.assertEqual([301], [s["siloNo"] for s in d_free["unassigned"]])
            self.assertEqual([1002], [s["siloNo"] for s in d_free["tempMatching"]])
            self.assertEqual([1001], [s["siloNo"] for s in d_free["tempFree"]])

            r_order = self.client.get("/api/truck-entry/silos?material_code=100&order_only=1")
            self.assertEqual(200, r_order.status_code)
            d_order = r_order.get_json()
            self.assertEqual([101], [s["siloNo"] for s in d_order["matching"]])
            self.assertEqual([], d_order["unassigned"])
            self.assertEqual([1002], [s["siloNo"] for s in d_order["tempMatching"]])
            self.assertEqual([], d_order["tempFree"])

    def test_create_order_enforces_matching_silo_with_order_and_allows_free_without_order(self):
        wb = {
            "order_no": 5001,
            "status": "open",
            "product_code": "100",
            "product_name": "Maize",
            "client_name": "Farm A",
            "quantity_kg": 15000.0,
        }
        fake_plc_routes, fake_temp, fake_wo, attached = self._route_env(wb_order=wb)
        import routes
        import services
        patches = {
            "routes.plc_routes": fake_plc_routes,
            "services.temp_silos": fake_temp,
            "services.weighbridge_orders": fake_wo,
        }
        with (
            mock.patch.dict(sys.modules, patches),
            mock.patch.object(routes, "plc_routes", fake_plc_routes, create=True),
            mock.patch.object(services, "temp_silos", fake_temp, create=True),
            mock.patch.object(services, "weighbridge_orders", fake_wo, create=True),
            mock.patch("routes.truck_entry_routes.is_valid_material_code", return_value=True),
            mock.patch("routes.truck_entry_routes.resolve_material_name", return_value="Maize"),
        ):
            # 1a: Order selected rejects missing, free plant, free temp, wrong material
            for payload in (
                {"truck_id": self.truck_id, "material_code": "100", "order_no": 5001},
                {"truck_id": self.truck_id, "material_code": "100", "order_no": 5001, "silo_no": 301},
                {"truck_id": self.truck_id, "material_code": "100", "order_no": 5001, "silo_no": 1001},
                {"truck_id": self.truck_id, "material_code": "100", "order_no": 5001, "silo_no": 102},
                {"truck_id": self.truck_id, "material_code": "100", "order_no": 5001, "silo_no": 1003},
                {"truck_id": self.truck_id, "material_code": "100", "order_no": 5001, "silo_no": 315},
            ):
                resp = self.client.post("/api/truck-entry/orders", json=payload)
                self.assertEqual(400, resp.status_code, f"Expected 400 for {payload}, got {resp.get_json()}")

            # 1a: Order selected accepts matching plant silo (101) or matching temp silo (1002)
            for idx, ok_silo in enumerate((101, 1002)):
                with self.app.app_context():
                    tr = Truck(license=f"ORD-M{idx}", model="", year="", capacity="", company="", status="active", contact="")
                    db.session.add(tr)
                    db.session.commit()
                    tid = tr.id
                resp = self.client.post(
                    "/api/truck-entry/orders",
                    json={"truck_id": tid, "material_code": "100", "order_no": 5001, "silo_no": ok_silo},
                )
                self.assertEqual(201, resp.status_code, resp.get_json())
                self.assertEqual(ok_silo, resp.get_json()["silo_no"])
            self.assertEqual(2, len(attached))

            # 1b: No order accepts free plant (301) and free temp (1001), rejects wrong material (102)
            bad_no_ord = self.client.post(
                "/api/truck-entry/orders",
                json={"truck_id": self.truck_id, "material_code": "100", "silo_no": 102},
            )
            self.assertEqual(400, bad_no_ord.status_code)

            for idx, free_silo in enumerate((301, 1001)):
                with self.app.app_context():
                    tr = Truck(license=f"FREE-{idx}", model="", year="", capacity="", company="", status="active", contact="")
                    db.session.add(tr)
                    db.session.commit()
                    tid = tr.id
                ok_no_ord = self.client.post(
                    "/api/truck-entry/orders",
                    json={"truck_id": tid, "material_code": "100", "silo_no": free_silo},
                )
                self.assertEqual(201, ok_no_ord.status_code, ok_no_ord.get_json())
                self.assertEqual(free_silo, ok_no_ord.get_json()["silo_no"])


if __name__ == "__main__":
    unittest.main()
