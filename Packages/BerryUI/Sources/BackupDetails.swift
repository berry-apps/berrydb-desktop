import BerryCore
import BerryDriverKit
import SwiftUI

/// What a backup says about itself, for the list. Nil stands for what it does
/// not say, as those of earlier versions.
struct BackupDetails: Hashable, Sendable {
    enum State: Sendable {
        case complete
        /// Something was left out, which `missing` names.
        case incomplete
        /// Its end is missing, or it cannot be read.
        case cutOff
        case unknown
    }

    struct Missing: Hashable, Sendable {
        var name: String
        var reason: String
    }

    /// With its version.
    var server: String?
    var database: String?
    var hasStructure: Bool?
    var hasData: Bool?
    var objects: Int?
    var state = State.unknown
    /// The first of what was left out; `missingCount` is all.
    var missing: [Missing] = []
    var missingCount = 0
    /// Whether all tables are from the same moment.
    var isOneMoment: Bool?
    /// Tables that are not, though the backup is.
    var withoutTransactions: [String] = []

    init() {}

    init(_ info: BackupFileInfo) {
        if case .format2(let header)? = info.header {
            let engine = DriverRegistry.driverType(for: header.engine)?.displayName ?? header.engine.rawValue
            server = header.server == "unknown" ? engine : "\(engine) \(header.server)"
            isOneMoment = header.consistency == .snapshot
        }
        if let contents = info.contents {
            database = contents.database
            hasStructure = contents.hasStructure
            hasData = contents.hasData
            objects = contents.objects
            missing = contents.leftOut.map { Missing(name: "\($0.kind) \($0.name)", reason: leftOutReason($0)) }
            missingCount = contents.leftOutCount
            withoutTransactions = contents.withoutTransactions
        }
        switch info.isComplete {
        case false?: state = .cutOff
        case true? where info.contents != nil: state = missingCount == 0 ? .complete : .incomplete
        default: state = .unknown
        }
    }

    var stateText: String {
        switch state {
        case .complete: L("Complete")
        case .incomplete: L("Incomplete")
        case .cutOff: L("Damaged")
        case .unknown: L("unknown")
        }
    }

    var contentsText: String? {
        switch (hasStructure, hasData) {
        case (true?, true?): L("Structure and data")
        case (true?, _): L("Structure")
        case (_, true?): L("Data")
        default: nil
        }
    }

    /// What the list shows in columns that a narrow window cuts off.
    var summary: String {
        [server, database, contentsText, objects.map { L("\($0) object(s)") }].compactMap(\.self).joined(separator: " · ")
    }
}

/// Why a backup does not hold an object.
func leftOutReason(_ item: SchemaDump.LeftOut) -> String {
    switch item.reason {
    case .notSupported: L("This app cannot write it.")
    case .otherDatabase: L("It is in another database, and the file is for one.")
    case .mayHoldSecret: L("Its definition can hold a password or a key.")
    case .notFound: L("It was not found, or its definition cannot be read.")
    case .needs(let object): L("It was not chosen, and \(object) needs it.")
    case .hiddenRows: L("A row security policy may hide rows of it from this user.")
    case .unknownPosition: L("This user may not read it, so the sequence starts again after a restore.")
    }
}

/// How a check of a backup ended, in words.
func checkText(_ finding: BackupCheck.Finding) -> String {
    switch finding {
    case .whole: L("Checked: the backup is as it was written.")
    case .notRecorded: L("Checked: it can be read to its end, but it has no checksum to compare.")
    case .damaged: L("Checked: the backup is damaged or was cut off. It cannot be restored.")
    }
}

func checkSymbol(_ finding: BackupCheck.Finding) -> String {
    switch finding {
    case .whole: "checkmark.seal"
    case .notRecorded: "questionmark.circle"
    case .damaged: "xmark.octagon"
    }
}

/// Shown instead of closing New Backup, so that a backup with a hole in it
/// does not look like a whole one.
struct IncompleteBackupView: View {
    let missing: [BackupDetails.Missing]
    var onDone: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Label(L("The backup is saved, but it is not complete"), systemImage: "exclamationmark.triangle")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            Divider()
            List(missing, id: \.self) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name).textSelection(.enabled)
                    Text(item.reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                Text(L("The backup file names these, too.")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("Done"), action: onDone)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(width: 500, height: 480)
    }
}

/// What the selected backup holds and what it does not.
struct BackupDetailsView: View {
    let file: BackupFile
    /// How the last check of it ended.
    let finding: BackupCheck.Finding?

    var body: some View {
        let details = file.details
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: file.name).font(.callout.weight(.medium)).textSelection(.enabled)
                if !details.summary.isEmpty { Text(verbatim: details.summary).font(.caption).textSelection(.enabled) }
                if let finding {
                    Label(checkText(finding), systemImage: checkSymbol(finding)).font(.caption)
                }
                if let isOneMoment = details.isOneMoment {
                    Text(isOneMoment ? L("All tables from the same moment") : L("Tables were read one after another")).font(.caption)
                }
                if !details.withoutTransactions.isEmpty {
                    Text(BackupReadingText.exceptions(details.withoutTransactions)).font(.caption)
                }
                switch details.state {
                case .complete: Text(L("Nothing was left out.")).font(.caption)
                case .unknown: if details.objects == nil { Text(L("This backup does not say what it holds.")).font(.caption) }
                case .cutOff: Text(L("Its end is missing. It may have been cut off.")).font(.caption)
                case .incomplete:
                    Text(L("Not in this backup: \(details.missingCount)")).font(.caption.weight(.medium))
                    ForEach(details.missing, id: \.self) { item in
                        Text(verbatim: item.name + ": " + item.reason).font(.caption).textSelection(.enabled)
                    }
                    if details.missingCount > details.missing.count {
                        Text(L("\(details.missingCount - details.missing.count) more are named in the file.")).font(.caption)
                    }
                }
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(height: 145)
    }
}

/// The name, the folder and the compression of a new backup.
struct BackupDestinationFields: View {
    @Binding var name: String
    @Binding var isCompressed: Bool
    @Binding var location: BackupLocation
    /// Nil where the folder is fixed.
    let locations: BackupLocations?
    @State private var problem: String?

    var body: some View {
        TextField(L("Name"), text: $name)
        if let locations {
            LabeledContent(L("Location")) {
                HStack(spacing: 6) {
                    Text(verbatim: location.isChosen ? location.url.path(percentEncoded: false) : L("BerryDB’s own folder"))
                        .lineLimit(1).truncationMode(.middle).help(location.url.path(percentEncoded: false))
                    Spacer(minLength: 0)
                    if location.isChosen { Button(L("Use Own Folder")) { choose(nil, in: locations) } }
                    Button(L("Choose…")) { pick(in: locations) }
                }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        Toggle(L("Compress"), isOn: $isCompressed)
    }

    private func pick(in locations: BackupLocations) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = L("Choose")
        if panel.runModal() == .OK, let folder = panel.url { choose(folder, in: locations) }
    }

    private func choose(_ folder: URL?, in locations: BackupLocations) {
        do {
            try locations.choose(folder)
            location = locations.current
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
