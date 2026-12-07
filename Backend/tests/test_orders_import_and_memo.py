"""Orders from the planning Excel sheet, and the Dispatch and Receive Memo page."""

import re
import unittest

from services import dispatch_memo as memo
from services import weighbridge_orders as wo


def row(**over):
    base = {"row": 2, "farm_code": 471, "farm_name": "Tarba (2)", "quantity_exp": 25,
            "feed_code": 102020006, "production_num": 564025}
    base.update(over)
    return base


class ImportPlanTests(unittest.TestCase):
    def test_a_sheet_row_becomes_an_order(self):
        plan = wo.plan_import([row()])
        self.assertEqual([], plan["errors"])
        self.assertEqual(
            {"row": 2, "order_no": 564025, "product_code": "102020006", "quantity_kg": 25000.0,
             "farm_code": "471", "farm_name": "Tarba (2)", "client_name": "Tarba (2) - 471"},
            plan["items"][0],
        )

    def test_quantity_is_in_tonnes_and_defaults_to_25000_kg(self):
        self.assertEqual(22000.0, wo.import_quantity_kg(22))
        self.assertEqual(5000.0, wo.import_quantity_kg("5"))
        self.assertEqual(25000.0, wo.import_quantity_kg(None))
        self.assertEqual(25000.0, wo.import_quantity_kg(" "))
        self.assertEqual(24500.0, wo.import_quantity_kg(24500))  # already kilograms

    def test_excel_numbers_arrive_as_floats_or_text(self):
        plan = wo.plan_import([row(farm_code=471.0, feed_code="102020006", production_num="564025 ")])
        self.assertEqual(("471", "102020006", 564025),
                         tuple(plan["items"][0][k] for k in ("farm_code", "product_code", "order_no")))

    def test_bad_rows_are_reported_with_their_sheet_row_and_the_rest_still_import(self):
        plan = wo.plan_import([
            row(),
            row(row=3, production_num="abc"),
            row(row=4, production_num=564026, feed_code=None),
            row(row=5, production_num=564027, farm_code=""),
            row(row=6, production_num=564028, quantity_exp=-1),
            row(row=7, production_num=564025),
            row(row=8, production_num=564029),
        ])
        self.assertEqual([564025, 564029], [i["order_no"] for i in plan["items"]])
        self.assertEqual([3, 4, 5, 6, 7], [e["row"] for e in plan["errors"]])
        self.assertIn("already on row 2", plan["errors"][-1]["reason"])

    def test_empty_lines_are_ignored(self):
        blank = {"row": 3, "farm_code": None, "farm_name": "", "quantity_exp": None, "feed_code": None,
                 "production_num": None}
        plan = wo.plan_import([row(), blank])
        self.assertEqual((1, 0), (len(plan["items"]), len(plan["errors"])))

    def test_not_a_sheet_is_refused(self):
        with self.assertRaises(wo.OrderError):
            wo.plan_import(None)

    def test_monthly_sheet_row_with_its_feed_name(self):
        # F/PRO/01 "Monthly Feed Requirements": Order Number restarts at 1, QTYs in tonnes.
        plan = wo.plan_import([row(row=7, farm_code=34, farm_name="Taima production (3)", quantity_exp=15,
                                   feed_code=102010008, feed_name="  GP - Production 2  Female line ",
                                   production_num=1)])
        self.assertEqual([], plan["errors"])
        item = plan["items"][0]
        self.assertEqual((7, 1, "102010008", 15000.0, "34", "GP - Production 2 Female line"),
                         (item["row"], item["order_no"], item["product_code"], item["quantity_kg"],
                          item["farm_code"], item["feed_name"]))

    def test_no_feed_name_column_adds_nothing(self):
        self.assertNotIn("feed_name", wo.plan_import([row()])["items"][0])


class DeleteManyIdsTests(unittest.TestCase):
    def test_ids_are_whole_numbers_each_once(self):
        self.assertEqual([3, 7, 12], wo.clean_ids([12, "7", 3, 7, " 3 "]))

    def test_bad_selections_are_refused(self):
        for bad in (None, [], "1,2", [1, "x"], [1, True], [1.5], [-1], list(range(wo.DELETE_MANY_MAX + 1))):
            with self.assertRaises(wo.OrderError):
                wo.clean_ids(bad)


class ImportClashTests(unittest.TestCase):
    item = {"row": 9, "order_no": 5, "product_code": "102030002", "farm_code": "4074"}

    def test_same_farm_and_product_is_the_same_order(self):
        self.assertIsNone(wo.clash_reason(self.item, {"product_code": "102030002", "farm_code": "4074",
                                                      "client_name": "Alaflaj - 4074"}))

    def test_another_farm_or_product_under_the_same_number_is_reported(self):
        for other in ({"product_code": "102030002", "farm_code": "471"},
                      {"product_code": "102040007", "farm_code": "4074"}):
            reason = wo.clash_reason(self.item, dict(other, client_name="Tarba (2) - 471"))
            self.assertIn("order 5 already exists for Tarba (2) - 471", reason)
            self.assertIn("not imported", reason)


