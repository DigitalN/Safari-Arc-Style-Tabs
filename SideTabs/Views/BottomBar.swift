import AppKit
import SwiftUI

/// The bar along the bottom of the sidebar. On the left, where Arc keeps its Archive, is the button
/// for the tabs cleanup closed (while cleanup is on). In the middle, one button per Safari profile,
/// in the user's order, else Safari's (#33, #88); on the right, a + for a new profile, with the Settings gear directly
/// above it (#43). The + and the gear always show, so the bar is always there; with a single
/// profile, only they show.
///
/// The profile buttons are centred in the sidebar whatever the ends hold (#39), and when they don't
/// fit in the same room on both sides, one dropdown takes their place (ProfileBarLayout). The gear
/// is a row up, so it takes none of their room.
struct BottomBar: View {
    @Binding var showsClosedTabs: Bool
    @Environment(AppSettings.self) private var settings
    @Environment(SafariProfiles.self) private var profiles
    /// The bar's width inside its insets, and its two ends', as last laid out.
    @State private var barWidth: CGFloat?
    @State private var leadingWidth: CGFloat = 0
    @State private var trailingWidth = ProfileBarLayout.trailingWidth

    private var layout: ProfileBarLayout.Middle {
        ProfileBarLayout.middle(
            profileCount: profiles.profiles.count,
            barWidth: barWidth ?? ProfileBarLayout.barWidth(sidebarWidth: settings.width),
            leading: leadingWidth,
            trailing: trailingWidth
        )
    }

    var body: some View {
        // The gear on a row of its own at the right, so it sits directly over the + and the row
        // below keeps its ends as they were.
        VStack(alignment: .trailing, spacing: ProfileBarLayout.buttonSpacing) {
            SettingsButton()
            // The ends at the edges, and the middle centred over them in the whole bar, so an empty
            // end (cleanup off) can't pull it to one side.
            ZStack {
                HStack(spacing: 0) {
                    HStack(spacing: 4) { leading }
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { leadingWidth = $0 }
                    Spacer(minLength: 0)
                    HStack(spacing: 4) { trailing }
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trailingWidth = $0 }
                }
                middle
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        }
        .padding(.horizontal, ProfileBarLayout.barInset)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var leading: some View {
        if settings.closesUnviewedTabs {
            ClosedTabsButton(isOn: $showsClosedTabs)
        }
    }

    /// The profile buttons, or the dropdown when they don't fit.
    @ViewBuilder private var middle: some View {
        switch layout {
        case .nothing:
            EmptyView()
        case .buttons:
            ProfileButtons()
        case .dropdown(let maxWidth):
            ProfileDropdown()
                .frame(maxWidth: maxWidth)
        }
    }

    private var trailing: some View {
        BarButton(systemImage: "plus", help: "New Profile") {
            profiles.newProfile()
        }
    }
}

/// One button per profile. The front window's profile is highlighted and the others dimmed; in a
/// private window, none is highlighted.
private struct ProfileButtons: View {
    @Environment(SafariProfiles.self) private var profiles

    var body: some View {
        HStack(spacing: ProfileBarLayout.buttonSpacing) {
            ForEach(profiles.ordered) { profile in
                ProfileButton(
                    profile: profile,
                    isCurrent: profile.id == profiles.highlightedID,
                    canMoveLeft: profiles.canMove(profile, by: -1),
                    canMoveRight: profiles.canMove(profile, by: 1),
                    move: { profiles.move(profile, by: $0) }
                ) {
                    profiles.select(profile)
                }
            }
        }
    }
}

/// A profile's SF Symbol in one neutral tint, or its first letter while the symbol hasn't been seen.
/// Hovering shows its name (names aren't unique, so two can show the same one). It switches on
/// mouse-down, like every other click in the sidebar. Right-clicking it, or Control-clicking, opens
/// Move Left and Move Right (#88) without switching or bringing Safari forward. It has no drag: Settings
/// → Profiles has the list to drag.
private struct ProfileButton: View {
    let profile: SafariProfile
    let isCurrent: Bool
    let canMoveLeft: Bool
    let canMoveRight: Bool
    /// Moves the profile one place: -1 left, 1 right.
    let move: (Int) -> Void
    let action: () -> Void
    @State private var hovering = false
    @State private var pressed = false

