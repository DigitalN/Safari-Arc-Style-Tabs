import SwiftUI
import UniformTypeIdentifiers

/// The favorites (#34): a grid of square tiles at the top of the sidebar. They're the Favorites of the
/// profile whose window is in front (#38); a private window has none. With no favorites it takes no
/// room, except during a drag, when
/// a drop area shows where the grid would be.
struct FavoritesSection: View {
    /// The Favorites of the profile whose window the sidebar shows.
    let list: BookmarkList
    @Environment(TabStore.self) private var store
    @Environment(SidebarDrag.self) private var drag
    @State private var width: CGFloat = 0

    private enum Slot: Identifiable {
        case favorite(Bookmark)
        case dropSlot

        var id: String {
            switch self {
            case .favorite(let favorite): favorite.id.uuidString
            case .dropSlot: "drop-slot"
            }
        }
    }

    /// Favorites in display order. While a favorite is dragged over the grid it moves to the target
    /// cell (and draws itself as the slot); a dragged tab or pinned item gets a slot of its own.
    private var slots: [Slot] {
        var favorites = store.bookmarks(in: list)
        switch (drag.item, drag.target) {
        case (.favorite(let dragged)?, .favorites(let index)):
            if let from = favorites.firstIndex(where: { $0.id == dragged.id }) {
                let moved = favorites.remove(at: from)
                favorites.insert(moved, at: min(index, favorites.count))
            }
            return favorites.map(Slot.favorite)
        case (.tab?, .favorites(let index)), (.pinned?, .favorites(let index)):
            var slots = favorites.map(Slot.favorite)
            slots.insert(.dropSlot, at: min(index, slots.count))
            return slots
        default:
            return favorites.map(Slot.favorite)
        }
    }

    private var metrics: TileGridMetrics { TileGridMetrics(width: width) }

    private var isDropTarget: Bool {
        if case .favorites = drag.target { true } else { false }
    }

    /// With no favorites, the drop area shows during a drag once the pointer has reached Pinned's header
    /// (FavoritesReveal), so a drag starting doesn't push everything down.
    private var showsDropArea: Bool {
        drag.isActive && drag.favoritesReveal.isShown
    }

    /// The favorite being renamed: tiles have no room for the name, so it's edited in a row below.
    private var renamed: Bookmark? {
        guard case .bookmark(let id) = store.renaming else { return nil }
        return store.bookmarks(in: list).first { $0.id == id }
    }

    var body: some View {
        let isEmpty = store.bookmarks(in: list).isEmpty
        VStack(alignment: .leading, spacing: 0) {
            if !isEmpty {
                TileGrid(metrics: metrics) {
                    ForEach(slots) { slot in
                        switch slot {
                        case .favorite(let favorite):
                            FavoriteTile(favorite: favorite)
                        case .dropSlot:
                            TileDropSlot()
                        }
                    }
                }
                .onSidebarFrame { drag.favoritesFrame = $0 }
                // Links dragged in from a web page or Safari's address bar.
                .onDrop(of: [.url], isTargeted: nil) { providers, location in
                    let index = metrics.slot(at: location, count: store.bookmarks(in: list).count)
                    return loadDroppedURL(from: providers) { url in
                        store.addBookmark(url: url, to: list, at: index)
                    }
                }
                if let renamed {
                    FavoriteRenameRow(favorite: renamed)
                        .padding(.top, 6)
                }
            } else if showsDropArea {
                // Only once the pointer heads for the top, and never for a folder, which Favorites refuses (#76).
                FavoritesDropArea(isTargeted: isDropTarget)
                    .frame(height: max(metrics.tile, TileGridMetrics.minimumTile))
                    .onSidebarFrame { drag.favoritesFrame = $0 }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            width = newWidth
            drag.favoritesMetrics = TileGridMetrics(width: newWidth)
        }
        .padding(.bottom, isEmpty && !showsDropArea ? 0 : 8)
    }
}

/// Places tiles in the cells of `TileGridMetrics`. A layout rather than a grid view, so the cells are
/// exactly where the drag computes them, and tiles moving between rows animate. The cells follow the
/// width the grid is given; `metrics` (the width last measured) only stands in when none is.
private struct TileGrid: Layout {
    let metrics: TileGridMetrics

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let grid = TileGridMetrics.proposed(proposal.width, measured: metrics)
        return CGSize(width: grid.width, height: grid.height(for: subviews.count))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let metrics = TileGridMetrics(width: bounds.width)
        let size = ProposedViewSize(width: metrics.tile, height: metrics.tile)
        for (index, subview) in subviews.enumerated() {
            let origin = metrics.origin(of: index)
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: size)
        }
    }
}

/// A favorite's tile: its site's icon. Its tab is like a pinned item's, with #25's rules: the tile
/// shows a soft tint while its tab is open in this window and a highlight while that tab is active.
/// There's no room for a "−": a middle click or Close Tab in its menu closes the tab. While its tab plays
/// sound or is muted, a small speaker badge in the corner shows it, and a click on the badge toggles mute (#89).
struct FavoriteTile: View {
    static let cornerRadius: CGFloat = 9
    static let iconSize: CGFloat = 20

    let favorite: Bookmark

