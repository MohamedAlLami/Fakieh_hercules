"""Weighbridge orders: what a truck is coming for (product, quantity, client).

Entered on Management > Weighbridge Orders, picked by number on the weighbridge.
Life of an order:  open  ->  in_progress (a truck trip is using it)  ->  closed (that truck exited).
Cancelling the trip puts the order back to open. One order is one truck trip.

Database only; nothing here touches the PLC.
"""
from __future__ import annotations

import threading
from typing import Optional

STATUSES = ("open", "in_progress", "closed")


class OrderError(Exception):
    """A rule was broken; the message is safe to show. `code` is the HTTP status to answer with."""

    def __init__(self, message: str, code: int = 400):
        super().__init__(message)
        self.code = code


# ---- pure validation (unit-tested without a database) ----

def clean_fields(order_no, product_code, quantity_kg, client_id) -> dict:
    """Validate and normalise what the form sends. order_no None = give the next number."""
    out = {}
    if order_no is None or order_no == "":
        out["order_no"] = None
    else:
        if isinstance(order_no, bool):
            raise OrderError("order number must be a whole number")
        try:
            n = int(str(order_no).strip())
        except (TypeError, ValueError):
            raise OrderError("order number must be a whole number")
        if n < 1 or n > 2_000_000_000:
            raise OrderError("order number must be 1 or more")
        out["order_no"] = n
    code = str(product_code or "").strip()
    if not code:
        raise OrderError("select a product")
    out["product_code"] = code
    if isinstance(quantity_kg, bool):
        raise OrderError("quantity must be a number")
    try:
        qty = round(float(quantity_kg), 3)
    except (TypeError, ValueError):
        raise OrderError("quantity must be a number")
    if qty != qty or qty in (float("inf"), float("-inf")) or qty <= 0:
        raise OrderError("quantity must be above zero")
    out["quantity_kg"] = qty
    if isinstance(client_id, bool) or client_id is None or client_id == "":
        raise OrderError("select a client")
    try:
        out["client_id"] = int(client_id)
    except (TypeError, ValueError):
        raise OrderError("select a client")
    return out


# ---- database ----

_ensure_lock = threading.Lock()
_ensured = False

_DDL = [
    """CREATE TABLE IF NOT EXISTS public.weighbridge_orders (
           id BIGSERIAL PRIMARY KEY,
           order_no INTEGER NOT NULL UNIQUE,
           product_code VARCHAR(50) NOT NULL,
           product_name VARCHAR(200) NOT NULL DEFAULT '',
           quantity_kg DOUBLE PRECISION NOT NULL,
           client_id INTEGER,
           client_name VARCHAR(200) NOT NULL DEFAULT '',
           status VARCHAR(20) NOT NULL DEFAULT 'open',
           trip_id BIGINT,
           created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
           closed_at TIMESTAMPTZ
       )""",
    "CREATE INDEX IF NOT EXISTS ix_weighbridge_orders_status ON public.weighbridge_orders (status)",
]

_COLS = ("id, order_no, product_code, product_name, quantity_kg, client_id, client_name, "
         "status, trip_id, created_at, closed_at")


def _engine():
    from routes import plc_routes
    return plc_routes._engine_app()


def ensure_tables(engine=None) -> None:
    global _ensured
    if _ensured:
        return
    with _ensure_lock:
        if _ensured:
            return
        engine = engine or _engine()
        with engine.begin() as conn:
            for stmt in _DDL:
                conn.exec_driver_sql(stmt)
        _ensured = True


def _row(r) -> dict:
    return {
        "id": int(r[0]), "order_no": int(r[1]), "product_code": r[2], "product_name": r[3] or "",
        "quantity_kg": float(r[4]), "client_id": r[5], "client_name": r[6] or "",
        "status": r[7], "trip_id": r[8],
        "created_at": r[9].isoformat() if r[9] else None,
        "closed_at": r[10].isoformat() if r[10] else None,
    }


def list_orders(status: Optional[str] = None, engine=None) -> list:
    engine = engine or _engine()
    ensure_tables(engine)
    sql = f"SELECT {_COLS} FROM public.weighbridge_orders"
    params = {}
    if status:
        sql += " WHERE status = %(st)s"
        params["st"] = status
    sql += " ORDER BY order_no DESC"
    with engine.connect() as conn:
        return [_row(r) for r in conn.exec_driver_sql(sql, params).fetchall()]


def next_number(engine=None) -> int:
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.connect() as conn:
        return int(conn.exec_driver_sql(
            "SELECT COALESCE(MAX(order_no), 0) + 1 FROM public.weighbridge_orders").scalar())


