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

    private static let arabicDefinitePrefix = "\u{0627}\u{0644}"
    private static let arabicDefiniteStopwords: Set<String> = ["التي", "الذي", "الذين", "اللاتي", "اللواتي"]
    private static let arabicAllah = "\u{0627}\u{0644}\u{0644}\u{0647}"

    /// Derived FTS5 tokens for the `extra` column: CamelCase/alpha-digit subwords, Arabic orthographic (`ة→ه`, `ى→ي`)
    /// and definite-prefix (`ال`) stems, and overlapping 2-`Character` bigrams over unspaced script runs.
    /// Deduplicated per segment; tokens identical to their original normalized word are omitted.
    public static func ftsExtra(for rawText: String, isCode: Bool = false) -> String {
        _ = isCode
        let norm = normalized(rawText)
        guard !norm.isEmpty else { return "" }
        var seen = Set<String>()
        var emitted: [String] = []
        func emit(_ candidate: String, originalLower: String) {
            guard !candidate.isEmpty, candidate != originalLower, seen.insert(candidate).inserted else { return }
            emitted.append(candidate)
        }
        // Split by Character (not scalar) so combining marks (Thai/Indic/Arabic) stay attached to their base letters.
        var tokenStart: String.Index?
        var index = norm.startIndex
        func processToken(_ rawToken: Substring) {
            let token = String(rawToken)
            let lower = token.lowercased()
            for part in splitIdentifierTokens(token) {
                emit(part, originalLower: lower)
            }
            if lower.unicodeScalars.contains(where: { Script.arabic.contains($0.value) }) {
                let folded = foldArabicOrthography(lower)
                emit(folded, originalLower: lower)
                if !arabicDefiniteStopwords.contains(lower), lower.hasPrefix(arabicDefinitePrefix) {
                    let stem = String(String.UnicodeScalarView(lower.unicodeScalars.dropFirst(2)))
                    if stem.unicodeScalars.count >= 3 {
                        emit(stem, originalLower: lower)
                        emit(foldArabicOrthography(stem), originalLower: lower)
                    }
                }
            }
            if lower.unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) {
                for bigram in unspacedBigrams(normalized: lower) {
                    emit(bigram, originalLower: lower)
                }
            }
        }
        while index < norm.endIndex {
            let ch = norm[index]
            if isWordCharacter(ch) {
                if tokenStart == nil { tokenStart = index }
            } else if let start = tokenStart {
                processToken(norm[start..<index])
                tokenStart = nil
            }
            index = norm.index(after: index)
        }
        if let start = tokenStart {
            processToken(norm[start..<norm.endIndex])
        }
        return emitted.joined(separator: " ")
    }

    /// Derived FTS5 tokens for a file's name row, combining filename (`isCode: true`) and folder (`isCode: false`).
    public static func ftsNameExtra(name: String, folder: String) -> String {
        var seen = Set<String>()
        var tokens: [String] = []
        for source in [ftsExtra(for: name, isCode: true), ftsExtra(for: folder, isCode: false)] where !source.isEmpty {
            for token in source.split(separator: " ") {
                let word = String(token)
                if seen.insert(word).inserted { tokens.append(word) }
            }
        }
        return tokens.joined(separator: " ")
    }

    /// Overlapping 2-`Character` bigrams over contiguous runs of unspaced-script word characters (preserving combining
    /// marks such as Thai vowels/tones). Returns empty when no unspaced run has at least 2 `Character`s.
    /// Preserves order and duplicates so query-side callers can form exact adjacent FTS5 phrases.
    public static func unspacedBigrams(_ word: String) -> [String] {
        let norm = normalized(word).lowercased()
        guard norm.unicodeScalars.contains(where: { Script.isUnspaced($0.value) }) else { return [] }
        return unspacedBigrams(normalized: norm)
    }

    private static func unspacedBigrams(normalized norm: String) -> [String] {
        var bigrams: [String] = []
        var run: [Character] = []
        func flush() {
            if run.count >= 2 {
                for i in 0..<(run.count - 1) {
                    bigrams.append(String([run[i], run[i + 1]]))
                }
            }
            run.removeAll(keepingCapacity: true)
        }
        for ch in norm {
            if isUnspacedWordCharacter(ch) {
                run.append(ch)
            } else if !run.isEmpty {
                flush()
            }
        }
        if !run.isEmpty { flush() }
        return bigrams
    }

    /// Unique normalized query variants for bidirectional Arabic matching (`ة↔ه`, `ى↔ي`, and definite `ال` stripping
    /// when at least 3 Unicode scalars remain, skipping stopwords).
    public static func arabicQueryVariants(_ word: String) -> [String] {
        let base = normalized(word).lowercased()
        guard !base.isEmpty else { return [] }
        guard base.unicodeScalars.contains(where: { Script.arabic.contains($0.value) }) else {
            return [base]
        }
        var variants: [String] = []
        var seen = Set<String>()
        func add(_ value: String) {
            if !value.isEmpty && seen.insert(value).inserted {
                variants.append(value)
            }
        }
        add(base)
        add(foldArabicOrthography(base))
        let isProtected = arabicDefiniteStopwords.contains(base) || base == arabicAllah
        if !isProtected, let reversed = reverseTrailingArabicOrthography(base) {
            add(reversed)
        }
        if !isProtected, base.hasPrefix(arabicDefinitePrefix) {
            let stem = String(String.UnicodeScalarView(base.unicodeScalars.dropFirst(2)))
            if stem.unicodeScalars.count >= 3 {
                add(stem)
                add(foldArabicOrthography(stem))
                if let reversedStem = reverseTrailingArabicOrthography(stem) {
                    add(reversedStem)
                }
            }
        }
        return variants
    }

    private static func foldArabicOrthography(_ word: String) -> String {
        var changed = false
        var out = String.UnicodeScalarView()
        out.reserveCapacity(word.unicodeScalars.count)
        for scalar in word.unicodeScalars {
            switch scalar.value {
            case 0x0629: out.append("\u{0647}"); changed = true   // ة → ه
            case 0x0649: out.append("\u{064A}"); changed = true   // ى → ي
            default: out.append(scalar)
            }
        }
        return changed ? String(out) : word
    }

    private static func reverseTrailingArabicOrthography(_ word: String) -> String? {
        let scalars = word.unicodeScalars
        guard scalars.count >= 3, let last = scalars.last else { return nil }
        switch last.value {
        case 0x0647: return String(String.UnicodeScalarView(scalars.dropLast())) + "\u{0629}"   // ه → ة
        case 0x064A: return String(String.UnicodeScalarView(scalars.dropLast())) + "\u{0649}"   // ي → ى
        default: return nil
        }
    }

    private static func isUnspacedWordCharacter(_ character: Character) -> Bool {
        guard let first = character.unicodeScalars.first, Script.isUnspaced(first.value) else { return false }
        return character.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func splitIdentifierTokens(_ token: String) -> [String] {
        let scalars = Array(token.unicodeScalars)
        guard scalars.count >= 2, scalars.count <= 80 else { return [] }
        func isLower(_ s: Unicode.Scalar) -> Bool { s.properties.isLowercase }
        func isUpper(_ s: Unicode.Scalar) -> Bool { s.properties.isUppercase }
        func isDigit(_ s: Unicode.Scalar) -> Bool { s.value >= 0x30 && s.value <= 0x39 }
        func isLetter(_ s: Unicode.Scalar) -> Bool { s.properties.isAlphabetic }

        // Pass 1: CamelCase & digit->letter boundaries (`lower->upper`, `upper->upper+lower`, `digit->letter`).
        var camelParts: [String] = []
        var start = 0
        for i in 1..<scalars.count {
            let prev = scalars[i - 1]
            let curr = scalars[i]
            let next = (i + 1 < scalars.count) ? scalars[i + 1] : nil
            let lowerToUpper = isLower(prev) && isUpper(curr)
            let acronymToWord = isUpper(prev) && isUpper(curr) && (next.map(isLower) ?? false)
            let digitToLetter = isDigit(prev) && isLetter(curr)
            if lowerToUpper || acronymToWord || digitToLetter {
                camelParts.append(String(String.UnicodeScalarView(scalars[start..<i])))
                start = i
            }
        }
        camelParts.append(String(String.UnicodeScalarView(scalars[start..<scalars.count])))

        // Guard against hashes, base64 strings, and minified identifiers.
        if camelParts.count > 12 { return [] }
        if camelParts.count >= 4 {
            let totalScalars = camelParts.reduce(0) { $0 + $1.unicodeScalars.count }
            if totalScalars <= camelParts.count * 2 { return [] }
        }

        var result: [String] = []
        var hasSplit = camelParts.count > 1
        for part in camelParts {
            let partScalars = Array(part.unicodeScalars)
            if partScalars.count >= 2 {
                result.append(part.lowercased())
            }
            // Pass 2: split `letter->digit` inside a part when preceded by >= 2 letters (`Grok4` -> `grok 4`,
            // while keeping `Q3` intact in `Q3Report` -> `q3 report`).
            var subStart = 0
            var letterRun = isLetter(partScalars[0]) ? 1 : 0
            var subParts: [(text: String, allDigits: Bool)] = []
            for i in 1..<partScalars.count {
                let prev = partScalars[i - 1]
                let curr = partScalars[i]
                if isLetter(prev) && isDigit(curr) && letterRun >= 2 {
                    let prefix = String(String.UnicodeScalarView(partScalars[subStart..<i]))
                    subParts.append((prefix.lowercased(), false))
                    subStart = i
                    letterRun = 0
                } else if isDigit(prev) && isLetter(curr) {
                    let digits = String(String.UnicodeScalarView(partScalars[subStart..<i]))
                    subParts.append((digits, true))
                    subStart = i
                    letterRun = 1
                } else if isLetter(curr) {
                    letterRun += 1
                } else {
                    letterRun = 0
                }
            }
            if subStart > 0 {
                hasSplit = true
                let tail = partScalars[subStart..<partScalars.count]
                let tailText = String(String.UnicodeScalarView(tail))
                let tailAllDigits = !tail.isEmpty && tail.allSatisfy(isDigit)
                subParts.append((tailText.lowercased(), tailAllDigits))
                if subParts.count <= 8 {
                    for sub in subParts where sub.allDigits || sub.text.unicodeScalars.count >= 2 {
                        result.append(sub.text)
                    }
                }
            }
        }
        return hasSplit ? result : []
    }

    private static func isSubwordBoundary(before: Character, at: Character, after: Character?) -> Bool {
        if !isWordCharacter(before) { return true }
        let beforeLower = before.unicodeScalars.last?.properties.isLowercase ?? false
        let beforeUpper = before.unicodeScalars.last?.properties.isUppercase ?? false
        let beforeDigit = before.unicodeScalars.last.map { $0.value >= 0x30 && $0.value <= 0x39 } ?? false
        let beforeLetter = before.unicodeScalars.last?.properties.isAlphabetic ?? false
        let atUpper = at.unicodeScalars.first?.properties.isUppercase ?? false
        let atDigit = at.unicodeScalars.first.map { $0.value >= 0x30 && $0.value <= 0x39 } ?? false
        let atLetter = at.unicodeScalars.first?.properties.isAlphabetic ?? false
        let afterLower = after?.unicodeScalars.first?.properties.isLowercase ?? false
        if beforeLower && atUpper { return true }
        if beforeUpper && atUpper && afterLower { return true }
        if (beforeLetter && atDigit) || (beforeDigit && atLetter) { return true }
        return false
    }

    private static func relaxedMatches(of word: String, needle: String, in text: String, folded: Folded,
                                       haystack: NSString, allowPrefix: Bool) -> [Range<String.Index>] {
        let isArabic = needle.unicodeScalars.contains { Script.arabic.contains($0.value) }
        let unspaced = needle.unicodeScalars.contains { Script.isUnspaced($0.value) }
        let prefix = allowPrefix || inflects(word)
        let needles = isArabic ? arabicQueryVariants(word) : [needle]
        var found: [Range<String.Index>] = []
        for candidate in needles where !candidate.isEmpty && hasBaseScalar(candidate) {
            var searchRange = NSRange(location: 0, length: haystack.length)
            while found.count < 500, searchRange.length > 0 {
                let hit = haystack.range(of: candidate, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: searchRange)
                guard hit.location != NSNotFound, hit.length > 0 else { break }
                searchRange = NSRange(location: hit.upperBound, length: haystack.length - hit.upperBound)
                guard var range = folded.original(hit) else { continue }
                if !unspaced {
                    // Left boundary: word start, optional Arabic `ال` at word start, or CamelCase/alpha-digit boundary.
                    if range.lowerBound > text.startIndex {
                        let prevIdx = text.index(before: range.lowerBound)
                        let prev = text[prevIdx]
                        let at = text[range.lowerBound]
                        let afterIdx = text.index(after: range.lowerBound)
                        let after = afterIdx < text.endIndex ? text[afterIdx] : nil
                        var leftOK = isSubwordBoundary(before: prev, at: at, after: after)
                        if !leftOK, isArabic, hit.location >= 2,
                           haystack.substring(with: NSRange(location: hit.location - 2, length: 2)) == arabicDefinitePrefix,
                           let withPrefix = folded.original(NSRange(location: hit.location - 2, length: hit.length + 2)) {
                            let prefixStartOK = withPrefix.lowerBound == text.startIndex
                                || !isWordCharacter(text[text.index(before: withPrefix.lowerBound)])
                            if prefixStartOK {
                                range = withPrefix.lowerBound..<range.upperBound
                                leftOK = true
                            }
                        }
                        if !leftOK { continue }
                    }
                    // Right boundary: word end, CamelCase/alpha-digit boundary, or inflected/prefix extension.
                    if range.upperBound < text.endIndex, isWordCharacter(text[range.upperBound]) {
                        let last = text[text.index(before: range.upperBound)]
                        let next = text[range.upperBound]
                        let afterNextIdx = text.index(after: range.upperBound)
                        let afterNext = afterNextIdx < text.endIndex ? text[afterNextIdx] : nil
                        if isSubwordBoundary(before: last, at: next, after: afterNext) {
                            // Keep highlight on the subword itself (e.g. `«payment»Declined`).
                        } else if prefix {
                            var end = range.upperBound
                            while end < text.endIndex, isWordCharacter(text[end]) { end = text.index(after: end) }
                            range = range.lowerBound..<end
                        } else {
                            continue
                        }
                    }
                }
                if found.contains(where: { $0.overlaps(range) }) { continue }
                found.append(range)
            }
        }
        return found
    }

    /// One line from `text` around the first of `terms` it has, the terms marked « » as SQLite's snippet() marks them:
    /// the excerpt of a keyword match, from the text as it's written. Nil when none of the terms is in it.
    /// Terms listed in `prefixTerms` also match as word prefixes (e.g. live typing `prefixLast` or auto-prefix terms).
    /// When `relaxedFallback` is true and standard whole-word matching finds nothing, allows CamelCase/alpha-digit
    /// subword boundaries (never mid-lowercase), Arabic `ة↔ه`/`ى↔ي`/optional leading `ال`, and unspaced substrings.
    public static func snippet(_ text: String, terms: [String], words: Int = 12,
                               prefixTerms: Set<String> = [],
                               relaxedFallback: Bool = false) -> String? {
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
        if marks.isEmpty, relaxedFallback {
            for entry in prepared {
                let allowPrefix = normalizedPrefixes.contains(entry.needle)
                marks.append(contentsOf: relaxedMatches(of: entry.word, needle: entry.needle, in: text,
                                                        folded: folded, haystack: haystack, allowPrefix: allowPrefix))
            }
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
