import Foundation

/// Text the way keyword search keeps it and matches it, so that a word is found however it was typed or extracted.
public enum SearchText {
    /// NFKC (Arabic presentation forms and ligatures become plain letters, full-width becomes ASCII, and Bengali's
    /// two spellings of "ো" become one), invisible formatting characters dropped (Bengali's zero-width joiners,
    /// direction marks), and Arabic the way people type it: no tatweel, no short-vowel marks, one alef.
    public static func normalized(_ text: String) -> String {
        let compatible = text.precomposedStringWithCompatibilityMapping
        var scalars = String.UnicodeScalarView()
        for scalar in compatible.unicodeScalars {
            switch scalar.value {
            case 0x200B: scalars.append(" ")   // zero-width space: a word break (Thai, Khmer)
            case 0x00AD, 0x061C, 0x200C...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF:
                continue                         // joiners, direction marks, soft hyphen, BOM
            case 0x0640, 0x064B...0x065F, 0x0670:
                continue                         // tatweel; harakat and the dagger alef
            case 0x0622, 0x0623, 0x0625, 0x0671:
                scalars.append("\u{0627}")       // alef with hamza or madda, wasla → alef
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// True for words of scripts that attach endings to words (Bengali, Hindi, Arabic): keyword search matches them as
    /// prefixes, so "কুমির" finds "কুমিরও" and "مدرس" finds "مدرسة".
    public static func inflects(_ word: String) -> Bool {
        word.unicodeScalars.contains { Script.indic.contains($0.value) || Script.arabic.contains($0.value) }
    }

    /// Whether text says something in words: at least a fifth of what isn't space is letters (marks count, such as
    /// Bengali vowel signs). A data dump or a table of numbers isn't, and gets keyword search only: a meaning vector of
    /// digits matches nothing anyone would describe. On the testbed (2026-10-09) real pages and chunks had 30% letters
    /// or more; a 970,000-character dump of numbers saved as .txt had none, and would have been 607 vectors.
    public static func hasWords(_ text: String) -> Bool {
        var letters = 0, others = 0
        for scalar in text.unicodeScalars where !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            if CharacterSet.letters.contains(scalar) { letters += 1 } else { others += 1 }
        }
        return letters > 0 && letters * 4 >= others
    }

    /// Enough prose for a vector: `hasWords`, and at least four whitespace-separated words with a letter in them (or at
    /// least twelve letters in unspaced scripts such as CJK, Japanese, Thai, Lao, Khmer, or Myanmar). A short stub
    /// (`DEBUG=true`, `root = true`, a two-line .gitignore) stays keyword-only so it doesn't win generic queries on
    /// meaning alone.
    public static func hasProse(_ text: String) -> Bool {
        guard hasWords(text) else { return false }
        var words = 0
        var unspaced = 0
        for word in text.split(whereSeparator: \.isWhitespace) {
            var hasLetter = false
            for scalar in word.unicodeScalars where CharacterSet.letters.contains(scalar) {
                hasLetter = true
                if Script.isUnspaced(scalar.value) {
                    unspaced += 1
                    if unspaced >= 12 { return true }
                }
            }
            if hasLetter {
                words += 1
                if words >= 4 { return true }
            }
        }
        return false
    }

    /// True when `needle` contains at least one base (non-combining) scalar, preventing zero-length diacritic-insensitive
    /// matches on combining-mark-only queries.
    static func hasBaseScalar(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.nonBaseCharacters.contains($0) }
    }

    /// Where `word` is in `text` as keyword search would find it (normalized, ignoring case and accents), as ranges of
    /// the text as it's written: whole words, and for a word of a language that attaches endings (or when `prefix` is
    /// true), the whole word it starts ("কুমির" marks all of "কুমিরের"). For marking matches on what's shown (it never
    /// splits a letter from its vowel sign).
    public static func matches(of word: String, in text: String, prefix: Bool = false) -> [Range<String.Index>] {
        let needle = normalized(word).lowercased()
        guard !needle.isEmpty, hasBaseScalar(needle) else { return [] }
        let folded = Folded(text)
        return matches(of: word, needle: needle, in: text, folded: folded, haystack: folded.text as NSString,
                       allowPrefix: prefix)
    }

    private static func matches(of word: String, needle: String, in text: String, folded: Folded,
                                haystack: NSString, allowPrefix: Bool) -> [Range<String.Index>] {
        let unspaced = needle.unicodeScalars.contains { Script.isUnspaced($0.value) }
        let prefix = allowPrefix || inflects(word)
        var found: [Range<String.Index>] = []
        var searchRange = NSRange(location: 0, length: haystack.length)
        while found.count < 500, searchRange.length > 0 {
            let hit = haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard hit.location != NSNotFound, hit.length > 0 else { break }
            searchRange = NSRange(location: hit.upperBound, length: haystack.length - hit.upperBound)
            guard var range = folded.original(hit) else { continue }
            if !unspaced {
                if range.lowerBound > text.startIndex, isWordCharacter(text[text.index(before: range.lowerBound)]) {
                    continue
                }
                if range.upperBound < text.endIndex, isWordCharacter(text[range.upperBound]) {
                    guard prefix else { continue }
                    var end = range.upperBound
                    while end < text.endIndex, isWordCharacter(text[end]) { end = text.index(after: end) }
                    range = range.lowerBound..<end
                }
            }
            if let last = found.last, last.overlaps(range) { continue }
            found.append(range)
        }
        return found
    }

    /// One line from `text` around the first of `terms` it has, the terms marked « » as SQLite's snippet() marks them:
    /// the excerpt of a keyword match, from the text as it's written. Nil when none of the terms is in it.
    /// Terms listed in `prefixTerms` also match as word prefixes (e.g. live typing `prefixLast` or auto-prefix terms).
    public static func snippet(_ text: String, terms: [String], words: Int = 12,
                               prefixTerms: Set<String> = []) -> String? {
        let prepared: [(word: String, needle: String)] = terms.compactMap { word in
            let needle = normalized(word).lowercased()
            guard !needle.isEmpty, hasBaseScalar(needle) else { return nil }
            return (word, needle)
        }
        guard !prepared.isEmpty else { return nil }
        let normalizedPrefixes: Set<String> = prefixTerms.isEmpty
            ? []
            : Set(prefixTerms.map { normalized($0).lowercased() })
        let folded = Folded(text)
        let haystack = folded.text as NSString
        var marks: [Range<String.Index>] = []
        for entry in prepared {
            let allowPrefix = normalizedPrefixes.contains(entry.needle)
            marks.append(contentsOf: matches(of: entry.word, needle: entry.needle, in: text,
                                             folded: folded, haystack: haystack, allowPrefix: allowPrefix))
        }
        marks.sort {
            if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
            return $0.upperBound > $1.upperBound
        }
        guard let first = marks.first else { return nil }
        // About `words` words, starting a few before the first match, with character caps so unspaced scripts
        // (CJK, Japanese, Thai) always center the window around the match rather than taking the entire chunk.
        let totalWords = max(1, words)
        let beforeLimit = totalWords / 3
        let maxBeforeChars = 120
        let maxAfterChars = 240

        var start = first.lowerBound
        var before = 0
        var beforeChars = 0
        var inWord = false
        while start > text.startIndex, beforeChars < maxBeforeChars {
            let prev = text.index(before: start)
            if text[prev].isWhitespace {
                if inWord {
                    before += 1
                    inWord = false
                    if before >= beforeLimit { break }
                }
            } else {
                if beforeLimit == 0 { break }
                inWord = true
            }
            start = prev
            beforeChars += 1
        }
        if inWord { before += 1 }
        if start > text.startIndex, beforeChars >= maxBeforeChars,
           !text[start].isWhitespace, !text[text.index(before: start)].isWhitespace,
           !text[start].unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) {
            var snapped = start
            while snapped < first.lowerBound, !text[snapped].isWhitespace {
                snapped = text.index(after: snapped)
            }
            if snapped < first.lowerBound { start = snapped }
        }
        while start < first.lowerBound, text[start].isWhitespace {
            start = text.index(after: start)
        }

        var end = first.upperBound
        var after = 0
        var afterChars = 0
        let afterLimit = max(1, totalWords - before)
        var wasSpace = true
        while end < text.endIndex, after < afterLimit, afterChars < maxAfterChars {
            let space = text[end].isWhitespace
            if space && !wasSpace {
                after += 1
                if after >= afterLimit { break }
            }
            wasSpace = space
            end = text.index(after: end)
            afterChars += 1
        }
        if end < text.endIndex, afterChars >= maxAfterChars,
           !text[end].isWhitespace, !text[text.index(before: end)].isWhitespace,
           !text[end].unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) {
            var snapped = end
            while snapped > first.upperBound, !text[text.index(before: snapped)].isWhitespace {
                snapped = text.index(before: snapped)
            }
            if snapped > first.upperBound { end = snapped }
        }
        while end > first.upperBound, text[text.index(before: end)].isWhitespace {
            end = text.index(before: end)
        }