def get_by_no(order_no: int, engine=None) -> Optional[dict]:
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.connect() as conn:
        r = conn.exec_driver_sql(
            f"SELECT {_COLS} FROM public.weighbridge_orders WHERE order_no = %(n)s", {"n": int(order_no)}
        ).fetchone()
    return _row(r) if r else None


def create(fields: dict, product_name: str, client_name: str, engine=None) -> dict:
    """fields: output of clean_fields. order_no None -> next free number."""
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        # One writer at a time for numbering, so two people saving together never get the same number.
        conn.exec_driver_sql("LOCK TABLE public.weighbridge_orders IN SHARE ROW EXCLUSIVE MODE")
        no = fields["order_no"]
        if no is None:
            no = int(conn.exec_driver_sql(
                "SELECT COALESCE(MAX(order_no), 0) + 1 FROM public.weighbridge_orders").scalar())
        elif conn.exec_driver_sql(
                "SELECT 1 FROM public.weighbridge_orders WHERE order_no = %(n)s", {"n": no}).fetchone():
            raise OrderError(f"order number {no} already exists", 409)
        r = conn.exec_driver_sql(
            "INSERT INTO public.weighbridge_orders "
            "(order_no, product_code, product_name, quantity_kg, client_id, client_name) "
            "VALUES (%(n)s, %(pc)s, %(pn)s, %(q)s, %(ci)s, %(cn)s) RETURNING " + _COLS,
            {"n": no, "pc": fields["product_code"], "pn": product_name or "", "q": fields["quantity_kg"],
             "ci": fields["client_id"], "cn": client_name or ""},
        ).fetchone()
    return _row(r)


def update(order_id: int, fields: dict, product_name: str, client_name: str, engine=None) -> dict:
    """Only an open order can be changed. The order number itself is not changed."""
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        cur = conn.exec_driver_sql(
            "SELECT status FROM public.weighbridge_orders WHERE id = %(i)s FOR UPDATE", {"i": int(order_id)}
        ).fetchone()
        if cur is None:
            raise OrderError("order not found", 404)
        if cur[0] != "open":
            raise OrderError("only an open order can be changed", 409)
        r = conn.exec_driver_sql(
            "UPDATE public.weighbridge_orders SET product_code = %(pc)s, product_name = %(pn)s, "
            "quantity_kg = %(q)s, client_id = %(ci)s, client_name = %(cn)s WHERE id = %(i)s RETURNING " + _COLS,
            {"pc": fields["product_code"], "pn": product_name or "", "q": fields["quantity_kg"],
             "ci": fields["client_id"], "cn": client_name or "", "i": int(order_id)},
        ).fetchone()
    return _row(r)


def delete(order_id: int, engine=None) -> None:
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        cur = conn.exec_driver_sql(
            "SELECT status FROM public.weighbridge_orders WHERE id = %(i)s FOR UPDATE", {"i": int(order_id)}
        ).fetchone()
        if cur is None:
            raise OrderError("order not found", 404)
        if cur[0] != "open":
            raise OrderError("only an open order can be deleted", 409)
        conn.exec_driver_sql("DELETE FROM public.weighbridge_orders WHERE id = %(i)s", {"i": int(order_id)})


DELETE_MANY_MAX = 20000


def clean_ids(ids) -> list:
    """The ids of the ticked rows: whole numbers, each once. Anything else is refused."""
    if not isinstance(ids, list) or not ids:
        raise OrderError("select the orders to delete")
    if len(ids) > DELETE_MANY_MAX:
        raise OrderError(f"select at most {DELETE_MANY_MAX} orders at a time")
    out = []
    for value in ids:
        if isinstance(value, bool) or not str(value).strip().isdigit():
            raise OrderError("order ids must be whole numbers")
        out.append(int(str(value).strip()))
    return sorted(set(out))


def delete_many(ids, engine=None) -> dict:
    """Delete the ticked orders that are open, in one go. An order a truck is using, or a closed
    one, is locked (the same rule as deleting one order) and stays. Unknown ids are counted."""
    ids = clean_ids(ids)
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        rows = conn.exec_driver_sql(
            "SELECT id, status FROM public.weighbridge_orders WHERE id = ANY(%(ids)s) FOR UPDATE", {"ids": ids}
        ).fetchall()
        open_ids = [int(r[0]) for r in rows if r[1] == "open"]
        if open_ids:
            conn.exec_driver_sql("DELETE FROM public.weighbridge_orders WHERE id = ANY(%(ids)s)", {"ids": open_ids})
    return {"deleted": len(open_ids), "locked": len(rows) - len(open_ids), "missing": len(ids) - len(rows)}


