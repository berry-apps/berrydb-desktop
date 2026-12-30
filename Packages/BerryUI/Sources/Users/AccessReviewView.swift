import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// Which accounts reach further than they seem, what was not checked, and what
/// was checked without a finding.
struct AccessReviewView<ActionMenu: View, ActionItems: View>: View {
    @Bindable var model: AccessReviewModel
    /// Whether the list "By user" has the account.
    let canOpen: (AccountName) -> Bool
    /// Shows the account of a finding there.
    let open: (AccessRisk) -> Void
    /// The menu "By user" has for the account, as a button and as its items.
    /// Nothing where nothing can be done.
    @ViewBuilder let actionMenu: (AccessRisk) -> ActionMenu
    @ViewBuilder let actionItems: (AccessRisk) -> ActionItems

    var body: some View {
        if let summary = model.summary {
            VStack(spacing: 0) {
                header(summary)
                Divider()
                if model.check.isReading {
                    TabNotice(Self.progress, symbol: "arrow.clockwise") { Button(L("Stop")) { model.stop() } }
                } else if let failure = model.check.failure {
                    TabNotice(L("Could not be read again: \(failure)"), symbol: "exclamationmark.triangle") { readAgain }
                } else if model.isOutdated {
                    TabNotice(L("Accounts were changed after this was read. Read it again to see how it is now.")) { readAgain }
                }
                if model.canFilter {
                    filter(summary)
                    Divider()
                }
                list(summary)
            }
        } else if model.check.isReading {
            StoppableProgress(text: Self.progress, done: nil, total: 0) { model.stop() }
        } else {
            explanation
        }
    }

    /// Only where a notice or a failure asks for it. Without one, "Reload" of the tab does
    /// the same.
    private var readAgain: some View { Button(L("Read Again")) { model.read() } }

    private static var progress: String { L("Reading the privileges of all accounts…") }

    // MARK: Before a reading

