"""Offline unit tests ensuring Daily / Weekly / Monthly reports sort by Product Code."""

from datetime import datetime, timezone
from types import SimpleNamespace
import unittest
from unittest import mock

from flask import Flask

import distribution_engine
from routes.kpi_calendar_routes import kpi_calendar_bp
from routes.kpi_material_routes import kpi_material_bp
from utils.kpi_pagination import product_code_sort_key


class _FakeConn:
    def __init__(self, product_rows, total_row, captured_sql):
        self._product_rows = product_rows
        self._total_row = total_row
        self._captured_sql = captured_sql
        self._calls = 0

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def execute(self, stmt, bind=None):
        self._captured_sql.append(str(stmt))
        self._calls += 1
        rows = self._product_rows if self._calls == 1 else [self._total_row]
        return SimpleNamespace(
            fetchall=lambda: list(rows),
            fetchone=lambda: rows[0] if rows else None,
        )


class _FakeEngine:
    def __init__(self, product_rows, total_row, captured_sql):
        self._product_rows = product_rows
        self._total_row = total_row
        self._captured_sql = captured_sql

    def connect(self):
        return _FakeConn(self._product_rows, self._total_row, self._captured_sql)


def _prod_row(code, name, batches=2, sp=1000.0, act=990.0):
    return SimpleNamespace(
        product_code=code,
        product_name=name,
        batch_count=batches,
        sum_sp=sp,
        sum_act=act,
        quantity_kg=act,
    )


class ProductCodeSortKeyTests(unittest.TestCase):
    def test_natural_numeric_alphanumeric_empty_last_and_name_tiebreak(self):
        raw = [
            ("", "Zeta Uncoded"),
            ("102030002", "BR-GR"),
            ("100", "Generic 100"),
            ("BR-10", "Line B"),
            ("12355", "BR-GR Legacy"),
            (None, "Alpha Uncoded"),
            ("2", "Item 2"),
            ("102030001", "BR-ST"),
            ("BR-2", "Line A"),
            ("   ", "Beta Uncoded"),
            ("10", "Item 10"),
            ("12355", "BR-FN Alternate"),
            ("13335", "BR-ST Legacy"),
        ]
        ordered = sorted(raw, key=lambda pair: product_code_sort_key(pair[0], pair[1]))
        self.assertEqual(
            ordered,
            [
                ("2", "Item 2"),
                ("10", "Item 10"),
                ("100", "Generic 100"),
                ("12355", "BR-FN Alternate"),
                ("12355", "BR-GR Legacy"),
                ("13335", "BR-ST Legacy"),
                ("102030001", "BR-ST"),
                ("102030002", "BR-GR"),
                ("BR-2", "Line A"),
                ("BR-10", "Line B"),
                (None, "Alpha Uncoded"),
                ("   ", "Beta Uncoded"),
                ("", "Zeta Uncoded"),
            ],
        )