def attach(order_no: int, trip_id: int, engine=None) -> dict:
    """A truck trip takes the order: open -> in_progress. Raises if it is not open any more."""
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        r = conn.exec_driver_sql(
            "UPDATE public.weighbridge_orders SET status = 'in_progress', trip_id = %(t)s "
            "WHERE order_no = %(n)s AND status = 'open' RETURNING " + _COLS,
            {"t": int(trip_id), "n": int(order_no)},
        ).fetchone()
    if r is None:
        raise OrderError(f"order {order_no} is not open any more", 409)
    return _row(r)


def release(trip_id: int, engine=None) -> None:
    """The trip was cancelled: its order is open again."""
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        conn.exec_driver_sql(
            "UPDATE public.weighbridge_orders SET status = 'open', trip_id = NULL "
            "WHERE trip_id = %(t)s AND status = 'in_progress'", {"t": int(trip_id)})


def close(trip_id: int, engine=None) -> None:
    """The truck exited: its order is closed."""
    engine = engine or _engine()
    ensure_tables(engine)
    with engine.begin() as conn:
        conn.exec_driver_sql(
            "UPDATE public.weighbridge_orders SET status = 'closed', closed_at = NOW() "
            "WHERE trip_id = %(t)s AND status = 'in_progress'", {"t": int(trip_id)})


# ---- import from the planning Excel sheet ----
# Two layouts are read by the browser (utils/readOrdersSheet.ts) and arrive here as the same rows:
#   old:  farm_code, farm_name, date_exp, Quantity_exp, feed_code, prodiction_num
#   new (monthly F/PRO/01 "Monthly Feed Requirements", sheet "prog"):
#         farm code, Farm name, Formula Cods, Feed Types, QTYs, Order Number
# One row is one order: order number = prodiction_num / Order Number, product = feed_code /
# Formula Cods, client = the farm. feed_name (Feed Types) names a product the material list lacks.

DEFAULT_IMPORT_QTY_KG = 25000.0
IMPORT_MAX_ROWS = 20000


def _whole_number(value):
    """7, 7.0, "7", " 7 " -> 7. Anything else -> None."""
    if value is None or isinstance(value, bool):
        return None
    try:
        number = float(str(value).strip())
    except (TypeError, ValueError):
        return None
    if number != number or number != int(number):
        return None
    return int(number)


def import_quantity_kg(value) -> float:
    """Quantity_exp is written in tonnes (25, 22 ...). Empty -> the default 25,000 kg.

    A value of 1000 or more can only be kilograms already, so it is taken as it is.
    """
    if value is None or str(value).strip() == "":
        return DEFAULT_IMPORT_QTY_KG
    if isinstance(value, bool):
        raise OrderError("quantity must be a number")
    try:
        number = float(str(value).strip())
    except (TypeError, ValueError):
        raise OrderError("quantity must be a number")
    if number != number or number <= 0 or number in (float("inf"),):
        raise OrderError("quantity must be above zero")
    return round(number if number >= 1000 else number * 1000.0, 3)


def import_client_name(farm_name, farm_code) -> str:
    name = " ".join(str(farm_name or "").split())
    return (f"{name} - {farm_code}" if name else str(farm_code))[:200]


def plan_import(rows) -> dict:
    """Check the sheet's rows without touching the database.

    Returns {"items": [...], "errors": [{"row", "reason"}]}; row numbers are the sheet's own
    (the header is row 1). An item: order_no, product_code, quantity_kg, farm_code, farm_name,
    client_name, row.
    """
    items, errors, seen = [], [], {}
    if not isinstance(rows, list):
        raise OrderError("the sheet has no rows")
    if len(rows) > IMPORT_MAX_ROWS:
        raise OrderError(f"the sheet has more than {IMPORT_MAX_ROWS} rows")
    for index, raw in enumerate(rows):
        row_no = index + 2
        if not isinstance(raw, dict):
            errors.append({"row": row_no, "reason": "not a row"})
            continue
        row_no = _whole_number(raw.get("row")) or row_no
        values = [raw.get(k) for k in ("farm_code", "farm_name", "quantity_exp", "feed_code", "production_num")]
        if all(v is None or str(v).strip() == "" for v in values):
            continue  # an empty line in the sheet
        order_no = _whole_number(raw.get("production_num"))
        if order_no is None or order_no < 1 or order_no > 2_000_000_000:
            errors.append({"row": row_no, "reason": "prodiction_num is not a whole number"})
            continue
        feed = _whole_number(raw.get("feed_code"))
        product_code = str(feed) if feed is not None else str(raw.get("feed_code") or "").strip()
        if not product_code:
            errors.append({"row": row_no, "reason": "feed_code is empty"})
            continue
        farm = _whole_number(raw.get("farm_code"))
        farm_code = str(farm) if farm is not None else str(raw.get("farm_code") or "").strip()
        if not farm_code:
            errors.append({"row": row_no, "reason": "farm_code is empty"})
            continue
        try:
            quantity = import_quantity_kg(raw.get("quantity_exp"))
        except OrderError as exc:
            errors.append({"row": row_no, "reason": str(exc)})
            continue
        if order_no in seen:
            errors.append({"row": row_no, "reason": f"order {order_no} is already on row {seen[order_no]}"})
            continue
        seen[order_no] = row_no
        farm_name = " ".join(str(raw.get("farm_name") or "").split())
        item = {
            "row": row_no, "order_no": order_no, "product_code": product_code[:50],
            "quantity_kg": quantity, "farm_code": farm_code[:100], "farm_name": farm_name[:200],
            "client_name": import_client_name(farm_name, farm_code),
        }
        feed_name = " ".join(str(raw.get("feed_name") or "").split())[:200]
        if feed_name:
            item["feed_name"] = feed_name
        items.append(item)
    return {"items": items, "errors": errors}


