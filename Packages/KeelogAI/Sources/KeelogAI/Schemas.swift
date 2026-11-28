import Foundation

/// Shared structured-output schemas (arch §6: "Schema shared, defined once in
/// `KeelogAI/Schemas`"). Field names are wire contracts — pipelines, prompts,
/// and the docs/04 §5.1 gold annotations build against them. Shape notes for
/// dependent cards live in `docs/03-work-items/contract_notes` records; the
/// authoritative summaries are the doc comments below.

/// Invoice extraction payload (arch §6 sequence; docs/04 §5.1 gold shape).
///
/// `docClass` uses the `documents.doc_class` vocabulary
/// (`finalInvoice|estimate|deposit|manual|unclear`); `header.*` maps to the
/// `invoices` columns; each `lines[]` entry maps to a `work_items` draft
/// (`desc`→description, `part`→part_number, `cost`→line_cost,
/// `isMaintenance`→is_maintenance) — `performedOn` is additive over the
/// §5.1 gold shape because `work_items.performed_on` is NOT NULL;
/// `hours[]` maps to `hour_entries` (always inserted unconfirmed);
/// `bookkeeping[]` captures non-maintenance lines for the L6 exclusion check.
public enum InvoiceExtractionSchema {
    public static let schema = JSONSchema(
        name: "invoice_extraction",
        description: "Invoice header, work lines, hour meter readings, and bookkeeping-only lines",
        root: Schema.object([
            ("docClass", Schema.enumerated(
                ["finalInvoice", "estimate", "deposit", "manual", "unclear"],
                "What this document actually is")),
            ("header", Schema.object([
                ("vendor", Schema.nullable(Schema.string("Vendor/business name"))),
                ("invoiceNo", Schema.nullable(Schema.string("Invoice number as printed"))),
                ("date", Schema.nullable(Schema.string("Invoice date, YYYY-MM-DD"))),
                ("subtotal", Schema.nullable(Schema.number("Declared subtotal"))),
                ("tax", Schema.nullable(Schema.number("Declared tax"))),
                ("total", Schema.nullable(Schema.number("Declared total"))),
                ("currency", Schema.nullable(Schema.string("ISO 4217 code, e.g. USD"))),
                ("paymentStatus", Schema.nullable(Schema.enumerated(
                    ["paid", "unpaid", "unknown"], "Payment status if stated"))),
            ], description: "Header facts")),
            ("lines", Schema.array(of: Schema.object([
                ("desc", Schema.string("Line description as printed")),
                ("part", Schema.nullable(Schema.string("Part number if present"))),
                ("system", Schema.nullable(Schema.enumerated(
                    ["engine", "genset", "drivetrain", "hull", "electrical",
                     "fuel", "steering", "safety", "other"],
                    "Vessel system this line belongs to"))),
                ("taskCode", Schema.nullable(Schema.string("Existing task code, or proposed new code"))),
                ("qty", Schema.nullable(Schema.number("Quantity"))),
                ("unitCost", Schema.nullable(Schema.number("Unit cost"))),
                ("cost", Schema.nullable(Schema.number("Line cost as printed"))),
                ("performedOn", Schema.nullable(Schema.string("Work performed on, YYYY-MM-DD"))),
                ("isMaintenance", Schema.boolean("True if this line is vessel maintenance")),
                ("page", Schema.nullable(Schema.integer("1-based page the line was read from"))),
            ]), "Every billable line, none omitted")),
            ("hours", Schema.array(of: Schema.object([
                ("system", Schema.string("System the meter belongs to")),
                ("value", Schema.number("Hour-meter reading")),
                ("page", Schema.integer("1-based page the reading was found on")),
            ]), "Hour-meter readings found on the document")),
            ("bookkeeping", Schema.array(of: Schema.object([
                ("desc", Schema.string("Non-maintenance line description")),
                ("cost", Schema.nullable(Schema.number("Line cost"))),
                ("page", Schema.nullable(Schema.integer("1-based page"))),
            ]), "Lines that are not vessel maintenance (fees, deposits, admin)")),
        ])
    )
}

/// Per-chunk manual-learning payload — field names are verbatim from
/// architecture §7 step 3, plus `category` on parts (schema v5 shelf
/// label; nullable so replies from before the bump still decode):
/// `{maintenance:[{title, system, interval{months?,hours?,calendarMonth?},
/// quote, page}], parts:[{part_number,name,category?,page}]}` (optionality
/// expressed as strict-mode nullable unions).
public enum MaintenanceChunkSchema {
    public static let schema = JSONSchema(
        name: "maintenance_chunk",
        description: "Maintenance intervals and parts found in one manual chunk",
        root: Schema.object([
            ("maintenance", Schema.array(of: Schema.object([
                ("title", Schema.string("Short name of the maintenance task")),
                ("system", Schema.string("Vessel system, e.g. 'port engine'")),
                ("interval", Schema.object([
                    ("months", Schema.nullable(Schema.integer("Interval in months"))),
                    ("hours", Schema.nullable(Schema.number("Interval in engine hours"))),
                    ("calendarMonth", Schema.nullable(
                        Schema.integer("Calendar trigger month, 1-12"))),
                ], description: "Any stated interval trigger; nulls where unstated")),
                ("quote", Schema.string("Verbatim sentence the interval came from")),
                ("page", Schema.integer("1-based page of the quote")),
            ]), "Every schedule statement found in this chunk")),
            ("parts", Schema.array(of: Schema.object([
                ("part_number", Schema.string("Part number as printed")),
                ("name", Schema.string("Part name/description")),
                ("category", Schema.nullable(Schema.string(
                    "Short plain shelf label, e.g. 'Engine', 'Safety'"))),
                ("group", Schema.nullable(Schema.string(
                    "Exploded-view group/section title this part was listed under, as printed"))),
                ("page", Schema.integer("1-based page")),
            ]), "Parts referenced by the manual")),
        ])
    )
}

