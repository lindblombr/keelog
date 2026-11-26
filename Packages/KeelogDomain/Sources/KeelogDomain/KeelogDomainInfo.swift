import Foundation

/// Scaffold placeholder (WI-001). The full domain layer lands in WI-002:
/// DDL §5 value types, Lifecycle, TaskTaxonomy, HoursResolver, Dedupe,
/// Interval/SchedulerTypes.
public enum KeelogDomainInfo: Sendable {
    public static let layerName = "KeelogDomain"
    /// Layering proof: this module imports Foundation only (CONTEXT rule 2).
    public static let allowedImports: [String] = ["Foundation"]
}
