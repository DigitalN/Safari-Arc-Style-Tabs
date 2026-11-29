import SwiftUI

/// A folder in the Pinned list (#76). A click anywhere on the row opens or closes it, when the button goes up, so a
/// press that turns into a drag doesn't. Like every left click on the sidebar, it brings Safari forward
/// (SidebarPanel). While it's collapsed, a count on the right says how many tabs of the items inside are open in this
/// window: those tabs aren't listed under Tabs (#25), so without it they'd be shown nowhere. For the same reason, while
/// any of them plays sound or is muted, a speaker beside the count shows it, and a click on it mutes or unmutes them
/// (#89). Mute Tabs in its menu, open or closed, works on every open tab inside, silent or not (`TabAudio.menuClick`).
struct FolderRow: View {
    let folder: PinnedFolder
    let depth: Int
    /// Whether its contents show: it's open, or sprang open during a drag.
    let expanded: Bool
    /// The tabs of the items inside it, at any depth, that are open in this window, from the pass that lays out the
    /// rows (`PinnedOutline`).
    let openTabs: [BrowserTab]
    let list: BookmarkList

    @Environment(TabStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(SidebarDrag.self) private var drag
    @State private var hovering = false
    @State private var rowTop: CGFloat = 0
    /// Where the speaker is, in sidebar coordinates (the space the row's gesture reports presses in). Presses on it
    /// belong to the speaker, not the row. Only trusted while it's showing.
    @State private var muteFrame = CGRect.zero
    /// Whether the press in progress opens or closes the folder when the button goes up: not when it landed on the
    /// speaker. Every press the row sees sets it.
    @State private var togglesOnRelease = false

    private var isRenaming: Bool { store.renaming == .folder(folder.id) }
    private var isSlot: Bool { drag.isSlot(pinned: folder.id) }
    private var isTucked: Bool { drag.isTucked(folder.id) }
    private var isDropTarget: Bool { drag.pinnedDrop == .into(folder.id) }
    private var showsCount: Bool { !expanded && !openTabs.isEmpty && !isRenaming }

    /// The speaker for the tabs inside, while the folder is collapsed and so doesn't show their rows. Nil when it
    /// doesn't show.
    private var audio: TabAudio? {
        guard showsCount else { return nil }
        let audio = TabAudio(openTabs)
        return audio.shows ? audio : nil
    }

    private func pressBegan(at point: CGPoint) -> Bool {
        togglesOnRelease = false
        guard !isRenaming else { return false }
        if audio != nil && muteFrame.containsCircle(point) {
            return false
        }
        togglesOnRelease = true
        return true
    }

    private func released() {
        guard togglesOnRelease else { return }
        togglesOnRelease = false
        toggle()
    }

    private func toggle() {
        guard !isRenaming else { return }
        store.toggleFolder(folder.id)
    }

    var body: some View {
        let audio = self.audio

        HStack(spacing: 8) {
            // Open while something would be dropped into it, too.
            FolderIcon(isOpen: expanded || isDropTarget, onAccent: isDropTarget)

            if isRenaming {
                RenameField(target: .folder(folder.id), text: folder.name)
            } else {
                Text(folder.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)

            if let audio {
                // Where a tab row's speaker sits, left of the count.
                SidebarIconButton(
                    systemImage: audio.symbol, help: audio.help, size: 10,
                    style: isDropTarget ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)
                ) {
                    store.toggleMute(inFolder: folder.id)
                }
                .onSidebarFrame { muteFrame = $0 }
            }

            if showsCount {
                // Where a pinned row's "−" sits. It does nothing on hover.
                Text("\(openTabs.count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(isDropTarget ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                    .frame(minWidth: 20)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(isDropTarget ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.leading, PinnedOutline.leading + CGFloat(depth) * PinnedOutline.indent)
        .padding(.trailing, showsCount ? 4 : 8)
        .frame(height: SidebarDrag.rowHeight)
        .background(RowBackground(isActive: false, isHovering: hovering && !drag.isActive))
        .background(FolderDropHighlight(isOn: isDropTarget))
        .background(MouseTracking(onHover: { hovering = $0 }))
        .opacity(isSlot || isTucked ? 0 : 1)
        .overlay {
            if isSlot {
                DropSlot()
                    .padding(.leading, CGFloat(depth) * PinnedOutline.indent)
            }
        }
        .contentShape(Rectangle())
        .sidebarRowGesture(
            .folder(folder),
            drag: drag,
            store: store,
            settings: settings,
            rowTop: rowTop,
            dragEnabled: !isRenaming,
            onPress: pressBegan(at:),
            onClick: released
        )
        .onSidebarTop { rowTop = $0 }
        .contextMenu { FolderMenu(folder: folder, list: list, openTabs: openTabs) }
        .help(folder.name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(folder.name)
        .accessibilityValue(!openTabs.isEmpty ? "\(expanded ? "expanded" : "collapsed"), \(openTabs.count) open" : expanded ? "expanded" : "collapsed")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .accessibilityAction(named: expanded ? "Collapse" : "Expand") { toggle() }
        .accessibilityActions {
            if let audio {
                Button(audio.help) { store.toggleMute(inFolder: folder.id) }
            }
        }
        .tucked(isTucked)
    }
}

/// A folder's menu (#76).
struct FolderMenu: View {
    let folder: PinnedFolder
    let list: BookmarkList
    /// The tabs of the items inside it, at any depth, that are open in the window the sidebar shows.
    let openTabs: [BrowserTab]
    @Environment(TabStore.self) private var store

    var body: some View {
        Button("Rename…") { store.beginRename(.folder(folder.id)) }
        Button("New Folder") { store.newFolder(in: list, .inside(folder.id)) }
        Divider()
        // Silent tabs too, so they can be muted before they play (#89).
        if let mute = TabAudio(openTabs).menuTitle {
            Button(mute) { store.toggleMuteFromMenu(inFolder: folder.id) }
        }
        if !openTabs.isEmpty {
            Button("Close Tabs") { store.closeTabs(inFolder: folder.id) }
        }
        Button("Delete Folder") { store.deleteFolder(folder.id) }
    }
}

/// "Empty", under an open folder with nothing in it. Dropping on it puts the item in the folder, and New Folder in its
/// menu makes a folder inside it.
struct EmptyFolderRow: View {
    let folder: UUID
    let depth: Int
    let list: BookmarkList
    @Environment(TabStore.self) private var store

    var body: some View {
        Text("Empty")
            .font(.system(size: 12))
            .foregroundStyle(.tertiary)
            .padding(.leading, PinnedOutline.leading + CGFloat(depth) * PinnedOutline.indent)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SidebarDrag.rowHeight)
            // A drop here goes into the folder, whose row highlights.
            .contentShape(Rectangle())
            // Its own menu rather than Pinned's: New Folder makes one inside this folder, as the folder's menu does.
            .contextMenu {
                Button("New Folder") { store.newFolder(in: list, .inside(folder)) }
            }
            .accessibilityLabel("Empty folder")
    }
}

/// The highlight of a folder something would be dropped into: filled with the accent color, as Finder highlights a
/// folder a drop goes into, with the row's text and icon white over it, so it reads in light and dark.
private struct FolderDropHighlight: View {
    let isOn: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.accentColor.opacity(isOn ? 1 : 0))
    }
}

/// A folder's symbol, open or closed to match. SF Symbols has only a closed folder, so the open one is drawn here in
/// the same style: its back with the tab, and the front flap tipped forward.
struct FolderIcon: View {
    let isOpen: Bool
    /// Drawn white, over a drop highlight.
    var onAccent = false

    var body: some View {
        Group {
            if isOpen {
                OpenFolderShape()
                    .stroke(style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
                    .frame(width: 15, height: 12)
            } else {
                Image(systemName: "folder")
                    .font(.system(size: 13))
            }
        }
        .foregroundStyle(onAccent ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

private struct OpenFolderShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * w, y: rect.minY + y * h) }
        var path = Path()
        // The back, with its tab, from the bottom left up and over to where the flap meets it.
        path.move(to: point(0.04, 0.96))
        path.addLine(to: point(0.04, 0.14))
        path.addQuadCurve(to: point(0.12, 0.04), control: point(0.04, 0.04))
        path.addLine(to: point(0.36, 0.04))
        path.addLine(to: point(0.46, 0.18))
        path.addLine(to: point(0.80, 0.18))
        path.addQuadCurve(to: point(0.88, 0.28), control: point(0.88, 0.18))
        path.addLine(to: point(0.88, 0.42))
        // The flap, tipped forward over the bottom.
        path.move(to: point(0.04, 0.96))
        path.addLine(to: point(0.22, 0.42))
        path.addLine(to: point(0.98, 0.42))
        path.addLine(to: point(0.80, 0.96))
        path.closeSubpath()
        return path
    }
}

extension View {
    /// The pinned item or folder being dragged, while it's over a folder it would go into (`SidebarDrag.isTucked`):
    /// not drawn, but its view stays where its room is, or its drag gesture would end.
    func tucked(_ isTucked: Bool) -> some View {
        accessibilityHidden(isTucked)
    }
}
