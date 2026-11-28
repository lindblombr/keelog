import Foundation
import Testing
@testable import KeelogAI

/// Schema-builder golden output + the two shared schema contracts.
@Suite("JSONSchema builder + shared schemas")
struct JSONSchemaTests {
    // MARK: Builder golden

    @Test("builder golden output (canonical, sorted keys)")
    func builderGolden() throws {
        let node = Schema.object([
            ("name", Schema.string("Who")),
            ("age", Schema.nullable(Schema.integer("Years"))),
        ], description: "A person")
        let golden = """
        {"additionalProperties":false,"description":"A person",\
        "properties":{"age":{"description":"Years","type":["null","integer"]},\
        "name":{"description":"Who","type":"string"}},\
        "required":["age","name"],"type":"object"}
        """
        #expect(try node.canonicalString() == golden)
    }

    @Test("nullable: scalar → type union; enum → enum∪null (strict-mode clean)")
    func nullable() throws {
        #expect(try Schema.nullable(Schema.number()).canonicalString()
            == #"{"type":["null","number"]}"#)
        let enumNode = Schema.nullable(Schema.enumerated(["a", "b"]))
        #expect(try enumNode.canonicalString()
            == #"{"enum":["a","b",null],"type":["null","string"]}"#)
        // Arrays/objects also become type unions (strict-clean, no anyOf):
        let fallback = Schema.nullable(Schema.array(of: Schema.string()))
        #expect(try fallback.canonicalString()
            == #"{"items":{"type":"string"},"type":["null","array"]}"#)
    }

    @Test("array + required are emitted strictly")
    func strictPieces() throws {
        let arr = Schema.array(of: Schema.string())
        #expect(try arr.canonicalString() == #"{"items":{"type":"string"},"type":"array"}"#)
        let obj = Schema.object([("z", Schema.boolean()), ("a", Schema.boolean())])
        let value = try JSONValue.decode(try obj.canonicalString())
        #expect(value["required"] == .array(["a", "z"].map { .string($0) }))
        #expect(value["additionalProperties"] == .bool(false))
    }

    // MARK: Shared schema field-name contracts

    @Test("InvoiceExtractionSchema field names (docs/04 §5.1 gold shape)")
    func invoiceSchemaFields() {
        let root = InvoiceExtractionSchema.schema.root
        #expect(InvoiceExtractionSchema.schema.name == "invoice_extraction")
        #expect(Set(root["properties"]!.objectValue!.keys)
            == ["docClass", "header", "lines", "hours", "bookkeeping"])
        #expect(root["properties"]!["docClass"]!["enum"]
            == .array(["finalInvoice", "estimate", "deposit", "manual", "unclear"]
                .map(JSONValue.string)))
        #expect(Set(root["properties"]!["header"]!["properties"]!.objectValue!.keys)
            == ["vendor", "invoiceNo", "date", "subtotal", "tax", "total",
                "currency", "paymentStatus"])
        let line = root["properties"]!["lines"]!["items"]!
        #expect(Set(line["properties"]!.objectValue!.keys)
            == ["desc", "part", "system", "taskCode", "qty", "unitCost", "cost",
                "performedOn", "isMaintenance", "page"])
        #expect(Set(root["properties"]!["hours"]!["items"]!["properties"]!.objectValue!.keys)
            == ["system", "value", "page"])
        #expect(Set(root["properties"]!["bookkeeping"]!["items"]!["properties"]!.objectValue!.keys)
            == ["desc", "cost", "page"])
    }

    @Test("MaintenanceChunkSchema field names are verbatim arch §7")
    func maintenanceSchemaFields() {
        let root = MaintenanceChunkSchema.schema.root
        #expect(MaintenanceChunkSchema.schema.name == "maintenance_chunk")
        #expect(Set(root["properties"]!.objectValue!.keys) == ["maintenance", "parts"])
        let m = root["properties"]!["maintenance"]!["items"]!
        #expect(Set(m["properties"]!.objectValue!.keys)
            == ["title", "system", "interval", "quote", "page"])
        #expect(Set(m["properties"]!["interval"]!["properties"]!.objectValue!.keys)
            == ["months", "hours", "calendarMonth"])
        let part = root["properties"]!["parts"]!["items"]!
        // snake_case preserved for parts (arch §7 spells part_number);
        // `category` added with the shelf label (schema v5 plumbing),
        // `group` with the exploded-view section title (manual-learn.v3).
        #expect(Set(part["properties"]!.objectValue!.keys)
            == ["part_number", "name", "page", "category", "group"])
        // The group is optional in the strict-mode spelling: nullable.
        #expect(part["properties"]!["group"]!["anyOf"] != nil
            || part["properties"]!["group"]!["type"]!.arrayValue?.contains(.string("null")) == true)
    }

    @Test("VariantScopeSchema fields: multiVariant + variants")
    func variantScopeSchemaFields() {
        let root = VariantScopeSchema.schema.root
        #expect(VariantScopeSchema.schema.name == "variant_scope")
        #expect(Set(root["properties"]!.objectValue!.keys) == ["multiVariant", "variants"])
    }

    @Test("both shared schemas satisfy OpenAI strict-mode shape invariants")
    func strictModeInvariants() {
        // Every object node: additionalProperties=false and required == all
        // property names; no anyOf anywhere in either shared schema.
        func walk(_ node: JSONValue, path: String = "$") {
            if case .object(let o) = node {
                #expect(o["anyOf"] == nil, "anyOf not strict at \(path)")
                if o["type"]?.stringValue == "object", let props = o["properties"]?.objectValue {
                    #expect(o["additionalProperties"] == .bool(false), "at \(path)")
                    let required = o["required"]?.arrayValue?
                        .compactMap(\.stringValue) ?? []
                    #expect(Set(required) == Set(props.keys), "required mismatch at \(path)")
                }
                for (key, child) in o { walk(child, path: "\(path).\(key)") }
            } else if case .array(let items) = node {
                for (index, child) in items.enumerated() {
                    walk(child, path: "\(path)[\(index)]")
                }
            }
        }
        walk(InvoiceExtractionSchema.schema.root)
        walk(MaintenanceChunkSchema.schema.root)
        walk(VariantScopeSchema.schema.root)
    }
}
