/**
 * Checks utils/readOrdersSheet.ts on both planning-sheet layouts.
 *
 *   npx tsx scripts/verify-orders-import.ts                 built-in sample workbooks only
 *   npx tsx scripts/verify-orders-import.ts <file> <count>  also a real sheet, expecting <count> orders
 *
 * Exit 0 = every check passed, 1 = a check failed, 2 = could not run.
 */
import { readFile } from "node:fs/promises";
import { basename } from "node:path";
import ExcelJS from "exceljs";
import { readOrdersSheet } from "../client/src/utils/readOrdersSheet";

let failed = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail ? `  (${detail})` : ""}`);
  if (!ok) failed += 1;
}

async function asFile(wb: ExcelJS.Workbook, name: string): Promise<File> {
  const buf = await wb.xlsx.writeBuffer();
  return new File([buf as ArrayBuffer], name);
}

/** The monthly F/PRO/01 layout: a hidden lookup sheet first, title rows, header on row 6. */
async function newLayout(name: string): Promise<File> {
  const wb = new ExcelJS.Workbook();
  const tables = wb.addWorksheet("tables", { state: "hidden" });
  tables.addRow([1, "Sun"]);
  tables.addRow([2, "Mon"]);
  const farms = wb.addWorksheet("famrs");
  farms.addRow(["sector", "farm_code", "farm_name", "location", "area"]);
  farms.addRow(["x", 34, "Taima production (3)", "y", "z"]);
  const ws = wb.addWorksheet("prog");
  ws.getCell("B1").value = "Fakieh Poultry Farms / Fakieh Feed Factory";
  ws.getCell("A2").value = "F/PRO/01";
  ws.getCell("C2").value = "Monthly Feed Requirements";
  ws.getCell("A4").value = new Date(Date.UTC(2026, 0, 1));
  ws.getRow(6).values = ["Days", "Schedule Date", "farm code", "Farm name", "Formula Cods", "Feed Types",
    "QTYs", "Size", "Order Number", "Manner of Delivery", "Delivery Date", "Driver Names", "Remarks"];
  const lookup = (r: number) => `IF($D${r}="","",IFERROR(INDEX(famrs!$B:$B,MATCH($D${r},famrs!$C:$C,0)),""))`;
  const data: [number, string, number, string, number, number][] = [
    [34, "Taima production (3)", 102010008, "GP - Production 2 Female line Female", 15, 1],
    [4074, "Alaflaj production (1)", 102040007, "Layer 3", 25, 2],
  ];
  data.forEach(([farm, farmName, feed, feedName, qty, no], i) => {
    const r = 7 + i;
    ws.getCell(`B${r}`).value = new Date(Date.UTC(2026, 11, 1));
    ws.getCell(`C${r}`).value = { formula: lookup(r), result: farm };
    ws.getCell(`D${r}`).value = farmName;
    ws.getCell(`E${r}`).value = feed;
    ws.getCell(`F${r}`).value = { formula: `VLOOKUP($E${r},'feed table'!$A$2:$B$45,2,FALSE)`, result: feedName };
    ws.getCell(`G${r}`).value = qty;
    ws.getCell(`I${r}`).value = no;
  });
  // The template's empty lines below the orders still carry formulas that give "".
  for (let r = 9; r <= 40; r += 1) {
    ws.getCell(`C${r}`).value = { formula: lookup(r), result: "" };
    ws.getCell(`F${r}`).value = { formula: `IF($E${r}="","",1)`, result: "" };
  }
  return asFile(wb, name);
}

/** The first layout the import was built for: header on row 1 of the first sheet. */
async function oldLayout(): Promise<File> {
  const wb = new ExcelJS.Workbook();
  const ws = wb.addWorksheet("Sheet1");
  ws.addRow(["farm_code", "farm_name", "date_exp", "Quantity_exp", "feed_code", "prodiction_num"]);
  ws.addRow([471, "Tarba (2)", "2026-11-13", 25, 102020006, 564025]);
  return asFile(wb, "plan.xlsx");
}

async function main() {
  for (const name of ["Month 12.xlsm", "Month 12.xlsx"]) {
    try {
      const rows = await readOrdersSheet(await newLayout(name));
      check(`new layout (${name}): two orders read`, rows.length === 2, `got ${rows.length}`);
      const first = rows[0] ?? ({} as Record<string, unknown>);
      check(`new layout (${name}): first order's values`,
        first.row === 7 && first.farm_code === 34 && first.farm_name === "Taima production (3)" &&
          first.feed_code === 102010008 && first.quantity_exp === 15 && first.production_num === 1 &&
          (first as { feed_name?: unknown }).feed_name === "GP - Production 2 Female line Female",
        JSON.stringify(first));
    } catch (e) {
      check(`new layout (${name}) is read`, false, e instanceof Error ? e.message : String(e));
    }
  }

  try {
    const rows = await readOrdersSheet(await oldLayout());
    check("old layout still read", rows.length === 1 && rows[0].production_num === 564025 && rows[0].row === 2,
      JSON.stringify(rows[0]));
  } catch (e) {
    check("old layout still read", false, e instanceof Error ? e.message : String(e));
  }

  try {
    await readOrdersSheet(new File([new Uint8Array([1, 2, 3])], "notes.csv"));
    check("a .csv file is refused", false, "it was accepted");
  } catch (e) {
    check("a .csv file is refused", true, e instanceof Error ? e.message : String(e));
  }

  const [path, expected] = process.argv.slice(2);
  if (path) {
    let file: File;
    try {
      file = new File([await readFile(path)], basename(path));
    } catch (e) {
      console.error(`could not open ${path}: ${e instanceof Error ? e.message : e}`);
      process.exit(2);
    }
    try {
      const rows = await readOrdersSheet(file);
      const numbers = rows.map((r) => Number(r.production_num));
      const missing = rows.filter((r) => [r.farm_code, r.feed_code, r.production_num, r.quantity_exp]
        .some((v) => v == null || String(v).trim() === "")).length;
      check(`real sheet ${basename(path)}: order count`, !expected || rows.length === Number(expected),
        `got ${rows.length}${expected ? `, expected ${expected}` : ""}`);
      check("real sheet: every order has farm, feed, quantity and number", missing === 0, `${missing} incomplete`);
      check("real sheet: order numbers are unique", new Set(numbers).size === numbers.length);
      console.log("first:", JSON.stringify(rows[0]));
      console.log("last: ", JSON.stringify(rows[rows.length - 1]));
    } catch (e) {
      check(`real sheet ${basename(path)} is read`, false, e instanceof Error ? e.message : String(e));
    }
  }

  console.log(failed ? `${failed} check(s) failed` : "all checks passed");
  process.exit(failed ? 1 : 0);
}

main().catch((e) => {
  console.error(e);
  process.exit(2);
});
