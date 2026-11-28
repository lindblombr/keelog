import Foundation
import KeelogDomain
import KeelogPersistence
import KeelogPipelines
import Observation

/// WI-014 (design §5 Flow B): the first-run tour — welcome → "Tell us
/// about your boat" (name, year, engine quick-add chips with editable
/// names) → drop nudge. Every step is skippable, and the whole tour is
/// re-showable (Boat ▸ "Show the welcome tour again"). AC: fresh install
/// reaches a usable manual mode in ≤3 screens — Welcome, Boat, Nudge.
///
/// Headless by design: the view-model owns all state transitions and the
/// vessel/system writes, so the hosted walkthrough tests drive the exact
/// same steps the sheets do (and count them for the AC table).
@MainActor
@Observable
final class OnboardingViewModel {
    enum Step: Equatable {
        case off          // tour finished/skipped (or never started)
        case welcome      // screen 1
        case aboutBoat    // screen 2
        case dropNudge    // screen 3
    }

    /// Engine quick-add chips (FR-1) the owner toggled, with the
    /// (editable) names they will be stored under.
    struct EngineEntry: Identifiable, Equatable {
        let chip: EngineChip
        var name: String
        var id: EngineChip { chip }
    }

    private let vessels: VesselRepo
    private let systems: SystemRepo
    private let settings: SettingsRepo

    private(set) var step: Step = .off

    // "Tell us about your boat" fields (kept live so the sheet can bind).
    var boatName = ""
    var boatYearText = ""
    /// Only the *selected* chips live here, in tap order; toggling a chip
    /// adds/removes its entry (the name stays editable while selected).
    var engines: [EngineEntry] = []

    /// Set when the tour created/failed so the view can speak plainly.
    var notice: String?

    init(vessels: VesselRepo, systems: SystemRepo, settings: SettingsRepo) {
        self.vessels = vessels
        self.systems = systems
        self.settings = settings
    }

    var showingTour: Bool { step != .off }

    // MARK: - Launch / re-show

    /// At launch: a fresh install (tour never finished) opens on Welcome;
    /// anything else stays closed. Boats imported before this build exist
    /// — no reason to nag, but the tour is one menu tap away.
    func restoreIfNeeded() async {
        do {
            let done = try await settings.onboardingCompleted()
            let existing = try await vessels.list()
            step = (!done && existing.isEmpty) ? .welcome : .off
        } catch {
            step = .off
        }
    }

    /// Re-showable forever (AC): restarts the tour from Welcome.
    func showTourAgain() {
        notice = nil
        step = .welcome
    }

    // MARK: - Steps

    /// Welcome ▸ "Let's set up" — screen 2.
    func beginSetup() {
        step = .aboutBoat
    }

    /// Skip from anywhere (Welcome, Boat, or Nudge): manual mode is fully
    /// usable without a boat on file, and the drop prompt still asks
    /// "Which boat is this for?" (FR-1/FR-2) when one finally arrives.
    func skip() async {
        step = .off
        try? await settings.setOnboardingCompleted(true)
    }

    /// Boat ▸ "Create my boat" — writes vessel + systems + current-vessel
    /// in one shot, then shows the drop nudge. Returns false with a
    /// `notice` when the name is unusable.
    @discardableResult
    func createBoat() async -> Bool {
        let name = boatName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            notice = UserCopy.onboardingNameNeeded
            return false
        }
        let year = Int(boatYearText.trimmingCharacters(in: .whitespaces))
        if !boatYearText.trimmingCharacters(in: .whitespaces).isEmpty, year == nil {
            notice = UserCopy.onboardingYearNeeded
            return false
        }
        do {
            let vessel = try await vessels.insert(Vessel(name: name, year: year))
            var sort = 0
            for chip in EngineChip.allCases {
                guard let entry = engines.first(where: { $0.chip == chip }) else { continue }
                let label = entry.name.trimmingCharacters(in: .whitespaces)
                _ = try await systems.insert(SystemNode(
                    vesselId: vessel.id,
                    kind: chip.systemKind,
                    name: label.isEmpty ? chip.defaultName : label,
                    sort: sort
                ))
                sort += 1
            }
            try await settings.setCurrentVesselId(vessel.id)
            try await settings.setOnboardingCompleted(true)
            notice = nil
            step = .dropNudge
            return true
        } catch {
            notice = UserCopy.errorCopy(for: error)
            return false
        }
    }

    /// Nudge ▸ "Got it" — done; the app is interactive behind the sheet.
    func finish() async {
        step = .off
        try? await settings.setOnboardingCompleted(true)
    }

    /// Chip toggle (tapping the chip toggles inclusion; the name stays
    /// editable after deselecting — it just won't be stored).
    func toggle(_ chip: EngineChip) {
        if let index = engines.firstIndex(where: { $0.chip == chip }) {
            engines.remove(at: index)
        } else if let template = EngineChip.allCases.first(where: { $0 == chip }) {
            engines.append(EngineEntry(chip: template, name: template.defaultName))
        }
    }

    func has(_ chip: EngineChip) -> Bool {
        engines.contains { $0.chip == chip }
    }
}

/// App-shell state shared between the window, the sidebar, and the menu
/// bar (WI-014): navigation selection, the boat sheets the menus can
/// raise, and the current-boat menu snapshot.
@MainActor
@Observable
final class AppShell {
    enum BoatSheet: Identifiable, Equatable {
        case create
        case edit(UUID)
        var id: String {
            switch self {
            case .create: "create"
            case .edit(let id): id.uuidString
            }
        }
        var editingID: UUID? {
            if case .edit(let id) = self { id } else { nil }
        }
    }

    var selection: RootView.Destination? = .boats
    /// One-shot: the next visit to Review opens the maintenance tab
    /// (set by a manual row's "Review N drafts →" action; the pane
    /// clears it when it applies the request).
    var reviewOpenMaintenance = false
    var boatSheet: BoatSheet?
    /// Menu snapshot of live vessels — refreshed after every mutation.
    var menuVessels: [Vessel] = []
    var currentVesselID: UUID?
    /// One-line confirmation of a boat action (switched/archived/…),
    /// shown by the Boats pane and cleared from there.
    var notice: String?
    /// File ▸ Import Vessel Data… raises the JSON picker (RootView owns
    /// the panel; picking a file only plans — nothing is written there).
    var showImportDataPicker = false
}
