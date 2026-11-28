import Foundation
import KeelogKeychain

// MARK: - ActivityStore (volatile troubleshooting tape)

/// Process-wide in-memory activity tape: a bounded ring of redacted lines
/// the app writes to as jobs change state and AI-helper calls finish,
/// surfaced in the Activity Log window for troubleshooting.
///
/// Deliberately VOLATILE: nothing here is ever written to SQLite, files, or
/// the Keychain (memory-only by design — the durable record of helper calls
/// stays the call-log table, which this tape does not duplicate). Every
/// message passes through `SecretRedaction` on the way in (CONTEXT rule 5),
/// so even a caller that forgets cannot put a registered secret on the tape.
///
/// Layering: lives in KeelogAI because this is the lowest lane both the
/// job runner (KeelogPipelines) and the helper-call wrapper (App) already
/// depend on, and KeelogAI's `KeelogKeychain` dependency is the sanctioned
/// SecretRedaction-only exception (WI-006 orchestrator ruling) — zero new
/// edges either way.
public actor ActivityStore {
    /// Which slice of the app produced a line. Mirrors the existing os_log
    /// category families: `jobs` (JobQueue), `provider`/`ai-helper`
    /// (helper calls), everything else `app`.
    public enum Lane: String, CaseIterable, Sendable {
        case jobs
        case helper
        case app
    }

    /// One tape line. `message` is stored already redacted.
    public struct Entry: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let at: Date
        public let lane: Lane
        public let message: String

        public init(id: UUID = UUID(), at: Date, lane: Lane, message: String) {
            self.id = id
            self.at = at
            self.lane = lane
            self.message = message
        }
    }

    /// Process-wide instance the app wires by default (the Activity Log
    /// window reads this one). Callers that need isolation — tests, or a
    /// second composition — construct their own.
    public static let shared = ActivityStore()

    /// Ring capacity: long enough to hold a full manual-learning run plus
    /// the calls around it, bounded so the tape can never grow without end.
    public static let defaultCapacity = 1_500

    private let capacity: Int
    private let redaction: SecretRedaction
    private var buffer: [Entry] = []

    /// `redaction` defaults to the process-wide registry (the same one the
    /// providers register access codes into); tests may inject a private
    /// instance for full isolation.
    public init(capacity: Int = ActivityStore.defaultCapacity, redaction: SecretRedaction = .shared) {
        precondition(capacity > 0, "ActivityStore needs a positive capacity")
        self.capacity = capacity
        self.redaction = redaction
    }

    /// Append one line, oldest-first order. The message is redacted here,
    /// unconditionally, before it lands on the tape.
    public func append(lane: Lane, message: String, at date: Date = Date()) {
        buffer.append(Entry(at: date, lane: lane, message: redaction.redact(message)))
        if buffer.count > capacity {
            buffer.removeFirst(buffer.count - capacity)
        }
    }

    /// The whole tape, oldest first.
    public func entries() -> [Entry] { buffer }

    public func clear() { buffer.removeAll() }

    /// @testable-visible wipe of the tape (tests/diagnostics only —
    /// user-facing clearing goes through `clear()` from the window).
    func reset() { buffer.removeAll() }
}
