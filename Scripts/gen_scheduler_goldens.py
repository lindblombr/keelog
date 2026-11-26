#!/usr/bin/env python3
"""Generate the WI-013 scheduler golden fixture matrix.

Reference implementation of docs/02-architecture.md §8 written
INDEPENDENTLY of the Swift code (pure date arithmetic via the stdlib
calendar module). Each scenario emits one JSON file under
Packages/KeelogDomain/Tests/KeelogDomainTests/Fixtures/Scheduler/ with
inputs + expected outputs; the Swift golden test must agree exactly.

Regenerate:  python3 Scripts/gen_scheduler_goldens.py
"""
import calendar
import json
import math
import os
from datetime import date, datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "Packages/KeelogDomain/Tests/KeelogDomainTests/Fixtures/Scheduler")

V = "11111111-1111-4111-8111-111111111111"
S1 = "22222222-2222-4222-8222-222222222222"
S2 = "33333333-3333-4333-8333-333333333333"

def D(s):  # "2026-01-31" -> date
    y, m, d = map(int, s.split("-"))
    return date(y, m, d)

def S(d):  # date -> "2026-01-31"
    return d.isoformat()

def ts(d):  # UTC day-noon-free: midnight epoch
    return (d - date(1970, 1, 1)).days * 86400

def add_months(d, m):
    y = d.year + (d.month - 1 + m) // 12
    mo = (d.month - 1 + m) % 12 + 1
    return date(y, mo, min(d.day, calendar.monthrange(y, mo)[1]))

def calendar_occurrence(anchor, mo):
    for y in (anchor.year, anchor.year + 1):
        c = date(y, mo, min(anchor.day, calendar.monthrange(y, mo)[1]))
        if c > anchor:
            return c
    raise AssertionError("no occurrence")

# ---------------------------------------------------------------- builders

_ITEM_ID = [0]

def item(name, months=None, hours=None, due_month=None, system=S1, warn=30,
         base_date=None, base_hours=None, snooze=None, enabled=True,
         task=None, parts=None, basis="manual"):
    _ITEM_ID[0] += 1
    return {
        "id": "aaaaaaaa-0000-4000-8000-%012x" % _ITEM_ID[0],
        "vesselId": V, "systemId": system, "title": name, "detail": None,
        "taskCode": task, "partNumbers": parts,
        "intervalMonths": months, "intervalHours": hours, "dueMonth": due_month,
        "warnDays": warn, "baselineDate": base_date, "baselineHours": base_hours,
        "snoozedUntil": snooze, "basis": basis, "state": "confirmed",
        "provenance": None, "enabled": enabled,
    }

def work(i, day, system=S1, state="confirmed", is_maint=True):
    return {
        "id": "bbbbbbbb-0000-4000-8000-%012x" % i,
        "vesselId": V, "systemId": system, "documentId": None,
        "performedOn": day, "description": "logged work %d" % i, "partNumber": None,
        "qty": None, "unitCost": None, "lineCost": None, "taskCode": None,
        "state": state, "isMaintenance": is_maint, "source": "manual",
        "provenance": None, "createdAt": "2026-01-01", "updatedAt": "2026-01-01",
    }

def match(i, item_id, work_id, confirmed=True, score=1.0):
    return {
        "id": "cccccccc-0000-4000-8000-%012x" % i,
        "maintenanceItemId": item_id, "workItemId": work_id,
        "method": "partNumber", "score": score, "confirmed": confirmed,
    }

def hour(i, day, h, system=S1, confirmed=True):
    return {
        "id": "dddddddd-0000-4000-8000-%012x" % i,
        "vesselId": V, "systemId": system, "hours": h, "recordedOn": day,
        "source": "manual", "note": None, "confirmed": confirmed,
    }

# ---------------------------------------------------------------- reference