TRIP = {
    "id": 7, "ticket": "TE-BE722FC0", "truck_plate": "DEMO-1002", "truck_company": "Demo Haulage",
    "material_code": "100", "material_name": "Maize", "order_client_name": "Tarba (2) - 471",
    "first_weight_kg": 15240.0, "first_ts": "2026-11-13T17:10:00+00:00",
    "second_weight_kg": 41760.0, "second_ts": "2026-11-13T17:11:00+00:00", "net_kg": 26520.0,
    "driver_name": "Demo Driver", "bags": 520, "exit_operator": "Ahmed", "memo_notes": "Seal <4471> & co",
}


class MemoTests(unittest.TestCase):
    def test_values_use_plant_time_and_plain_formats(self):
        v = memo.memo_values(TRIP)
        self.assertEqual("13/11/2026", v["date"])
        self.assertEqual(("08:10 PM", "08:11 PM"), (v["arrivalTime"], v["departureTime"]))  # Riyadh = UTC+3
        self.assertEqual(("15,240 kg", "41,760 kg", "26,520 kg"), (v["entryWeight"], v["exitWeight"], v["netWeight"]))
        self.assertEqual(("520", "Maize - 100", "Demo Haulage"), (v["bags"], v["product"], v["carrier"]))
        self.assertEqual(("", ""), (v["poNumber"], v["productionReference"]))

    def test_po_and_production_ref_are_optional_and_escaped(self):
        trip = dict(TRIP, po_number="PO-2026-<884>", production_ref="PR-9910 & A")
        v = memo.memo_values(trip)
        self.assertEqual(("PO-2026-<884>", "PR-9910 & A"), (v["poNumber"], v["productionReference"]))
        page = memo.build_memo_html(trip)
        self.assertIn("P.O. Number", page)
        self.assertIn("رقم أمر الشراء", page)
        self.assertIn("Production Reference", page)
        self.assertIn("رقم أمر الانتاج", page)
        self.assertIn('data-memo="poNumber">PO-2026-&lt;884&gt;<', page)
        self.assertIn('data-memo="productionReference">PR-9910 &amp; A<', page)
        blank = memo.build_memo_html({"ticket": "TE-BLANK"})
        self.assertIn('data-memo="poNumber">&nbsp;<', blank)
        self.assertIn('data-memo="productionReference">&nbsp;<', blank)

    def test_pdf_fits_on_one_a4_page_when_browser_available(self):
        if not memo.browser_candidates():
            self.skipTest("Chrome/Edge not installed on this machine")
        for sample in (
            dict(TRIP, order_no=42, po_number="PO-2026-884", production_ref="PR-9910"),
            {"ticket": "TE-BLANK"},
        ):
            pdf = memo.html_to_pdf(memo.build_memo_html(sample))
            self.assertTrue(pdf.startswith(b"%PDF"))
            pages = len(re.findall(rb"/Type\s*/Page(?!s)\b", pdf))
            self.assertEqual(1, pages, f"Expected 1 A4 page, got {pages}")

    def test_missing_details_stay_empty_for_the_pen(self):
        v = memo.memo_values({"ticket": "TE-1"})
        self.assertEqual({"TE-1", ""}, set(v.values()))

    def test_page_carries_the_values_and_escapes_typed_text(self):
        page = memo.build_memo_html(TRIP)
        self.assertIn('data-memo="operationNo">TE-BE722FC0<', page)
        self.assertIn('data-memo="clientName">Tarba (2) - 471<', page)
        self.assertIn("Seal &lt;4471&gt; &amp; co", page)
        self.assertNotIn("<4471>", page)
        self.assertIn("QMS : F/TRN/04", page)

    def test_operation_number_is_the_order_number_when_the_trip_has_an_order(self):
        self.assertEqual("564025", memo.memo_values(dict(TRIP, order_no=564025))["operationNo"])
        self.assertEqual("TE-BE722FC0", memo.memo_values(dict(TRIP, order_no=None))["operationNo"])

    def test_several_trips_make_one_document_with_a_page_each(self):
        page = memo.build_memos_html([dict(TRIP, order_no=7), dict(TRIP, ticket="TE-2")])
        self.assertEqual(2, page.count('class="sheet"'))
        self.assertEqual(1, page.count("<html>"))
        self.assertIn('data-memo="operationNo">7<', page)
        self.assertIn('data-memo="operationNo">TE-2<', page)

    def test_file_name_is_safe(self):
        self.assertEqual("Dispatch-Memo-TE-1.pdf", memo.memo_file_name({"ticket": 'TE-1"/..\\'}))

    def test_no_browser_gives_a_clear_error_not_a_crash(self):
        original = memo.browser_candidates
        memo.browser_candidates = lambda: []
        try:
            with self.assertRaises(memo.MemoPdfError):
                memo.html_to_pdf("<html></html>")
        finally:
            memo.browser_candidates = original


if __name__ == "__main__":
    unittest.main()
