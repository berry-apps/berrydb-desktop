import SwiftUI

extension Text {
    /// A name of the database, or words with one in them, that may need more
    /// than one line.
    ///
    /// SwiftUI breaks a long word with a hyphen of its own, which a reader
    /// takes for a part of the name. Here the word goes on in the next line
    /// without one, and a copy has the same bytes.
    public init(databaseText text: String) { self.init(databaseText: AttributedString(text)) }

    /// The same for words that have colours or the like.
    init(databaseText text: AttributedString) {
        self = Text(text.withoutHyphens)
            // VoiceOver reads the plain words in its own language.
            .accessibilityLabel(Text(verbatim: String(text.characters)))
    }
}

extension AttributedString {
    /// Only a word of a language with rules for it is hyphenated, so the text
    /// says that it is of none: "zxx" is "no linguistic content" in ISO 639-2.
    /// `typesettingLanguage` does the same, but makes the lines lower than
    /// those of the text around it where the Mac has a language with high
    /// letters, such as Vietnamese (seen on macOS 27.3).
    var withoutHyphens: AttributedString {
        var text = self
        text.languageIdentifier = "zxx"
        return text
    }
}