def hours_at(entries, system_id, day):
    """HoursResolver mirror: latest CONFIRMED <= day, same system,
    same-date tie -> larger reading."""
    best = None
    for e in entries:
        if not e["confirmed"] or e["systemId"] != system_id:
            continue
        rec = D(e["recordedOn"])
        if rec > day:
            continue
        cur = None if best is None else (D(best["recordedOn"]), best["hours"])
        if cur is None or rec > cur[0] or (rec == cur[0] and e["hours"] > best["hours"]):
            best = e
    return best["hours"] if best else None

def latest_entry(entries, system_id, day):
    best = None
    for e in entries:
        if not e["confirmed"] or e["systemId"] != system_id:
            continue
        rec = D(e["recordedOn"])
        if rec > day:
            continue
        cur = None if best is None else (D(best["recordedOn"]), best["hours"])
        if cur is None or rec > cur[0] or (rec == cur[0] and e["hours"] > best["hours"]):
            best = e
    return best

def snapshot_ref(it, matches, works, hours, now):
    """Scheduler mirror returning the expect-block."""
    out = {
        "status": None, "nextDueDay": None, "nextDueSource": None,
        "anchorSource": None, "anchorDay": None, "anchorHours": None,
        "anchorWorkItem": None, "remainingHours": None,
        "usageHoursTrailing90d": None, "projected": False, "partial": False,
        "needsInputReason": None, "warnWindowDays": None, "snoozed": False,
    }
    if not it["enabled"]:
        out["status"] = "disabled"
        return out
    trig = []
    if it["intervalMonths"] is not None:
        trig.append(("months", it["intervalMonths"]))
    if it["intervalHours"] is not None:
        trig.append(("hours", it["intervalHours"]))
    if it["dueMonth"] is not None:
        trig.append(("calendarMonth", it["dueMonth"]))
    if not trig:
        out["status"], out["needsInputReason"] = "needsInput", "noTriggers"
        return out

    # anchor: newest confirmed match (state confirmed, maintenance) -> baseline
    byid = {w["id"]: w for w in works}
    cands = []
    for m in matches:
        if not m["confirmed"] or m["maintenanceItemId"] != it["id"]:
            continue
        row = byid.get(m["workItemId"])
        if row is None or row["vesselId"] != it["vesselId"]:
            continue
        if row["state"] != "confirmed" or not row["isMaintenance"]:
            continue
        sysid = row["systemId"] or it["systemId"]
        at = hours_at(hours, sysid, D(row["performedOn"])) if sysid else None
        cands.append((D(row["performedOn"]), at if at is not None else -1, row["id"], row))
    anchor_date = anchor_hours = None
    anchor_src = None
    anchor_work = None
    hours_system = None
    if cands:
        cands.sort(key=lambda c: (c[0], c[1]), reverse=True)
        # tie on (day, hours) -> id ascending
        top_key = (cands[0][0], cands[0][1])
        tied = sorted([c for c in cands if (c[0], c[1]) == top_key], key=lambda c: c[2])
        _, at, wid, row = tied[0]
        anchor_src, anchor_date = "confirmedMatch", row["performedOn"]
        anchor_hours = at if at is not None and at >= 0 else it["baselineHours"]
        anchor_work = wid
        hours_system = row["systemId"] or it["systemId"]
    elif it["baselineDate"] is not None or it["baselineHours"] is not None:
        anchor_src, anchor_date = "baseline", it["baselineDate"]
        anchor_hours = it["baselineHours"]
        hours_system = it["systemId"]
    else:
        out["status"], out["needsInputReason"] = "needsInput", "noAnchor"
        return out

    out.update(anchorSource=anchor_src, anchorDay=anchor_date,
               anchorHours=anchor_hours, anchorWorkItem=anchor_work)
    adate = D(anchor_date) if anchor_date else None

    remaining = usage = None
    partial = False
    hour_data_missing = False
    dated = []  # (date, source, tie)
    resolvable = False
    for kind, n in trig:
        if kind == "months":
            if n > 0 and adate:
                dated.append((add_months(adate, n), "months", 0))
                resolvable = True
            else:
                partial = True
        elif kind == "calendarMonth":
            if 1 <= n <= 12 and adate:
                dated.append((calendar_occurrence(adate, n), "calendarMonth", 1))
                resolvable = True
            else:
                partial = True
        else:  # hours
            if n > 0 and anchor_hours is not None and hours_system:
                top = latest_entry(hours, hours_system, now)
                latest = max(anchor_hours, top["hours"] if top else anchor_hours)
                due_h = anchor_hours + n
                remaining = due_h - latest
                resolvable = True
                if remaining <= 0:
                    crossed = sorted(
                        [D(e["recordedOn"]) for e in hours
                         if e["confirmed"] and e["systemId"] == hours_system
                         and e["hours"] >= due_h
                         and (adate is None or D(e["recordedOn"]) >= adate)])
                    dated.append((crossed[0] if crossed else (adate or now),
                                  "hoursCrossed", 2))
                else:
                    proj = None
                    if top:
                        cutoff = now - timedelta(days=90)
                        base = latest_entry(hours, hours_system, cutoff)
                        if base:
                            delta = top["hours"] - base["hours"]
                            if delta >= 5 and D(top["recordedOn"]) >= D(base["recordedOn"]):
                                span = max(1, (D(top["recordedOn"]) - D(base["recordedOn"])).days)
                                rate = delta / span
                                naive = ts(now) + (remaining / rate) * 86400
                                if adate and top["hours"] > anchor_hours and ts(now) > ts(adate):
                                    elapsed = ts(now) - ts(adate)
                                    cadence = elapsed * n / (top["hours"] - anchor_hours)
                                    cap = ts(adate) + 2.0 * cadence
                                else:
                                    cap = ts(now) + 2.0 * (n / rate) * 86400
                                proj = min(naive, cap)
                                usage = delta
                    if proj is not None:
                        pd = datetime.fromtimestamp(proj, timezone.utc).date()
                        dated.append((pd, "hoursProjected", 3))
                    else:
                        resolvable = True
            else:
                partial = True
                hour_data_missing = True
    if not resolvable:
        out.update(status="needsInput",
                   needsInputReason="noHourData" if hour_data_missing else "noAnchor",
                   partial=True)
        return out
    out["remainingHours"] = remaining
    out["usageHoursTrailing90d"] = usage
    out["partial"] = partial
    if dated:
        due, src, _ = min(dated, key=lambda x: (ts(x[0]), x[2]))
        # NOTE: projected dates come from date.fromtimestamp (floor) — the
        # Swift side compares at day granularity the same way.
        out["nextDueDay"], out["nextDueSource"] = S(due), src
        out["projected"] = src == "hoursProjected"
        w = None
        if adate and due > adate:
            days = max(1, (due - adate).days)
            tenth = max(1, math.floor(days * 0.1 + 0.5))
            w = max(1, min(tenth, it["warnDays"]))
        else:
            w = min(30, max(1, it["warnDays"]))
        out["warnWindowDays"] = w
        warn_start = due - timedelta(days=w)
        status = "overdue" if now >= due else ("due" if now >= warn_start else "upcoming")
    else:
        status = "upcoming"  # remaining-only: never a date claim
    if it["snoozedUntil"] and D(it["snoozedUntil"]) > now and status in ("due", "overdue"):
        status, out["snoozed"] = "upcoming", True
    out["status"] = status
    return out

