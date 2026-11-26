#!/usr/bin/env python3
"""Generate StubProvider replay recordings for the WI-008 invoice fixtures.

Each file is a `[StubProvider.FixtureExchange]` JSON array (the exact shape
StubProvider(fixtureFile:) decodes): one exchange per provider call, matched
by the schema name inside the canonical request. Dev tooling; the CI test
run only replays these files — no network.
"""
import json, pathlib

OUT = pathlib.Path(__file__).resolve().parent.parent / "Eval/Fixtures/invoices/stub_recordings"
OUT.mkdir(parents=True, exist_ok=True)

HEADER = "invoice_header_extract"
LINES = "invoice_extraction"


def pv(value, quote, page):
    return {"value": value, "quote": quote, "page": page}


def header_reply(cls, class_quote, class_page, *, vendor, vendor_q, invoice_no, date,
                 subtotal, tax, total, payment_status, payment_q,
                 subtotal_page=None, payment_page=2, currency="USD"):
    """`class_page`/`subtotal_page`/`payment_page` are PER-FIXTURE facts of
    the generated PDFs (Scripts/make_invoice_fixtures.swift) — totals do not
    live on page 2 everywhere. Printed money is quoted with %.2f so the
    quote text matches the printed digits exactly (the strict provenance
    tier compares token-by-token; the eval now gates header/class quotes
    with the same contiguous-run policy as line quotes)."""
    def money(v):
        return f"{v:.2f}" if isinstance(v, (int, float)) else v

    obj = {
        "docClass": cls,
        "classQuote": class_quote,
        "classPage": class_page,
        "header": {
            "vendor": pv(vendor, vendor_q, 1),
            "invoiceNo": pv(invoice_no, invoice_no, 1),
            "date": pv(date, date, 1),
            "subtotal": pv(subtotal, f"SUBTOTAL {money(subtotal)}" if subtotal else None,
                           subtotal_page),
            "tax": pv(tax, None, None),
            "total": pv(total, None, None),
            "currency": pv(currency, None, None),
            "paymentStatus": pv(payment_status, payment_q, payment_page if payment_q else None),
        },
    }
    return json.dumps(obj)


def lines_reply(lines, hours=(), bookkeeping=()):
    return json.dumps({"lines": lines, "hours": list(hours), "bookkeeping": list(bookkeeping)})


def line(desc, cost, *, part=None, system=None, task=None, qty=1.0, unit=None,
         page=1, maint=True):
    return {"desc": desc, "part": part, "system": system, "taskCode": task,
            "qty": qty, "unitCost": unit if unit is not None else cost,
            "cost": cost, "performedOn": None, "isMaintenance": maint, "page": page}


def bkpg(desc, cost, page):
    return {"desc": desc, "cost": cost, "page": page}


def exchanges(header_text, lines_text):
    return [
        {"requestHash": None, "requestMatch": [HEADER],
         "response": {"text": header_text, "json": None, "finishReason": "stop",
                      "usage": {"inputTokens": 900, "outputTokens": 500}}},
        {"requestHash": None, "requestMatch": [LINES],
         "response": {"text": lines_text, "json": None, "finishReason": "stop",
                      "usage": {"inputTokens": 1200, "outputTokens": 900}}},
    ]


def write(name, header_text, lines_text):
    path = OUT / f"{name}.stub.json"
    path.write_text(json.dumps(exchanges(header_text, lines_text), indent=2) + "\n")
    print(f"  {path.name}")