        var raw = start > text.startIndex ? "…" : ""
        var cursor = start
        for mark in marks where mark.lowerBound >= start && mark.upperBound <= end && mark.lowerBound >= cursor {
            raw += text[cursor..<mark.lowerBound] + "«" + text[mark] + "»"
            cursor = mark.upperBound
        }
        raw += text[cursor..<end] + (end < text.endIndex ? "…" : "")

        // Collapse whitespace runs to a single space without regex overhead.
        var out = String.UnicodeScalarView()
        out.reserveCapacity(raw.unicodeScalars.count)
        var pendingSpace = false
        var hasOutput = false
        for scalar in raw.unicodeScalars {
            if scalar.properties.isWhitespace {
                if hasOutput { pendingSpace = true }
            } else {
                if pendingSpace {
                    out.append(" ")
                    pendingSpace = false
                }
                out.append(scalar)
                hasOutput = true
            }
        }
        return String(out)
    }

    fileprivate static func firstMatches(of words: [String], in text: String) -> [String] {
        let prepared: [(word: String, needle: String)] = words.compactMap { word in
            let needle = normalized(word).lowercased()
            guard !needle.isEmpty, hasBaseScalar(needle) else { return nil }
            return (word, needle)
        }
        guard !prepared.isEmpty else { return [] }
        let folded = Folded(text)
        let haystack = folded.text as NSString
        return prepared.compactMap { entry in
            matches(of: entry.word, needle: entry.needle, in: text, folded: folded, haystack: haystack,
                    allowPrefix: false)
                .first.map { String(text[$0]) }
        }
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    /// `text` normalized one character at a time, remembering where each piece came from.
    private struct Folded {
        let text: String
        /// For each UTF-16 unit of `text`, the original character it came from.
        private let origin: [String.Index]
        private let source: String

        init(_ source: String) {
            self.source = source
            var text = ""
            text.reserveCapacity(source.utf8.count)
            var origin: [String.Index] = []
            origin.reserveCapacity(source.utf16.count)
            var index = source.startIndex
            for character in source {
                let scalars = character.unicodeScalars
                if scalars.count == 1, let scalar = scalars.first, scalar.isASCII {
                    let lower = (scalar.value >= 65 && scalar.value <= 90)
                        ? Unicode.Scalar(scalar.value + 32)! : scalar
                    text.unicodeScalars.append(lower)
                    origin.append(index)
                } else {
                    let piece = normalized(String(character)).lowercased()
                    text += piece
                    for _ in 0..<piece.utf16.count { origin.append(index) }
                }
                index = source.index(after: index)
            }
            self.text = text
            self.origin = origin
        }

        /// The characters of the source that `range` (in `text`) came from.
        func original(_ range: NSRange) -> Range<String.Index>? {
            guard range.length > 0, range.upperBound <= origin.count else { return nil }
            let first = origin[range.location], last = origin[range.upperBound - 1]
            return first..<source.index(after: last)
        }
    }
}

