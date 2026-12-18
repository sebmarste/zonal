import AppKit
import SwiftUI

struct ProfileLayoutEditor: View {
    @Binding var profile: DisplayProfile
    @Binding var selectedZoneID: ZoneID?
    var revealDisplay: (DisplayRoleID) -> Void
    var commit: () -> Void

    @State private var dragStartFrames: [ZoneID: NormalizedFrame] = [:]
    @State private var resizeStartLayouts: [ZoneID: [ZoneID: NormalizedFrame]] = [:]
    @State private var snapGuides: [ZoneSnapGuide] = []
    @State private var draftFrames: [ZoneID: NormalizedFrame] = [:]
    @State private var lastGeometryEdit: ZoneGeometryEdit?
    @State private var invalidDimension: ZoneDimension?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if profile.displayRoles.isEmpty {
                displaySection(roleID: .workspace, descriptor: nil, name: "Display")
            } else {
                ForEach(profile.displayRoles) { role in
                    displaySection(roleID: role.id, descriptor: role.descriptor, name: role.name)
                }
            }
            if let selectedZone, !profile.displayRoles.isEmpty,
               !profile.displayRoles.contains(where: { $0.id == displayRole(for: selectedZone) }) {
                Divider()
                zoneSettings(selectedZone)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: selectedZoneID) { _, _ in invalidDimension = nil }
        .onAppear {
            if selectedZone == nil { selectedZoneID = profile.mainZoneID }
        }
    }

    private func displaySection(roleID: DisplayRoleID, descriptor: DisplayDescriptor?, name: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(name, systemImage: "display")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let descriptor {
                    Text("\(descriptor.width) × \(descriptor.height)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            displayCanvas(roleID: roleID, descriptor: descriptor)
            if let selectedZone, displayRole(for: selectedZone) == roleID {
                let frame = zoneWithDraftFrame(selectedZone).frame
                ZoneGeometryDock(center: frame.x + frame.width / 2) {
                    geometrySettings(selectedZone)
                }
                if let invalidDimension {
                    let range = invalidDimension.allowedRange(for: selectedZone, on: zones(on: roleID))
                    Text("Enter \(range.lowerBound)–\(range.upperBound)% for \(invalidDimension.label).")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Divider()
                zoneSettings(selectedZone)
            }
        }
        .id(roleID)
    }

    private func displayCanvas(roleID: DisplayRoleID, descriptor: DisplayDescriptor?) -> some View {
        let displayZones = zones(on: roleID)
        let previewWidth = CGFloat(descriptor?.width ?? 1920)
        let aspect = max(0.1, previewWidth / max(1, CGFloat(descriptor?.height ?? 1200)))
        return GeometryReader { proxy in
            let displayRect = CGRect(origin: .zero, size: proxy.size).insetBy(dx: 5, dy: 5)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.15))
                    }

                ForEach(displayZones) { zone in
                    let displayedZone = zoneWithDraftFrame(zone)
                    let rect = LayoutEngine().zoneFrame(for: displayedZone, in: displayRect,
                        spacing: profile.zoneSpacing * displayRect.width / max(1, previewWidth))
                    ZoneRectView(
                        zone: zone,
                        rect: rect,
                        isSelected: dragStartFrames.isEmpty ? zone.id == selectedZoneID : dragStartFrames[zone.id] != nil,
                        select: { selectedZoneID = zone.id },
                        drag: dragGesture(zoneID: zone.id, roleID: roleID, displayRect: displayRect),
                        resize: resizeGesture(zoneID: zone.id, roleID: roleID, displayRect: displayRect)
                    )
                }

                if !snapGuides.isEmpty, displayZones.contains(where: { draftFrames[$0.id] != nil }) {
                    ZoneSnapGuides(guides: snapGuides, displayRect: displayRect)
                        .zIndex(110)
                }
            }
            .coordinateSpace(name: roleID)
        }
        .aspectRatio(aspect, contentMode: .fit)
    }

    private func zoneSettings(_ zone: Zone) -> some View {
        let defaults = profile.zoneAppearance
        let appearance = profile.appearance(for: zone)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Selected zone").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Zone", selection: Binding(get: { selectedZoneID }, set: { id in
                    selectedZoneID = id
                    if let selectedZone { revealDisplay(displayRole(for: selectedZone)) }
                })) {
                    ForEach(profile.zones) { candidate in Text(candidate.name).tag(Optional(candidate.id)) }
                }
                .labelsHidden()
            }
            .padding(.bottom, 7)
            if !profile.displayRoles.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text("Display")
                    Spacer()
                    Picker("Display", selection: displayRoleBinding(zoneID: zone.id)) {
                        let currentRoleID = displayRole(for: zone)
                        if !profile.displayRoles.contains(where: { $0.id == currentRoleID }) {
                            Text("Unavailable display").tag(currentRoleID)
                        }
                        ForEach(profile.displayRoles) { role in Text(role.name).tag(role.id) }
                    }
                    .labelsHidden()
                }
                .padding(.vertical, 7)
            }
            overrideRow("Zone type", isCustom: zone.windowPresentation != nil, reset: {
                guard let index = profile.zones.firstIndex(where: { $0.id == zone.id }) else { return }
                profile.zones[index].useProfilePresentation()
                commit()
            }) {
                Picker("Zone type", selection: presentationBinding(zoneID: zone.id)) {
                    ForEach(ZonePresentationOption.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .labelsHidden()
            }
            if appearance.presentation == .tabFrame {
                overrideRow("Frame border", isCustom: zone.tabBorderWidth != nil, reset: {
                    resetOverride(zone.id, \.tabBorderWidth)
                }) {
                    SettingsPointField(value: zoneValueBinding(zone.id, \.tabBorderWidth, default: defaults.tabBorderWidth),
                                       range: ZoneTabMetrics.borderWidthRange, title: "Frame border", commit: commit)
                }
            }
            if appearance.presentation == .peekStack {
                overrideRow("Peek edge", isCustom: zone.peekDirection != nil, reset: {
                    resetOverride(zone.id, \.peekDirection)
                }) {
                    Picker("Peek edge", selection: zoneValueBinding(zone.id, \.peekDirection, default: defaults.peekDirection, save: true)) {
                        ForEach(ZonePeekDirection.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }
                overrideRow("Peek offset", isCustom: zone.peekWidth != nil, reset: {
                    resetOverride(zone.id, \.peekWidth)
                }) {
                    SettingsPointField(value: zoneValueBinding(zone.id, \.peekWidth, default: defaults.peekWidth),
                                       range: 8...160, title: "Peek offset", commit: commit)
                }
            }
        }
        .pickerStyle(.menu)
    }

    private func overrideRow<Content: View>(_ title: String, isCustom: Bool, reset: @escaping () -> Void,
                                            @ViewBuilder control: () -> Content) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title)
                Spacer()
                HStack(spacing: 6) {
                    if isCustom {
                        Button(action: reset) {
                            Image(systemName: "arrow.uturn.backward").frame(width: 16)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Reset \(title) to profile")
                        .help("Reset to profile default")
                    }
                    Text(isCustom ? "Zone override" : "Profile default")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                control()
            }
            .padding(.vertical, 7)
        }
    }

    private func geometrySettings(_ zone: Zone) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return HStack(spacing: 14) {
            Text("Geometry").font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            geometryField(.x, for: zone)
            geometryField(.y, for: zone)
            geometryField(.width, for: zone)
            geometryField(.height, for: zone)
            if lastGeometryEdit?.undoFrames(for: zone.id, in: profile.zones) != nil {
                Divider().frame(height: 18)
                Button("Undo", systemImage: "arrow.uturn.backward", action: undoGeometryEdit)
                    .buttonStyle(.borderless)
                    .disabled(!draftFrames.isEmpty)
                    .help("Undo the last geometry change to this zone")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .fixedSize()
        .background {
            shape.fill(.regularMaterial)
                .shadow(color: .black.opacity(0.16), radius: 6, y: 2)
        }
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.12))
                .allowsHitTesting(false)
        }
        .id(zone.id)
    }

    private func zoneWithDraftFrame(_ zone: Zone) -> Zone {
        guard let frame = draftFrames[zone.id] else { return zone }
        var zone = zone
        zone.frame = frame
        return zone
    }

    private func geometryField(_ dimension: ZoneDimension, for zone: Zone) -> some View {
        HStack(spacing: 5) {
            Text(dimension.label)
            HStack(spacing: 3) {
                TransactionalPercentField(
                    value: percentValue(zoneID: zone.id, dimension: dimension),
                    allowedRange: dimension.allowedRange(for: zone, on: zones(on: displayRole(for: zone))),
                    accessibilityLabel: "\(dimension.label) percentage",
                    validationChanged: { isInvalid in
                        if isInvalid {
                            invalidDimension = dimension
                        } else if invalidDimension == dimension {
                            invalidDimension = nil
                        }
                    },
                    commit: { commitPercent($0, zoneID: zone.id, dimension: dimension) }
                )
                .frame(width: 38)
                Text("%").foregroundStyle(.secondary)
            }
        }
    }

    private var selectedZone: Zone? {
        profile.zones.first { $0.id == selectedZoneID }
    }

    private func displayRole(for zone: Zone) -> DisplayRoleID {
        guard let firstRole = profile.displayRoles.first else { return .workspace }
        return zone.displayRoleID ?? firstRole.id
    }

    private func zones(on roleID: DisplayRoleID) -> [Zone] {
        profile.zones.filter { displayRole(for: $0) == roleID }
    }

    private func presentationBinding(zoneID: ZoneID) -> Binding<ZonePresentationOption> {
        Binding(get: {
            guard let zone = profile.zones.first(where: { $0.id == zoneID }) else { return profile.zoneAppearance.presentation }
            return profile.appearance(for: zone).presentation
        }, set: { option in
            guard let index = profile.zones.firstIndex(where: { $0.id == zoneID }),
                  profile.appearance(for: profile.zones[index]).presentation != option else { return }
            option.apply(to: &profile.zones[index])
            commit()
        })
    }

    private func resetOverride<Value>(_ zoneID: ZoneID, _ keyPath: WritableKeyPath<Zone, Value?>) {
        guard let index = profile.zones.firstIndex(where: { $0.id == zoneID }) else { return }
        profile.zones[index][keyPath: keyPath] = nil
        commit()
    }

    private func zoneValueBinding<Value>(_ zoneID: ZoneID, _ keyPath: WritableKeyPath<Zone, Value?>,
                                         default inherited: Value, save: Bool = false) -> Binding<Value> {
        Binding(get: { profile.zones.first { $0.id == zoneID }?[keyPath: keyPath] ?? inherited }, set: { value in
            guard let index = profile.zones.firstIndex(where: { $0.id == zoneID }) else { return }
            profile.zones[index][keyPath: keyPath] = value
            if save { commit() }
        })
    }

    private func dragGesture(zoneID: ZoneID, roleID: DisplayRoleID, displayRect: CGRect) -> some Gesture {
        DragGesture(coordinateSpace: .named(roleID))
            .onChanged { value in
                guard let zoneIndex = profile.zones.firstIndex(where: { $0.id == zoneID }) else { return }
                if dragStartFrames[zoneID] == nil {
                    // Keep the selected display's controls in place until the drag ends.
                    dragStartFrames[zoneID] = profile.zones[zoneIndex].frame
                }
                guard let start = dragStartFrames[zoneID] else { return }
                let result = ZoneGeometrySnappingPolicy().snappedDrag(
                    proposed: NormalizedFrame(
                        x: start.x + Double(value.translation.width / displayRect.width),
                        y: start.y + Double(value.translation.height / displayRect.height),
                        width: start.width,
                        height: start.height
                    ),
                    movingZoneID: zoneID,
                    zones: zones(on: roleID),
                    horizontalThreshold: 6 / Double(max(1, displayRect.width)),
                    verticalThreshold: 6 / Double(max(1, displayRect.height)),
                    isDisabled: NSEvent.modifierFlags.contains(.option)
                )
                draftFrames = [zoneID: result.frame]
                snapGuides = result.guides
            }
            .onEnded { _ in
                dragStartFrames[zoneID] = nil
                commitDraftFrames(for: zoneID)
            }
    }

    private func resizeGesture(zoneID: ZoneID, roleID: DisplayRoleID, displayRect: CGRect) -> some Gesture {
        DragGesture(coordinateSpace: .named(roleID))
            .onChanged { value in
                guard profile.zones.contains(where: { $0.id == zoneID }) else { return }
                if resizeStartLayouts[zoneID] == nil {
                    selectedZoneID = zoneID
                    resizeStartLayouts[zoneID] = Dictionary(
                        uniqueKeysWithValues: zones(on: roleID).map { ($0.id, $0.frame) }
                    )
                }
                guard let startLayout = resizeStartLayouts[zoneID],
                      let start = startLayout[zoneID] else { return }
                let startZones = zones(on: roleID).map { zone in
                    Zone(
                        id: zone.id,
                        name: zone.name,
                        frame: startLayout[zone.id] ?? zone.frame,
                        displayRoleID: zone.displayRoleID
                    )
                }
                let result = ZoneGeometrySnappingPolicy().snappedBottomRightResize(
                    proposed: NormalizedFrame(
                        x: start.x,
                        y: start.y,
                        width: start.width + Double(value.translation.width / displayRect.width),
                        height: start.height + Double(value.translation.height / displayRect.height)
                    ),
                    resizingZoneID: zoneID,
                    zones: startZones,
                    horizontalThreshold: 6 / Double(max(1, displayRect.width)),
                    verticalThreshold: 6 / Double(max(1, displayRect.height)),
                    isDisabled: NSEvent.modifierFlags.contains(.option)
                )
                let layout = ZoneSharedBoundaryPolicy().resizedLayout(
                    zoneID: zoneID,
                    from: startLayout,
                    to: result.frame,
                    linkHorizontalBoundary: true,
                    linkVerticalBoundary: true
                )
                draftFrames = layout
                snapGuides = result.guides
            }
            .onEnded { _ in
                resizeStartLayouts[zoneID] = nil
                commitDraftFrames(for: zoneID)
            }
    }

    private func commitDraftFrames(for zoneID: ZoneID) {
        let frames = draftFrames
        draftFrames = [:]
        snapGuides = []
        selectedZoneID = zoneID
        commitGeometryEdit(frames, for: zoneID)
    }

    private func commitGeometryEdit(_ frames: [ZoneID: NormalizedFrame], for zoneID: ZoneID) {
        guard let edit = ZoneGeometryEdit(zoneID: zoneID, zones: profile.zones, frames: frames) else { return }
        apply(layout: frames)
        lastGeometryEdit = edit
        commit()
    }

    private func undoGeometryEdit() {
        guard draftFrames.isEmpty, let selectedZoneID,
              let frames = lastGeometryEdit?.undoFrames(for: selectedZoneID, in: profile.zones) else { return }
        apply(layout: frames)
        lastGeometryEdit = nil
        commit()
    }

    private func percentValue(zoneID: ZoneID, dimension: ZoneDimension) -> Int {
        guard let frame = profile.zones.first(where: { $0.id == zoneID })?.frame else { return 0 }
        return dimension.percent(in: draftFrames[zoneID] ?? frame)
    }

    private func commitPercent(
        _ value: Int,
        zoneID: ZoneID,
        dimension: ZoneDimension
    ) {
        guard let zone = profile.zones.first(where: { $0.id == zoneID }),
              value != dimension.percent(in: zone.frame) else { return }
        let displayZones = zones(on: displayRole(for: zone))
        guard dimension.allowedRange(for: zone, on: displayZones).contains(value) else { return }
        commitGeometryEdit(dimension.frames(for: value, zone: zone, on: displayZones), for: zoneID)
    }

    private func apply(layout: [ZoneID: NormalizedFrame]) {
        var zones = profile.zones
        for index in zones.indices {
            if let frame = layout[zones[index].id] {
                zones[index].frame = frame
            }
        }
        if zones != profile.zones { profile.zones = zones }
    }

    private func displayRoleBinding(zoneID: ZoneID) -> Binding<DisplayRoleID> {
        Binding(
            get: {
                profile.zones.first { $0.id == zoneID }?.displayRoleID
                    ?? profile.displayRoles.first?.id
                    ?? .workspace
            },
            set: { roleID in
                guard let zoneIndex = profile.zones.firstIndex(where: { $0.id == zoneID }) else { return }
                profile.zones[zoneIndex].displayRoleID = roleID
                commit()
                revealDisplay(roleID)
            }
        )
    }

}