# ---------------------------------------------------------------- scenarios

def scenario(name, item, works=(), matches=(), hours=(), now="2026-06-15"):
    doc = {
        "name": name, "now": now, "item": item, "matches": list(matches),
        "workItems": list(works), "hourEntries": list(hours),
    }
    doc["expect"] = snapshot_ref(item, matches, works, hours, D(now))
    return doc

SCENARIOS = []

def add(name, **kw):
    SCENARIOS.append(scenario(name, **kw))

w1 = work(1, "2026-03-15")
w2 = work(2, "2026-01-31")
w3 = work(3, "2024-01-31")
w4 = work(4, "2024-02-29")
w5 = work(5, "2025-11-15")
w6 = work(6, "2026-05-01")
w7 = work(7, "2026-01-10")
w8 = work(8, "2026-03-01")
w9 = work(9, "2026-03-15")

# A — months ---------------------------------------------------------------
it = item("months basic", months=6); a = add("01_months_upcoming_basic", item=it, works=[w1], matches=[match(1, it["id"], w1["id"])], now="2026-06-15")
it = item("months due window", months=6); add("02_months_due_in_window", item=it, works=[w1], matches=[match(1, it["id"], w1["id"])], now="2026-09-01")
it = item("months overdue", months=6); add("03_months_overdue", item=it, works=[w1], matches=[match(1, it["id"], w1["id"])], now="2026-09-20")
it = item("jan31 +1", months=1); add("04_months_jan31_plus1_clamp", item=it, works=[w2], matches=[match(1, it["id"], w2["id"])], now="2026-03-05")
it = item("jan31 +1 leap", months=1); add("05_months_jan31_plus1_leap", item=it, works=[w3], matches=[match(1, it["id"], w3["id"])], now="2024-02-25")
it = item("leap anchor +12", months=12); add("06_months_leap_anchor_plus12", item=it, works=[w4], matches=[match(1, it["id"], w4["id"])], now="2025-01-15")
it = item("year boundary +3", months=3); add("07_months_year_boundary", item=it, works=[w5], matches=[match(1, it["id"], w5["id"])], now="2026-01-20")
it = item("months baseline only", base_date="2026-01-10", months=12)
add("08_months_baseline_only", item=it, now="2026-12-20")
it = item("months no anchor", months=6)
add("09_months_no_anchor_needs_input", item=it)
it = item("newest wins", months=6)
wa, wb = work(10, "2025-05-01"), work(11, "2026-02-01")
add("10_months_match_newest_wins", item=it, works=[wa, wb],
    matches=[match(2, it["id"], wa["id"]), match(3, it["id"], wb["id"])], now="2026-06-01")
