import SwiftUI

/// Settings → Profiles' list of the profiles, each with its symbol and name, to drag into the order of the buttons
/// (#88). It's the way to reorder when the bar shows the dropdown in place of the buttons, and works whatever the bar
/// shows. With one profile there's nothing to order, and it doesn't show.
///
/// A list of its own, a few rows tall and scrolling past that, so Settings doesn't grow past the screen with many
/// profiles.
struct ProfileOrderList: View {
    @Environment(SafariProfiles.self) private var profiles

    /// Rows shown before the list scrolls.
    private static let visibleRows = 6
    private static let rowHeight: CGFloat = 24

    var body: some View {
        let shown = profiles.ordered
        if shown.count > 1 {
            VStack(alignment: .leading, spacing: 6) {
                Text("Order")
                Text("Drag the profiles into the order you want for the buttons at the bottom of the sidebar.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                List {
                    ForEach(shown) { profile in
                        ProfileOrderRow(profile: profile)
                            .frame(height: Self.rowHeight)
                            .accessibilityActions {
                                if profiles.canMove(profile, by: -1) {
                                    Button("Move Up") { profiles.move(profile, by: -1) }
                                }
                                if profiles.canMove(profile, by: 1) {
                                    Button("Move Down") { profiles.move(profile, by: 1) }
                                }
                            }
                    }
                    .onMove { offsets, destination in
                        profiles.move(fromOffsets: offsets, toOffset: destination)
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .environment(\.defaultMinListRowHeight, Self.rowHeight)
                .frame(height: CGFloat(min(shown.count, Self.visibleRows)) * Self.rowHeight + 8)
            }
        }
    }
}

/// A profile in the list: its symbol (or first letter) and its name. Names aren't unique, so two rows can read the
/// same; their symbols tell them apart once Side Tabs has seen a window of each.
private struct ProfileOrderRow: View {
    let profile: SafariProfile

    var body: some View {
        HStack(spacing: 8) {
            ProfileIcon(profile: profile)
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(profile.name.isEmpty ? "Default" : profile.name)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
