#!/usr/bin/env swift
// WI-015 — synthetic 40-page manual fixture + gold checklist (docs/04 §5.2,
// WI-015 §Deliverables). Deterministic single source of truth: the printed
// schedule sentences and the gold JSON are emitted from the SAME literals,
// so the §5.2 quote-on-page hard gate is checked against what the document
// actually says. Rerun after edits:  swift Packages/KeelogEvalKit/scripts/make_manual_fixture.swift
//
// Layout contract: page 1 cover, page 2 TOC, pages 3–40 content. Six
// schedule statements (five with intervals, one deliberately interval-less
// that must NOT be scheduled), at the pages recorded in the gold.
import AppKit
import Foundation

let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    .appendingPathComponent("Eval/Fixtures/manuals", isDirectory: true)
let pdfURL = repoRoot.appendingPathComponent("sea_ray_280_manual.pdf")
let goldURL = repoRoot
    .appendingPathComponent("gold", isDirectory: true)
    .appendingPathComponent("sea_ray_280_manual.gold.json")

struct Sched {
    let id: String
    let section: String
    let title: String
    let system: String
    let kind: String?       // nil = interval-less item
    let value: Double?
    let monthsFallback: Double?
    let page: Int
    let quote: String
    let expectScheduled: Bool
}

let statements: [Sched] = [
    .init(id: "oil", section: "ENGINE - LUBRICATION", title: "Engine oil and filter",
          system: "engine", kind: "hours", value: 100, monthsFallback: 12, page: 6,
          quote: "Change the engine oil and filter every 100 operating hours or annually, whichever occurs first.",
          expectScheduled: true),
    .init(id: "impeller", section: "ENGINE - COOLING", title: "Raw-water pump impeller",
          system: "engine", kind: "months", value: 24, monthsFallback: nil, page: 9,
          quote: "Replace the raw-water pump impeller every two years.",
          expectScheduled: true),
    .init(id: "anode", section: "GENERATOR - MAINTENANCE", title: "Genset zinc anode",
          system: "genset", kind: "hours", value: 250, monthsFallback: nil, page: 14,
          quote: "Replace the generator zinc anode every 250 operating hours.",
          expectScheduled: true),
    .init(id: "gearcase", section: "TRANSMISSION - FLUID", title: "Transmission fluid and filter",
          system: "drivetrain", kind: "hours", value: 3000, monthsFallback: nil, page: 19,
          quote: "Change the transmission fluid and filter at or above 3000 operating hours.",
          expectScheduled: true),
    .init(id: "cutless", section: "HULL - CUTLESS BEARING", title: "Cutless bearing fittings",
          system: "drivetrain", kind: "months", value: 6, monthsFallback: nil, page: 24,
          quote: "Inspect and grease the cutless bearing fittings semiannually.",
          expectScheduled: true),
    .init(id: "float", section: "SAFETY - BILGE", title: "Bilge float switch",
          system: "electrical", kind: nil, value: nil, monthsFallback: nil, page: 28,
          quote: "The bilge pump float switch should be tested periodically by the owner.",
          expectScheduled: false),
]

let tocEntries: [(String, Int)] = [
    ("ENGINE - LUBRICATION", 6), ("ENGINE - COOLING", 9),
    ("GENERATOR - MAINTENANCE", 14), ("TRANSMISSION - FLUID", 19),
    ("HULL - CUTLESS BEARING", 24), ("SAFETY - BILGE", 28),
    ("WARRANTY APPENDIX", 32), ("WINTERIZATION", 34),
]

let filler = [
    "The sample vessel is a synthetic fixture; all names, numbers and procedures here are fictional.",
    "Consult the warranty appendix before performing any procedure listed in this chapter.",
    "Use only replacement parts listed in the parts index; unlisted parts void the sample warranty.",
    "Rinse the work area with fresh water after each procedure and log the service interval applied.",
    "If a reading in this manual conflicts with the class rules for the sample vessel, stop and ask the dealer.",
]

func draw(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, bold: Bool = false) {
    let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,
    ]
    (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attrs)
}