struct ZoneGeometryEdit {
    private struct Change {
        var displayRoleID: DisplayRoleID?
        var before: NormalizedFrame
        var after: NormalizedFrame
    }

    private let zoneID: ZoneID
    private let changes: [ZoneID: Change]

    init?(zoneID: ZoneID, zones: [Zone], frames: [ZoneID: NormalizedFrame]) {
        self.zoneID = zoneID
        changes = Dictionary(uniqueKeysWithValues: zones.compactMap { zone in
            guard let frame = frames[zone.id], frame != zone.frame else { return nil }
            return (zone.id, Change(displayRoleID: zone.displayRoleID, before: zone.frame, after: frame))
        })
        guard !changes.isEmpty else { return nil }
    }

    func undoFrames(for selectedZoneID: ZoneID, in zones: [Zone]) -> [ZoneID: NormalizedFrame]? {
        guard selectedZoneID == zoneID else { return nil }
        let matching = zones.compactMap { zone -> (ZoneID, NormalizedFrame)? in
            guard let change = changes[zone.id], change.displayRoleID == zone.displayRoleID,
                  change.after == zone.frame else { return nil }
            return (zone.id, change.before)
        }
        guard matching.count == changes.count else { return nil }
        return Dictionary(uniqueKeysWithValues: matching)
    }
}

