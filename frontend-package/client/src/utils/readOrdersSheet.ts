import type { OrderImportRow } from "../api/weighbridgeOrders";

/**
 * Read the planning Excel sheet the plant sends. Two layouts are known:
 *   monthly F/PRO/01 "Monthly Feed Requirements" (.xlsm, sheet "prog", header on row 6):
 *     Days | Schedule Date | farm code | Farm name | Formula Cods | Feed Types | QTYs | Size | Order Number | ...
 *   first layout (.xlsx, header on row 1):
 *     farm_code | farm_name | date_exp | Quantity_exp | feed_code | prodiction_num
 * The header row is found by its text on any sheet within the first rows, so sheets, title rows
 * and column order may change and extra columns are ignored. Macros are never run: only the
 * values Excel saved in the cells are read.
 */

type Field = keyof Omit<OrderImportRow, "row">;

const HEADERS: Record<Field, string[]> = {
  farm_code: ["farm_code", "farmcode"],
  farm_name: ["farm_name", "farmname"],
  quantity_exp: ["quantity_exp", "quantityexp", "quantity", "qtys", "qty"],
  feed_code: ["feed_code", "feedcode", "formula_cods", "formula_code", "formula_codes"],
  feed_name: ["feed_types", "feed_type", "feed_name"],
  production_num: [
    "prodiction_num", "production_num", "prodictionnum", "productionnum", "order_number", "order_no",
  ],
};
const FIELDS = Object.keys(HEADERS) as Field[];
const REQUIRED: Field[] = ["farm_code", "feed_code", "production_num"];
const HEADER_SEARCH_ROWS = 30;
const FILE_TYPES = /\.(xlsx|xlsm)$/i;

const norm = (value: unknown) =>
  String(value ?? "").trim().toLowerCase().replace(/[\s-]+/g, "_").replace(/[^a-z0-9_]/g, "");

/** A cell's plain value: formulas give their result, rich text its text. */
function plain(value: unknown): unknown {
  if (value == null) return null;
  if (value instanceof Date) return value.toISOString();
  if (typeof value === "object") {
    const v = value as { result?: unknown; text?: unknown; richText?: { text: string }[] };
    if (v.result !== undefined) return plain(v.result);
    if (Array.isArray(v.richText)) return v.richText.map((part) => part.text).join("");
    if (v.text !== undefined) return plain(v.text);
    return null;
  }
  return value;
}

type Sheet = {
  rowCount: number;
  getRow: (r: number) => {
    eachCell: (cb: (cell: { value: unknown }, col: number) => void) => void;
    getCell: (c: number) => { value: unknown };
  };
};

/** The columns a row names, by field. */
function headerColumns(sheet: Sheet, r: number) {
  const columns: Partial<Record<Field, number>> = {};
  sheet.getRow(r).eachCell((cell, col) => {
    const text = norm(plain(cell.value));
    FIELDS.forEach((key) => {
      if (columns[key] == null && HEADERS[key].includes(text)) columns[key] = col;
    });
  });
  return columns;
}

export async function readOrdersSheet(file: File): Promise<OrderImportRow[]> {
  if (!FILE_TYPES.test(file.name)) {
    throw new Error("Choose an Excel file that ends in .xlsx or .xlsm");
  }
  const ExcelJS = (await import("exceljs")).default;
  const wb = new ExcelJS.Workbook();
  try {
    await wb.xlsx.load(await file.arrayBuffer());
  } catch {
    throw new Error("This file could not be read as an Excel sheet");
  }
  if (wb.worksheets.length === 0) throw new Error("The file has no sheet");

  // The first sheet and row whose header names every required column.
  let found: { sheet: Sheet; header: number; columns: Partial<Record<Field, number>> } | null = null;
  let best: Partial<Record<Field, number>> = {};
  for (const sheet of wb.worksheets as unknown as Sheet[]) {
    const last = Math.min(sheet.rowCount, HEADER_SEARCH_ROWS);
    for (let r = 1; r <= last && !found; r += 1) {
      const columns = headerColumns(sheet, r);
      if (REQUIRED.every((key) => columns[key] != null)) found = { sheet, header: r, columns };
      else if (Object.keys(columns).length > Object.keys(best).length) best = columns;
    }
    if (found) break;
  }
  if (!found) {
    const missing = REQUIRED.filter((key) => best[key] == null);
    throw new Error(
      "No sheet has a header row with the farm code, feed code and order number columns " +
        `(farm code / farm_code, Formula Cods / feed_code, Order Number / prodiction_num). Missing: ${missing
          .map((key) => HEADERS[key][0])
          .join(", ")}`
    );
  }

  const { sheet, header, columns } = found;
  const rows: OrderImportRow[] = [];
  for (let r = header + 1; r <= sheet.rowCount; r += 1) {
    const row = sheet.getRow(r);
    const cell = (key: Field) => (columns[key] == null ? null : plain(row.getCell(columns[key]!).value));
    const item: OrderImportRow = {
      row: r,
      farm_code: cell("farm_code"),
      farm_name: cell("farm_name"),
      quantity_exp: cell("quantity_exp"),
      feed_code: cell("feed_code"),
      feed_name: cell("feed_name"),
      production_num: cell("production_num"),
    };
    // A template line with no order on it (its lookup formulas give "") is not an order.
    const empty = [item.farm_code, item.farm_name, item.quantity_exp, item.feed_code, item.production_num].every(
      (v) => v == null || String(v).trim() === ""
    );
    if (!empty) rows.push(item);
  }
  if (rows.length === 0) throw new Error("The sheet has no orders under the header row");
  return rows;
}