    private var explanation: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Label(model.check.failure == nil ? L("Not read yet") : L("The privileges could not be read"), systemImage: "person.badge.shield.checkmark").font(.headline).accessibilityAddTraits(.isHeader)
            if let failure = model.check.failure { ProblemLabel(failure) }
            if model.source?.isProduction() == true { Text(L("BerryDB does not read the privileges of a production server by itself.")) }
            if let database = model.database { Text(databaseText: L("Database: \(database)")) }
            ForEach(AccessReviewText.about) { line in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: line.label).fontWeight(.medium)
                    Text(verbatim: line.text).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 460, alignment: .leading)
        .padding(.horizontal)
        .scrollsWhereLow {
            HStack(spacing: BerryTheme.Space.sm) {
                if model.check.failure == nil {
                    Button(L("Read the Privileges of This Server…")) { model.read() }
                } else {
                    readAgain
                }
                databaseMenu(without: model.database)
            }
        }
    }

    @ViewBuilder private func databaseMenu(_ title: String = L("Choose…"), without shown: String?) -> some View {
        let others = model.databases.filter { $0 != shown }
        if !others.isEmpty {
            Menu(title) {
                ForEach(others, id: \.self) { name in Button { model.choose(name) } label: { Text(verbatim: name) } }
            }
            .fixedSize()
            .accessibilityLabel(L("Choose another database"))
        }
    }

    // MARK: What was read

    private func header(_ summary: AccessReviewSummary) -> some View {
        let review = summary.review
        return VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    title
                    Spacer(minLength: BerryTheme.Space.sm)
                    actions(summary)
                }
                VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                    title
                    HStack(alignment: .firstTextBaseline) { actions(summary) }
                }
            }
            AnnotationCaption(AccessReviewText.sum(summary))
            if let hidden = AccessReviewText.hidden(review) {
                AccessNote(text: hidden, symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            if let coverage = UserAccessText.coverage(review.listing.scope) { AnnotationCaption(coverage) }
            AnnotationCaption(AccessReviewText.limits(review.listing.scope.product))
        }
        // Without it a short block stands in the middle.
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }

    private var title: some View {
        Text(databaseText: AccessReviewText.heading(model.source?.name ?? "")).font(.headline).lineLimit(1).truncationMode(.middle)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func actions(_ summary: AccessReviewSummary) -> some View {
        let readAt = summary.review.readAt, read = L("Read at \(ReadTime.text(readAt))"), name = model.source?.name ?? L("Review")
        EvidenceButton(evidence: Evidence(count: .exact, source: .catalog, readAt: readAt), text: read, spoken: read)
        Menu(L("Export")) {
            Button(L("Copy as CSV")) { GridCopy.write(AccessReviewText.csv(summary, of: name), formulaProtected: true) }
            Button(L("Save as CSV…")) { AccessExport.save(AccessReviewText.csv(summary, of: name), named: name) }
        }
        .fixedSize()
        .controlSize(.small)
    }

    private func filter(_ summary: AccessReviewSummary) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            FilterField(prompt: L("Filter by account or role"), text: $model.typed)
            if model.isFiltering {
                let count = AccessReviewText.filtered(model.found, of: summary)
                AnnotationCaption(count)
                    // Said once typing pauses, and not at each key.
                    .task(id: model.typed) {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        NSAccessibility.announce(count)
                    }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    private func list(_ summary: AccessReviewSummary) -> some View {
        ScrollViewReader { proxy in
            rows(summary)
                // Back from the account that a finding is about.
                .onAppear { if case .risk(let id) = model.selection { proxy.scrollTo(id, anchor: .center) } }
        }
    }

    private func rows(_ summary: AccessReviewSummary) -> some View {
        List(selection: $model.selection) {
            if summary.found.isEmpty { Text(verbatim: AccessReviewText.nothing(summary.review)).selectionDisabled() }
            ForEach(model.found) { risks($0, in: summary) }
            if !summary.unchecked.isEmpty {
                Section {
                    ForEach(summary.unchecked) { line in
                        AccessUncheckedRow(line: line) {
                            if line.offersDatabases { databaseMenu(without: summary.review.listing.scope.database).controlSize(.small) }
                        }
                        .tag(AccessReviewModel.RowID.unchecked(line.id))
                    }
                } header: {
                    Text(L("Not checked")).accessibilityAddTraits(.isHeader)
                }
            }
            // Apart from "Not checked", which it is not a part of.
            Section {
                if !summary.nothingFound.isEmpty { nothingFound(summary) }
                if !summary.absent.isEmpty {
                    AnnotationCaption(L("Rules that do not apply to this server: \(AccessReviewText.names(summary.absent)).")).selectionDisabled()
                }
            }
        }
        .listStyle(.inset)
        .accessibilityLabel(L("Review"))
        // The keys of the list do not go on to the buttons in a row.
        .contextMenu(forSelectionType: AccessReviewModel.RowID.self) { rows in
            if let risk = rows.first.flatMap({ model.risk($0) }) { menu(of: risk, in: summary.review) }
            if case .unchecked(let id) = rows.first, let line = summary.unchecked.first(where: { $0.id == id }) {
                // For the person who can grant the right.
                Button(L("Copy")) { NSPasteboard.general.copyText(line.title + "\n" + line.text) }
                if line.offersDatabases {
                    databaseMenu(L("Choose another database"), without: summary.review.listing.scope.database)
                }
            }
        }
        .onKeyPress(.return) { activate() }
        .onKeyPress(.rightArrow) { fold(true) }
        .onKeyPress(.leftArrow) { fold(false) }
    }

    @ViewBuilder private func risks(_ found: AccessReviewSummary.Found, in summary: AccessReviewSummary) -> some View {
        let row = AccessReviewModel.RowID.kind(found.kind), isOpen = model.isOpen(row), shown = model.shown(found)
        let whole = summary.found.first { $0.kind == found.kind }
        let note = AccessReviewText.count(found, of: whole, on: summary.review.listing.scope.product)
        FindingDisclosure(title: AccessReviewText.title(found.kind), note: note, isOpen: isOpen) {
            model.setOpen(row, !isOpen)
        }
        .fontWeight(.medium)
        .accessibilityAddTraits(.isHeader)
        .tag(row)
        if isOpen {
            ForEach(shown) { risk in
                AccessRiskRow(risk: risk, summary: summary, open: canOpen(risk.account) ? { open(risk) } : nil) { actionMenu(risk) }
                    .padding(.leading, BerryTheme.Space.lg)
                    .tag(AccessReviewModel.RowID.risk(risk.id))
            }
            if shown.count < found.risks.count {
                Button(L("Show All \(found.risks.count)")) { model.showAll(found.kind) }
                    .buttonStyle(.link)
                    .padding(.leading, BerryTheme.Space.lg)
                    .tag(AccessReviewModel.RowID.all(found.kind))
            }
        }
    }

    @ViewBuilder private func nothingFound(_ summary: AccessReviewSummary) -> some View {
        let row = AccessReviewModel.RowID.nothingFound, isOpen = model.isOpen(row)
        FindingDisclosure(title: L("No findings"), note: L("Rules: \(summary.nothingFound.count)"), isOpen: isOpen) {
            model.setOpen(row, !isOpen)
        }
        .fontWeight(.medium)
        .accessibilityAddTraits(.isHeader)
        .tag(row)
        if isOpen {
            ForEach(summary.nothingFound) { AccessNothingFoundRow(rule: $0).padding(.leading, BerryTheme.Space.lg).selectionDisabled() }
        }
    }

    @ViewBuilder private func menu(of risk: AccessRisk, in review: AccessReview) -> some View {
        let scope = review.listing.scope
        if canOpen(risk.account) { Button(L("Show \(risk.account.text)")) { open(risk) } }
        if let why = risk.why(in: scope), let page = why.page {
            Link(L("Documentation of \(why.subject)"), destination: page)
        }
        Button(L("Copy")) {
            NSPasteboard.general.copyText(AccessReviewText.account(risk) + ": " + AccessReviewText.sentence(risk, scope: scope))
        }
        AccessRemedyItems(remedy: model.remedy(for: risk), readAt: review.readAt)
        actionItems(risk)
    }

    // MARK: Keyboard

    private func activate() -> KeyPress.Result {
        guard let row = model.selection else { return .ignored }
        switch row {
        case .kind, .nothingFound: model.setOpen(row, !model.isOpen(row))
        case .all(let kind): model.showAll(kind)
        case .risk:
            guard let risk = model.risk(row), canOpen(risk.account) else { return .ignored }
            open(risk)
        case .unchecked: return .ignored
        }
        return .handled
    }

    private func fold(_ isOpen: Bool) -> KeyPress.Result {
        guard let row = model.selection else { return .ignored }
        if !isOpen, let heading = model.heading(of: row) {
            model.selection = heading
            return .handled
        }
        switch row {
        case .kind, .nothingFound:
            guard model.isOpen(row) != isOpen else { return .ignored }
            model.setOpen(row, isOpen)
            return .handled
        case .risk, .all, .unchecked: return .ignored
        }
    }
}

/// One account with what it can do and how it comes to it.
struct AccessRiskRow<ActionMenu: View>: View {
    let risk: AccessRisk
    /// The review it is in.
    let summary: AccessReviewSummary
    /// Shows the account. Nil where there is no list that has it.
    let open: (() -> Void)?
    @ViewBuilder let actionMenu: ActionMenu

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            finding
            actionMenu
        }
        .padding(.vertical, 2)
    }

    private var finding: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let open {
                Button(action: open) { words.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .help(L("Show \(risk.account.text)"))
                    .accessibilityHint(L("Shows the account under “By user”."))
            } else {
                words.accessibilityElement(children: .combine)
            }
            if let why = risk.why(in: scope) {
                AnnotationCaption(AccessReviewText.why(why.reason))
                if let page = why.page {
                    // The name of the account stays in BerryDB, and this does not.
                    Link(destination: page) {
                        HStack(spacing: BerryTheme.Space.xs) {
                            Text(databaseText: L("Documentation of \(why.subject)"))
                            Image(systemName: "arrow.up.right.square").accessibilityHidden(true)
                        }
                    }
                    .font(.caption)
                }
            }
            if summary.isDenied(risk) { AnnotationCaption(AccessReviewText.denied) }
        }
    }

    private var scope: AccessScope { summary.review.listing.scope }

    private var words: some View {
        let account = AccessReviewText.account(risk), sentence = AccessReviewText.sentence(risk, scope: scope)
        let isSaidByTitle = AccessReviewText.isSaidByTitle(risk.kind)
        // Too long for a place beside the name in a narrow pane.
        let isNoteBelow = if case .role = risk.holder { true } else { false }
        let note = AccessReviewText.note(risk, hasHiddenLogin: summary.hasHiddenLogin(risk)).map { AnnotationCaption($0) }
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
                Text(databaseText: account).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(open == nil ? Color.primary : Color(nsColor: .linkColor))
                    // Who hears one row alone has not heard the title.
                    .accessibilityLabel(isSaidByTitle ? "\(account). \(sentence)" : account)
                if !isNoteBelow { note }
            }
            if isNoteBelow { note }
            if !isSaidByTitle { Text(databaseText: sentence).fixedSize(horizontal: false, vertical: true) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The items of a menu about how to take away what a finding is about.
/// BerryDB copies the statement and never runs it.
struct AccessRemedyItems: View {
    let remedy: AccessRemedy?
    /// When the review was read.
    let readAt: Date?

    var body: some View {
        if let remedy, let readAt {
            let text = AccessReviewText.sql(remedy, readAt: readAt)
            Button(L("Copy Statement That Takes It Away")) {
                if let text { NSPasteboard.general.copyText(text) }
            }
            .disabled(text == nil)
            // A line of a menu is always visible, where a tooltip is not.
            if let note = AccessReviewText.note(remedy) { Text(databaseText: note) }
        }
    }
}

/// A rule that found nothing, and in how much.
struct AccessNothingFoundRow: View {
    let rule: AccessReviewSummary.Nothing

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: AccessReviewText.title(rule.kind))
            AnnotationCaption(rule.text)
        }
        .accessibilityElement(children: .combine)
    }
}

/// What was not looked at, why, and what helps.
struct AccessUncheckedRow<Buttons: View>: View {
    let line: AccessReviewSummary.Unchecked
    @ViewBuilder let buttons: Buttons

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.sm) {
            Image(systemName: EvidenceMark.notChecked.symbolName).imageScale(.small).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(databaseText: line.title).fixedSize(horizontal: false, vertical: true)
                AnnotationCaption(line.text)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: BerryTheme.Space.sm)
            buttons
        }
        .padding(.vertical, 1)
    }
}