private struct ZoneRectView<Drag: Gesture, Resize: Gesture>: View {
    var zone: Zone
    var rect: CGRect
    var isSelected: Bool
    var select: () -> Void
    var drag: Drag
    var resize: Resize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        shape
            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(nsColor: .windowBackgroundColor).opacity(0.85))
            .overlay {
                shape.strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.13),
                                   lineWidth: isSelected ? 2 : 1)
            }
            .overlay {
                if rect.width >= 42 && rect.height >= 20 {
                    Text(zone.name)
                        .font(.callout.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .onTapGesture(perform: select)
            .gesture(drag)
            .overlay(alignment: .bottomTrailing) {
                if isSelected {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 23, height: 23)
                        .contentShape(Rectangle())
                        .highPriorityGesture(resize)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .zIndex(isSelected ? 10 : 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(zone.name)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default) { select() }
    }
}

private struct ZoneGeometryDock: Layout {
    var center: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let panel = subviews[0].sizeThatFits(.unspecified)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? panel.width
        return CGSize(width: max(width, panel.width), height: panel.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let panel = subviews[0].sizeThatFits(.unspecified)
        let leading = bounds.minX + bounds.width * center - panel.width / 2
        let x = max(bounds.minX, min(leading, bounds.maxX - panel.width))
        subviews[0].place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: .unspecified)
    }
}

enum ZoneDimension {
    case x
    case y
    case width
    case height

    var label: String {
        switch self {
        case .x: "X"
        case .y: "Y"
        case .width: "Width"
        case .height: "Height"
        }
    }

    func percent(in frame: NormalizedFrame) -> Int {
        let value: Double
        switch self {
        case .x: value = frame.x
        case .y: value = frame.y
        case .width: value = frame.width
        case .height: value = frame.height
        }
        return Int((value * 100).rounded())
    }

    func allowedRange(for zone: Zone, on displayZones: [Zone]) -> ClosedRange<Int> {
        switch self {
        case .x: return 0...(100 - Self.width.percent(in: zone.frame))
        case .y: return 0...(100 - Self.height.percent(in: zone.frame))
        case .width, .height:
            let maximum = frames(for: 100, zone: zone, on: displayZones)[zone.id] ?? zone.frame
            return 5...percent(in: maximum)
        }
    }

    func frames(for value: Int, zone: Zone, on displayZones: [Zone]) -> [ZoneID: NormalizedFrame] {
        var proposed = zone.frame
        set(Double(value) / 100, in: &proposed)
        proposed = proposed.roundedToPercentStep()
        guard self == .width || self == .height else { return [zone.id: proposed] }
        let currentLayout = Dictionary(uniqueKeysWithValues: displayZones.map { ($0.id, $0.frame) })
        return ZoneSharedBoundaryPolicy().resizedLayout(
            zoneID: zone.id, from: currentLayout, to: proposed,
            linkHorizontalBoundary: self == .width, linkVerticalBoundary: self == .height
        )
    }

    static func nudged(_ text: String, fallback: Int, by delta: Int, in allowed: ClosedRange<Int>) -> Int {
        let current = min(allowed.upperBound, max(allowed.lowerBound, Int(text) ?? fallback))
        return min(allowed.upperBound, max(allowed.lowerBound, current + delta))
    }

    private func set(_ value: Double, in frame: inout NormalizedFrame) {
        switch self {
        case .x: frame.x = value
        case .y: frame.y = value
        case .width: frame.width = value
        case .height: frame.height = value
        }
    }
}

private struct ZoneSnapGuides: View {
    var guides: [ZoneSnapGuide]
    var displayRect: CGRect

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(guides.enumerated()), id: \.offset) { _, guide in
                let isHorizontal = guide.axis == .horizontal
                let position = isHorizontal
                    ? displayRect.minY + displayRect.height * guide.position
                    : displayRect.minX + displayRect.width * guide.position
                Rectangle()
                    .fill(Color.accentColor.opacity(0.9))
                    .frame(
                        width: isHorizontal ? displayRect.width : 2,
                        height: isHorizontal ? 2 : displayRect.height
                    )
                    .position(
                        x: isHorizontal ? displayRect.midX : position,
                        y: isHorizontal ? position : displayRect.midY
                    )
                Text("Align · \(guide.label)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule())
                    .position(
                        x: isHorizontal ? displayRect.maxX - 48 : position,
                        y: isHorizontal ? position - 12 : displayRect.minY + 14
                    )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct TransactionalPercentField: NSViewRepresentable {
    var value: Int
    var allowedRange: ClosedRange<Int>
    var accessibilityLabel: String
    var validationChanged: (Bool) -> Void
    var commit: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: String(value))
        field.delegate = context.coordinator
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.drawsBackground = true
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        field.setAccessibilityLabel(accessibilityLabel)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilityHelp("Enter \(allowedRange.lowerBound)–\(allowedRange.upperBound) percent.")
        guard field.currentEditor() == nil else { return }
        let text = String(value)
        if field.stringValue != text { field.stringValue = text }
        field.textColor = .labelColor
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TransactionalPercentField
        private var originalValue: Int
        private var didCommitDuringEditing = false

        init(parent: TransactionalPercentField) {
            self.parent = parent
            self.originalValue = parent.value
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            originalValue = parent.value
            didCommitDuringEditing = false
            field.stringValue = String(parent.value)
            field.currentEditor()?.selectAll(nil)
            validate(field)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            validate(field)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if !didCommitDuringEditing, !commitDraft(in: field) {
                field.stringValue = String(originalValue)
            }
            field.textColor = .labelColor
            parent.validationChanged(false)
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            guard let field = control as? NSTextField else { return false }
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                didCommitDuringEditing = commitDraft(in: field)
                if didCommitDuringEditing {
                    field.window?.makeFirstResponder(nil)
                } else {
                    NSSound.beep()
                    validate(field)
                    textView.selectAll(nil)
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                field.stringValue = String(originalValue)
                field.textColor = .labelColor
                didCommitDuringEditing = true
                field.window?.makeFirstResponder(nil)
                return true
            case #selector(NSResponder.moveUp(_:)):
                nudge(field, delta: 1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                nudge(field, delta: -1)
                return true
            default:
                return false
            }
        }

        private func nudge(_ field: NSTextField, delta: Int) {
            let next = ZoneDimension.nudged(field.stringValue, fallback: parent.value, by: delta, in: parent.allowedRange)
            field.stringValue = String(next)
            field.textColor = .labelColor
            parent.validationChanged(false)
            originalValue = next
            parent.commit(next)
            field.currentEditor()?.selectAll(nil)
        }

        @discardableResult
        private func commitDraft(in field: NSTextField) -> Bool {
            guard let value = Int(field.stringValue), parent.allowedRange.contains(value) else { return false }
            if value != originalValue {
                parent.commit(value)
                originalValue = value
            }
            return true
        }

        private func validate(_ field: NSTextField) {
            let isValid = Int(field.stringValue).map(parent.allowedRange.contains) == true
            field.textColor = isValid ? .labelColor : .systemRed
            parent.validationChanged(!isValid)
        }
    }
}
