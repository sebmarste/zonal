import AppKit
import SwiftUI

extension SettingsView {
    var zonesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(zoneCatalog) { zone in
                ZoneCard(
                    zoneID: zone.id,
                    name: zoneNameBinding(zoneID: zone.id),
                    isMain: mainZoneBinding(zoneID: zone.id),
                    canDelete: zoneCatalog.count > 1,
                    select: { selectedZoneID = zone.id },
                    moveBefore: { movingZoneID in moveZone(movingZoneID, before: zone.id) },
                    draggedZoneID: $draggedZoneID,
                    deleteAction: {
                        pendingDeletion = .zone(id: zone.id, name: zone.name)
                    }
                )
            }

            Button(action: addZone) {
                Label("Add Zone", systemImage: "plus")
            }
            .buttonStyle(.bordered)
            .padding(.top, 2)
        }
    }

    var profilesSection: some View {
        let matchedID = profileManager.matchedProfile(for: profileManager.currentSnapshot())?.id
        return VStack(spacing: 0) {
            if let index = selectedProfileIndex {
                profileToolbar(index, matchedID: matchedID)
                Divider()
                ScrollViewReader { scroll in
                    Form {
                        Section {
                            ProfileLayoutEditor(
                                profile: profileBinding(index),
                                selectedZoneID: $selectedZoneID,
                                revealDisplay: { roleID in
                                    withAnimation { scroll.scrollTo(roleID, anchor: .top) }
                                },
                                commit: { persist() }
                            )
                            .id(configuration.profiles[index].id)
                        }
                        profileAppearanceSections(index)
                    }
                    .formStyle(.grouped)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Rename Profile", isPresented: Binding(
            get: { profileRenameDraft != nil },
            set: { if !$0 { profileRenameDraft = nil } }
        )) {
            TextField("Profile name", text: Binding(get: { profileRenameDraft ?? "" }, set: { profileRenameDraft = $0 }))
            Button("Rename") {
                if let id = selectedProfileID, let name = profileRenameDraft?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    profileNameBinding(profileID: id).wrappedValue = name
                    persist()
                }
                profileRenameDraft = nil
            }
            Button("Cancel", role: .cancel) { profileRenameDraft = nil }
        }
    }

    private func profileToolbar(_ index: Int, matchedID: String?) -> some View {
        let profile = configuration.profiles[index]
        return HStack(spacing: 9) {
            Menu {
                ForEach(configuration.profiles) { candidate in
                    Button {
                        selectedProfileID = candidate.id
                    } label: {
                        let title = candidate.id == matchedID ? "\(candidate.name) · Matches displays" : candidate.name
                        if candidate.id == profile.id {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
                Divider()
                Button("New Profile", systemImage: "plus", action: addProfile)
            } label: {
                Text(profile.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 150, alignment: .leading)
            }
            .menuStyle(.borderedButton)
            .fixedSize()
            .accessibilityLabel("Profile")
            .accessibilityValue(profile.name)

            Spacer(minLength: 4)

            Button("Display Setups…") { showProfileDisplaySetups.toggle() }
                .buttonStyle(.bordered)
                .popover(isPresented: $showProfileDisplaySetups, arrowEdge: .bottom) {
                    profileDisplaySetups(profile)
                }
            Button("Apply Layout…") { beginProfileApply(profile.id) }
                .buttonStyle(.borderedProminent)
                .help("Preview the window moves for this layout.")
            Menu {
                Button("Rename…", systemImage: "pencil") { profileRenameDraft = profile.name }
                Divider()
                Button("Move Earlier", systemImage: "arrow.up") {
                    moveProfiles(from: IndexSet(integer: index), to: index - 1)
                }
                .disabled(index == 0)
                Button("Move Later", systemImage: "arrow.down") {
                    moveProfiles(from: IndexSet(integer: index), to: index + 2)
                }
                .disabled(index >= configuration.profiles.count - 1)
                Divider()
                Button("Delete Profile…", systemImage: "trash", role: .destructive) {
                    pendingDeletion = .profile(id: profile.id, name: profile.name)
                }
                .disabled(configuration.profiles.count <= 1)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(minHeight: 16)
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderedButton)
            .fixedSize()
            .accessibilityLabel("Manage profiles")
        }
        .controlSize(.regular)
        // Match the grouped form’s centered column at both minimum and expanded window widths.
        .frame(maxWidth: 704)
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    private func profileDisplaySetups(_ profile: DisplayProfile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Display Setups").font(.headline)
            if profile.setupBindings.isEmpty {
                Text("No display setups assigned").foregroundStyle(.secondary)
            }
            ForEach(profile.setupBindings) { setup in
                HStack {
                    Label(setup.name, systemImage: "display")
                    Spacer()
                    Button(role: .destructive) {
                        showProfileDisplaySetups = false
                        pendingDeletion = .displaySetup(profileID: profile.id, profileName: profile.name,
                                                        setupID: setup.id, setupName: setup.name)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(setup.name)")
                    .help("Remove \(setup.name)")
                }
            }
            Divider()
            Button("Use Current Display Setup…", systemImage: "plus") {
                showProfileDisplaySetups = false
                beginDisplayCapture(profileID: profile.id)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    func profileTabBinding<Value>(_ index: Int, _ keyPath: WritableKeyPath<ProfileTabAppearance, Value>) -> Binding<Value> {
        Binding(get: { configuration.tabAppearance(for: configuration.profiles[index])[keyPath: keyPath] },
            set: { value in
                var appearance = configuration.tabAppearance(for: configuration.profiles[index])
                appearance[keyPath: keyPath] = value
                configuration.profiles[index].tabAppearance = appearance
                persist()
            })
    }

    @ViewBuilder
    private func profileAppearanceSections(_ index: Int) -> some View {
        let profile = configuration.profiles[index]
        let presentations = profile.zones.map { profile.appearance(for: $0).presentation } + [profile.zoneAppearance.presentation]
        Section("Defaults for all zones") {
            Picker("Zone type", selection: profileZoneBinding(index, \.presentation)) {
                ForEach(ZonePresentationOption.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            if presentations.contains(.tabFrame) {
                profilePointRow("Frame border", value: $configuration.profiles[index].zoneAppearance.tabBorderWidth,
                                range: ZoneTabMetrics.borderWidthRange)
            }
            if presentations.contains(.peekStack) {
                Picker("Peek edge", selection: profileZoneBinding(index, \.peekDirection)) {
                    ForEach(ZonePeekDirection.allCases) { Text($0.title).tag($0) }
                }
                profilePointRow("Peek offset", value: $configuration.profiles[index].zoneAppearance.peekWidth,
                                range: 8...160)
            }
            profilePointRow("Zone spacing", value: $configuration.profiles[index].zoneSpacing,
                            range: DisplayProfile.zoneSpacingRange)
        }

        if presentations.contains(where: \.isTabbed) {
            Section("Tab bar") {
                Picker("Tab edge", selection: profileTabBinding(index, \.edge)) {
                    ForEach(ZoneTabEdge.allCases) { Text($0.title).tag($0) }
                }
                Picker("Tab labels", selection: profileTabBinding(index, \.showsNames)) {
                    Text("Icons and full names").tag(true)
                    Text("Icons only").tag(false)
                }
                Picker("Overlapping zone tabs", selection: profileTabBinding(index, \.overlappingTabs)) {
                    ForEach(OverlappingZoneTabs.allCases) { Text($0.title).tag($0) }
                }
                .help("When zones share a tab bar, show the current zone’s tabs, add one shortcut per other zone, or show all their windows.")
            }
            Section("Status items") {
                tabStatusSettings(index, profile: profile)
            }
        }

        Section("macOS menu bar") {
            Picker("Desktop behavior", selection: Binding(
                get: { configuration.profiles[index].nativeMenuBarPreference ?? .system },
                set: { preference in
                    configuration.profiles[index].nativeMenuBarPreference = preference == .system ? nil : preference
                    persist()
                }
            )) {
                ForEach(NativeMenuBarPreference.allCases) { Text($0.title).tag($0) }
            }
            .help("The display-matched profile controls the desktop menu bar across all displays.")
            if let error = appContainer.nativeMenuBarError {
                Text(error).foregroundStyle(.orange)
            }
        }
    }

    private func profileNativeMenuSettings(_ index: Int, profile: DisplayProfile, mirror: NativeMenuMirror,
                                           destinationHasTabBar: Bool) -> some View {
        let appearance = profileTabBinding(index, \.nativeMenuItems)
        let items = Binding(get: { appearance.wrappedValue ?? ProfileNativeMenuItems() },
                            set: { appearance.wrappedValue = $0 })
        return Group {
            Toggle("Mirror macOS menu bar items", isOn: items.isEnabled)
                .help("Bring the apps and system items from the macOS menu bar into the selected zone’s tab bar.")
            if items.wrappedValue.isEnabled {
                Toggle(isOn: items.matchesNativeColors) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Match macOS menu bar appearance")
                        Text("Use light or dark styling to match the macOS menu bar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                NativeMenuMirrorSettings(mirror: mirror, preferences: items.preferences, profileID: profile.id,
                                         nativeMenuBundleIDs: items.nativeMenuBundleIDs)
                    .id(profile.id)
                DisclosureGroup("Zonal controls and fallbacks") {
                    Text("Use Zonal’s controls in the same slot as matching macOS items, or show them on their own when there’s no match.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    builtinStatusControls(index)
                }
                .disabled(!destinationHasTabBar)
            } else {
                builtinStatusControls(index)
                    .disabled(!destinationHasTabBar)
            }
        }
    }

    private func profilePointRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                Slider(value: value, in: range, step: 1, onEditingChanged: { if !$0 { persist() } }) {
                    Text(title)
                }
                .labelsHidden()
                .frame(width: 140)
                SettingsPointField(value: value, range: range, title: title, commit: { persist() })
            }
        }
    }

    private func profileZoneBinding<Value>(_ index: Int, _ keyPath: WritableKeyPath<ProfileZoneAppearance, Value>) -> Binding<Value> {
        Binding(get: { configuration.profiles[index].zoneAppearance[keyPath: keyPath] },
                set: { configuration.profiles[index].zoneAppearance[keyPath: keyPath] = $0; persist() })
    }

    @ViewBuilder
    private func tabStatusSettings(_ index: Int, profile: DisplayProfile) -> some View {
        let appearance = configuration.tabAppearance(for: profile)
        let destination = appearance.statusZone(in: profile)
        let eligibleIDs = Set(profile.zones.filter {
            ZoneTabGroupPolicy.owner(for: $0, profile: profile) != nil
        }.map(\.id))
        let destinationHasTabBar = eligibleIDs.contains(destination)
        Picker("Show in zone", selection: Binding(
            get: {
                let current = configuration.profiles[index]
                return configuration.tabAppearance(for: current).statusZone(in: current)
            },
            set: { id in profileTabBinding(index, \.statusZoneID).wrappedValue = id == profile.mainZoneID ? nil : id }
        )) {
            ForEach(profile.zones.filter { $0.id == destination || eligibleIDs.contains($0.id) }) { zone in
                let title = eligibleIDs.contains(zone.id) ? zone.name : "\(zone.name) (no tab bar)"
                Text(title).tag(zone.id)
            }
        }
        .help("Choose which zone’s tab bar shows the clock, system controls, and mirrored items.")
        if !destinationHasTabBar {
            Text("Choose a zone with a tab bar to show status items.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if let mirror = appContainer.nativeMenuMirror {
            profileNativeMenuSettings(index, profile: profile, mirror: mirror, destinationHasTabBar: destinationHasTabBar)
        } else {
            builtinStatusControls(index).disabled(!destinationHasTabBar)
        }
    }

    private func builtinStatusControls(_ index: Int) -> some View {
        Group {
            Toggle("Clock", isOn: profileTabBinding(index, \.showsClock))
            ForEach(SystemControlItem.allCases) { item in
                Toggle(item.title, isOn: Binding(get: {
                    let appearance = configuration.tabAppearance(for: configuration.profiles[index])
                    return appearance.systemControls?.shows(item) ?? false
                }, set: { enabled in
                    var controls = configuration.tabAppearance(for: configuration.profiles[index]).systemControls ?? SystemControlSettings()
                    controls.setShown(item, enabled)
                    profileTabBinding(index, \.systemControls).wrappedValue = controls
                }))
            }
        }
    }
}