# --- Coastal Wave 9282 (Flow A invoice; two pages) ------------------------
coastal_lines = [
    line("ENGINE OIL CHANGE - PORT (VOLVO PENTA 5.7)", 189.50, system="engine", task="oil_change"),
    line("OIL FILTER - PORT", 38.25, part="875365", system="engine", task="oil_change"),
    line("ENGINE OIL CHANGE - STARBOARD (VOLVO PENTA)", 189.50, system="engine", task="oil_change"),
    line("OIL FILTER - STARBOARD", 38.25, part="875365", system="engine", task="oil_change"),
    line("RAW WATER IMPELLER - PORT", 96.00, part="18-6391", system="engine", task="impeller"),
    line("RAW WATER IMPELLER - STBD", 96.00, part="18-6391", system="engine", task="impeller"),
    line("EXHAUST MANIFOLD AND ELBOW - PORT", 214.00, system="engine", task="exhaust_manifold_service", page=2),
    line("ZINC ANODE SET - HULL", 54.00, system="hull", task="anode_service", qty=2, unit=27.00, page=2),
    line("TRANSDUCER REINSTALL - PORT", 74.50, system="engine", task="transducer_reinstall", page=2),
    line("SHIFT CABLE ADJUSTER - STARBOARD", 122.75, system="engine", task="steering_service", page=2),
    line("BILGE PUMP TEST AND CLEAN", 85.00, system="electrical", task="bilge_pump", page=2),
    line("COOLANT HOSE - GENSET", 77.66, system="genset", task="other", page=2),
    line("SERVICE CALL", 45.00, system=None, task="other", page=2, maint=False),
    line("SHOP SUPPLIES", 32.00, system=None, task="other", page=2, maint=False),
    line("CONVENIENCE FEE", 0.00, system=None, task="other", page=2, maint=False),
]
coastal_hours = [
    {"system": "PORT ENGINE", "value": 412.3, "page": 2},
    {"system": "GENSET", "value": 431.7, "page": 2},
]
write(
    "coastal_wave_9282",
    header_reply(
        "finalInvoice", "BALANCE DUE $0.00", 2,
        vendor="Coastal Wave Marine", vendor_q="COASTAL WAVE MARINE",
        invoice_no="9282", date="2026-04-08",
        subtotal=1352.41, tax=71.58, total=1423.99,
        payment_status="paid", payment_q="PAID 04/22/2026",
        subtotal_page=2, payment_page=2,
    ),
    lines_reply(coastal_lines, coastal_hours,
                [bkpg("SERVICE CALL", 45.00, 2), bkpg("SHOP SUPPLIES", 32.00, 2),
                 bkpg("CONVENIENCE FEE", 0.00, 2)]),
)

# --- Southeastern RO DMS-5412 (five pages, unit records) ------------------
southeast_lines = [
    line("RAW WATER PUMP - PORT", 189.00, part="82-8262", system="engine", task="cooling_pump", page=4),
    line("ELBOW INSPECTION - PORT", 220.00, system="engine", task="exhaust_manifold_service", qty=2.0, unit=110.00, page=4),
    line("GENSET OIL AND FILTER", 121.50, system="genset", task="oil_change", page=4),
    line("SHAFT BEARING CHECK - STBD", 96.00, system="engine", task="ujoint_service", page=4),
    line("HULL ANODE REPLACEMENT", 57.00, system="hull", task="anode_service", qty=3, unit=19.00, page=4),
    line("SHOP SUPPLIES", 26.00, task="other", page=4, maint=False),
]
southeast_hours = [
    {"system": "PORT ENGINE", "value": 433.9, "page": 2},
    {"system": "GENSET", "value": 389.6, "page": 3},
]
write(
    "southeastern_ro_5412",
    header_reply(
        "finalInvoice", "BALANCE DUE 747.10", 5,
        vendor="Southeastern Marine Services", vendor_q="SOUTHEASTERN MARINE SERVICES - REPAIR ORDER",
        invoice_no="DMS-5412", date="2026-05-19",
        subtotal=709.50, tax=37.60, total=747.10,
        payment_status="unpaid", payment_q="Payment status: UNPAID net 30",
        subtotal_page=5, payment_page=5,
    ),
    lines_reply(southeast_lines, southeast_hours, [bkpg("SHOP SUPPLIES", 26.00, 4)]),
)

