import Foundation
import Testing

@testable import Keelog
import KeelogDomain
import KeelogKeychain
import KeelogPersistence
import KeelogPipelines

/// WI-014 hosted: the first-run tour (headless VM — every step of the
/// sheets runs through the same view-model the views call). Covers the
/// AC-1 walkthrough (fresh install → first vessel → usable manual mode in
/// ≤3 screens), skipping, re-showing, editable engine names, and the
/// repo-level vessel-management round trip behind the Boats pane.
@Suite("WI-014 onboarding + vessel management (hosted)")
struct OnboardingWalkthroughTests {
    private struct Tour {
        var db: SQLDB
        var vessels: VesselRepo
        var systems: SystemRepo
        var settings: SettingsRepo
        var vm: OnboardingViewModel
    }

    @MainActor
    private static func makeTour() async throws -> Tour {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let vessels = VesselRepo(db: db)
        let systems = SystemRepo(db: db)
        let settings = SettingsRepo(db: db)
        return Tour(
            db: db, vessels: vessels, systems: systems, settings: settings,
            vm: OnboardingViewModel(vessels: vessels, systems: systems, settings: settings)
        )
    }

    /// AC-1: fresh install → first vessel + manual mode in ≤3 screens.
    /// The printed table is the step-count evidence for the card report.
    @MainActor
    @Test("walkthrough: welcome → boat → nudge = 3 screens; vessel + systems + current land")
    func happyPathWalkthrough() async throws {
        let t = try await Self.makeTour()
        var table: [(screen: Int, action: String, stateAfter: String)] = []

        await t.vm.restoreIfNeeded()
        #expect(t.vm.step == .welcome)                 // screen 1
        table.append((1, "App opens on “Welcome to Keelog”", "step = welcome"))

        t.vm.beginSetup()
        #expect(t.vm.step == .aboutBoat)               // screen 2
        table.append((2, "Tap “Tell us about your boat”", "step = aboutBoat"))

        t.vm.boatName = "Dawn Treader"
        t.vm.boatYearText = "2007"
        t.vm.toggle(.port)
        t.vm.toggle(.genset)
        if let i = t.vm.engines.firstIndex(where: { $0.chip == .port }) {
            t.vm.engines[i].name = "Port — Volvo Penta 5.7"
        }
        let created = await t.vm.createBoat()
        #expect(created)
        #expect(t.vm.step == .dropNudge)               // screen 3
        table.append((3, "Fill name + year, tap 2 chips, “Create my boat”", "step = dropNudge"))

        await t.vm.finish()
        #expect(t.vm.step == .off)
        table.append((3, "Tap “Got it — take me in”", "tour closed — app usable"))

        // Everything the tour promised is on disk.
        let vessels = try await t.vessels.list()
        #expect(vessels.count == 1)
        let vessel = try #require(vessels.first)
        #expect(vessel.name == "Dawn Treader")
        #expect(vessel.year == 2007)
        let systems = try await t.systems.list(vesselID: vessel.id)
        #expect(systems.map(\.name) == ["Port — Volvo Penta 5.7", "Generator"])
        #expect(systems.map(\.kind) == [.engine, .genset])
        #expect(try await t.settings.currentVesselId() == vessel.id)
        #expect(try await t.settings.onboardingCompleted())
        // Manual mode is live: no provider was configured anywhere.
        #expect(try await ProviderSettingsService(db: t.db, secrets: InMemorySecretStore())
            .list().isEmpty)

