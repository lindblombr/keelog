import KeelogDomain
import KeelogPipelines
import SwiftUI

/// WI-014 first-run tour sheets (design §5 Flow B). One sheet, three
/// steps (Welcome → Boat → Drop nudge), skippable from every step. All
/// logic lives in `OnboardingViewModel` so the hosted walkthrough tests
/// drive the same transitions headlessly.
struct OnboardingSheets: View {
    @Environment(AppContainer.self) private var container

    var body: some View {
        let vm = container.onboardingVM
        switch vm.step {
        case .off: EmptyView()
        case .welcome: WelcomePane(vm: vm)
        case .aboutBoat: AboutBoatPane(vm: vm)
        case .dropNudge: DropNudgePane(vm: vm)
        }
    }
}

private struct WelcomePane: View {
    let vm: OnboardingViewModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "sailboat")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text(UserCopy.welcomeTitle)
                .font(.title.weight(.semibold))
            Text(UserCopy.welcomeBody)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            Button(UserCopy.welcomeStart) { vm.beginSetup() }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .accessibilityIdentifier("onboarding-begin")
            Button(UserCopy.welcomeSkip) { Task { await vm.skip() } }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("onboarding-skip")
        }
        .padding(32)
        .frame(width: 480)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UserCopy.welcomeTitle)
        .accessibilityIdentifier("onboarding-welcome")
    }
}

private struct AboutBoatPane: View {
    let vm: OnboardingViewModel

    var body: some View {
        @Bindable var vm = vm
        VStack(alignment: .leading, spacing: 14) {
            Text(UserCopy.aboutBoatTitle)
                .font(.title2.weight(.semibold))
            TextField(UserCopy.aboutBoatNamePlaceholder, text: $vm.boatName)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(UserCopy.aboutBoatNamePrompt)
                .accessibilityIdentifier("onboarding-boat-name")
            TextField(UserCopy.aboutBoatYearPrompt, text: $vm.boatYearText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 140)
                .accessibilityIdentifier("onboarding-boat-year")
            Text(UserCopy.aboutBoatEnginesPrompt)
                .font(.callout.weight(.medium))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(EngineChip.allCases, id: \.self) { chip in
                    EngineChipRow(vm: vm, chip: chip)
                }
            }
            Text(UserCopy.aboutBoatSystemsLater)
                .font(.callout)
                .foregroundStyle(.secondary)
            if let notice = vm.notice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("onboarding-boat-notice")
            }
            HStack {
                Button(UserCopy.aboutBoatAddLater) { Task { await vm.skip() } }
                    .accessibilityIdentifier("onboarding-boat-later")
                Spacer()
                Button(UserCopy.aboutBoatCreate) {
                    Task { await vm.createBoat() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(vm.boatName.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityIdentifier("onboarding-boat-create")
            }
        }
        .padding(24)
        .frame(width: 480)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UserCopy.aboutBoatTitle)
        .accessibilityIdentifier("onboarding-boat")
    }
}

/// One quick-add chip: the toggle picks it up, and while selected the
/// name beside it is editable (FR-1 "each nameable").
private struct EngineChipRow: View {
    let vm: OnboardingViewModel
    let chip: EngineChip

    var body: some View {
        @Bindable var vm = vm
        HStack(spacing: 10) {
            Toggle(chip.defaultName, isOn: Binding(
                get: { vm.has(chip) },
                set: { on in if on != vm.has(chip) { vm.toggle(chip) } }
            ))
            .toggleStyle(.button)
            .accessibilityIdentifier("onboarding-chip-\(chip.rawValue)")
            if vm.has(chip), let index = vm.engines.firstIndex(where: { $0.chip == chip }) {
                TextField(chip.defaultName, text: $vm.engines[index].name)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
                    .accessibilityLabel("Name for \(chip.defaultName)")
                    .accessibilityIdentifier("onboarding-chip-name-\(chip.rawValue)")
            }
        }
    }
}

private struct DropNudgePane: View {
    let vm: OnboardingViewModel

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.doc")
                .font(.system(size: 40))
                .foregroundStyle(.tint)
            Text(UserCopy.dropNudgeTitle)
                .font(.title2.weight(.semibold))
            Text(UserCopy.dropNudgeBody)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button(UserCopy.dropNudgeDone) { Task { await vm.finish() } }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .accessibilityIdentifier("onboarding-done")
        }
        .padding(32)
        .frame(width: 480)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UserCopy.dropNudgeTitle)
        .accessibilityIdentifier("onboarding-nudge")
    }
}
