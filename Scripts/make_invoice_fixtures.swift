#!/usr/bin/env swift
// WI-008 fixture generator — synthetic invoice documents under
// Eval/Fixtures/invoices/. Dev-time tooling only (imports AppKit for the
// scanned-page bitmap; the shipped app never imports it). Documents are
// synthetic in the spirit of the prototype's vendors (docs/04 §2), never
// redacted-real files.
//
// Run:  swift Scripts/make_invoice_fixtures.swift [outDir]
//
// Six scenarios:
//   coastal_wave_9282.pdf      two-page QuickBooks text PDF, BALANCE DUE $0.00 (paid),
//                              12 maintenance lines (port/stbd/genset/hull/electrical),
//                              3 bookkeeping lines, 2 hour meters, Σlines+bookkeeping=subtotal
//   southeastern_ro_5412.pdf   five-page DocuSign-style RO, unit records with
//                              "Odom/Hrs In" / "GENSET HRS" readings
//   estimate_coastal_wave_4471.pdf   estimate with Accepted By block, rows DON'T sum
//   deposit_only_4471.pdf      single "Deposit against estimate #4471" row
//   multi_system_mix_771.pdf   one invoice, port+stbd+genset+hull+electrical lines,
//                              Σ(lines+bookkeeping) ≠ subtotal by $18.50 (yellow-flag case)
//   scanned_harbor_point_2091.png    image-only invoice page (no text layer possible);
//   scanned_harbor_point_2091.pdf    same page wrapped in a 1-page PDF (provider-PDF routing)

import AppKit
import CoreGraphics
import Foundation
import PDFKit

let fm = FileManager.default
let repoRoot = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : fm.currentDirectoryPath, isDirectory: true)
    .appendingPathComponent("Eval/Fixtures/invoices", isDirectory: true)
try fm.createDirectory(at: repoRoot, withIntermediateDirectories: true)

// MARK: - Text PDF helper (vector text drawn into a CGContext PDF sink =
// a real PDFKit text layer for the L1 path)

func drawInvoiceLines(_ ctx: CGContext, lines: [String], pageSize: NSSize, fontSize: CGFloat) {
    let previous = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    var y = pageSize.height - 56.0
    for line in lines {
        let bold = line.hasPrefix("#")
        let text = bold ? String(line.dropFirst()) : line
        let attrs: [NSAttributedString.Key: Any] = [
            .font: bold ? NSFont.boldSystemFont(ofSize: fontSize + 2) : NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor.black,
        ]
        NSAttributedString(string: text, attributes: attrs).draw(at: NSPoint(x: 52, y: y))
        y -= bold ? 22.0 : 15.0
    }
    NSGraphicsContext.current = previous
}

func makePDFCoreGraphics(name: String, pages: [[String]], pageSize: NSSize = NSSize(width: 612, height: 792)) {
    let url = repoRoot.appendingPathComponent(name)
    guard let consumer = CGDataConsumer(url: url as CFURL) else { fatalError("consumer \(name)") }
    var box = CGRect(origin: .zero, size: pageSize)
    guard let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { fatalError("ctx \(name)") }
    for lines in pages {
        ctx.beginPage(mediaBox: &box)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(box)
        drawInvoiceLines(ctx, lines: lines, pageSize: pageSize, fontSize: 10)
        ctx.endPage()
    }
    ctx.closePDF()
    // Sanity: text layer must be extractable.
    guard let pdf = PDFDocument(url: url) else { fatalError("unreadable \(name)") }
    let chars = (0..<pdf.pageCount).reduce(0) { $0 + (pdf.page(at: $1)?.string ?? "").count }
    print("  \(name): \(pdf.pageCount) page(s), \(chars) text-layer chars")
}