        print("AC-1 walkthrough (fresh install → usable manual mode):")
        for row in table {
            print("  screen \(row.screen) | \(row.action) | \(row.stateAfter)")
        }
        print("  total screens: \(table.map(\.screen).max() ?? 0) (AC: ≤3)")
    }

    @MainActor
    @Test("skippable everywhere; a skipped tour never auto-reopens")
    func skipPaths() async throws {
        // Skip at Welcome: no vessel required, manual mode still usable.
        let t = try await Self.makeTour()
        await t.vm.restoreIfNeeded()
        await t.vm.skip()
        #expect(t.vm.step == .off)
        #expect(try await t.vessels.list().isEmpty)
        #expect(try await t.settings.onboardingCompleted())

        // Relaunch: the tour does NOT nag again…
        let t2 = OnboardingViewModel(vessels: t.vessels, systems: t.systems, settings: t.settings)
        await t2.restoreIfNeeded()
        #expect(t2.step == .off)

        // …but it is re-showable forever.
        t2.showTourAgain()
        #expect(t2.step == .welcome)
        t2.beginSetup()
        await t2.skip() // skip from the boat step too
        #expect(t2.step == .off)
    }

    @MainActor
    @Test("a vessel already on file means no nag on first launch of this build")
    func existingOwnerSkipsTour() async throws {
        let t = try await Self.makeTour()
        _ = try await t.vessels.insert(Vessel(name: "Sea Ray 280"))
        await t.vm.restoreIfNeeded()
        #expect(t.vm.step == .off)
    }

    @MainActor
    @Test("validation: missing name / bad year refuse with plain notice, stay on step 2")
    func validation() async throws {
        let t = try await Self.makeTour()
        await t.vm.restoreIfNeeded()
        t.vm.beginSetup()

        t.vm.boatName = "   "
        #expect(!(await t.vm.createBoat()))
        #expect(t.vm.notice == UserCopy.onboardingNameNeeded)
        #expect(t.vm.step == .aboutBoat)

        t.vm.boatName = "Dawn Treader"
        t.vm.boatYearText = "two thousand seven"
        #expect(!(await t.vm.createBoat()))
        #expect(t.vm.notice == UserCopy.onboardingYearNeeded)
        #expect(t.vm.step == .aboutBoat)

        // A blank year is fine (optional field).
        t.vm.boatYearText = " "
        #expect(await t.vm.createBoat())
        let vessel = try #require(try await t.vessels.list().first)
        #expect(vessel.year == nil)
    }

    @MainActor
    @Test("chip names fall back to defaults when left blank")
    func chipNameFallback() async throws {
        let t = try await Self.makeTour()
        await t.vm.restoreIfNeeded()
        t.vm.beginSetup()
        t.vm.boatName = "Simplon"
        t.vm.toggle(.starboard)
        if let i = t.vm.engines.firstIndex(where: { $0.chip == .starboard }) {
            t.vm.engines[i].name = "   "
        }
        #expect(await t.vm.createBoat())
        let vessel = try #require(try await t.vessels.list().first)
        let systems = try await t.systems.list(vesselID: vessel.id)
        #expect(systems.map(\.name) == ["Starboard engine"])
    }

    /// Repo-level proxy for the Boats pane: create → edit → switch →
    /// archive (vanishes from live lists, history stays) → bring back.
    @MainActor
    @Test("vessel management round trip: create/edit/archive/switch/restore")
    func vesselManagementRoundTrip() async throws {
        let db = try SQLDB.openMemory()
        try await db.migrate()
        let vessels = VesselRepo(db: db)
        let settings = SettingsRepo(db: db)

        let a = try await vessels.insert(Vessel(name: "Dawn Treader", year: 2007))
        let b = try await vessels.insert(Vessel(name: "Second Boat"))
        try await settings.setCurrentVesselId(a.id)

        // Edit = full-row update.
        var edited = a
        edited.make = "Sea Ray"
        edited.notes = "Repainted 2026"
        #expect(try await vessels.update(edited))
        let fetched = try #require(try await vessels.fetch(id: a.id))
        #expect(fetched.make == "Sea Ray")
        #expect(fetched.notes == "Repainted 2026")

        // Archive: out of the live list, inside the archive, history kept.
        #expect(try await vessels.setArchived(id: b.id, archived: true))
        #expect(try await vessels.list().map(\.id) == [a.id])
        #expect(try await vessels.list(showArchivedOnly: true).map(\.id) == [b.id])
        #expect(try await vessels.list(includeArchived: true).count == 2)

        // Switch works for live boats only (the pane lists only those).
        try await settings.setCurrentVesselId(a.id)
        #expect(try await settings.currentVesselId() == a.id)

        // Bring back.
        #expect(try await vessels.setArchived(id: b.id, archived: false))
        #expect(try await vessels.list().count == 2)
    }
}
