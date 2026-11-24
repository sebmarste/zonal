import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
        let runtimeSnapshot = profileManager.currentSnapshot()
        let matchedProfile = profileManager.matchedProfile(for: runtimeSnapshot)
        let matchedProfileID = matchedProfile?.id
        return VStack(alignment: .leading, spacing: 12) {
            Panel(maxHeight: false) {
                HStack {
                    Text("Profiles")
                        .font(.headline)
                    Spacer()
                    Button(action: addProfile) {
                        Label("Add Profile", systemImage: "plus")
                    }
                }

                VStack(spacing: 6) {
                    ForEach(configuration.profiles) { profile in
                        ProfileListRow(
                            profileID: profile.id,
                            name: profileNameBinding(profileID: profile.id),
                            isSelected: profile.id == selectedProfileID,
                            isMatched: profile.id == matchedProfileID,
                            isLastApplied: profile.id == configuration.activeProfileID,
                            displaySetups: profile.setupBindings,
                            canDelete: configuration.profiles.count > 1,
                            selectAction: { selectedProfileID = profile.id },
                            moveBefore: { movingProfileID in moveProfile(movingProfileID, before: profile.id) },
                            draggedProfileID: $draggedProfileID,
                            bindDisplaysAction: {
                                beginDisplayCapture(profileID: profile.id)
                            },
                            removeSetupAction: { setup in
                                pendingDeletion = .displaySetup(profileID: profile.id, profileName: profile.name,
                                                                setupID: setup.id, setupName: setup.name)
                            },
                            activateAction: { beginProfileApply(profile.id) },
                            deleteAction: {
                                pendingDeletion = .profile(id: profile.id, name: profile.name)
                            }
                        )
                    }
                }

            }

            if let index = selectedProfileIndex {
                profileAppearanceSection(index, isMatched: configuration.profiles[index].id == matchedProfileID)
                Panel(padding: 0, maxHeight: false) {
                    ProfileLayoutEditor(
                        profile: profileBinding(index),
                        selectedZoneID: $selectedZoneID,
                        commit: { persist() }
                    )
                    .id(configuration.profiles[index].id)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }


}

extension SettingsView {
    func profileTabBinding<Value>(_ index: Int, _ keyPath: WritableKeyPath<ProfileTabAppearance, Value>) -> Binding<Value> {
        Binding(get: { configuration.tabAppearance(for: configuration.profiles[index])[keyPath: keyPath] },
            set: { value in
                var appearance = configuration.tabAppearance(for: configuration.profiles[index])
                appearance[keyPath: keyPath] = value
                configuration.profiles[index].tabAppearance = appearance
                persist()
            })
    }

    func profileAppearanceSection(_ index: Int, isMatched: Bool) -> some View {
        let profile = configuration.profiles[index]
        let presentations = profile.zones.map { profile.appearance(for: $0).presentation } + [profile.zoneAppearance.presentation]
        let tabs = configuration.tabAppearance(for: profile)
        let controlsEnabled = tabs.systemControls?.isEnabled ?? false
        return VStack(alignment: .leading, spacing: 12) {
            Text("Appearance · \(profile.name)").font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Panel(maxHeight: false) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Zone defaults").font(.headline)
                    Picker("Zone type", selection: profileZoneBinding(index, \.presentation)) {
                        ForEach(ZonePresentationOption.allCases, id: \.self) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    if presentations.contains(.tabFrame) {
                        FrameBorderControl(width: $configuration.profiles[index].zoneAppearance.tabBorderWidth,
                                           commit: { persist() })
                    }
                    if presentations.contains(.peekStack) {
                        ZonePeekControls(width: $configuration.profiles[index].zoneAppearance.peekWidth,
                                         direction: $configuration.profiles[index].zoneAppearance.peekDirection,
                                         commit: { persist() })
                    }
                    HStack {
                        Text("Zone spacing")
                        Slider(value: $configuration.profiles[index].zoneSpacing, in: DisplayProfile.zoneSpacingRange, step: 1,
                               onEditingChanged: { editing in if !editing { persist() } })
                            .accessibilityLabel("Zone spacing")
                        TextField("Points", value: Binding(get: { configuration.profiles[index].zoneSpacing }, set: { value in
                            guard value.isFinite else { return }
                            configuration.profiles[index].zoneSpacing = min(DisplayProfile.zoneSpacingRange.upperBound, max(0, value.rounded()))
                            persist()
                        }), format: .number).frame(width: 44)
                        Text("pt").foregroundStyle(.secondary)
                    }
                    Text("Defaults apply to every zone in this profile. Set exceptions in the layout editor below.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Panel(maxHeight: false) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Tab bar").font(.headline)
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
                    Text("Zones with identical frames on the same display share the main zone’s tab appearance when it has tabs enabled.")
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    Toggle("Show clock in main tab bar", isOn: profileTabBinding(index, \.showsClock))
                    Toggle("Show system controls in main tab bar", isOn: profileSystemControlBinding(index, \.isEnabled))
                    if controlsEnabled {
                        HStack(spacing: 16) {
                            ForEach(SystemControlItem.allCases) { item in
                                Toggle(item.title, isOn: Binding(get: {
                                    configuration.tabAppearance(for: configuration.profiles[index]).systemControls?.items.contains(item) ?? true
                                }, set: { selected in
                                    var appearance = configuration.tabAppearance(for: configuration.profiles[index])
                                    var controls = appearance.systemControls ?? SystemControlSettings()
                                    controls.items.removeAll { $0 == item }
                                    if selected { controls.items.append(item) }
                                    appearance.systemControls = controls
                                    configuration.profiles[index].tabAppearance = appearance
                                    persist()
                                }))
                            }
                        }
                    }
                }
            }

            Panel(maxHeight: false) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("macOS menu bar").font(.headline)
                    Picker("Desktop behavior", selection: Binding(
                        get: { configuration.profiles[index].nativeMenuBarPreference ?? .system },
                        set: { preference in
                            configuration.profiles[index].nativeMenuBarPreference = preference == .system ? nil : preference
                            persist()
                        }
                    )) {
                        ForEach(NativeMenuBarPreference.allCases) { Text($0.title).tag($0) }
                    }
                    Text("The display-matched profile controls the desktop menu bar across all displays. Top tabs can use the space while it is hidden.")
                        .font(.caption).foregroundStyle(.secondary)
                    if isMatched, let autoHides = appContainer.desktopMenuBarAutoHides {
                        Text("Current behavior · \(autoHides ? "Auto-hide" : "Always show")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error = appContainer.nativeMenuBarError {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func profileZoneBinding<Value>(_ index: Int, _ keyPath: WritableKeyPath<ProfileZoneAppearance, Value>) -> Binding<Value> {
        Binding(get: { configuration.profiles[index].zoneAppearance[keyPath: keyPath] },
                set: { configuration.profiles[index].zoneAppearance[keyPath: keyPath] = $0; persist() })
    }

    func profileSystemControlBinding(_ index: Int, _ keyPath: WritableKeyPath<SystemControlSettings, Bool>) -> Binding<Bool> {
        Binding(get: {
            (configuration.tabAppearance(for: configuration.profiles[index]).systemControls ?? SystemControlSettings())[keyPath: keyPath]
        }, set: { value in
            var appearance = configuration.tabAppearance(for: configuration.profiles[index])
            var controls = appearance.systemControls ?? SystemControlSettings()
            controls[keyPath: keyPath] = value
            appearance.systemControls = controls
            configuration.profiles[index].tabAppearance = appearance
            persist()
        })
    }
}
