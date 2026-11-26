#!/usr/bin/env python3
"""Generate Eval/Fixtures/interchange golden files (WI-010).

This implements docs/05 §1 canonical rules *independently* of the Swift
CanonicalJSON writer, so agreement between the two is a real cross-check:
UTF-8, 2-space indent, LF, trailing newline, spec key order, arrays sorted
per spec, minimal string escaping, canonical numbers (round-half-even to
the spec rounding, no trailing zeros)."""
import json, hashlib, base64, os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "Eval", "Fixtures", "interchange")


class Num(str):
    """Pre-rendered canonical number text."""


def num(v, decimals=None):
    if decimals is not None:
        f = 10 ** decimals
        v = round(v * f) / f  # round-half-even, same as Swift .rounded()
    if v == int(v) and abs(v) < 1e15:
        return Num(str(int(v)))
    return Num(repr(float(v)))


def dump(v, depth=0):
    pad_i, pad_o = "  " * (depth + 1), "  " * depth
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, Num):
        return str(v)
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return repr(v)
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)
    if isinstance(v, list):
        if not v:
            return "[]"
        return "[\n" + ",\n".join(pad_i + dump(e, depth + 1) for e in v) + "\n" + pad_o + "]"
    if isinstance(v, dict):
        if not v:
            return "{}"
        return ("{\n"
                + ",\n".join(pad_i + json.dumps(k, ensure_ascii=False) + ": " + dump(val, depth + 1)
                             for k, val in v.items())
                + "\n" + pad_o + "}")
    raise TypeError(v)


def canonical(root):
    return (dump(root) + "\n").encode("utf-8")


def doc(d_id, kind, manual, filename, mime, sha, imported, status, doc_class,
        invoice, extraction, data, omitted=False):
    """DocumentDTO canonicalNode emission order (§4.a table order)."""
    o = {
        "id": d_id, "kind": kind, "manualKind": manual, "filename": filename,
        "mime": mime, "sha256": sha, "importedAt": imported, "status": status,
        "docClass": doc_class, "invoice": invoice, "extraction": extraction, "data": data,
    }
    if omitted:
        o["dataOmitted"] = True
    return o


def work_item(i, sys_id, doc_id, day, desc, pn, qty, unit, line, code, state, maint, src, prov, created, updated):
    o = {
        "id": i, "systemId": sys_id, "documentId": doc_id, "performedOn": day,
        "description": desc, "partNumber": pn,
    }
    # §1: optional numbers are OMITTED when absent (qty/unitCost/lineCost).
    if qty is not None: o["qty"] = qty
    if unit is not None: o["unitCost"] = unit
    if line is not None: o["lineCost"] = line
    o["taskCode"] = code
    o["state"] = state
    o["isMaintenance"] = maint
    o["source"] = src
    o["provenance"] = prov
    o["createdAt"] = created
    o["updatedAt"] = updated
    return o


def hours(i, sys_id, h, day, src, note, confirmed):
    return {"id": i, "systemId": sys_id, "hours": h, "recordedOn": day,
            "source": src, "note": note, "confirmed": confirmed}


def maint_item(i, sys_id, title, detail, code, pns, im, ih, dm, warn, bdate, bhours,
               basis, state, enabled, prov):
    o = {"id": i, "systemId": sys_id, "title": title, "detail": detail, "taskCode": code}
    o["partNumbers"] = pns
    if im is not None: o["intervalMonths"] = Num(str(im))
    if ih is not None: o["intervalHours"] = ih
    if dm is not None: o["dueMonth"] = Num(str(dm))
    o["warnDays"] = Num(str(warn))
    o["baselineDate"] = bdate
    if bhours is not None: o["baselineHours"] = bhours
    o["basis"] = basis
    o["state"] = state
    o["enabled"] = enabled
    o["provenance"] = prov
    return o


def part(i, doc_id, pn, name, sys_id, prov):
    return {"id": i, "documentId": doc_id, "partNumber": pn, "name": name,
            "systemId": sys_id, "provenance": prov}


def match(i, mi, wi, method, score, confirmed):
    return {"id": i, "maintenanceItemId": mi, "workItemId": wi, "method": method,
            "score": score, "confirmed": confirmed}


# ---------------------------------------------------------------- embedded bytes
DOC_A = b"%PDF-1.4 Keelog WI-010 interchange fixture invoice (not a real PDF).\n"
DOC_B = b"Owner manual excerpt: winterization checklist.\n"
SHA_A = hashlib.sha256(DOC_A).hexdigest()
SHA_B = hashlib.sha256(DOC_B).hexdigest()
B64_A = base64.b64encode(DOC_A).decode()
B64_B = base64.b64encode(DOC_B).decode()

