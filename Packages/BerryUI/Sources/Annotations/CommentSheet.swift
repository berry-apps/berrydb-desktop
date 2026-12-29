import SwiftUI

/// The field for a comment of the database. What is typed goes to a review of
/// the statement, which opens over it.
struct CommentSheet: View {
    @Bindable var draft: CommentDraft
    let onClose: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Text(L("Comment in the Database")).font(.headline)
            Text(databaseText: draft.place)
                .font(.callout)
                .fontDesign(.monospaced)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            AnnotationCaption(L("The comment is kept in the database, for everyone who works with it. Names and descriptions are kept in BerryDB and stay as they are."))
            switch draft.phase {
            case .reading: ProgressView().controlSize(.small).accessibilityLabel(L("Reading…"))
            case .failed(let reason):
                ProblemLabel(reason)
                Button(L("Try Again")) { draft.readAgain() }
            case .ready, .planning: field
            }
            if let newer = draft.newer { choice(newer) }
            if let problem = draft.problem { ProblemLabel(problem) }
            buttons
        }
        .padding()
        .connectionWaitBanner(draft.session)
        .task { await draft.load() }
        // The settings would have to open over the field, in which the text is.
        .sheet(item: $draft.review) { ReviewChangesSheet(model: $0, linksToSettings: false) }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            TextField(L("Comment in the database"), text: $draft.text, prompt: Text(L("No comment")), axis: .vertical)
                .lineLimit(3...10)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .disabled(draft.phase == .planning)
                .onAppear { isFocused = true }
                .onChange(of: draft.phase) { _, phase in
                    // It loses the focus while it is disabled.
                    if phase == .ready { isFocused = true }
                }
            if !draft.former.isEmpty { AnnotationCaption(L("An empty text removes the comment.")) }
        }
    }

    /// The comment that is there now, whole, so that nothing somebody else has
    /// written goes unseen.
    private func choice(_ newer: String) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            ProblemLabel(CommentText.changed(to: newer))
            if !newer.isEmpty {
                CappedScrollView(limit: 160) {
                    Text(databaseText: newer)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack(spacing: BerryTheme.Space.sm) {
                Button(L("Use the Other Text")) { draft.useNewer() }
                    .help(L("Replaces the text in the field."))
                Button(L("Use the Typed Text")) { draft.keepText() }
                    .help(L("Leaves the text in the field. The review shows the statement that replaces the comment."))
            }
        }
    }

    private var buttons: some View {
        HStack {
            if draft.phase == .planning { ProgressView().controlSize(.small).accessibilityLabel(L("Reading…")) }
            Spacer()
            Button(L("Cancel")) {
                draft.close()
                onClose()
            }
            .keyboardShortcut(.cancelAction)
            Button(L("Review…")) { draft.startReview() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(draft.phase != .ready || draft.newer != nil)
                .help(L("Shows the statement before it runs"))
        }
    }
}
