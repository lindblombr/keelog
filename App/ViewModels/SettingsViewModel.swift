import Foundation
import KeelogDomain
import KeelogPersistence
import Observation

/// Settings stub for WI-007's scope: the FR-1 prompt toggle + default boat
/// picker. The AI-helper setup screen lands with a later card; the Jobs
/// panel is live today.
@MainActor
@Observable
final class SettingsViewModel {
    private let settings: SettingsRepo
    private let vesselRepo: VesselRepo

    var askEveryImport = true
    var vessels: [Vessel] = []
    var currentVesselId: UUID?

    init(settings: SettingsRepo, vessels: VesselRepo) {
        self.settings = settings
        self.vesselRepo = vessels
    }

    func load() async {
        do {
            askEveryImport = try await settings.askEveryImport()
            vessels = try await vesselRepo.list()
            currentVesselId = try await settings.currentVesselId()
        } catch {
            vessels = []
            currentVesselId = nil
        }
    }

    func setAskEveryImport(_ value: Bool) async {
        askEveryImport = value
        try? await settings.setAskEveryImport(value)
    }

    func setCurrentVessel(_ id: UUID?) async {
        currentVesselId = id
        try? await settings.setCurrentVesselId(id)
    }
}
