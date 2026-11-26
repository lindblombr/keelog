#!/usr/bin/env python3
"""Derive Eval/Fixtures/invoices/gold/*.gold.json (WI-015, docs/04 §5.1).

Ground truth sources — read, never rewritten:
  * Eval/Fixtures/invoices/stub_recordings/<name>.stub.json (WI-008
    recordings: header/lines/hours/bookkeeping payloads)
  * Scripts/make_invoice_fixtures.swift (document layout: pages, Σ
    relations, scanned=no-text-layer)

Gold = the recorded truth in the §5.1 annotation schema. Dev tooling; the
eval CLI only consumes the produced JSON.
"""
import json
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[3]
INV = ROOT / "Eval/Fixtures/invoices"
RECORDINGS = INV / "stub_recordings"
OUT = INV / "gold"
OUT.mkdir(parents=True, exist_ok=True)

# document filename per fixture + which fixture is image-only (scanned class)
TEXT_LAYER = {
    "coastal_wave_9282": True,
    "southeastern_ro_5412": True,
    "estimate_coastal_wave_4471": True,
    "deposit_only_4471": True,
    "multi_system_mix_771": True,
    "scanned_harbor_point_2091": False,
}
DOC = {name: f"{name}.pdf" for name in TEXT_LAYER}

NOTES = {
    "coastal_wave_9282":
        "Σ(12 maintenance lines)=1275.41 + bookkeeping 77.00 = subtotal 1352.41; "
        "tax 71.58; total 1423.99; BALANCE DUE $0.00 (paid)",
    "southeastern_ro_5412":
        "Σ(lines+bookkeeping)=709.50 = subtotal; tax 37.60; total 747.10 unpaid; "
        "unit-record Odom/GENSET meters (L7)",
    "estimate_coastal_wave_4471":
        "rows 1080.00+45.00 ≠ ESTIMATED TOTAL 1105.00 (estimate, never counted "
        "as performed work — L2)",
    "deposit_only_4471":
        "single deposit line 500.00 = TOTAL COLLECTED (deposit class)",
    "multi_system_mix_771":
        "Σ(printed items)=878.50 vs subtotal 897.00 → $18.50 unexplained gap "
        "(yellow-flag fixture); Σ(maintenance)=773.50, bookkeeping=105.00",
    "scanned_harbor_point_2091":
        "image-only page (no text layer): TOTAL 612.50 = Σ(3 maintenance lines)",
}


def hour_kind(label: str) -> str:
    l = label.lower()
    if "gen" in l:
        return "genset"
    if "port" in l or "stbd" in l or "starboard" in l or "engine" in l:
        return "engine"
    if "hull" in l:
        return "hull"
    return "other"


def load(name: str):
    exchanges = json.loads((RECORDINGS / f"{name}.stub.json").read_text())
    header = lines = None
    for ex in exchanges:
        needles = ex.get("requestMatch") or []
        if "invoice_header_extract" in needles:
            header = json.loads(ex["response"]["text"])
        elif "invoice_extraction" in needles:
            lines = json.loads(ex["response"]["text"])
    assert header and lines, name
    return header, lines


for name, text_layer in TEXT_LAYER.items():
    header, lines = load(name)
    fields = header["header"]
    gold = {
        "fixture": name,
        "document": DOC[name],
        "docClass": header["docClass"],
        "textLayer": text_layer,
        "header": {
            "vendor": fields["vendor"]["value"],
            "invoiceNo": fields["invoiceNo"]["value"],
            "date": fields["date"]["value"],
            "subtotal": fields["subtotal"]["value"],
            "tax": fields["tax"]["value"],
            "total": fields["total"]["value"],
            "paymentStatus": fields["paymentStatus"]["value"],
        },
        "lines": [
            {
                "desc": ln["desc"],
                "part": ln.get("part"),
                "system": ln.get("system"),
                "taskCode": ln.get("taskCode"),
                "cost": ln["cost"],
                "isMaintenance": bool(ln.get("isMaintenance", True)),
                "page": ln["page"],
            }
            for ln in lines["lines"]
        ],
        "hours": [
            {"system": h["system"], "systemKind": hour_kind(h["system"]),
             "value": h["value"], "page": h["page"]}
            for h in lines.get("hours", [])
        ],
        "bookkeeping": [b["desc"] for b in lines.get("bookkeeping", [])],
        "totalRelationNote": NOTES[name],
    }
    path = OUT / f"{name}.gold.json"
    path.write_text(json.dumps(gold, indent=2) + "\n")
    maint = sum(l["cost"] for l in gold["lines"] if l["isMaintenance"])
    print(f"  {path.name}: class={gold['docClass']} lines={len(gold['lines'])} "
          f"maintΣ={maint:.2f} hours={len(gold['hours'])}")
print("done.")
