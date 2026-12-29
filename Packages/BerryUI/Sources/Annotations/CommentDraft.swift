import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// The comment of one table, view or column while it is typed.
@MainActor @Observable
final class CommentDraft {
    enum Phase: Equatable {
        case reading, ready
        /// The server is asked for the statements.
        case planning
        /// The comment that is there could not be read.
        case failed(String)
    }

    struct Work {
        var read: @MainActor () async throws -> ObjectTabState.CommentReading
        /// Opens the review of what the draft wants, or says in an error why
        /// there is none.
        var review: @MainActor (CommentDraft) async throws -> Void
    }

    /// The table, view or column, in words.
    let place: String
    var text = "" {
        didSet { if text != oldValue { problem = nil } }
    }
    private(set) var phase = Phase.reading
    /// Why no review was opened.
    private(set) var problem: String?
    /// The comment that the text is to replace, empty for none.
    @ObservationIgnored private(set) var former = ""
    /// What the database has in place of `former`, empty for no comment. No
    /// review opens until the person has chosen between the two texts.
    private(set) var newer: String?
    /// Stands over the field, so that Cancel leads back to the text.
    var review: ReviewChangesSheetModel?

    /// Whose connection the field and the review wait for.
    @ObservationIgnored let session: Session?
    @ObservationIgnored private let work: Work
    @ObservationIgnored private(set) var planning: Task<Void, Never>?
    @ObservationIgnored private(set) var reading: Task<Void, Never>?

    init(place: String, session: Session? = nil, work: Work) {
        self.place = place
        self.session = session
        self.work = work
    }

    /// Asks again after a failure.
    func readAgain() {
        guard case .failed = phase else { return }
        phase = .reading
        reading = Task { await load() }
    }

    /// Once: a text that was typed is not read over.
    func load() async {
        guard phase == .reading else { return }
        do {
            switch try await work.read() {
            case .text(let comment): former = comment
            case .absent: former = ""
            case .notRead: return fail(CommentText.reason(.notRead))
            }
            text = former
            phase = .ready
        } catch {
            let cause: any Error = error as? ObjectReader.Refusal == .waitWasStopped ? DriverError.cancelled : error
            fail(CommentText.notRead(QueryFailure(cause).message))
        }
    }

    private func fail(_ reason: String) {
        phase = .failed(reason)
        say(reason)
    }

    func startReview() {
        guard phase == .ready, newer == nil else { return }
        phase = .planning
        problem = nil
        planning = Task {
            do {
                try await work.review(self)
            } catch let changed as CommentsChangedMeanwhile {
                let now = changed.edits.first?.old ?? ""
                newer = now
                say(CommentText.changed(to: now))
            } catch {
                let reason = CommentText.failure(error)
                problem = reason
                say(reason)
            }
            phase = .ready
        }
    }

    /// For the review: text without a character that shows is no comment.
    var wanted: String { text.allSatisfy(\.isWhitespace) ? "" : text }

    /// Puts the comment that is there now in place of the text.
    func useNewer() {
        guard let newer else { return }
        text = newer
        keepText()
    }

    /// The text is to replace the comment that is there now.
    func keepText() {
        guard let newer else { return }
        former = newer
        self.newer = nil
    }

    /// It appears away from the button that was pressed. The field can have
    /// been closed meanwhile.
    private func say(_ text: String) {
        if !Task.isCancelled { NSAccessibility.announce(text) }
    }

    /// The field was closed, so no review is to come any more.
    func close() {
        planning?.cancel()
        reading?.cancel()
    }
}