    var body: some View {
        ProfileIcon(profile: profile)
            .frame(width: ProfileBarLayout.buttonWidth, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(isCurrent ? 0.12 : hovering ? 0.055 : 0))
            )
            .foregroundStyle(isCurrent ? .primary : .secondary)
            .opacity(isCurrent || hovering ? 1 : 0.65)
            .contentShape(Rectangle())
            .background(MouseTracking(onHover: { hovering = $0 }))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressed else { return }
                        pressed = true
                        // Runs while the mouse-down is being dispatched. A Control-click is a right-click: the
                        // menu below, and no switch.
                        guard NSApp.currentEvent?.modifierFlags.contains(.control) != true else { return }
                        action()
                    }
                    .onEnded { _ in pressed = false }
            )
            // The panel doesn't bring Safari forward for a Control-click here, as for a right-click.
            .controlClickKeepsSafariBehind()
            .contextMenu {
                Button("Move Left") { move(-1) }
                    .disabled(!canMoveLeft)
                Button("Move Right") { move(1) }
                    .disabled(!canMoveRight)
            }
            .help(profile.name)
            .accessibilityElement()
            .accessibilityLabel(profile.name)
            .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { action() }
            .accessibilityActions {
                if canMoveLeft {
                    Button("Move Left") { move(-1) }
                }
                if canMoveRight {
                    Button("Move Right") { move(1) }
                }
            }
    }

}

/// A profile's SF Symbol, or its first letter while the symbol hasn't been seen (or doesn't exist on
/// this macOS). Without a profile (a private window), a neutral symbol. Settings → Profiles' list shows it too.
struct ProfileIcon: View {
    let profile: SafariProfile?

    var body: some View {
        if let profile {
            if let symbol = profile.symbol, NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
            } else {
                Text(profile.initial)
                    .font(.system(size: 12, weight: .semibold))
            }
        } else {
            Image(systemName: ProfileMenuView.noProfileSymbol)
                .font(.system(size: 12, weight: .medium))
        }
    }
}

/// In place of the buttons when they don't fit: the current profile's symbol, its name (shortened to
/// fit) and a chevron, which opens a menu of every profile. In a private window, where no profile is
/// current, a neutral symbol and "Profiles". It opens on mouse-down, like the buttons switch.
private struct ProfileDropdown: View {
    @Environment(SafariProfiles.self) private var profiles
    @State private var hovering = false

    private var current: SafariProfile? {
        profiles.profiles.first { $0.id == profiles.highlightedID }
    }

    var body: some View {
        let name = current?.name ?? "Profiles"
        HStack(spacing: 5) {
            ProfileIcon(profile: current)
                .frame(width: 16)
            Text(name)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.1 : 0.06))
        )
        .background(MouseTracking(onHover: { hovering = $0 }))
        // The view on top gets the click; it reads as the pop-up button.
        .accessibilityHidden(true)
        .overlay(ProfileMenuTarget(profiles: profiles.ordered, currentID: profiles.highlightedID, name: current?.name) { profile in
            profiles.select(profile)
        })
    }
}

/// The clickable part of the dropdown: an AppKit view over its label, so the menu opens on mouse-down
/// and the panel can tell the click is the dropdown's (see OpensMenuOnMouseDown).
private struct ProfileMenuTarget: NSViewRepresentable {
    let profiles: [SafariProfile]
    let currentID: UUID?
    let name: String?
    /// Switches to the profile chosen; says whether that started a switch.
    let select: (SafariProfile) -> Bool

    func makeNSView(context: Context) -> ProfileMenuView {
        let view = ProfileMenuView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ProfileMenuView, context: Context) {
        view.profiles = profiles
        view.currentID = currentID
        view.name = name
        view.select = select
        view.toolTip = name ?? "Profiles"
    }
}

/// A small button in the bar.
private struct BarButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .frame(width: ProfileBarLayout.sideButtonWidth, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(hovering ? 0.055 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .background(MouseTracking(onHover: { hovering = $0 }))
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Opens Side Tabs' Settings (#43), the window the menu bar's Settings… opens, in front of Safari. Its
/// click doesn't bring Safari forward first, as every other click on the sidebar does: Safari would come
/// out over the window it opens.
private struct SettingsButton: View {
    @Environment(\.showSideTabsSettings) private var showSettings

    var body: some View {
        BarButton(systemImage: "gearshape", help: "Settings") {
            showSettings()
        }
        .keepsSafariBehind()
    }
}

/// Opens Side Tabs' Settings window (AppDelegate.showSettings), for the sidebar's gear.
struct ShowSettingsAction: Equatable {
    let show: () -> Void

    func callAsFunction() { show() }

    /// Set once, where the sidebar is made, so there's only ever the one: a new copy never needs the views
    /// that read it updated.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var showSideTabsSettings = ShowSettingsAction {}
}

/// Shows or hides the list of tabs cleanup closed (ClosedTabsList).
private struct ClosedTabsButton: View {
    @Binding var isOn: Bool
    @State private var hovering = false

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Image(systemName: "archivebox")
                .font(.system(size: 13, weight: .medium))
                .frame(width: ProfileBarLayout.sideButtonWidth, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isOn ? 0.12 : hovering ? 0.055 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? .primary : .secondary)
        .background(MouseTracking(onHover: { hovering = $0 }))
        .help(isOn ? "Back to Tabs" : "Closed Tabs")
        // Gone when cleanup is turned off, and the list with it, so turning it back on doesn't
        // bring the list back by itself.
        .onDisappear { isOn = false }
        .accessibilityLabel("Closed Tabs")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