let coastalLinesPage1 = [
    "#COASTAL WAVE MARINE        QuickBooks",
    "INVOICE            9282",
    "Invoice date       04/08/2026",
    "Bill to: B. Blom   Vessel: 2007 Sea Ray 280",
    "",
    "#Item / Description                          Qty   Unit      Amount",
    "ENGINE OIL CHANGE - PORT (VOLVO PENTA 5.7)   1     189.50    189.50",
    "OIL FILTER - PORT             875365         1     38.25     38.25",
    "ENGINE OIL CHANGE - STARBOARD (VOLVO PENTA)  1     189.50    189.50",
    "OIL FILTER - STARBOARD        875365         1     38.25     38.25",
    "RAW WATER IMPELLER - PORT     18-6391        1     96.00     96.00",
    "RAW WATER IMPELLER - STBD     18-6391        1     96.00     96.00",
]
let coastalLinesPage2 = [
    "EXHAUST MANIFOLD AND ELBOW - PORT            1     214.00    214.00",
    "ZINC ANODE SET - HULL                        2     27.00     54.00",
    "TRANSDUCER REINSTALL - PORT                  1     74.50     74.50",
    "SHIFT CABLE ADJUSTER - STARBOARD             1     122.75    122.75",
    "BILGE PUMP TEST AND CLEAN                    1     85.00     85.00",
    "COOLANT HOSE - GENSET                        1     77.66     77.66",
    "SERVICE CALL                                           45.00     45.00",
    "SHOP SUPPLIES                                            32.00     32.00",
    "CONVENIENCE FEE                                            0.00",
    "",
    "SUBTOTAL                                                     1,352.41",
    "TAX (5.3%)                                                     71.58",
    "TOTAL                                                        1,423.99",
    "BALANCE DUE                                                  $0.00",
    "PAID 04/22/2026",
    "",
    "Unit note: PORT ENGINE Odom/Hrs In 412.3   Odom/Hrs Out 413.9",
    "Unit note: GENSET HRS 431.7",
]

let southeasternPages: [[String]] = [
    [
        "#SOUTHEASTERN MARINE SERVICES - REPAIR ORDER",
        "RO DMS-5412          Date: 05/19/2026",
        "Customer: B. Blom    Vessel: 2007 Sea Ray 280",
        "Agreement #60421     Signed electronically: /s/ B. Blom",
        "DocuSign ENVELOPE ID aa1b-c2d3",
    ],
    [
        "#UNIT RECORD - 5.7GI-A S/N BB0xxxxx PORT",
        "Odom/Hrs In    431.2",
        "Odom/Hrs Out   433.9",
        "Service: replace raw water pump, inspect elbows",
    ],
    [
        "#UNIT RECORD - ONAN 4.0 CUD GENSET",
        "GENSET HRS     388.4",
        "GENSET HRS OUT 389.6",
        "Service: oil and filter, load test",
    ],
    [
        "#LABOR AND PARTS",
        "RAW WATER PUMP - PORT       82-8262      1    189.00    189.00",
        "ELBOW INSPECTION - PORT                 2.0   110.00    220.00",
        "GENSET OIL AND FILTER                   1     121.50    121.50",
        "SHAFT BEARING CHECK - STBD              1      96.00     96.00",
        "HULL ANODE REPLACEMENT                  3      19.00     57.00",
        "SHOP SUPPLIES                                     26.00     26.00",
    ],
    [
        "#TOTALS",
        "SUBTOTAL                                                       709.50",
        "TAX                                                              37.60",
        "TOTAL                                                          747.10",
        "BALANCE DUE                                                    747.10",
        "Payment status: UNPAID net 30",
    ],
]

let estimatePages = [
    [
        "#ESTIMATE - COASTAL WAVE MARINE       QuickBooks",
        "ESTIMATE #4471       Date: 06/02/2026",
        "Prepared for: B. Blom   Vessel: 2007 Sea Ray 280",
        "",
        "#Item / Description                                   Amount",
        "REPLACE PORT EXHAUST ELBOW                           540.00",
        "REPLACE STBD EXHAUST ELBOW                           540.00",
        "SHOP SUPPLIES                                         45.00",
        "",
        "ESTIMATED TOTAL                                     1,105.00",
        "(rows above do not equal this total - estimate)",
        "",
        "Accepted By: ______________________    Date: __________",
        "Signature authorizes work to proceed.",
    ],
]

let depositPages = [
    [
        "#DEPOSIT RECEIPT - COASTAL WAVE MARINE   QuickBooks",
        "Receipt R-2214        Date: 06/03/2026",
        "Customer: B. Blom",
        "",
        "Deposit against estimate #4471                          500.00",
        "",
        "TOTAL COLLECTED                                          500.00",
        "PAID by card 06/03/2026",
    ],
]