SYS_ENGINE = "11111111-1111-4111-8111-111111111111"
SYS_GENSET = "22222222-2222-4222-8222-222222222222"
SYS_SAFETY = "a3a3a3a3-3a3a-4a3a-8a3a-a3a3a3a3a3a3"
DOC_INVOICE = "33333333-3333-4333-8333-333333333333"
DOC_MANUAL = "77777777-7777-4777-8777-777777777777"
WI_EXHAUST = "44444444-4444-4444-8444-444444444444"
WI_BOOKKEEPING = "88888888-8888-4888-8888-888888888888"
WI_REVIEW = "99999999-9999-4999-8999-999999999999"
WI_ESTIMATE = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
MAINT_OIL = "66666666-6666-4666-8666-666666666666"
MAINT_REVIEW = "c6c6c6c6-c6c6-4c6c-8c6c-c6c6c6c6c6c6"
MAINT_SEASONAL = "d4d4d4d4-d4d4-4d4d-8d4d-d4d4d4d4d4d4"

# ---------------------------------------------------------------------- v1-full
aurora = {
    "id": "0f6f3a1e-2b47-4a1b-9a5f-9a52f0f6d3ab",
    "name": "Aurora",
    "make": None, "model": None, "hullId": None, "notes": None,
    "archived": True,
    "createdAt": "2026-01-04T12:00:00Z",
    # systems: sort ascending (spec §1 exception)
    "systems": [{
        "id": "a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1",
        "kind": "hull", "name": "Hull & running gear", "sort": Num("0"),
    }],
    "documents": [], "workItems": [], "hourEntries": [],
    "maintenanceItems": [], "partsIndex": [], "matches": [],
}

