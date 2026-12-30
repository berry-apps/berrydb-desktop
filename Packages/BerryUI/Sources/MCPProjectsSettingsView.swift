import AppKit
import BerryStore
import SwiftUI

/// Sizes of the Settings pane and of the editor sheet presented over it. The
/// sheet must stay inside the Settings window, whose size follows the pane;
/// at 620 points the sheet ran past the window's bottom edge. At the sizes
/// below the sheet fits in the running app and the footer buttons stay in
/// view while the form scrolls.
private enum MCPSettingsLayout {
    static let paneWidth = SettingsPaneLayout.width
    static let paneHeight = SettingsPaneLayout.height
    static let sheetWidth: CGFloat = 540
    static let sheetHeight: CGFloat = 500
}

/// The "AI Agents" settings tab: the MCP projects that coding agents reach
/// through the `berrydb-mcp` helper. Opens its own store connection
/// the first time the tab appears; the store file allows several
/// connections, the same way the AI panel keeps its own.
public struct MCPProjectsSettingsView: View {
    @State private var model: MCPProjectsSettingsModel?
    @State private var openError: String?

    public init() {}

    public var body: some View {
        Group {
            if let model {
                MCPProjectsPane(model: model)
            } else if let openError {
                Text(openError)
                    .foregroundStyle(.red)
                    .padding(16)
            } else {
                ProgressView()
            }
        }
        .frame(width: MCPSettingsLayout.paneWidth, height: MCPSettingsLayout.paneHeight)
        .onAppear(perform: openOrReload)
    }

    /// Reloads on every appearance so connections saved in the main window
    /// since the tab was last shown are listed.
    private func openOrReload() {
        if let model {
            model.reload()
            return
        }
        do {
            model = MCPProjectsSettingsModel(store: try StoreUpgrade.shared.open())
        } catch {
            openError = L("The BerryDB store could not be opened: \(error.localizedDescription)")
        }
    }
}

/// The project being edited in the sheet; `isNew` hides Delete.
private struct MCPProjectEditorRequest: Identifiable {
    var draft: MCPProjectsSettingsModel.Draft
    var isNew: Bool
    var id: UUID { draft.id }
}