it = item("tie bigger hours", months=6)
wt1 = work(12, "2026-04-01")            # system S1, 412 h at service
wt2 = work(13, "2026-04-01", system=S2)  # system S2, 300 h at service
add("11_months_match_tie_bigger_hours", item=it, works=[wt1, wt2],
    matches=[match(4, it["id"], wt1["id"]), match(5, it["id"], wt2["id"])],
    hours=[hour(1, "2026-03-20", 400, S1), hour(2, "2026-03-25", 412, S1),
           hour(31, "2026-03-25", 300, S2)],
    now="2026-06-01")
it = item("unconfirmed falls back", months=12, base_date="2026-01-05")
wu = work(14, "2026-05-01")
add("12_months_unconfirmed_match_falls_back", item=it, works=[wu],
    matches=[match(6, it["id"], wu["id"], confirmed=False)], now="2026-12-20")
it = item("rejected work", months=6, base_date="2026-02-15")
wr = work(15, "2026-04-01", state="rejected")
add("13_months_rejected_work_no_anchor", item=it, works=[wr],
    matches=[match(7, it["id"], wr["id"])], now="2026-05-01")
it = item("match beats newer baseline", months=3, base_date="2026-05-01")
add("14_months_match_beats_newer_baseline", item=it, works=[w8],
    matches=[match(8, it["id"], w8["id"])], now="2026-06-10")