/// Words to search for in a PDF so its page is among the matches (Preview, opened the way Spotlight opens documents,
/// fills its search with them and lists the matches by page).
public enum Landmark {
    /// `texts`: the PDF's own text (what the app searches, as PDFKit reads it) of pages 1 through `page`. The first of
    /// `words` that's on that page, spelled as the page spells it, preferring one that isn't on an earlier page. Nil for
    /// page 1 (it opens there anyway), or when none of the words is on it.
    public static func find(page: Int, texts: [String], words: [String]) -> String? {
        guard page > 1, texts.count >= page else { return nil }
        let target = texts[page - 1]
        let before = texts.prefix(page - 1).map { SearchText.normalized($0).lowercased() }
        let onPage = SearchText.firstMatches(of: words.filter { $0.count >= 3 }, in: target)
        return onPage.first { word in !before.contains { $0.contains(SearchText.normalized(word).lowercased()) } }
            ?? onPage.first
    }
}

enum Script {
    static let indic: ClosedRange<UInt32> = 0x0900...0x0DFF
    static let arabic: ClosedRange<UInt32> = 0x0600...0x06FF

    /// Scripts that routinely write full sentences without spaces between words (CJK, Japanese, Thai, Lao, Myanmar, Khmer).
    static func isUnspaced(_ value: UInt32) -> Bool {
        switch value {
        case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF, 0x20000...0x2EBEF, 0x30000...0x323AF: true
        case 0x3040...0x309F, 0x30A0...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: true
        case 0x0E00...0x0E7F, 0x0E80...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF: true
        default: false
        }
    }
}