second_wind = {
    "id": "6e0c4a10-2b47-4a1b-9a5f-9a52f0f6d3aa",
    "name": "Second Wind",
    "make": "Sea Ray", "model": "280 Sundancer", "year": Num("2007"),
    "hullId": "CZ45214B607", "notes": "Freshwater only; shrink-wrap each November.",
    "archived": False,
    "createdAt": "2025-12-31T09:15:00Z",
    # systems ordered by sort: safety(5) < engine(10) < genset(30)
    "systems": [
        {"id": SYS_SAFETY, "kind": "safety", "name": "Safety & lifesaving", "sort": Num("5")},
        {"id": SYS_ENGINE, "kind": "engine", "name": "Port — Volvo Penta 5.7", "sort": Num("10")},
        {"id": SYS_GENSET, "kind": "genset", "name": "Onan Mariner 5.0", "sort": Num("30")},
    ],
    # documents sorted by id: 3333… < 7777…
    "documents": [
        doc(DOC_INVOICE, "invoice", None, "Invoice 9282.pdf", "application/pdf",
            SHA_A, "2026-06-12T14:02:11Z", "done", "finalInvoice",
            {
                "vendor": "Coastal Wave Marine", "invoiceNo": "9282",
                "invoiceDate": "2026-06-05",
                "subtotal": num(1352.41, 2), "tax": num(144.98, 2), "total": num(1497.39, 2),
                "currency": "USD", "paymentStatus": "paid",
            },
            {
                # extraction keys sorted lexicographically (canonical rule for
                # the un-specced raw model payload)
                "items": [{"lineCost": Num("237"), "partNumber": "710-22-863786A1", "qty": Num("2")}],
                "vendor": "Coastal Wave Marine",
            },
            B64_A),
        doc(DOC_MANUAL, "manual", "owner", "owner-manual.pdf", "application/pdf",
            SHA_B, "2026-02-01T08:30:00Z", "done", "manual",
            None, None, None),
    ],
    # workItems sorted by id
    "workItems": [
        work_item(WI_EXHAUST, SYS_ENGINE, DOC_INVOICE, "2026-06-05",
                  "Replace exhaust manifold drain fittings", "710-22-863786A1",
                  num(2), num(118.50, 2), num(237.00, 2), "exhaust_manifold_service",
                  "confirmed", True, "extraction",
                  {"documentId": DOC_INVOICE, "page": Num("1"),
                   "quote": "FITTING, DRAIN 710-22-863786A1"},
                  "2026-06-12T14:05:40Z", "2026-06-12T14:09:02Z"),
        work_item(WI_BOOKKEEPING, None, None, "2026-09-01",
                  "Marina slip rental — Q3", None, None, None,
                  num(750.00, 2), None, "excludedBookkeeping", False, "manual",
                  None, "2026-09-02T10:00:00Z", "2026-09-02T10:00:00Z"),
        work_item(WI_REVIEW, SYS_GENSET, DOC_INVOICE, "2026-06-05",
                  "Raw water pump impeller (from invoice line 3)", "18-6081",
                  num(1), num(64.99, 2), num(64.99, 2), "impeller_replacement",
                  "needsReview", True, "extraction",
                  {"documentId": DOC_INVOICE, "page": Num("1"),
                   "quote": "IMPELLER, RAW WATER 18-6081"},
                  "2026-06-12T14:05:40Z", "2026-06-12T14:05:40Z"),
        work_item(WI_ESTIMATE, SYS_ENGINE, None, "2026-07-02",
                  "Estimate: stern gland repack", None, None, None,
                  num(1500.00, 2), "shaft_seal_service", "pendingEstimate", True, "extraction",
                  None, "2026-07-03T09:00:00Z", "2026-07-03T09:00:00Z"),
    ],
    # hourEntries by recordedOn, then id: (2026-08-14, aaaa…) < (2026-08-14, b5b5…) < (2026-09-30, 5555…)
    "hourEntries": [
        hours("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", SYS_ENGINE,
              num(12.0, 1), "2026-08-14", "extracted", None, False),
        hours("b5b5b5b5-b5b5-4b5b-8b5b-b5b5b5b5b5b5", SYS_GENSET,
              num(3.5, 1), "2026-08-14", "manual", "Summer passage log", True),
        hours("55555555-5555-4555-8555-555555555555", SYS_GENSET,
              num(4.8, 1), "2026-09-30", "manual", "genset hour meter", True),
    ],
    # maintenanceItems sorted by id
    "maintenanceItems": [
        maint_item(MAINT_OIL, SYS_ENGINE, "Engine oil & filter change", None,
                   "oil_change", ["863777T"], 12, num(100.0, 1), None, 30,
                   None, num(87.5, 1), "manual", "confirmed", True,
                   {"documentId": DOC_MANUAL, "page": Num("42"),
                    "quote": "Change engine oil and filter every 100 hours or annually."}),
        maint_item(MAINT_REVIEW, None, "Check stuffing box drip", None, None, None,
                   None, None, None, 30, None, None,
                   "modelInferred", "needsReview", True, None),
        maint_item(MAINT_SEASONAL, SYS_SAFETY, "Annual safety-equipment survey",
                   "Flares, extinguishers, bellows", "safety_survey", None,
                   None, None, 4, 45, "2026-01-04", None,
                   "web", "confirmed", False,
                   {"url": "https://example.com/yard-checklist", "sourceName": "Harboryard checklist"}),
    ],
    # partsIndex sorted by id
    "partsIndex": [
        part("c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1", DOC_INVOICE, "863777T",
             "Oil filter (spin-on)", SYS_ENGINE,
             {"documentId": DOC_INVOICE, "page": Num("1"), "quote": "FILTER, LUBE 863777T"}),
        part("c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2", None, None,
             "Zinc anode (3/4in shaft)", None, None),
    ],
    # matches sorted by id
    "matches": [
        match("f1f1f1f1-f1f1-4f1f-8f1f-f1f1f1f1f1f1", MAINT_OIL, WI_EXHAUST,
              "partNumber", num(0.92), True),
        match("f2f2f2f2-f2f2-4f2f-8f2f-f2f2f2f2f2f2", MAINT_REVIEW, WI_ESTIMATE,
              "user", num(1.0), False),
    ],
}

v1_full = {
    "format": "keelog-export",
    "schemaVersion": Num("1"),
    "minAppVersion": "1.0",
    "exportedAt": "2026-11-23T18:04:22Z",
    "includes": ["vessels"],
    # vessels sorted by id: 0f6f… < 6e0c…
    "vessels": [aurora, second_wind],
}

# -------------------------------------------------------------------- v1-minimal
v1_minimal = {
    "format": "keelog-export",
    "schemaVersion": Num("1"),
    "minAppVersion": "1.0",
    "exportedAt": "2026-11-23T18:04:22Z",
    "includes": ["vessels"],
    "vessels": [],
}

# ------------------------------------------------------------------- smaller ones
# Same canonical writer (2-space, LF, trailing newline); these files are
# input-only fixtures, canonical form is not asserted for them.
def compact(obj):
    return (dump(obj) + "\n").encode("utf-8")

