import SwiftUI

/// Opens the import from Arc window (AppDelegate.showArcImport), for the button in Settings → General (#87).
struct ShowArcImportAction: Equatable {
    let show: () -> Void

    func callAsFunction() { show() }

    /// Set once, where Settings is made, so a new copy never needs the views that read it updated.
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var showArcImport = ShowArcImportAction {}
}

/// Settings → General's "Import from Arc…", shown only while Arc's sidebar file is there. Looked for each time
/// Settings comes to the front.
struct ArcImportButton: View {
    let fileExists: Bool
    @Environment(\.showArcImport) private var showArcImport

    var body: some View {
        if fileExists {
            LabeledContent {
                Button("Import from Arc…") { showArcImport() }
            } label: {
                Text("Arc")
                Text("Adds the pinned tabs and folders of your Arc spaces to Safari profiles.")
            }
        }
    }
}

/// The import from Arc window (#87): one row per Arc space, with what it holds and the Safari profile it goes to.
struct ArcImportWindow: View {
    let model: ArcImportModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.phase {
            case .reading:
                message("Looking at your Arc spaces…", detail: nil, progress: true)
            case .importing:
                message("Importing…", detail: nil, progress: true)
            case .saving:
                message("Arc is writing its file right now.", detail: "Wait a moment, then click Refresh.", refresh: true)
            case .unreadable:
                message("Side Tabs can't read Arc's file.",
                        detail: "It's laid out in a way Side Tabs doesn't know, so nothing can be imported from it.", refresh: true)
            case .cannotOpen:
                message("Side Tabs couldn't open Arc's file.",
                        detail: "macOS didn't let it read the file. Check that Arc is installed for this user, then click Refresh.", refresh: true)
            case .missing:
                message("Arc's file isn't there anymore.", detail: nil, refresh: true)
            case .failed:
                message("Nothing was imported.", detail: "Side Tabs couldn't make a copy of its saved bookmarks first.", refresh: true)
            case .imported(let outcome, let backup):
                imported(outcome, backup: backup)
            case .read(let sidebar):
                preview(sidebar)
            }
        }
        .frame(width: 560)
    }

    // MARK: - Messages

    private func message(_ text: String, detail: String?, progress: Bool = false, refresh: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if progress {
                    ProgressView().controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(text).font(.headline)
                    if let detail {
                        Text(detail)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Spacer()
                if refresh {
                    Button("Refresh") { model.read() }
                }
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
    }

    private func imported(_ outcome: ArcImport.Outcome, backup: URL?) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Imported \(Self.summary(outcome)).").font(.headline)
                    if let backup {
                        Text("Your bookmarks from before were saved as “\(backup.lastPathComponent)”, next to Side Tabs' state.json.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }

    // MARK: - The preview

    private func preview(_ sidebar: ArcSidebar) -> some View {
        let flow = model.flow
        return VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if flow.asksToCreate(sidebar) {
                        CreateProfilesQuestion(model: model, spaces: flow.spacesWithoutProfile(sidebar))
                    } else if flow.createAnswer == .creating {
                        CreatingProfiles(model: model)
                    }
                } header: {
                    Text("Pick a Safari profile for each Arc space. Its pinned tabs and folders go at the end of that profile's Pinned list, and its Arc profile's Favorites at the end of the profile's Favorites. Unpinned tabs stay in Arc, and nothing opens in Safari.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textCase(nil)
                }

                Section("Arc spaces") {
                    if sidebar.spaces.isEmpty {
                        Text("Arc has no spaces.").foregroundStyle(.secondary)
                    }
                    ForEach(sidebar.spaces) { space in
                        SpaceRow(model: model, flow: flow, space: space)
                    }
                }

                let notReady = flow.profiles.filter { !flow.isReady($0) }
                if !notReady.isEmpty {
                    Section {
                        ForEach(notReady) { profile in
                            NotReadyRow(model: model, profile: profile, label: flow.label(profile), reason: flow.notReady(profile))
                        }
                    } header: {
                        Text("Not ready yet")
                    } footer: {
                        Text("A profile can be picked once Side Tabs is on in it and Side Tabs has seen one of its windows.")
                            .foregroundStyle(.secondary)
                    }
                }

                SkippedSection(sidebar: sidebar)
            }
            .formStyle(.grouped)
            // Shorter only where the screen is (FittedWindow); the buttons below always show.
            .frame(idealHeight: 240, maxHeight: 520)

            Divider()
            HStack(spacing: 8) {
                Button("Refresh") { model.read() }
                    .help("Reads Arc's file again")
                Spacer()
                let preview = flow.preview(sidebar)
                if !preview.isEmpty {
                    Text("Adds \(Self.summary(preview))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Import") { model.runImport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.canImport(sidebar))
            }
            .padding(16)
        }
    }

    /// "3 pinned items, 1 folder and 8 favorites".
    static func summary(_ outcome: ArcImport.Outcome) -> String {
        var parts: [String] = []
        if outcome.pinnedItems > 0 { parts.append(count(outcome.pinnedItems, "pinned item", "pinned items")) }
        if outcome.folders > 0 { parts.append(count(outcome.folders, "folder", "folders")) }
        if outcome.favorites > 0 { parts.append(count(outcome.favorites, "favorite", "favorites")) }
        if parts.isEmpty { return "nothing" }
        if parts.count == 1 { return parts[0] }
        return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    }

    static func count(_ number: Int, _ one: String, _ many: String) -> String {
        "\(number) \(number == 1 ? one : many)"
    }
}

/// One Arc space: its name, what it holds, and the Safari profile it goes to.
private struct SpaceRow: View {
    let model: ArcImportModel
    let flow: ArcImportFlow
    let space: ArcSidebar.Space

    var body: some View {
        let choice = flow.choice(for: space)
        LabeledContent {
            HStack(spacing: 6) {
                if flow.isBeingCreated(space) {
                    status(choice)
                }
                ProfileMenu(model: model, flow: flow, space: space, choice: choice)
                    .frame(width: 190)
            }
        } label: {
            Text(space.displayName)
            Text(details(choice))
        }
    }

    @ViewBuilder
    private func status(_ choice: ArcImportFlow.Choice) -> some View {
        switch choice {
        case .profile:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .help("Its profile is ready")
        case .awaiting:
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
                .help("Waiting for its profile")
        case .skip, .notReady:
            EmptyView()
        }
    }

    private func details(_ choice: ArcImportFlow.Choice) -> String {
        var parts = [
            ArcImportWindow.count(space.pinnedItemCount, "pinned item", "pinned items"),
            ArcImportWindow.count(space.folderCount, "folder", "folders")
        ]
        if !space.skipped.isEmpty {
            parts.append("\(space.skipped.count) skipped")
        }
        var text = parts.joined(separator: ", ")
        switch choice {
        case .notReady(let profile):
            text += ". “\(flow.label(profile))” isn't ready, so Import waits."
        case .awaiting:
            text += ". Waiting for its profile."
        case .skip:
            if flow.picks[space.id] == nil, let namesake = flow.namesake(of: space), !flow.isReady(namesake) {
                text += ". “\(flow.label(namesake))” isn't ready yet."
            }
        case .profile:
            break
        }
        return text
    }
}

/// A space's Safari profile: Don't import, or a profile, of which only ready ones can be picked.
private struct ProfileMenu: View {
    let model: ArcImportModel
    let flow: ArcImportFlow
    let space: ArcSidebar.Space
    let choice: ArcImportFlow.Choice

    var body: some View {
        Menu {
            Button("Don't import") { model.pick(.skip, for: space) }
            Divider()
            ForEach(flow.profiles) { profile in
                let ready = flow.isReady(profile)
                Button {
                    model.pick(.profile(profile.id), for: space)
                } label: {
                    Text(ready ? flow.label(profile) : "\(flow.label(profile)) (not ready)")
                }
                .disabled(!ready)
            }
        } label: {
            Text(label)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var label: String {
        switch choice {
        case .skip: "Don't import"
        case .profile(let profile): flow.label(profile)
        case .notReady(let profile): "\(flow.label(profile)) (not ready)"
        case .awaiting: "Waiting…"
        }
    }
}

/// A Safari profile that can't be picked yet, why, and what to do about it.
private struct NotReadyRow: View {
    let model: ArcImportModel
    let profile: ArcImportProfile
    let label: String
    let reason: ArcImportFlow.NotReady?

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                if reason == .unmatched {
                    Button("Open a Window") { model.openWindow(of: profile) }
                        .help("Opens a window of this profile in Safari, so Side Tabs can match it")
                }
                Button("Turn On Side Tabs…") { model.turnOnSideTabs(in: profile) }
                    .help("Opens this profile's extensions in Safari Settings")
            }
        } label: {
            Text(label)
            switch reason {
            case .off?:
                Text("Side Tabs is off in this profile.")
            case .unmatched?:
                Text("Side Tabs is off in this profile, or hasn't seen a window of it yet.")
            case nil:
                EmptyView()
            }
        }
    }
}

/// "Create Safari profiles for these first?", for the spaces no profile is named after.
private struct CreateProfilesQuestion: View {
    let model: ArcImportModel
    let spaces: [ArcSidebar.Space]

    var body: some View {
        let names = spaces.map { "“\($0.displayName)”" }
        VStack(alignment: .leading, spacing: 8) {
            Text("Create Safari profiles for these first?").font(.headline)
            Text(ListFormatter.localizedString(byJoining: names))
                .fixedSize(horizontal: false, vertical: true)
            Text("Side Tabs opens Safari's Manage Profiles. Add a profile for each of these spaces, ideally with its name, and tick Side Tabs in the profile's Extensions tab. When you close Safari's Settings, Side Tabs opens a window in each new profile and picks it here once it's ready.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("No") { model.declineCreating() }
                Button("Create Profiles…") { model.createProfiles() }
            }
        }
        .padding(.vertical, 4)
    }
}

/// While "Create Safari profiles" waits for the new profiles.
private struct CreatingProfiles: View {
    let model: ArcImportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if model.flow.opening != nil {
                    ProgressView().controlSize(.small)
                    Text("Opening a window in a new profile…").font(.headline)
                } else {
                    Text("Waiting for the new profiles").font(.headline)
                }
            }
            Text("In Safari's Settings → Profiles, add a profile for each space marked with a clock, and tick Side Tabs in its Extensions tab. Then close Safari's Settings. Each space is checked off once its profile is ready; Import waits until then, or until it's set to Don't import.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Stop Waiting") { model.stopWaiting() }
                Button("Open Manage Profiles") { model.openManageProfiles() }
            }
        }
        .padding(.vertical, 4)
    }
}