    @Environment(TabStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @Environment(SidebarDrag.self) private var drag
    @Environment(SidebarRows.self) private var rows
    @Environment(\.sidebarPageWindow) private var pageWindow
    @State private var hovering = false
    @State private var frame = CGRect.zero
    /// Whether the press in progress opens the favorite when the button goes up (see
    /// `TabStore.pressBookmark`). Every press sets it.
    @State private var opensOnRelease = false
    /// Where the speaker badge is, in sidebar coordinates (the space the tile's gesture reports presses in). Presses on
    /// it belong to the badge, not the tile. Only trusted while it's showing.
    @State private var badgeFrame = CGRect.zero

    private var isRenaming: Bool { store.renaming == .bookmark(favorite.id) }
    private var isSlot: Bool { drag.isSlot(favorite: favorite) }

    private func pressBegan(at point: CGPoint) -> Bool {
        opensOnRelease = false
        guard !isRenaming else { return false }
        if store.audio(of: favorite, inPage: pageWindow)?.shows == true && badgeFrame.containsCircle(point) {
            return false
        }
        opensOnRelease = store.pressBookmark(favorite, command: NSEvent.modifierFlags.contains(.command))
        return true
    }

    private func released() {
        guard opensOnRelease, !isRenaming else { return }
        opensOnRelease = false
        store.open(favorite, inNewTab: NSEvent.modifierFlags.contains(.command))
    }

    private func fill(isOpen: Bool, isActive: Bool) -> Color {
        if isActive {
            return Color.accentColor.opacity(0.24)
        }
        if isOpen {
            return Color.accentColor.opacity(hovering && !drag.isActive ? 0.17 : 0.12)
        }
        return Color.primary.opacity(hovering && !drag.isActive ? 0.09 : 0.05)
    }

    var body: some View {
        let openTab = store.openTab(for: favorite, inPage: pageWindow)
        let isActive = openTab?.active == true
        let audio = openTab.map { TabAudio([$0]) }
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)

        FaviconView(iconURL: favorite.faviconURL, pageURL: favorite.url, size: Self.iconSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.fill(fill(isOpen: openTab != nil, isActive: isActive)))
            .overlay {
                if isActive {
                    shape.strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let audio, audio.shows, !isSlot {
                    SpeakerBadge(audio: audio) { store.toggleBookmarkTabMute(favorite.id) }
                        .onSidebarFrame { badgeFrame = $0 }
                        .padding(3)
                }
            }
            .opacity(isSlot ? 0 : 1)
            .overlay {
                if isSlot {
                    TileDropSlot()
                }
            }
            .background(MouseTracking(onHover: { hovering = $0 }))
            .contentShape(shape)
            // Like a pinned row: an open favorite switches to its tab on mouse-down, a closed one opens
            // on mouse-up, so a press that turns into a drag doesn't open it.
            .sidebarRowGesture(
                .favorite(favorite),
                drag: drag,
                store: store,
                settings: settings,
                rowTop: frame.minY,
                rowLeft: frame.minX,
                dragEnabled: !isRenaming,
                onPress: pressBegan(at:),
                onClick: released
            )
            .onSidebarFrame { frame = $0 }
            // Where the tile is, so a middle click on it can be found (SidebarPanel.sendEvent).
            .onWindowFrame { rows.setFrame($0, forBookmark: favorite.id) }
            .onDisappear { rows.removeBookmark(favorite.id) }
            .contextMenu { BookmarkMenu(bookmark: favorite, isFavorite: true, tab: openTab) }
            .help(favorite.title)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(favorite.title)
            .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { store.open(favorite) }
            .accessibilityActions {
                if let audio, audio.shows {
                    Button(audio.help) { store.toggleBookmarkTabMute(favorite.id) }
                }
            }
    }
}

/// A favorite's speaker (#89): a tab row's symbol, small, on a disc in the tile's corner so it reads over the tile's
/// fill in light and dark. Its own button, which the tile's press leaves alone.
private struct SpeakerBadge: View {
    static let size: CGFloat = 18

    let audio: TabAudio
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: audio.symbol)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: Self.size, height: Self.size)
                .background(Circle().fill(.background.opacity(hovering ? 1 : 0.85)))
                .overlay(Circle().strokeBorder(Color.primary.opacity(hovering ? 0.2 : 0.1), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .background(MouseTracking(onHover: { hovering = $0 }))
        .help(audio.help)
        .accessibilityLabel(audio.help)
    }
}

/// The open cell where a dragged tile, row or tab will land among the favorites.
private struct TileDropSlot: View {
    var body: some View {
        RoundedRectangle(cornerRadius: FavoriteTile.cornerRadius, style: .continuous)
            .fill(Color.accentColor.opacity(0.1))
            .strokeBorder(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
    }
}

/// Where the favorites' grid would be, shown during a drag while there are none.
private struct FavoritesDropArea: View {
    let isTargeted: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: FavoriteTile.cornerRadius, style: .continuous)
            .fill(Color.accentColor.opacity(isTargeted ? 0.12 : 0.04))
            .strokeBorder(Color.accentColor.opacity(isTargeted ? 0.7 : 0.35), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            .overlay {
                Label("Favorites", systemImage: "star")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
    }
}

/// Renaming a favorite. A tile has no room for its name, so the name is edited in a row under the grid.
private struct FavoriteRenameRow: View {
    let favorite: Bookmark
    @Environment(TabStore.self) private var store

    var body: some View {
        HStack(spacing: 8) {
            FaviconView(iconURL: favorite.faviconURL, pageURL: favorite.url)
            RenameField(target: .bookmark(favorite.id), text: favorite.title)
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8)
        .frame(height: SidebarDrag.rowHeight)
        .background(RowBackground(isActive: true, isHovering: false))
    }
}
