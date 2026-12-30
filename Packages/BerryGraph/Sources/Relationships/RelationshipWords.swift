import BerryDriverKit

/// The words about a relationship that was checked against the rows. They say
/// what was counted, and in how many rows, and never that two tables belong
/// together. They hold no value of a row, so agents can have them too.
public enum RelationshipWords {
    /// Lines that only stand together: what was counted, what makes the numbers
    /// say little, and whether a foreign key declares it.
    public static func lines(_ check: RelationshipCheck, in language: FindingWords.Language = .ofTheApp) -> [String] {
        lines(check, spoken: FindingWords.Speech(language))
    }

    static func lines(_ check: RelationshipCheck, spoken text: FindingWords.Speech) -> [String] {
        [matches(check, text), doubts(check, text), [declaration(check.declaration, text)]].filter { !$0.isEmpty }.map { $0.joined(separator: " ") }
    }

    /// What was counted, in sentences.
    static func matches(_ check: RelationshipCheck, _ text: FindingWords.Speech) -> [String] {
        let parent = FindingWords.shown(check.key.target, from: check.key.source.database)
        var sentences: [String] = []
        if let rows = check.rows, let missing = check.withoutParent {
            let isWhole = check.evidence.count == .exact
            // Nothing had a value that could be without a match.
            if rows == 0 {
                return [isWhole ? text("There are no rows, so nothing was compared.") : text("No row was read, so nothing was compared.")]
            }
            if check.empty == rows {
                let nothing = check.key.pairs.count == 1
                    ? text("Rows with a value in the column: none of the \(text.number(rows)) that were read, so nothing was compared.")
                    : text("Rows with a value in every column of the key: none of the \(text.number(rows)) that were read, so nothing was compared.")
                return [nothing] + (isWhole ? [] : [text("The other rows were not read.")])
            }
            if isWhole {
                sentences.append(text("Rows without a match in \(parent): \(text.number(missing)) of \(text.number(rows))."))
            } else {
                if missing == 0 {
                    sentences.append(text("Rows without a match in \(parent): none in the \(text.number(rows)) rows that were read."))
                } else if check.evidence.count == .atLeast {
                    sentences.append(text("Rows without a match in \(parent): at least \(text.number(missing)), found in the \(text.number(rows)) rows that were read."))
                } else {
                    // A sample can have read a row twice.
                    sentences.append(text("Rows without a match in \(parent): \(text.number(missing)) of the \(text.number(rows)) that were read."))
                }
                sentences.append(text("The other rows were not read."))
            }
            if missing == 0, !isDeclared(check) {
                sentences.append(text("A match can be by chance, so this alone does not show that the one refers to the other."))
            }
        } else {
            sentences.append(text("It is not known how many rows have no match in \(parent)."))
            if let reason = check.evidence.reason {
                let words = FindingWords.reason(reason, spoken: text)
                sentences.append(words + (words.hasSuffix(".") ? "" : "."))
            }
        }
        if let empty = check.empty, empty > 0 {
            sentences.append(
                check.key.pairs.count == 1
                    ? text("Rows without a value in the column: \(text.number(empty)). They refer to nothing.")
                    : text("Rows without a value in a column of the key: \(text.number(empty)). They refer to nothing.")
            )
        } else if let empty = check.emptyRange {
            sentences.append(text("Rows without a value in a column of the key: at least \(text.number(empty.lowerBound)). They refer to nothing."))
            // Zero without a match would read like a good sign.
            if check.withoutParent == 0, empty.upperBound == check.rows {
                sentences.append(text("These can be all rows that were read, and then nothing was compared."))
            }
        } else if check.empty == nil, check.rows != nil, check.withoutParent != nil {
            sentences.append(
                check.key.pairs.count == 1
                    ? text("Only rows with a value in the column were compared.")
                    : text("Only rows with a value in every column of the key were compared.")
            )
        }
        return sentences
    }

    private static func doubts(_ check: RelationshipCheck, _ text: FindingWords.Speech) -> [String] {
        var sentences: [String] = []
        if let values = check.differentValues, values > 0, !isDeclared(check) {
            sentences.append(text("Different values in the rows that were read: \(text.number(Int64(values))). So few numbers can match many keys by chance."))
        }
        if let long = check.longText {
            sentences.append(text("The longest value that was read has \(text.number(long.longest)) characters, and the key takes at most \(text.number(Int64(long.limit)))."))
        }
        return sentences
    }

    private static func isDeclared(_ check: RelationshipCheck) -> Bool {
        switch check.declaration {
        case .notDeclared?, nil: false
        case .enforced?, .notEnforced?, .notChecked?, .declared?: true
        }
    }

    /// Whether a foreign key declares it, and what the server says of that key.
    /// It is the last of `lines`.
    package static func declaration(_ declaration: RelationshipCheck.Declaration?, in language: FindingWords.Language = .ofTheApp) -> String {
        Self.declaration(declaration, FindingWords.Speech(language))
    }

    static func declaration(_ declaration: RelationshipCheck.Declaration?, _ text: FindingWords.Speech) -> String {
        switch declaration {
        case nil: text("It was not read whether a foreign key declares it.")
        case .notDeclared?: text("No foreign key declares it.")
        case .enforced?: text("A foreign key declares it, and the server enforces it.")
        case .notEnforced?: text("A foreign key declares it, but the server does not enforce it.")
        case .notChecked?: text("A foreign key declares it, but the server has not checked every row.")
        case .declared?: text("A foreign key declares it. The database does not say whether every row was checked.")
        }
    }
}