/// Manual variant-scope check (the quick preliminary the Learn sheet runs
/// before learning starts): does this one document cover several distinct
/// products (engines, drives, boats) rather than exactly the reader's?
/// `{multiVariant, variants:[string]}`. Names are camelCase here on
/// purpose — this payload never joins an on-disk or wire contract; it is
/// read once, answered by the owner, and the CHOICE lives in
/// `documents.variant_scope`.
public enum VariantScopeSchema {
    public static let schema = JSONSchema(
        name: "variant_scope",
        description: "Whether one manual covers several distinct products, and which ones",
        root: Schema.object([
            ("multiVariant", Schema.boolean(
                "True only when the document covers more than one specific product")),
            ("variants", Schema.array(of: Schema.string(
                "Plain short name of one product the document covers, as printed"),
             "Every distinct product covered; empty when there is exactly one")),
        ])
    )
}

/// Web schedule-lookup payload (arch §7 step 5, FR-6 opt-in path): one
/// suggested trigger set for an item the manual left open, with the web
/// provenance the review queue must show. `url` + `sourceName` are the
/// plain-language trail ("always shows you where it found something");
/// `note` is the one-line plain explanation the card asks for, never a
/// bare number without a source.
public enum ScheduleSuggestionSchema {
    public static let schema = JSONSchema(
        name: "schedule_suggestion",
        description: "A maintenance interval found on the web for one item, with its source",
        root: Schema.object([
            ("interval", Schema.object([
                ("months", Schema.nullable(Schema.integer("Interval in months"))),
                ("hours", Schema.nullable(Schema.number("Interval in engine hours"))),
                ("calendarMonth", Schema.nullable(
                    Schema.integer("Calendar trigger month, 1-12"))),
            ], description: "Stated trigger set; nulls where unstated")),
            ("url", Schema.nullable(Schema.string("Page the interval was read from"))),
            ("sourceName", Schema.nullable(Schema.string(
                "Plain name of the site or publisher, e.g. 'manufacturer service bulletins'"))),
            ("note", Schema.nullable(Schema.string(
                "One plain sentence saying what the source says"))),
        ])
    )
}

/// WI-013 model-assist batch verdicts (arch §9, opt-in path): for each
/// judged work↔schedule pair, a probability the two are the SAME job.
/// NOTE the deliberate absence of any "confirmed" field — model output
/// is a *suggestion score* by construction; confirmation lives in
/// KeelogDomain's tap/3-of-3 doors only.
public enum MatchSuggestSchema {
    public static let schema = JSONSchema(
        name: "match_suggest",
        description: "Which logged work lines are past occurrences of which schedule items",
        root: Schema.object([
            ("matches", Schema.array(of: Schema.object([
                ("workItemId", Schema.string("workItemId of the judged log line")),
                ("maintenanceItemId", Schema.string("maintenanceItemId of the judged schedule item")),
                ("match", Schema.number("Probability 0.0-1.0 the two are the same job")),
                ("why", Schema.nullable(Schema.string(
                    "One plain sentence explaining the judgment"))),
            ]), "Judged pairs (only those supplied in the request)")),
        ])
    )
}

/// Curated web offers for one exact part (schema v6 wave, App Parts
/// pane "Find Offers Online…"): `{offers:[{retailer,title,price?,
/// availability?,url?}]}`. `retailer` + `title` are the required spine
/// (an offer you cannot name or attribute is no offer); price and
/// availability are free text **as the page prints them** — never
/// parsed numbers, because the App shows them with a "Keelog can't
/// verify" stamp, not as bookkeeping. `url` is the honest trail back to
/// the listing. An empty list is a valid, expected answer.
public enum PartOffersSchema {
    public static let schema = JSONSchema(
        name: "part_offers",
        description: "Current retail offers seen on the web for one exact boat part",
        root: Schema.object([
            ("offers", Schema.array(of: Schema.object([
                ("retailer", Schema.string("Shop or seller name, plainly")),
                ("title", Schema.string("Product listing title as the page prints it")),
                ("price", Schema.nullable(Schema.string(
                    "Price exactly as printed, e.g. \"$34.99\"; null when unstated"))),
                ("availability", Schema.nullable(Schema.string(
                    "Stock wording as printed, e.g. \"In stock\"; null when unstated"))),
                ("url", Schema.nullable(Schema.string(
                    "Page the offer was read from; null when the page gave none"))),
            ]), "Offers actually found; empty when the search turned up none")),
        ])
    )
}

/// Plain-language part description (schema v6 wave, low-priority
/// `partEnrich` job): `{notes}`. One owner's-manual-style paragraph —
/// what the part is, where it usually lives, how it's typically
/// serviced, one tip. The job writes the answer ONLY to
/// `parts_index.notes_draft` (suggested, never adopted).
public enum PartEnrichSchema {
    public static let schema = JSONSchema(
        name: "part_enrich",
        description: "One short plain-language description of a boat part for its owner",
        root: Schema.object([
            ("notes", Schema.string(
                "A few short plain sentences: what this part is, where it usually "
                + "lives on a boat like this one, how it is typically replaced or "
                + "serviced, and one maintenance tip")),
        ])
    )
}
