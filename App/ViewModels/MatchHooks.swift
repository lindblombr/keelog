import Foundation

import KeelogDomain
import KeelogPersistence
import KeelogPipelines

/// WI-013 App-side accept hooks. Every path that makes a work item or a
/// schedule item official funnels through here so the matcher pass can
/// never be forgotten by a future entry point. Matching is best-effort
/// UI enrichment: failures here must NEVER block or roll back the
/// accept the owner just tapped (matching problems surface in the
/// review cards, not as errors on the tap).
@MainActor
enum MatchHooks {
    /// A work item just entered the official history (invoice accept,
    /// manual add).
    static func afterWorkAccepted(_ work: WorkItem, _ container: AppContainer) async {
        _ = try? await Matching.onWorkItemAccepted(
            work, schedules: container.maintenance, matches: container.matches
        )
        guard await assistEnabled(container) else { return }
        let items = (try? await container.maintenance.list(vesselID: work.vesselId)) ?? []
        await runAssist(container, workItems: [work], scheduleItems: items)
    }

    /// A schedule item just became official (maintenance review accept).
    static func afterScheduleAccepted(_ item: MaintenanceItem, _ container: AppContainer) async {
        _ = try? await Matching.onScheduleAccepted(
            item, work: container.workItems, matches: container.matches
        )
        guard await assistEnabled(container) else { return }
        let rows = (try? await container.workItems.list(
            WorkItemQuery(vesselId: item.vesselId, state: .confirmed)
        )) ?? []
        await runAssist(container, workItems: rows, scheduleItems: [item])
    }

    /// Settings toggle (default OFF — the deterministic pass never
    /// needs an endpoint; assist is strictly additive suggestions).
    static func assistEnabled(_ container: AppContainer) async -> Bool {
        (try? await container.settings.bool(
            forKey: SettingsKey.matchingModelAssist.rawValue, default: false
        )) ?? false
    }

    private static func runAssist(
        _ container: AppContainer,
        workItems: [WorkItem],
        scheduleItems: [MaintenanceItem]
    ) async {
        guard let plan = await AppContainer.resolveHelper(
            settings: container.providerSettings, secrets: container.secrets,
            waits: container.waits
        ) else { return }
        // WI-014: assist calls belong on the trust screen too.
        let recorder = CallRecordingClient(
            inner: plan.client, purpose: .matching,
            helperLabel: plan.endpoint.label,
            defaultModelName: plan.endpoint.defaultModel,
            log: container.callLog
        )
        _ = try? await Matching.assistedPass(
            workItems: workItems,
            scheduleItems: scheduleItems,
            matches: container.matches,
            plan: Matching.AssistPlan(client: recorder),
            vesselName: nil
        )
    }
}