private struct MCPProjectsPane: View {
    @ObservedObject var model: MCPProjectsSettingsModel
    @State private var editing: MCPProjectEditorRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("AI Agents")).font(.headline)
            Text(L("Coding agents read schema and graph metadata of the connections assigned to a project through the berrydb-mcp helper. The folder an agent works in selects the project."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // The helper declares no `listChanged` tools capability, so it
            // sends no list-changed notification
            // (https://modelcontextprotocol.io/specification/2025-11-25/server/tools#capabilities),
            // and a host that keeps the tool list it fetched at session start
            // never learns that a project became available.
            Text(L("An agent can keep the tool list it loaded when its session started. If it does not see BerryDB’s tools after a change here, start a new agent session."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(L("Start BerryDB in the background for AI tools"), isOn: Binding(
                get: { model.launchesAppInBackground },
                set: { model.setLaunchesAppInBackground($0) }
            ))
            Text(L("When an agent starts while BerryDB is closed, the berrydb-mcp helper opens BerryDB without a window. When this is off, the agent is told that BerryDB is not running."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(model.projects) { project in
                row(project)
            }
            .overlay {
                if model.projects.isEmpty {
                    Text(L("No MCP projects yet")).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button(L("New Project…")) {
                    model.errorMessage = nil
                    editing = MCPProjectEditorRequest(draft: model.draftForNewProject(), isNew: true)
                }
                Spacer()
            }
            if let error = model.errorMessage, editing == nil {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .sheet(item: $editing) { request in
            MCPProjectEditorSheet(model: model, draft: request.draft, isNew: request.isNew)
        }
    }

    private func row(_ project: MCPProject) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name)
                Text(L("Connections: \(project.profiles.count)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.unverifiedProjectIDs.contains(project.id) {
                // The stored enabled flag is unverified. The helper still
                // selects the project and serves its metadata, with live
                // reads off and integrity reported as unavailable. The
                // editing copy opens disabled, and saving keeps it disabled
                // unless Enabled is turned on first, as the editor says.
                Text(L("Not verified — save to confirm"))
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(project.isEnabled ? L("Enabled") : L("Disabled"))
                    .font(.caption)
                    .foregroundStyle(project.isEnabled ? Color.green : Color.secondary)
            }
            Button(L("Edit…")) { edit(project) }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { edit(project) }
    }

    private func edit(_ project: MCPProject) {
        model.errorMessage = nil
        guard let draft = model.draft(for: project.id) else { return }
        editing = MCPProjectEditorRequest(draft: draft, isNew: false)
    }
}

struct MCPProjectEditorSheet: View {
    @ObservedObject var model: MCPProjectsSettingsModel
    @State var draft: MCPProjectsSettingsModel.Draft
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var rootError: String?
    @State private var confirmDelete = false
    /// The redacted-columns fields as typed, by profile.
    @State private var redactionText: [UUID: String] = [:]
    /// The expiry the user chose per profile, as an index into
    /// `productionConsentDurations`. Only a pick or a renewal writes it to
    /// the draft, so an untouched draft keeps the stored expiry.
    @State private var consentDurationIndex: [UUID: Int] = [:]
    /// The "Add Connection…" popover and the text typed into its search field.
    @State private var isPickingConnection = false
    @State private var connectionQuery = ""

    init(model: MCPProjectsSettingsModel, draft: MCPProjectsSettingsModel.Draft, isNew: Bool) {
        self.model = model
        _draft = State(initialValue: draft)
        self.isNew = isNew
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form {
                TextField(L("Name"), text: $draft.name)
                if let notice = model.renameNotice(for: draft) {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle(L("Enabled"), isOn: $draft.isEnabled)
                if model.unverifiedProjectIDs.contains(draft.id) {
                    Text(L("This project opened disabled because its saved settings could not be verified. Turn Enabled on and save to confirm them."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                rootsSection
                connectionsSection
                if !isNew { activitySection }
                snippetsSection
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .frame(width: MCPSettingsLayout.sheetWidth, height: MCPSettingsLayout.sheetHeight)
        .confirmationDialog(L("Delete this MCP project?"), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(L("Delete"), role: .destructive) {
                if model.delete(id: draft.id) { dismiss() }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Coding agents working in its folders will no longer find a project."))
        }
    }

    private var header: some View {
        HStack {
            Text(isNew ? L("New MCP Project") : L("Edit MCP Project")).font(.headline)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                if !isNew {
                    Button(L("Delete…"), role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button(L("Cancel"), role: .cancel) {
                    // Clears an error left by a failed save and refreshes the
                    // verification marks after a key that save may already
                    // have rotated. A successful Save or Delete reloads
                    // inside the model instead, so each path reloads once.
                    model.reload()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(L("Save")) {
                    if model.save(draft) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
    }

    private var rootsSection: some View {
        Section(L("Workspace Folders")) {
            Text(L("Add every folder whose code uses these connections. Subfolders and worktrees inside a folder are included."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(draft.workspaceRoots, id: \.self) { root in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(root)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(root)
                        Spacer()
                        Button {
                            draft.workspaceRoots.removeAll { $0 == root }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Remove"))
                        .accessibilityLabel(L("Remove"))
                    }
                    if MCPProjectsSettingsModel.isHomeDirectory(root) {
                        Text(L("This is your home folder: every repository inside it selects this project unless another project has a more specific folder."))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            Button(L("Add Folder…"), action: addFolder)
            if let rootError {
                Text(rootError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The project's connections, each with a remove button and its
    /// live-read settings, and a picker that adds one more. Only the
    /// assigned connections are listed, so the editor stays short however
    /// many connections are saved; the picker searches the rest.
    private var connectionsSection: some View {
        Section(L("Connections")) {
            let assigned = model.assignedProfiles(in: draft)
            if assigned.isEmpty {
                Text(model.profiles.isEmpty ? L("No saved connections yet.") : L("No connections assigned yet."))
                    .foregroundStyle(.secondary)
            }
            ForEach(assigned) { profile in
                let detail = MCPProjectsSettingsModel.connectionRowDetail(for: profile)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(profile.name)
                            if detail.isProduction {
                                ProductionBadge()
                            }
                        }
                        Text(detail.text).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        membership(of: profile.id).wrappedValue = false
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(L("Remove from this project"))
                    .accessibilityLabel(L("Remove from this project"))
                }
                if MCPProjectsSettingsModel.supportsLiveRead(profile) {
                    liveReadSettings(for: profile, isProduction: detail.isProduction)
                }
                if MCPProjectsSettingsModel.hasSchemaTexts(profile) {
                    textSettings(for: profile)
                }
            }
            connectionPicker
            Text(L("Schema and graph metadata of these connections, and the rows of live reads, become visible to coding agents you configure and to their model providers."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L("Every program that runs under your user account can read an enabled project through the berrydb-mcp helper, including its live reads; workspace folders only select the project and do not limit who can read it."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One button that opens a searchable list of the connections the
    /// project does not have yet; picking one adds it to the list above.
    private var connectionPicker: some View {
        let nothingLeft = !model.profiles.isEmpty && model.assignableProfiles(in: draft, matching: "").isEmpty
        return HStack(spacing: 8) {
            Button {
                connectionQuery = ""
                isPickingConnection = true
            } label: {
                Label(L("Add Connection…"), systemImage: "plus.circle")
            }
            .disabled(model.profiles.isEmpty || nothingLeft)
            .popover(isPresented: $isPickingConnection, arrowEdge: .bottom) {
                MCPConnectionPicker(model: model, draft: draft, query: $connectionQuery) { profile in
                    membership(of: profile.id).wrappedValue = true
                    isPickingConnection = false
                }
            }
            if nothingLeft {
                Text(L("Every saved connection is already in this project."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var activitySection: some View {
        Section {
            if model.activity.isEmpty {
                Text(L("No activity recorded yet.")).foregroundStyle(.secondary)
            }
            ForEach(model.activity) { row in
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(row.at, format: .dateTime.month().day().hour().minute())
                        Text(row.host)
                        Text(row.tool)
                        if let connection = row.connection {
                            Text(connection)
                        } else if row.connectionRemoved {
                            Text(L("connection removed")).foregroundStyle(.orange)
                        }
                    }
                    .font(.caption.monospacedDigit())
                    Text(MCPProjectsSettingsModel.activityLine(row))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(L("Written by BerryDB to mcp-audit.jsonl in its data folder for every tool call an agent makes. For visibility only: any process running as you can edit it."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            HStack {
                Text(L("Recent Activity"))
                Spacer()
                Button(L("Refresh")) {
                    Task { await model.loadActivity(for: draft.id) }
                }
            }
        }
        .task(id: draft.id) { await model.loadActivity(for: draft.id) }
    }

    /// The live-read settings of an assigned profile, indented under its
    /// row. The redactions are shown while live reads are on, and for a
    /// connection whose saved settings could not be verified also while they
    /// are off (`showsRedactions`); the production notice only while live
    /// reads are on; the production consent while a save would turn them on
    /// or renew their expiry (`needsProductionConsent`), and the privilege
    /// check's result only while a save would turn them on, since `save`
    /// asks for neither for live reads that stay on unchanged.
    @ViewBuilder
    private func liveReadSettings(for profile: ConnectionProfile, isProduction: Bool) -> some View {
        let id = profile.id
        let turnsOn = MCPProjectsSettingsModel.turnsLiveReadsOn(id, in: draft)
        let isDynamoDB = profile.driver == .dynamodb
        Group {
            if model.unverifiedProfileIDs[draft.id]?.contains(id) == true {
                Text(isDynamoDB
                    ? L("The server or sign-in of this connection was changed, or its saved settings could not be verified, so its live reads are off. Review its redacted attributes before saving.")
                    : L("The server or sign-in of this connection was changed, or its saved settings could not be verified, so its live reads are off. Review its redacted columns before saving."))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(L("Live reads"), isOn: liveRead(of: profile))
            if model.showsRedactions(for: id, in: draft) {
                TextField(isDynamoDB ? L("Redacted attributes") : L("Redacted columns"), text: redactedColumns(of: id))
                Text(isDynamoDB
                    ? L("Values of these top-level attributes are removed before an agent sees them. Nested values are not inspected; use IAM to keep sensitive attributes out of reach.")
                    : L("Values in these result columns are replaced before an agent sees them. A column read under another name is not redacted; use database column privileges for sensitive columns."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if draft.access[id]?.liveRead == true {
                if isDynamoDB {
                    Text(L("BerryDB cannot check this connection’s IAM permissions. Use an access key limited to dynamodb:ListTables (used by the connection check), dynamodb:DescribeTable and dynamodb:Query on the tables the agent may read."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isProduction {
                    Text(isDynamoDB
                        ? L("Live reads on a production DynamoDB table consume its read capacity and can throttle your application. Point this connection at a replica or an on-demand table where you can.")
                        : L("Live reads on a production database use its resources and take shared locks, which can delay migrations. Point this connection at a read replica where you can."))
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isProduction, MCPProjectsSettingsModel.needsProductionConsent(id, in: draft) {
                    Toggle(
                        isDynamoDB
                            ? L("I reviewed the redacted attributes and accept reads on this production database")
                            : L("I reviewed the redacted columns and accept reads on this production database"),
                        isOn: acknowledgment(.production(id))
                    )
                }
                if isProduction {
                    productionConsentExpiry(for: id)
                }
                if turnsOn {
                    privilegeStatus(of: id, isProduction: isProduction)
                }
            }
        }
        .padding(.leading, 20)
    }

    /// Whether agents get the texts of the schema of an assigned profile. It
    /// says itself why the setting is off again: what live reads say names
    /// only them, and a connection can have shared nothing but texts.
    @ViewBuilder
    private func textSettings(for profile: ConnectionProfile) -> some View {
        let id = profile.id
        Group {
            Toggle(L("Share defaults, comments, checks and view queries"), isOn: Binding(
                get: { draft.access[id]?.sharesTexts ?? false },
                set: { draft.access[id, default: .init()].sharesTexts = $0 }
            ))
            Text(L("This includes the conditions and expressions of indexes, exclusion constraints, the expressions of generated columns and the arguments of virtual tables, in the schema and in its recorded changes. These texts can contain values from your data. While this is off, agents see the names, types with the values an ENUM lists, keys, indexes and rules of tables, and only that such a text exists."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.unverifiedProfileIDs[draft.id]?.contains(id) == true {
                Text(L("The server or sign-in of this connection was changed, or its saved settings could not be verified, so these texts are not shared."))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.leading, 20)
    }

    /// The consent lasts a limited time. A renewal clears the acknowledgment
    /// so the user has to confirm again before the new expiry can be saved.
    @ViewBuilder
    private func productionConsentExpiry(for id: UUID) -> some View {
        let durations = MCPProjectsSettingsModel.productionConsentDurations
        let defaultIndex = durations.firstIndex { $0.duration == MCPProjectsSettingsModel.defaultProductionConsent } ?? 0
        let index = consentDurationIndex[id] ?? defaultIndex
        Picker(L("Live reads expire after"), selection: Binding(
            get: { index },
            set: { picked in
                consentDurationIndex[id] = picked
                setConsentExpiry(of: id, index: picked)
            }
        )) {
            ForEach(durations.indices, id: \.self) { Text(durations[$0].label).tag($0) }
        }
        switch model.liveReadStatus(for: id, in: draft) {
        case .none:
            EmptyView()
        case let .until(date):
            Text(L("Live reads until \(date.formatted(date: .abbreviated, time: .shortened))"))
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .expired(date):
            Text(L("Live reads expired \(date.formatted(date: .abbreviated, time: .shortened))"))
                .font(.caption)
                .foregroundStyle(.orange)
        }
        if draft.verifiedLiveReads.contains(id) {
            Button(L("Renew")) {
                setConsentExpiry(of: id, index: index)
                draft.acknowledged.remove(.production(id))
            }
        }
    }

    private func setConsentExpiry(of id: UUID, index: Int) {
        let durations = MCPProjectsSettingsModel.productionConsentDurations
        guard durations.indices.contains(index) else { return }
        let seconds = Double(durations[index].duration.components.seconds)
        draft.access[id, default: .init()].liveReadUntil = model.currentDate().addingTimeInterval(seconds)
    }

    @ViewBuilder
    private func privilegeStatus(of profileID: UUID, isProduction: Bool) -> some View {
        switch model.privilegeStates[profileID] ?? .notChecked {
        case .notChecked, .readOnlyRole:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("Checking this connection’s privileges…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .writableRole(findings):
            Text(L("This database user can change data (\(findings.joined(separator: ", "))). BerryDB runs every agent query in a read-only transaction, but a read-only database user is the safer setup."))
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if isProduction {
                Text(L("Live reads stay off on this production connection while its database user can write. Use a SELECT-only role or a read replica."))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Toggle(L("Use this connection for live reads anyway"), isOn: acknowledgment(.writableRole(profileID)))
            }
        case let .failed(message):
            Text(L("BerryDB could not check this user’s privileges: \(message)"))
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(L("Use this connection for live reads anyway"), isOn: acknowledgment(.writableRole(profileID)))
        }
    }

    private var snippetsSection: some View {
        Section(L("Agent Setup")) {
            let snippets = model.configurationSnippets(project: draft.id)
            if let unavailable = model.agentSetupUnavailableReason {
                Text(unavailable)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(L("Each user-level command adds an entry named berrydb to the agent’s user configuration; run one of them once per agent. The shared entry works in every repository and selects the project from the agent’s folder."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.isSaved(draft.id) {
                    Text(L("An entry marked “always this project” serves this project in every folder the agent works in, whatever workspace folders would select, except in a repository with its own entry."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(snippets.enumerated()), id: \.offset) { _, snippet in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(snippet.host).font(.caption).fontWeight(.semibold)
                            Spacer()
                            Button(L("Copy")) { copy(snippet.text) }
                                .buttonStyle(.borderless)
                        }
                        Text(snippet.text)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        if let caption = snippet.caption {
                            Text(caption)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                // The model's per-repository entries cover Claude Code and
                // Codex only; `configurationSnippets` records why Antigravity
                // has none.
                if model.isSaved(draft.id) {
                    Text(L("Antigravity has no per-repository entry: version 1.3.1 reads MCP servers only from its user configuration and plugins."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func membership(of profileID: UUID) -> Binding<Bool> {
        Binding(
            get: { draft.profileIDs.contains(profileID) },
            set: { isOn in
                if !isOn {
                    draft.profileIDs.removeAll { $0 == profileID }
                } else if !draft.profileIDs.contains(profileID) {
                    draft.profileIDs.append(profileID)
                }
            }
        )
    }

    /// Turning live reads on starts the privilege check when the model asks
    /// for one; `save` refuses the draft until the check has a result.
    private func liveRead(of profile: ConnectionProfile) -> Binding<Bool> {
        let model = model
        return Binding(
            get: { draft.access[profile.id]?.liveRead ?? false },
            set: { isOn in
                var updated = draft
                updated.access[profile.id, default: .init()].liveRead = isOn
                draft = updated
                if isOn, MCPProjectsSettingsModel.startsPrivilegeCheck(for: profile, in: updated) {
                    Task { await model.checkPrivileges(of: profile.id) }
                }
            }
        )
    }

    /// The field keeps the text as typed, and the draft the columns parsed
    /// from it: deriving the text from the parsed list would drop a comma
    /// or space the moment it is typed.
    private func redactedColumns(of profileID: UUID) -> Binding<String> {
        Binding(
            get: {
                redactionText[profileID]
                    ?? (draft.access[profileID]?.redactedColumns ?? []).joined(separator: ", ")
            },
            set: { text in
                redactionText[profileID] = text
                draft.access[profileID, default: .init()].redactedColumns =
                    MCPProjectsSettingsModel.redactedColumns(from: text)
            }
        )
    }

    private func acknowledgment(_ acknowledgment: MCPProjectsSettingsModel.Acknowledgment) -> Binding<Bool> {
        Binding(
            get: { draft.acknowledged.contains(acknowledgment) },
            set: { isOn in
                if isOn {
                    draft.acknowledged.insert(acknowledgment)
                } else {
                    draft.acknowledged.remove(acknowledgment)
                }
            }
        )
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let addition = MCPProjectsSettingsModel.addingRoots(panel.urls.map(\.path), to: draft.workspaceRoots)
        draft.workspaceRoots = addition.roots
        rootError = addition.rejections.isEmpty ? nil : addition.rejections.joined(separator: "\n")
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// The searchable list behind "Add Connection…": a filter field over the
/// name, host, database, group and driver, and the matching connections.
/// A click, or Return for the first match, adds the connection.
private struct MCPConnectionPicker: View {
    @ObservedObject var model: MCPProjectsSettingsModel
    let draft: MCPProjectsSettingsModel.Draft
    @Binding var query: String
    let onPick: (ConnectionProfile) -> Void
    @FocusState private var isSearchFocused: Bool

    private var candidates: [ConnectionProfile] {
        model.assignableProfiles(in: draft, matching: query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(L("Search connections"), text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($isSearchFocused)
                .onSubmit {
                    if let first = candidates.first { onPick(first) }
                }
            if candidates.isEmpty {
                Text(L("No connections match.")).font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(candidates) { profile in
                            let detail = MCPProjectsSettingsModel.connectionRowDetail(for: profile)
                            Button {
                                onPick(profile)
                            } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(profile.name)
                                        if detail.isProduction {
                                            ProductionBadge()
                                        }
                                    }
                                    Text([detail.text, profile.shownHost].compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(12)
        .frame(width: 320)
        .onAppear { isSearchFocused = true }
    }
}