# Unknown enum values must refuse the offending ITEMS with per-item reasons
# (docs/05 §1) — everything else in the file should still validate.
unknown_enum = {
    "format": "keelog-export", "schemaVersion": 1, "minAppVersion": "1.0",
    "exportedAt": "2026-11-23T18:04:22Z", "includes": ["vessels"],
    "vessels": [{
        "id": "6e0c4a10-2b47-4a1b-9a5f-9a52f0f6d3aa", "name": "Second Wind",
        "make": None, "model": None, "hullId": None, "notes": None,
        "archived": False, "createdAt": "2025-12-31T09:15:00Z",
        "systems": [
            {"id": SYS_ENGINE, "kind": "engine", "name": "Port engine", "sort": 10},
            {"id": "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", "kind": "plasma_drive",
             "name": "Warp drive", "sort": 20},
        ],
        "documents": [],
        "workItems": [
            work_item(WI_REVIEW, SYS_ENGINE, None, "2026-06-05",
                      "Good line — keep me", None, None, None, None, None,
                      "needsReview", True, "manual", None,
                      "2026-06-12T14:05:40Z", "2026-06-12T14:05:40Z"),
            work_item(WI_ESTIMATE, SYS_ENGINE, None, "2026-07-02",
                      "Exploded line", None, None, None, None, None,
                      "exploded", True, "manual", None,
                      "2026-07-03T09:00:00Z", "2026-07-03T09:00:00Z"),
        ],
        "hourEntries": [],
        "maintenanceItems": [
            maint_item(MAINT_OIL, SYS_ENGINE, "Oil change", None, "oil_change", None,
                       12, None, None, 30, None, None,
                       "telepathy", "confirmed", True, None),
        ],
        "partsIndex": [], "matches": [],
    }],
}

newer_version = {
    "format": "keelog-export", "schemaVersion": 99, "minAppVersion": "2.4",
    "exportedAt": "2027-11-23T18:04:22Z", "includes": ["vessels"],
    "vessels": [{
        "id": "6e0c4a10-2b47-4a1b-9a5f-9a52f0f6d3aa", "name": "Second Wind",
        "make": None, "model": None, "year": 2007, "hullId": None, "notes": None,
        "archived": False, "createdAt": "2025-12-31T09:15:00Z",
        "systems": [], "documents": [], "workItems": [], "hourEntries": [],
        "maintenanceItems": [], "partsIndex": [], "matches": [],
    }],
}

# Unknown fields at every level must be ignored (§1 forward-compat rule),
# including inside the raw extraction payload. Everything valid must import.
forward_compat = {
    "format": "keelog-export", "schemaVersion": 1, "minAppVersion": "1.0",
    "exportedAt": "2026-11-23T18:04:22Z", "includes": ["vessels"],
    "futureRootField": {"nested": [1, 2, 3], "note": "added by schemaVersion 2"},
    "vessels": [{
        "id": "6e0c4a10-2b47-4a1b-9a5f-9a52f0f6d3aa", "name": "Second Wind",
        "make": "Sea Ray", "model": None, "year": 2007, "hullId": None,
        "notes": None, "archived": False, "createdAt": "2025-12-31T09:15:00Z",
        "quantumClass": "sloop",
        "systems": [
            {"id": SYS_ENGINE, "kind": "engine", "name": "Port engine",
             "sort": 10, "torqueCurve": [1, 2, 3]},
        ],
        "documents": [{
            "id": DOC_INVOICE, "kind": "invoice", "manualKind": None,
            "filename": "Invoice 9282.pdf", "mime": "application/pdf",
            "sha256": SHA_A, "importedAt": "2026-06-12T14:02:11Z",
            "status": "done", "docClass": "finalInvoice",
            "invoice": {"vendor": "Coastal Wave Marine", "invoiceNo": "9282",
                        "invoiceDate": "2026-06-05", "subtotal": 1352.41,
                        "tax": 144.98, "total": 1497.39, "currency": "USD",
                        "paymentStatus": "paid", "loyaltyPoints": 12},
            "extraction": {"vendor": "Coastal Wave Marine",
                           "futureModelField": {"a": None, "b": [True, 2.5]}},
            "data": B64_A,
            "hologramTag": "none",
        }],
        "workItems": [
            work_item(WI_EXHAUST, SYS_ENGINE, DOC_INVOICE, "2026-06-05",
                      "Replace exhaust manifold drain fittings", "710-22-863786A1",
                      2, 118.50, 237.00, "exhaust_manifold_service",
                      "confirmed", True, "extraction",
                      {"documentId": DOC_INVOICE, "page": 1,
                       "quote": "FITTING, DRAIN 710-22-863786A1"},
                      "2026-06-12T14:05:40Z", "2026-06-12T14:09:02Z"),
        ],
        "hourEntries": [], "maintenanceItems": [], "partsIndex": [], "matches": [],
    }],
}

os.makedirs(OUT, exist_ok=True)
files = {
    "v1-full.json": canonical(v1_full),
    "v1-minimal.json": canonical(v1_minimal),
    "unknown-enum.json": compact(unknown_enum),
    "newer-version.json": compact(newer_version),
    "forward-compat-unknown-fields.json": compact(forward_compat),
}
for name, blob in files.items():
    path = os.path.join(OUT, name)
    with open(path, "wb") as fh:
        fh.write(blob)
    print(f"{name}: {len(blob)} bytes sha256 {hashlib.sha256(blob).hexdigest()[:16]}…")