def clash_reason(item: dict, existing: dict):
    """An order number that is already stored. Same farm and product: the same order, imported
    before (None). Anything else is a different order that wants the same number: say why."""
    if existing["product_code"] == item["product_code"] and existing["farm_code"] == item["farm_code"]:
        return None
    return (f"order {item['order_no']} already exists for {existing['client_name'] or 'another client'}, "
            f"product {existing['product_code']}; not imported")


def import_orders(items, product_name_of, engine=None) -> dict:
    """Store the planned orders. An order whose number is already there for the same farm and
    product is left exactly as it is, so the same sheet can be imported again and again. A number
    that is already there for another farm or product is not imported and is reported in
    "clashes" (row, reason), never skipped in silence. A farm that is not in Clients yet is added.

    product_name_of(code) -> name or "" (the material list). The sheet's feed name is used when
    the material list has no name for the code.
    """
    engine = engine or _engine()
    ensure_tables(engine)
    created, existing, new_clients = 0, 0, 0
    unknown_products, clashes = {}, []
    with engine.begin() as conn:
        conn.exec_driver_sql("LOCK TABLE public.weighbridge_orders IN SHARE ROW EXCLUSIVE MODE")
        have = {}
        for r in conn.exec_driver_sql(
                "SELECT o.order_no, o.product_code, o.client_name, c.client_number "
                "FROM public.weighbridge_orders o LEFT JOIN public.clients c ON c.id = o.client_id").fetchall():
            have[int(r[0])] = {"product_code": str(r[1] or "").strip(), "client_name": r[2] or "",
                               "farm_code": str(r[3] or "").strip()}
        clients = {}
        for r in conn.exec_driver_sql(
                "SELECT id, client_number FROM public.clients WHERE client_number IS NOT NULL ORDER BY id DESC"
        ).fetchall():
            clients[str(r[1]).strip()] = int(r[0])
        names = {}
        for item in items:
            if item["order_no"] in have:
                reason = clash_reason(item, have[item["order_no"]])
                if reason:
                    clashes.append({"row": item["row"], "reason": reason})
                else:
                    existing += 1
                continue
            client_id = clients.get(item["farm_code"])
            if client_id is None:
                client_id = int(conn.exec_driver_sql(
                    "INSERT INTO public.clients (name, phone, client_number, created_at) "
                    "VALUES (%(n)s, '-', %(c)s, NOW()) RETURNING id",
                    {"n": item["farm_name"] or item["farm_code"], "c": item["farm_code"]},
                ).scalar())
                clients[item["farm_code"]] = client_id
                new_clients += 1
            code = item["product_code"]
            if code not in names:
                names[code] = product_name_of(code) or ""
            if not names[code]:
                unknown_products[code] = unknown_products.get(code, 0) + 1
            conn.exec_driver_sql(
                "INSERT INTO public.weighbridge_orders "
                "(order_no, product_code, product_name, quantity_kg, client_id, client_name) "
                "VALUES (%(n)s, %(pc)s, %(pn)s, %(q)s, %(ci)s, %(cn)s)",
                {"n": item["order_no"], "pc": code, "pn": names[code] or item.get("feed_name", ""),
                 "q": item["quantity_kg"], "ci": client_id, "cn": item["client_name"]},
            )
            have[item["order_no"]] = {"product_code": code, "client_name": item["client_name"],
                                      "farm_code": item["farm_code"]}
            created += 1
    return {
        "created": created, "already_there": existing, "new_clients": new_clients,
        "unknown_products": [{"code": c, "orders": n} for c, n in sorted(unknown_products.items())],
        "clashes": clashes,
    }
