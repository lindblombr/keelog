import KeelogDomain
import SwiftUI

/// Multi-select "Systems" menu for one logged line of work (SchemaV8):
/// an invoice that clubs both engines into a single line can tag BOTH
/// engines instead of an invented "all engines" system. The FIRST
/// checked system is the row's main one — it keeps the display label,
/// the hour-meter attachment and the `systemId` the exported data uses;
/// the rest are extra associations. With one system ticked this is
/// exactly the old single picker.
struct SystemChecklistMenu: View {
    let systems: [SystemNode]
    /// The ticked systems in tick order — element 0 is the main one.
    @Binding var orderedSelection: [UUID]
    /// What the menu says when nothing is ticked.
    var emptyLabel: String = "Which systems?"
    /// Optional suffix for the "main" note when extras are ticked too.
    var mainNote: String? = "main"

    private let accessibilityID: String

    init(
        systems: [SystemNode],
        orderedSelection: Binding<[UUID]>,
        emptyLabel: String = "Which systems?",
        accessibilityIdentifier: String
    ) {
        self.systems = systems
        self._orderedSelection = orderedSelection
        self.emptyLabel = emptyLabel
        self.accessibilityID = accessibilityIdentifier
    }

    var body: some View {
        Menu {
            ForEach(systems) { system in
                Toggle(isOn: binding(for: system.id)) {
                    Text(label(for: system))
                }
            }
            if !orderedSelection.isEmpty {
                Divider()
                Button("None of these") { orderedSelection = [] }
            }
        } label: {
            Text(summary)
                .foregroundStyle(orderedSelection.isEmpty ? Color.secondary : Color.primary)
        }
        .fixedSize()
        .accessibilityIdentifier(accessibilityID)
    }

    /// Checked names in order — "Port, Starboard".
    private var summary: String {
        let names = orderedSelection.compactMap { id in
            systems.first { $0.id == id }?.name
        }
        return names.isEmpty ? emptyLabel : names.joined(separator: ", ")
    }

    private func label(for system: SystemNode) -> String {
        if orderedSelection.first == system.id, orderedSelection.count > 1, let mainNote {
            return "\(system.name) (main)"
        }
        return system.name
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { orderedSelection.contains(id) },
            set: { on in
                if on {
                    if !orderedSelection.contains(id) { orderedSelection.append(id) }
                } else {
                    orderedSelection.removeAll { $0 == id }
                    // Dropping the main system promotes the next ticked
                    // one (first-in-order stays the primary).
                }
            }
        )
    }
}