class ReportEndpointsAndDistributionOrderTests(unittest.TestCase):
    def setUp(self):
        app = Flask(__name__)
        app.register_blueprint(kpi_calendar_bp, url_prefix="/api")
        app.register_blueprint(kpi_material_bp, url_prefix="/api")
        self.client = app.test_client()

    def test_kpi_calendar_details_orders_by_product_code_not_quantity(self):
        captured_sql = []
        # Returned in quantity_kg DESC order on purpose
        sample = [
            _prod_row("102030002", "BR-GR", act=50000.0),
            _prod_row("12355", "BR-GR Old", act=30000.0),
            _prod_row("", "No Code Feed", act=10000.0),
            _prod_row("102030001", "BR-ST", act=2000.0),
        ]

        def fake_fetchall(sql, bind):
            captured_sql.append(sql)
            return sample

        with mock.patch("routes.kpi_calendar_routes._fetchall", side_effect=fake_fetchall):
            resp = self.client.get("/api/kpi_calendar/details?date=2026-12-15")

        self.assertEqual(200, resp.status_code)
        codes = [r["product_code"] for r in resp.get_json()]
        self.assertEqual(codes, ["12355", "102030001", "102030002", ""])
        self.assertIn("[ProductCode], dbo.[", captured_sql[0])
        self.assertNotIn("quantity_kg DESC", captured_sql[0])

    def test_kpi_calendar_product_summary_orders_by_product_code(self):
        captured_sql = []
        prod_rows = [
            _prod_row("102030002", "Alpha Name"),
            _prod_row("2", "Middle Name"),
            _prod_row("", "Missing Code"),
            _prod_row("10", "Zebra Name"),
        ]
        tot_row = SimpleNamespace(batch_count=8, sum_sp=4000.0, sum_act=3960.0)

        def fake_fetchall(sql, bind):
            captured_sql.append(sql)
            return prod_rows if len(captured_sql) == 1 else [tot_row]

        with mock.patch("routes.kpi_calendar_routes._fetchall", side_effect=fake_fetchall):
            resp = self.client.get(
                "/api/kpi_calendar/product-summary?startDate=2026-12-01&endDate=2026-12-15"
            )

        self.assertEqual(200, resp.status_code)
        codes = [r["productCode"] for r in resp.get_json()["products"]]
        self.assertEqual(codes, ["2", "10", "102030002", ""])
        order_idx = captured_sql[0].index("ORDER BY")
        self.assertIn("[ProductCode]", captured_sql[0][order_idx:])
        self.assertLess(
            captured_sql[0].index("[ProductCode]", order_idx),
            captured_sql[0].index("[Product Name]", order_idx),
        )

    def test_reports_product_summary_orders_by_product_code(self):
        captured_sql = []
        prod_rows = [
            _prod_row("102030003", "BR-FN"),
            _prod_row("13335", "BR-ST Legacy"),
            _prod_row("", "Uncoded"),
            _prod_row("102030001", "BR-ST"),
        ]
        tot_row = SimpleNamespace(batch_count=8, sum_sp=4000.0, sum_act=3960.0)
        fake_engine = _FakeEngine(prod_rows, tot_row, captured_sql)

        with mock.patch("routes.kpi_material_routes.db.get_engine", return_value=fake_engine):
            resp = self.client.get(
                "/api/reports/product-summary?startDate=2026-12-01T00:00:00Z&endDate=2026-12-15T00:00:00Z"
            )

        self.assertEqual(200, resp.status_code)
        codes = [r["productCode"] for r in resp.get_json()["products"]]
        self.assertEqual(codes, ["13335", "102030001", "102030003", ""])
        order_idx = captured_sql[0].index("ORDER BY")
        self.assertLess(
            captured_sql[0].index("[ProductCode]", order_idx),
            captured_sql[0].index("[Product Name]", order_idx),
        )

    def test_distribution_fetch_product_summary_and_aggregate_sort_by_product_code(self):
        captured_sql = []
        prod_rows = [
            _prod_row("102030002", "BR-GR", act=45000.0),
            _prod_row("10", "Starter Mix", act=12000.0),
            _prod_row("", "Manual Mix", act=5000.0),
            _prod_row("2", "Pre-Starter", act=1500.0),
        ]
        tot_row = SimpleNamespace(batch_count=8, sum_sp=64000.0, sum_act=63500.0)
        fake_engine = _FakeEngine(prod_rows, tot_row, captured_sql)
        dt0 = datetime(2026, 12, 14, 0, 0, tzinfo=timezone.utc)
        dt1 = datetime(2026, 12, 15, 0, 0, tzinfo=timezone.utc)

        with mock.patch("distribution_engine.db.get_engine", return_value=fake_engine):
            _, sql_rows, _ = distribution_engine._fetch_product_summary_sql(dt0, dt1)

        self.assertEqual([r["Product Code"] for r in sql_rows], ["2", "10", "102030002", ""])
        order_idx = captured_sql[0].index("ORDER BY")
        self.assertLess(
            captured_sql[0].index("[ProductCode]", order_idx),
            captured_sql[0].index("[Product Name]", order_idx),
        )

        # Also check fallback _aggregate_by_product
        mats = [
            SimpleNamespace(product_code="102030002", product_name="BR-GR", batch_guid="g1", setpoint_float=5000, actual_value_float=5000),
            SimpleNamespace(product_code="2", product_name="Pre-Starter", batch_guid="g2", setpoint_float=100, actual_value_float=100),
            SimpleNamespace(product_code="", product_name="No Code", batch_guid="g3", setpoint_float=200, actual_value_float=200),
            SimpleNamespace(product_code="10", product_name="Starter Mix", batch_guid="g4", setpoint_float=300, actual_value_float=300),
        ]
        with mock.patch("distribution_engine._fetch_batch_rows", return_value=mats):
            _, agg_rows = distribution_engine._aggregate_by_product(dt0, dt1)

        self.assertEqual([r["Product Code"] for r in agg_rows], ["2", "10", "102030002", ""])


if __name__ == "__main__":
    unittest.main()