# --- Estimate 4471 (rows don't sum; Accepted By) --------------------------
estimate_lines = [
    line("REPLACE PORT EXHAUST ELBOW", 540.00, system="engine", task="exhaust_manifold_service"),
    line("REPLACE STBD EXHAUST ELBOW", 540.00, system="engine", task="exhaust_manifold_service"),
    line("SHOP SUPPLIES", 45.00, task="other", maint=False),
]
write(
    "estimate_coastal_wave_4471",
    header_reply(
        "estimate", "ESTIMATE #4471", 1,
        vendor="Coastal Wave Marine", vendor_q="ESTIMATE - COASTAL WAVE MARINE",
        invoice_no="4471", date="2026-06-02",
        subtotal=None, tax=None, total=1105.00,
        payment_status="unknown", payment_q=None, payment_page=1,
    ),
    lines_reply(estimate_lines),
)

# --- Deposit-only receipt --------------------------------------------------
write(
    "deposit_only_4471",
    header_reply(
        "deposit", "Deposit against estimate #4471", 1,
        vendor="Coastal Wave Marine", vendor_q="DEPOSIT RECEIPT - COASTAL WAVE MARINE",
        invoice_no="R-2214", date="2026-06-03",
        subtotal=None, tax=None, total=500.00,
        payment_status="paid", payment_q="PAID by card 06/03/2026", payment_page=1,
    ),
    lines_reply([line("Deposit against estimate #4471", 500.00, task="other", maint=False)]),
)

# --- Multi-system mix 771 (Σ-mismatch yellow-flag) -------------------------
multi_lines = [
    line("THERMOSTAT AND HOSE - PORT", 142.25, system="engine", task="other"),
    line("WATER SEPARATOR - STBD", 118.00, system="engine", task="fuel_filter"),
    line("GENSET COOLANT FLUSH", 96.50, system="genset", task="other"),
    line("THROUGH-HULL INSPECTION - HULL", 210.00, system="hull", task="through_hull"),
    line("BONDING WIRE REPAIR - HULL", 74.75, system="hull", task="bonding_repair"),
    line("NAV LIGHT REWIRE - ELECTRICAL", 132.00, system="electrical", task="electrical_service"),
    line("MARINA FEE", 60.00, task="other", maint=False),
    line("FUEL", 45.00, task="other", maint=False),
]
write(
    "multi_system_mix_771",
    header_reply(
        "finalInvoice", "BALANCE DUE $897.00", 1,
        vendor="Chesapeake Boatworks", vendor_q="CHESAPEAKE BOATWORKS",
        invoice_no="771", date="2026-07-11",
        subtotal=897.00, tax=None, total=897.00,
        payment_status="unpaid", payment_q="BALANCE DUE $897.00",
        subtotal_page=1, payment_page=1,
    ),
    lines_reply(multi_lines, (),
                [bkpg("MARINA FEE", 60.00, 1), bkpg("FUEL", 45.00, 1)]),
)

# --- Scanned Harbor Point 2091 (vision/PDF/OCR reply) ----------------------
scanned_lines = [
    line("PUMP-OUT AND HULL RINSE", 185.00, system="hull", task="bottom_maintenance"),
    line("CLEAN AND INSPECT THROUGH-HULLS", 240.00, system="hull", task="through_hull"),
    line("REPLACE CUTLASS BEARING", 187.50, system="drivetrain", task="ujoint_service"),
]
write(
    "scanned_harbor_point_2091",
    header_reply(
        "finalInvoice", "INVOICE 2091", 1,
        vendor="Harbor Point Marina", vendor_q="HARBOR POINT MARINA",
        invoice_no="2091", date="2026-08-01",
        subtotal=None, tax=None, total=612.50,
        payment_status="unknown", payment_q=None, payment_page=1,
    ),
    lines_reply(scanned_lines),
)

print("done.")