# B — calendarMonth ---------------------------------------------------------
it = item("calendar later", due_month=8)
wm = work(16, "2026-03-20")
add("15_calendar_later_this_year", item=it, works=[wm], matches=[match(9, it["id"], wm["id"])], now="2026-06-01")
it = item("calendar wrap", due_month=4)
wc = work(17, "2026-08-20")
add("16_calendar_wrap_next_year", item=it, works=[wc], matches=[match(10, it["id"], wc["id"])], now="2026-12-01")
it = item("calendar day clamp", due_month=4)
wd = work(18, "2026-01-31")
add("17_calendar_day_clamp", item=it, works=[wd], matches=[match(11, it["id"], wd["id"])], now="2026-03-01")
it = item("calendar strictly after", due_month=4)
ws = work(19, "2026-04-10")
add("18_calendar_strictly_after", item=it, works=[ws], matches=[match(12, it["id"], ws["id"])], now="2026-05-01")
it = item("dec to jan", due_month=1)
wz = work(20, "2025-12-15")
add("19_calendar_year_boundary_upcoming", item=it, works=[wz], matches=[match(13, it["id"], wz["id"])], now="2026-01-10")
it2 = item("dec to jan due", due_month=1)
w21 = work(21, "2025-12-15")
add("20_calendar_year_boundary_due", item=it2, works=[w21],
    matches=[match(14, it2["id"], w21["id"])], now="2026-01-13")

# C — hours ----------------------------------------------------------------
it = item("hours remaining only", hours=100)
add("21_hours_remaining_only_no_usage", item=it, works=[w6],
    matches=[match(15, it["id"], w6["id"])],
    hours=[hour(3, "2026-05-01", 400), hour(4, "2026-06-01", 405)], now="2026-06-15")
it = item("hours crossed", hours=100)
add("22_hours_crossed_overdue", item=it, works=[w7],
    matches=[match(16, it["id"], w7["id"])],
    hours=[hour(5, "2026-01-05", 400), hour(6, "2026-04-01", 495), hour(7, "2026-05-02", 505)], now="2026-05-10")
it = item("hours crossed exact", hours=100)
add("23_hours_crossed_exactly_at_due", item=it, works=[w7],
    matches=[match(17, it["id"], w7["id"])],
    hours=[hour(8, "2026-01-05", 400), hour(9, "2026-05-01", 500)], now="2026-05-10")
it = item("hours project naive", hours=100)
wp = work(22, "2026-03-01")
add("24_hours_projection_naive", item=it, works=[wp],
    matches=[match(18, it["id"], wp["id"])],
    hours=[hour(10, "2026-02-20", 400), hour(11, "2026-05-25", 430)], now="2026-06-01")
it = item("hours project below usage", hours=100)
w23 = work(23, "2026-03-01")
add("25_hours_projection_usage_below_5", item=it, works=[w23],
    matches=[match(19, it["id"], w23["id"])],
    hours=[hour(12, "2026-02-20", 400), hour(13, "2026-05-25", 404)], now="2026-06-01")
it = item("hours cap bites", hours=100)
wcap = work(24, "2026-05-01")
add("26_hours_projection_cap_bites", item=it, works=[wcap],
    matches=[match(20, it["id"], wcap["id"])],
    hours=[hour(14, "2026-03-01", 70), hour(15, "2026-05-25", 100)], now="2026-06-01")
it = item("hours no baseline", hours=100)
add("27_hours_no_baseline_no_projection", item=it, works=[work(25, "2026-05-01")],
    matches=[match(21, it["id"], work(25, "2026-05-01")["id"])],
    hours=[hour(16, "2026-05-01", 400), hour(17, "2026-05-20", 420)], now="2026-06-01")
it = item("hours meter reset", hours=100)
wreset = work(26, "2026-01-10")
add("28_hours_meter_reset_note", item=it, works=[wreset],
    matches=[match(22, it["id"], wreset["id"])],
    hours=[hour(18, "2026-01-05", 400), hour(19, "2026-04-01", 500),
           hour(20, "2026-04-20", 20)], now="2026-05-01")
it = item("hours baseline hours only", hours=100, base_hours=400)
add("29_hours_baseline_hours_only", item=it, now="2026-06-01")
it = item("hours no data", hours=100)
wn = work(27, "2026-02-10")
add("30_hours_needs_input_no_hour_data", item=it, works=[wn],
    matches=[match(23, it["id"], wn["id"])])