/// What doesn't come in: each space's skipped items and unpinned tabs, and Favorites' skipped items.
private struct SkippedSection: View {
    let sidebar: ArcSidebar

    var body: some View {
        let spaces = sidebar.spaces.filter { !$0.skipped.isEmpty || $0.unpinnedCount > 0 }
        let favorites = sidebar.skippedFavorites.sorted { $0.key < $1.key }.flatMap(\.value)
        if !spaces.isEmpty || !favorites.isEmpty {
            Section("Not imported") {
                ForEach(spaces) { space in
                    DisclosureGroup {
                        if space.unpinnedCount > 0 {
                            Text("\(ArcImportWindow.count(space.unpinnedCount, "unpinned tab", "unpinned tabs")) (Today)")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(Array(space.skipped.enumerated()), id: \.offset) { _, item in
                            SkippedRow(item: item)
                        }
                    } label: {
                        Text("\(space.displayName): \(space.skipped.count + space.unpinnedCount)")
                    }
                }
                if !favorites.isEmpty {
                    DisclosureGroup {
                        ForEach(Array(favorites.enumerated()), id: \.offset) { _, item in
                            SkippedRow(item: item)
                        }
                    } label: {
                        Text("Favorites: \(favorites.count)")
                    }
                }
            }
        }
    }
}

private struct SkippedRow: View {
    let item: ArcSidebar.Skipped

    var body: some View {
        LabeledContent(item.title) {
            Text(item.label).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }
}