try FileManager.default.createDirectory(
    at: goldURL.deletingLastPathComponent(), withIntermediateDirectories: true)

guard let ctx = CGContext(pdfURL as CFURL, mediaBox: nil, nil) else {
    fatalError("cannot open \(pdfURL.path)")
}
var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
let sectionByPage = Dictionary(uniqueKeysWithValues: statements.map { ($0.page, $0.section) })
    .merging([32: "WARRANTY APPENDIX", 34: "WINTERIZATION"]) { a, _ in a }

for page in 1...40 {
    ctx.beginPage(mediaBox: &mediaBox)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

    var y: CGFloat = mediaBox.height - 72
    switch page {
    case 1:
        draw("OWNER'S MANUAL", x: 72, y: y, size: 28, bold: true)
        y -= 40
        draw("SAMPLE SERIES 280 - SYNTHETIC FIXTURE (WI-015)", x: 72, y: y, size: 14, bold: true)
        y -= 28
        draw("This document is fabricated for eval purposes only.", x: 72, y: y, size: 11)
    case 2:
        draw("TABLE OF CONTENTS", x: 72, y: y, size: 16, bold: true)
        y -= 30
        for (title, target) in tocEntries {
            draw(title, x: 72, y: y, size: 11)
            draw("\(target)", x: 500, y: y, size: 11)
            y -= 20
        }
    default:
        if let section = sectionByPage[page] {
            draw(section, x: 72, y: y, size: 14, bold: true)
            y -= 26
            if let schedule = statements.first(where: { $0.page == page }) {
                draw("MAINTENANCE SCHEDULE:", x: 72, y: y, size: 11, bold: true)
                y -= 20
                draw(schedule.quote, x: 72, y: y, size: 11)
                y -= 26
            }
            draw("Paragraph 1.", x: 72, y: y, size: 10)
            y -= 16
        }
        for k in 0..<10 {
            draw(filler[(page + k) % filler.count], x: 72, y: y, size: 10)
            y -= 16
        }
        draw("Page \(page) - Sample Series 280 Owner's Manual", x: 72, y: 40, size: 9)
    }

    NSGraphicsContext.restoreGraphicsState()
    ctx.endPage()
}
ctx.closePDF()

// Gold checklist (ManualGold schema, docs/04 §5.2). Hand-assembled JSON so
// key order is stable and the file doubles as human-readable documentation.
var gold = "{\n"
gold += "  \"fixture\": \"sea_ray_280_manual\",\n"
gold += "  \"document\": \"sea_ray_280_manual.pdf\",\n"
gold += "  \"pageCount\": 40,\n"
gold += "  \"toc\": [\n"
gold += tocEntries.map { "    { \"title\": \"\($0.0)\", \"page\": \($0.1) }" }.joined(separator: ",\n")
gold += "\n  ],\n  \"statements\": [\n"
for statement in statements {
    let interval: String
    if let kind = statement.kind {
        let fallback = statement.monthsFallback.map { String(format: "%.1f", $0) } ?? "null"
        interval = "{ \"kind\": \"\(kind)\", \"value\": \(String(format: "%.1f", statement.value!)), \"monthsFallback\": \(fallback) }"
    } else {
        interval = "null"
    }
    gold += "    {\n"
    gold += "      \"id\": \"\(statement.id)\",\n"
    gold += "      \"title\": \"\(statement.title)\",\n"
    gold += "      \"system\": \"\(statement.system)\",\n"
    gold += "      \"interval\": \(interval),\n"
    gold += "      \"page\": \(statement.page),\n"
    gold += "      \"quote\": \"\(statement.quote)\",\n"
    gold += "      \"expectScheduled\": \(statement.expectScheduled)\n"
    gold += "    }"
    gold += statement.id == statements.last!.id ? "\n" : ",\n"
}
gold += "  ]\n}\n"
try gold.write(to: goldURL, atomically: true, encoding: .utf8)

print("wrote \(pdfURL.path)")
print("wrote \(goldURL.path)")
