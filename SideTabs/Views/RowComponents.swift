import AppKit
import SwiftUI

/// Hover detection that works even though Side Tabs is never the active app (SwiftUI's own
/// hover tracking only runs in the active app). (Middle clicks are not handled here: this view
/// never gets them, see SidebarPanel.)
struct MouseTracking: NSViewRepresentable {
    var onHover: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onHover = onHover
        return view
    }

    func updateNSView(_ view: TrackingView, context: Context) {
        view.onHover = onHover
    }

    final class TrackingView: NSView {
        var onHover: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea {
                removeTrackingArea(trackingArea)
            }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }
        override func mouseExited(with event: NSEvent) { onHover?(false) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                onHover?(false)
            }
        }

        /// Never claims a click: they all go to the SwiftUI row.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct RowBackground: View {
    var isActive: Bool
    var isHovering: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(isActive ? 0.12 : isHovering ? 0.055 : 0))
    }
}

extension View {
    /// Reports this view's frame in the window's coordinates, whenever it changes.
    func onWindowFrame(_ action: @escaping (CGRect) -> Void) -> some View {
        onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            action(frame)
        }
    }
}

struct SidebarIconButton: View {
    let systemImage: String
    let help: String
    var size: CGFloat = 11
    /// Its color: white over a folder's drop highlight (FolderRow).
    var style = AnyShapeStyle(.secondary)
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .semibold))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.12 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(style)
        .background(MouseTracking(onHover: { hovering = $0 }))
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Inline text field used to rename tabs, bookmarks and folders. Return keeps what's typed, Escape the old name. So
/// does a click anywhere outside the field, which DockController watches for while a rename is open, using what the
/// field tells the store (`TabStore.renameFieldChanged`).
struct RenameField: View {
    /// What's being renamed: the store only takes this field's word for that rename, not a later one.
    let target: RenameTarget
    @State var text: String
    @Environment(TabStore.self) private var store
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Name", text: $text)
            .textFieldStyle(.plain)
            .focused($focused)
            .onSubmit { store.commitRename(text, how: .returnKey, of: target) }
            .onExitCommand { store.cancelRename(how: .escape, of: target) }
            .onAppear {
                store.renameFieldChanged(target, text: text)
                DispatchQueue.main.async { focused = true }
            }
            .onChange(of: text) { _, text in
                store.renameFieldChanged(target, text: text)
            }
            .onWindowFrame { frame in
                store.renameFieldChanged(target, frame: frame)
            }
            .onChange(of: focused) { _, isFocused in
                if !isFocused {
                    store.commitRename(text, how: .lostFocus, of: target)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                if note.object is SidebarPanel {
                    store.commitRename(text, how: .resignKey, of: target)
                }
            }
    }
}

struct SectionHeader<Accessory: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            accessory
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .frame(height: 24)
    }
}