/// What's wrong with the text PDFKit read from a page, when the page's text layer can't be used as it is.
enum PageTextProblem: Equatable {
    /// Bengali or Hindi read in glyph order: vowel signs ahead of their consonants, conjuncts lost ("চুক্তিপত্র" reads
    /// "চিপ"). PDFKit reads most Bengali PDFs this way, whatever made them (Quartz, WebKit, Chrome). The page is used
    /// as a picture instead (Apple's OCR doesn't read Bengali).
    case glyphOrder
    /// Arabic letters lost where the font drew a lam ligature: the article's lam goes with the ligature, leaving a bare
    /// alef before a "?" or "." ("الأردن" reads "ا?ردن", "المبيعات" "ا.بيعات"). The page is read again by OCR. A bare
    /// alef, not أ: "أ.د." (Prof. Dr.) and "ذ.م.م" (LLC) are real abbreviations.
    case lostLetters

    static func check(_ text: String) -> PageTextProblem? {
        let text = text.precomposedStringWithCanonicalMapping
        var vowelSigns = 0, misplaced = 0, lostLetters = 0
        var previous: Unicode.Scalar = " ", beforePrevious: Unicode.Scalar = " "
        for scalar in text.unicodeScalars {
            if isIndicVowelSign(scalar.value) {
                vowelSigns += 1
                if !isIndicConsonantOrNukta(previous.value) { misplaced += 1 }
            }
            if beforePrevious == "\u{0627}", "?.\u{FFFD}".unicodeScalars.contains(previous),
               Script.arabic.contains(scalar.value), scalar.properties.isAlphabetic {
                lostLetters += 1
            }
            beforePrevious = previous
            previous = scalar
        }
        if vowelSigns >= 10, misplaced * 20 >= vowelSigns { return .glyphOrder }
        if lostLetters >= 2 { return .lostLetters }
        return nil
    }

    /// Dependent vowel signs of Bengali and Devanagari: in a real word, each follows a consonant (or its nukta).
    private static func isIndicVowelSign(_ value: UInt32) -> Bool {
        switch value {
        case 0x09BE...0x09C4, 0x09C7, 0x09C8, 0x09CB, 0x09CC, 0x09D7, 0x09E2, 0x09E3: true
        case 0x093A, 0x093B, 0x093E...0x094C, 0x094E, 0x094F, 0x0955...0x0957, 0x0962, 0x0963: true
        default: false
        }
    }

    private static func isIndicConsonantOrNukta(_ value: UInt32) -> Bool {
        switch value {
        case 0x0995...0x09B9, 0x09BC, 0x09CE, 0x09DC, 0x09DD, 0x09DF, 0x09F0, 0x09F1: true
        case 0x0915...0x0939, 0x093C, 0x0958...0x095F, 0x0979...0x097F: true
        default: false
        }
    }
}