# D — combined --------------------------------------------------------------
it = item("months+hours min", months=6, hours=50)
add("31_months_hours_min_wins_months", item=it, works=[w9],
    matches=[match(24, it["id"], w9["id"])],
    hours=[hour(21, "2026-03-10", 400), hour(22, "2026-04-20", 430)], now="2026-06-01")
it = item("months+hours projected min", months=6, hours=100)
add("32_months_hours_projected_min_wins_hours", item=it, works=[w9],
    matches=[match(25, it["id"], w9["id"])],
    hours=[hour(23, "2026-01-01", 400), hour(24, "2026-03-15", 400),
           hour(25, "2026-05-15", 480)], now="2026-06-01")
it = item("months+calendar min", months=12, due_month=2)
wmc = work(28, "2026-06-01")
add("33_months_calendar_min", item=it, works=[wmc],
    matches=[match(26, it["id"], wmc["id"])], now="2026-12-01")
it = item("months + missing hour data", months=3, hours=100)
wph = work(29, "2026-04-01")
add("34_months_partial_hour_indeterminate", item=it, works=[wph],
    matches=[match(27, it["id"], wph["id"])], now="2026-05-15")
it = item("three triggers", months=24, hours=50, due_month=6)
wt3 = work(30, "2026-01-01")
add("35_three_triggers_min_wins_crossed", item=it, works=[wt3],
    matches=[match(28, it["id"], wt3["id"])],
    hours=[hour(26, "2025-12-20", 100), hour(27, "2026-04-10", 152)], now="2026-05-01")

# E — statuses / snooze / warn ----------------------------------------------
it = item("disabled", months=6, base_date="2026-01-01", enabled=False)
add("36_disabled_item", item=it)
it = item("no triggers")
add("37_needs_input_no_triggers", item=it)
it = item("snoozed", months=1, base_date="2026-04-01", snooze="2026-08-01")
add("38_snoozed_overdue_to_upcoming", item=it, now="2026-06-15")
it = item("snooze expired", months=1, base_date="2026-04-01", snooze="2026-06-01")
add("39_snooze_expired_stays_overdue", item=it, now="2026-06-15")
it = item("warn exact start", months=12, base_date="2025-06-01")
add("40_warn_window_edge_exact_start", item=it, now="2026-05-02")
it = item("warn user small upcoming", months=12, base_date="2025-06-01", warn=7)
add("41_warn_user_window_small_upcoming", item=it, now="2026-05-20")
it = item("warn user small due", months=12, base_date="2025-06-01", warn=7)
add("42_warn_user_window_small_due", item=it, now="2026-05-26")
it = item("warn 10pct caps", months=1, base_date="2026-05-01")
add("43_warn_10pct_smaller_than_warn_days", item=it, now="2026-05-29")  # window=3 -> due
it = item("warn tenth wins", months=3, base_date="2026-01-01")
add("44_warn_tenth_of_interval", item=it, now="2026-03-23")
it = item("anchor confirmed only", hours=100)
wco = work(31, "2026-01-10")
add("45_hours_anchor_uses_confirmed_only", item=it, works=[wco],
    matches=[match(29, it["id"], wco["id"])],
    hours=[hour(28, "2026-01-05", 400, confirmed=False),
           hour(29, "2026-01-06", 250), hour(30, "2026-05-01", 260)], now="2026-06-01")

def main():
    os.makedirs(OUT, exist_ok=True)
    for f in os.listdir(OUT):
        if f.endswith(".json"):
            os.remove(os.path.join(OUT, f))
    for doc in SCENARIOS:
        path = os.path.join(OUT, doc["name"] + ".json")
        with open(path, "w") as fh:
            json.dump(doc, fh, indent=1, sort_keys=False)
            fh.write("\n")
    print("wrote %d fixtures to %s" % (len(SCENARIOS), OUT))

if __name__ == "__main__":
    main()
