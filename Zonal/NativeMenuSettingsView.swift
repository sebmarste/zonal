import SwiftUI

private struct HiddenMenuItemLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let frames = frames(for: subviews, width: width)
        return CGSize(width: width.isFinite ? width : (frames.map(\.maxX).max() ?? 0), height: frames.last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(for: subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat) -> [CGRect] {
        let spacing: CGFloat = 10
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}

struct NativeMenuMirrorSettings: View {
    enum DropTarget: Equatable {
        case hidden, endOfBar, before(String), after(String)
    }

    private enum Region: Hashable {
        case bar, bucket, item(String)
    }

    private struct ItemFrames: PreferenceKey {
        static let defaultValue: [Region: CGRect] = [:]
        static func reduce(value: inout [Region: CGRect], nextValue: () -> [Region: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
        }
    }

    private struct ItemDrag {
        let row: NativeMenuItemPreference
        let grabOffset: CGSize
        var location: CGPoint
        var target: DropTarget?
    }

    private struct BarScroll: Equatable {
        var offset: CGFloat = 0
        var maxOffset: CGFloat = 0
    }

    private static let editorSpace = "native-menu-items-editor"
    @ObservedObject var mirror: NativeMenuMirror
    @Binding var preferences: [NativeMenuItemPreference]
    var profileID: String
    @Binding var nativeMenuBundleIDs: [String]?
    @State private var frames: [Region: CGRect] = [:]
    @State private var drag: ItemDrag?
    @State private var scrollPosition = ScrollPosition(x: 0)
    @State private var barScroll = BarScroll()
    @State private var hoveredItem: String?
    @GestureState private var gestureActive = false
    @FocusState private var focusedItem: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let rows = mirror.settingsRows(preferences: preferences, profileID: profileID)
        let captures = mirror.profileID == nil || mirror.profileID == profileID ? mirror.settingsItems() : [:]
        let inspected = rows.first { $0.id == (hoveredItem ?? focusedItem) }
        VStack(alignment: .leading, spacing: 8) {
            if !CGPreflightScreenCaptureAccess() {
                Button("Allow Screen Recording…") { _ = CGRequestScreenCaptureAccess() }
            }
            if let notice = mirror.notice {
                Text(notice).foregroundStyle(.secondary)
            }
            if mirror.profileID != profileID {
                Text("Live previews require this profile to be active with a window in the selected tab group.")
                    .foregroundStyle(.secondary)
            } else if captures.isEmpty {
                Text("Reveal the native menu bar to refresh unavailable items.").foregroundStyle(.secondary)
            }
            Text("Drag to reorder or move items. Click to show or hide an item.")
                .font(.caption)
                .foregroundStyle(.secondary)
            editor(rows, captures: captures)
            Text(inspected.map { row in
                let info = details(row, item: captures[row.id])
                return "\(info.title). \(info.description)"
            } ?? "Hover over an item or select it with the keyboard for details.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2, reservesSpace: true)
            nativeMenuSettings(captures)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func nativeMenuSettings(_ captures: [String: NativeMenuMirrorItem]) -> some View {
        let apps = Set(captures.values.compactMap(\.ownerBundleIdentifier))
            .union(nativeMenuBundleIDs ?? []).filter { !$0.hasPrefix("com.apple.") && !$0.isEmpty }.sorted()
        if !apps.isEmpty {
            DisclosureGroup("Open the app’s own menu") {
                Text("Choose apps with custom popovers or commands that only update when the menu opens. For other apps, Zonal may briefly reveal the macOS menu bar to read hidden commands.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(apps, id: \.self) { bundle in
                    let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)?
                        .deletingPathExtension().lastPathComponent ?? bundle
                    Toggle(name, isOn: Binding(
                        get: { nativeMenuBundleIDs?.contains(bundle) == true },
                        set: { enabled in
                            var ids = Set(nativeMenuBundleIDs ?? [])
                            if enabled { ids.insert(bundle) } else { ids.remove(bundle) }
                            nativeMenuBundleIDs = ids.isEmpty ? nil : ids.sorted()
                        }
                    ))
                    .help(bundle)
                }
            }
        }
    }

    private func editor(_ rows: [NativeMenuItemPreference], captures: [String: NativeMenuMirrorItem]) -> some View {
        let draft = drag.flatMap { drag in drag.target.flatMap { Self.moving(drag.row.id, to: $0, in: rows) } } ?? rows
        let visible = draft.filter(\.isVisible)
        let hidden = draft.filter { !$0.isVisible }
        let scheme = mirror.settingsPalette?.colorScheme ?? colorScheme
        let scrollDirection = dragScrollDirection
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Visible").font(.subheadline.weight(.semibold))
                Spacer()
                if barScroll.maxOffset > 1 {
                    Text("Scroll for more").font(.caption).foregroundStyle(.secondary)
                }
            }
            ScrollView(.horizontal) {
                HStack(spacing: NativeMenuMirrorStrip.itemSpacing) {
                    if visible.isEmpty { emptyBucket("Drop items here to show them") }
                    ForEach(visible) { row in
                        tile(row, item: captures[row.id])
                            .accessibilityAction(named: Text("Move Earlier")) { _ = step(row.id, by: -1) }
                            .accessibilityAction(named: Text("Move Later")) { _ = step(row.id, by: 1) }
                            .onKeyPress(keys: [.leftArrow, .rightArrow], phases: .down) { press in
                                guard press.modifiers.contains(.option) else { return .ignored }
                                return step(row.id, by: press.key == .leftArrow ? -1 : 1) ? .handled : .ignored
                            }
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: visible.map(\.id))
                .padding(8)
            }
            .scrollIndicators(.automatic)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: BarScroll.self) { geometry in
                BarScroll(offset: geometry.contentOffset.x + geometry.contentInsets.leading,
                          maxOffset: max(0, geometry.contentSize.width - geometry.visibleRect.width))
            } action: { _, metrics in
                barScroll = metrics
            }
            .task(id: scrollDirection) {
                guard scrollDirection != 0 else { return }
                while !Task.isCancelled {
                    let next = min(barScroll.maxOffset, max(0, barScroll.offset + scrollDirection * 12))
                    if next != barScroll.offset { scrollPosition.scrollTo(x: next) }
                    try? await Task.sleep(for: .milliseconds(45))
                }
            }
            .frame(height: ZoneTabLayout.menuBarRowHeight + 16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .environment(\.colorScheme, scheme)
            .background { measure(.bar) }
            Text("Hidden").font(.subheadline.weight(.semibold))
            Group {
                if hidden.isEmpty {
                    emptyBucket("Drop items here to hide them")
                } else {
                    HiddenMenuItemLayout {
                        ForEach(hidden) { row in tile(row, item: captures[row.id]) }
                    }
                }
            }
            .animation(.easeInOut(duration: 0.15), value: hidden.map(\.id))
            .padding(8)
            .frame(maxWidth: .infinity, minHeight: ZoneTabLayout.menuBarRowHeight + 16, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .environment(\.colorScheme, scheme)
            .background { measure(.bucket) }
        }
        .contentShape(Rectangle())
        .overlay(alignment: .topLeading) {
            if let drag {
                artwork(drag.row, item: captures[drag.row.id])
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .shadow(radius: 3, y: 1)
                    .offset(x: drag.location.x - drag.grabOffset.width, y: drag.location.y - drag.grabOffset.height)
                    .environment(\.colorScheme, scheme)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .coordinateSpace(.named(Self.editorSpace))
        .onPreferenceChange(ItemFrames.self) {
            frames = $0
            if dragScrollDirection != 0, let drag { updateDragTarget(at: drag.location, rows: rows) }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.editorSpace))
            .updating($gestureActive) { _, active, _ in active = true }
            .onChanged { updateDrag($0, rows: rows) }
            .onEnded { value in
                if let drag, let target = dropTarget(at: value.location, item: drag.row.id, visible: visible) {
                    _ = move(drag.row.id, to: target)
                }
                drag = nil
            })
        .onChange(of: gestureActive) { _, active in
            if !active { drag = nil }
        }
    }

    private func emptyBucket(_ title: String) -> some View {
        Text(title).font(.caption).foregroundStyle(.secondary)
            .frame(height: ZoneTabLayout.menuBarRowHeight)
    }

    private func measure(_ region: Region) -> some View {
        GeometryReader { geometry in
            Color.clear.preference(key: ItemFrames.self, value: [region: geometry.frame(in: .named(Self.editorSpace))])
        }
    }

    private func tile(_ row: NativeMenuItemPreference, item: NativeMenuMirrorItem?) -> some View {
        let info = details(row, item: item)
        let lifted = drag?.row.id == row.id
        return Button {
            guard drag == nil else { return }
            _ = move(row.id, to: row.isVisible ? .hidden : .endOfBar)
        } label: {
            artwork(row, item: item)
                .opacity(lifted ? 0 : 1)
                .background {
                    RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(lifted || hoveredItem == row.id ? 0.12 : 0))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedItem, equals: row.id)
        .onHover { inside in
            if inside { hoveredItem = row.id }
            else if hoveredItem == row.id { hoveredItem = nil }
        }
        .background { measure(.item(row.id)) }
        .accessibilityLabel(info.title)
        .accessibilityValue(info.description)
        .accessibilityHint(row.isVisible ? "Move to Hidden Items" : "Move to Visible Bar")
        .help("\(info.title). \(info.description)")
    }

    private func details(_ row: NativeMenuItemPreference, item: NativeMenuMirrorItem?) -> (title: String, description: String) {
        let label = row.label ?? item?.label ?? "Menu bar item"
        let identifier = NativeMenuMirrorItem.appleIdentifier(in: item?.preferenceID ?? row.id)
        let info = Self.systemItemDetails(identifier: identifier) ?? {
            let bundle = item?.ownerBundleIdentifier ?? Self.bundleIdentifier(for: row.id)
            if let bundle, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                let appName = app.deletingPathExtension().lastPathComponent
                let title = label == "Native menu item" || label == "Menu bar item" ? appName : label
                return (title, title == appName ? "Menu bar item from this app." : "Menu bar item from \(appName).")
            }
            return (label, label == "Native menu item" || label == "Menu bar item"
                ? "macOS did not supply a name for this item." : "Item from the macOS menu bar.")
        }()
        let missingArtwork = item?.glyph == nil && !isClock(row, item: item)
        return (info.title, info.description + (missingArtwork ? " Live preview unavailable." : ""))
    }

    static func systemItemDetails(identifier: String?) -> (title: String, description: String)? {
        switch identifier?.lowercased() {
        case NativeMenuMirrorItem.clockIdentifier: ("Clock", "Shows the current date and time.")
        case "com.apple.menuextra.sound", "com.apple.menuextra.volume": ("Sound", "Shows volume and audio output.")
        case "com.apple.menuextra.bluetooth": ("Bluetooth", "Shows Bluetooth status and device controls.")
        case "com.apple.menuextra.wifi", "com.apple.menuextra.airport": ("Network", "Shows network status and connection controls.")
        case "com.apple.menuextra.battery": ("Battery", "Shows battery charge and power status.")
        case "com.apple.menuextra.controlcenter", "control center": ("Control Center", "Opens macOS quick controls.")
        case "com.apple.menuextra.spotlight", "com.apple.spotlight", "spotlight": ("Spotlight", "Searches apps, files, and other content.")
        case "com.apple.menuextra.audiovideocontrols", "audio and video controls":
            ("Audio and Video Controls", "Shows microphone and camera controls during calls or recordings.")
        default: nil
        }
    }

    private func isClock(_ row: NativeMenuItemPreference, item: NativeMenuMirrorItem?) -> Bool {
        item?.isNativeClock == true || NativeMenuMirrorItem.appleIdentifier(in: row.id) == NativeMenuMirrorItem.clockIdentifier
    }

    private func artwork(_ row: NativeMenuItemPreference, item: NativeMenuMirrorItem?) -> some View {
        Group {
            if isClock(row, item: item) {
                TimelineView(.everyMinute) { context in
                    Text(ZoneTabClockLabel.text(for: context.date))
                        .font(Font(SystemControlImages.font))
                        .foregroundStyle(mirror.settingsPalette.map { Color(nsColor: $0.foreground) } ?? Color.primary)
                }
            } else if item?.glyph != nil, let icon = item?.icon() {
                Image(nsImage: icon)
            } else if let control = item?.systemControl
                        ?? NativeMenuMirrorItem.appleIdentifier(in: row.id).flatMap(NativeMenuMirrorItem.systemControl(for:)),
                      let icon = SystemControlImages.statusImage(symbol: control.symbol) {
                Image(nsImage: icon)
            } else {
                HStack(spacing: 4) {
                    if let bundle = item?.ownerBundleIdentifier ?? Self.bundleIdentifier(for: row.id),
                       let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                            .resizable().scaledToFit().frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "menubar.rectangle")
                    }
                    Text(details(row, item: item).title).font(.caption).lineLimit(1)
                }
                .padding(.horizontal, 4)
            }
        }
        .fixedSize()
        .frame(height: ZoneTabLayout.menuBarRowHeight)
    }

    private static func bundleIdentifier(for preferenceID: String) -> String? {
        let parts = preferenceID.split(separator: "|", maxSplits: 1)
        guard parts.count == 2, parts[0] != "session" else { return nil }
        return String(parts[0] == "app" ? parts[1] : parts[0])
    }

    private func updateDrag(_ value: DragGesture.Value, rows: [NativeMenuItemPreference]) {
        if drag == nil {
            guard let row = rows.first(where: { row in
                frames[row.isVisible ? .bar : .bucket]?.contains(value.startLocation) == true
                    && frames[.item(row.id)]?.contains(value.startLocation) == true
            }), let origin = frames[.item(row.id)]?.origin else { return }
            drag = ItemDrag(row: row, grabOffset: CGSize(width: value.startLocation.x - origin.x,
                                                         height: value.startLocation.y - origin.y),
                            location: value.location)
        }
        updateDragTarget(at: value.location, rows: rows)
    }

    private var dragScrollDirection: CGFloat {
        guard let location = drag?.location, let bar = frames[.bar], bar.contains(location) else { return 0 }
        if location.x - bar.minX < 18 { return -1 }
        if bar.maxX - location.x < 18 { return 1 }
        return 0
    }

    private func updateDragTarget(at location: CGPoint, rows: [NativeMenuItemPreference]) {
        guard var current = drag else { return }
        let draft = current.target.flatMap { Self.moving(current.row.id, to: $0, in: rows) } ?? rows
        let target = dropTarget(at: location, item: current.row.id, visible: draft.filter(\.isVisible))
        if current.location != location || current.target != target {
            current.location = location
            current.target = target
            drag = current
        }
    }

    private func dropTarget(at location: CGPoint, item: String, visible: [NativeMenuItemPreference]) -> DropTarget? {
        if frames[.bucket]?.contains(location) == true { return .hidden }
        guard frames[.bar]?.contains(location) == true else { return nil }
        let others = visible.compactMap { row in frames[.item(row.id)].map { (id: row.id, centerX: $0.midX) } }
        return Self.insertionTarget(for: item, x: location.x, among: others)
    }

    static func insertionTarget(for id: String, x: CGFloat, among items: [(id: String, centerX: CGFloat)]) -> DropTarget {
        items.first { $0.id != id && x < $0.centerX }.map { .before($0.id) } ?? .endOfBar
    }

    private func step(_ id: String, by offset: Int) -> Bool {
        let rows = mirror.settingsRows(preferences: preferences, profileID: profileID).filter(\.isVisible)
        guard let index = rows.firstIndex(where: { $0.id == id }), rows.indices.contains(index + offset) else { return false }
        let neighbor = rows[index + offset]
        return move(id, to: offset < 0 ? .before(neighbor.id) : .after(neighbor.id))
    }

    private func move(_ id: String, to target: DropTarget) -> Bool {
        let rows = mirror.settingsRows(preferences: preferences, profileID: profileID)
        guard let updated = Self.moving(id, to: target, in: rows) else { return false }
        let restoreFocus = focusedItem == id
        preferences = mirror.saveSettingsRows(updated, keeping: preferences, profileID: profileID)
        if restoreFocus {
            Task { @MainActor in focusedItem = id }
        }
        return true
    }

    static func moving(_ id: String, to target: DropTarget,
                       in rows: [NativeMenuItemPreference]) -> [NativeMenuItemPreference]? {
        guard var item = rows.first(where: { $0.id == id }) else { return nil }
        let visible = rows.filter(\.isVisible)
        let hidden = rows.filter { !$0.isVisible }
        var bar = visible.filter { $0.id != id }
        var bucket = hidden.filter { $0.id != id }
        switch target {
        case .hidden:
            guard item.isVisible else { return nil }
            item.isVisible = false
            bucket.append(item)
        case .endOfBar:
            item.isVisible = true
            bar.append(item)
        case .before(let anchor), .after(let anchor):
            guard let index = bar.firstIndex(where: { $0.id == anchor }) else { return nil }
            item.isVisible = true
            if case .after = target { bar.insert(item, at: index + 1) }
            else { bar.insert(item, at: index) }
        }
        let updated = bar + bucket
        return updated == visible + hidden ? nil : updated
    }
}