let multiSystemPages = [
    [
        "#CHESAPEAKE BOATWORKS",
        "INVOICE 771            Date: 07/11/2026",
        "Customer: B. Blom      Vessel: 2007 Sea Ray 280",
        "",
        "#Item / Description                                   Amount",
        "THERMOSTAT AND HOSE - PORT                           142.25",
        "WATER SEPARATOR - STBD                               118.00",
        "GENSET COOLANT FLUSH                                  96.50",
        "THROUGH-HULL INSPECTION - HULL                       210.00",
        "BONDING WIRE REPAIR - HULL                            74.75",
        "NAV LIGHT REWIRE - ELECTRICAL                        132.00",
        "MARINA FEE                                              60.00",
        "FUEL                                                   45.00",
        "",
        "SUBTOTAL                                               897.00",
        "TOTAL                                                    897.00",
        "BALANCE DUE $897.00",
    ],
]

let scannedLines = [
    "#HARBOR POINT MARINA",
    "INVOICE 2091     DATE 08/01/2026",
    "DOCK 12 SLIP 4    2007 SEA RAY 280",
    "PUMP-OUT AND HULL RINSE                185.00",
    "CLEAN AND INSPECT THROUGH-HULLS        240.00",
    "REPLACE CUTLASS BEARING                187.50",
    "TOTAL                                  612.50",
    "THANK YOU",
]

print("Writing fixtures to \(repoRoot.path)")

// Coastal Wave — the Flow A invoice. Σ(12 maintenance)=1275.41, bookkeeping
// SERVICE CALL 45 + SHOP SUPPLIES 32 + CONVENIENCE FEE 0 = 77.00 (matches
// subtotal-minus-lines), subtotal 1352.41, tax 71.58, total 1423.99,
// BALANCE DUE $0.00 → paid.
makePDFCoreGraphics(name: "coastal_wave_9282.pdf",
                    pages: [coastalLinesPage1, coastalLinesPage2])
makePDFCoreGraphics(name: "southeastern_ro_5412.pdf", pages: southeasternPages)
makePDFCoreGraphics(name: "estimate_coastal_wave_4471.pdf", pages: estimatePages)
makePDFCoreGraphics(name: "deposit_only_4471.pdf", pages: depositPages)
// Σ(all printed items)=878.50 vs subtotal 897.00 → $18.50 unexplained gap
// (yellow-flag fixture). Σ(maintenance lines) = 773.50, bookkeeping 105.00.
makePDFCoreGraphics(name: "multi_system_mix_771.pdf", pages: multiSystemPages)

// Scanned page: rasterize the text into a bitmap (no text layer possible),
// save as PNG and wrap into a 1-page image-only PDF.
let pageSize = NSSize(width: 1650, height: 2200) // 11x14in-ish @150dpi
let image = NSImage(size: pageSize)
image.lockFocus()
NSColor.white.setFill()
NSRect(origin: .zero, size: pageSize).fill()
var y = pageSize.height - 120.0
for line in scannedLines {
    let bold = line.hasPrefix("#")
    let text = bold ? String(line.dropFirst()) : line
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: bold ? 44 : 34, weight: bold ? .bold : .regular),
        .foregroundColor: NSColor.black,
    ]
    NSAttributedString(string: text, attributes: attrs).draw(at: NSPoint(x: 90, y: y))
    y -= bold ? 90.0 : 74.0
}
image.unlockFocus()
guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]),
      let cg = rep.cgImage else { fatalError("scanned bitmap failed") }
try png.write(to: repoRoot.appendingPathComponent("scanned_harbor_point_2091.png"))
print("  scanned_harbor_point_2091.png: \(png.count) bytes")

let pdfURL = repoRoot.appendingPathComponent("scanned_harbor_point_2091.pdf")
guard let consumer = CGDataConsumer(url: pdfURL as CFURL) else { fatalError("consumer") }
var box = CGRect(origin: .zero, size: NSSize(width: 612, height: 816))
guard let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { fatalError("ctx") }
ctx.beginPage(mediaBox: &box)
ctx.setFillColor(NSColor.white.cgColor)
ctx.fill(box)
ctx.interpolationQuality = .high
ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 612, height: 816)) // picture only, no text
ctx.endPage()
ctx.closePDF()
if let pdf = PDFDocument(url: pdfURL) {
    let chars = (0..<pdf.pageCount).reduce(0) { $0 + (pdf.page(at: $1)?.string ?? "").count }
    print("  scanned_harbor_point_2091.pdf: \(pdf.pageCount) page(s), \(chars) text-layer chars (expect 0)")
}
print("done.")
