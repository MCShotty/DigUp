import Foundation

/// Code for the code index: a source file, a repo's doc or a notebook, cut into stretches of whole lines (a notebook's
/// into whole cells) that the model reads one at a time, each knowing where it is, so that a result opens there.
public enum CodeExtractor {
    /// A stretch of a file: its text, its first and last lines (or cells), from 1, and optional enclosing scope
    /// breadcrumb opened strictly before `first` (`nil` for top-level stretches).
    public struct Piece: Sendable, Equatable {
        public let text: String
        public let first: Int
        public let last: Int
        public let context: String?

        public init(text: String, first: Int, last: Int, context: String? = nil) {
            self.text = text
            self.first = first
            self.last = last
            self.context = context
        }
    }

    struct File: Sendable {
        let pieces: [Piece]
        /// For the model, the file's title: its path in its repo ("payments/retry.py" in the "billing" repo reads
        /// "billing/payments/retry.py"), which says more about code than its name alone (2026-10-09, the real-code
        /// eval: the file name alone had 22 vs 24 of 27 in the top 5, MRR 0.69 vs 0.79).
        let title: String
        /// The repo (or code project) it's in, if any.
        let repo: String?
        let lines: Int
        /// A notebook's cells (code and notes; outputs are never read). Nil for anything else.
        let cells: Int?
    }

    /// The model reads 2,048 tokens of an input at most; a single line longer than this is cut here.
    static let longestPiece = 4000

    static func read(_ url: URL, options: IndexOptions) throws -> File {
        let ext = url.pathExtension.lowercased()
        let isNotebook = ext == "ipynb"
        let limit = isNotebook ? options.maxNotebookBytes : options.maxCodeBytes
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        if data.count > limit {
            let description = limit >= (1 << 20) ? "file over \(limit >> 20) MB" : "file over \(limit) bytes"
            throw ExtractError.leftOut(description)
        }
        let (repo, title) = place(of: url.path)
        if isNotebook {
            let typed = try notebookTypedCells(data)
            let text = typed.map(\.text).joined(separator: "\n")
            // As for any code: more than this was written by a program (data pasted into a cell).
            if text.utf8.count > options.maxCodeBytes { throw ExtractError.leftOut("cells over \(options.maxCodeBytes >> 20) MB") }
            try check(text, source: true)
            return File(pieces: Self.cells(typed, size: options.codeStretch), title: title, repo: repo,
                        lines: lineCount(text), cells: typed.count)
        }
        let text = try decodeCodeText(data)
        try check(text, source: Rules.sourceExtensions.contains(ext))
        return File(pieces: lines(text, size: options.codeStretch, language: Self.language(of: url.path)),
                    title: title, repo: repo, lines: lineCount(text), cells: nil)
    }

    /// Decodes a source file, recognizing UTF-32/UTF-16 BOMs before the binary NUL check and stripping any leading BOM.
    static func decodeCodeText(_ data: Data) throws -> String {
        if data.isEmpty { return "" }
        if data.count >= 4 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(data.startIndex, offsetBy: 1)]
            let b2 = data[data.index(data.startIndex, offsetBy: 2)]
            let b3 = data[data.index(data.startIndex, offsetBy: 3)]
            if b0 == 0xFF, b1 == 0xFE, b2 == 0x00, b3 == 0x00 {
                let aligned = data.count & ~3
                if let decoded = String(data: data.prefix(aligned), encoding: .utf32LittleEndian) {
                    let clean = decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
                    if clean.unicodeScalars.prefix(4000).contains("\0") { throw ExtractError.leftOut("not text") }
                    return clean
                }
            } else if b0 == 0x00, b1 == 0x00, b2 == 0xFE, b3 == 0xFF {
                let aligned = data.count & ~3
                if let decoded = String(data: data.prefix(aligned), encoding: .utf32BigEndian) {
                    let clean = decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
                    if clean.unicodeScalars.prefix(4000).contains("\0") { throw ExtractError.leftOut("not text") }
                    return clean
                }
            }
        }
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFF, b1 == 0xFE {
                let even = data.count & ~1
                if let decoded = String(data: data.prefix(even), encoding: .utf16LittleEndian) {
                    let clean = decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
                    if clean.unicodeScalars.prefix(4000).contains("\0") { throw ExtractError.leftOut("not text") }
                    return clean
                }
            } else if b0 == 0xFE, b1 == 0xFF {
                let even = data.count & ~1
                if let decoded = String(data: data.prefix(even), encoding: .utf16BigEndian) {
                    let clean = decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
                    if clean.unicodeScalars.prefix(4000).contains("\0") { throw ExtractError.leftOut("not text") }
                    return clean
                }
            }
        }
        if data.prefix(8000).contains(0) { throw ExtractError.leftOut("not text") }
        let raw = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1) ?? ""
        return raw.hasPrefix("\u{FEFF}") ? String(raw.dropFirst()) : raw
    }

    /// Code that's no use to read: it holds a private key, or (`source`: code, not a repo's notes) a program wrote it
    /// (its generator says so at the top: "DO NOT EDIT", "@generated") or it's minified.
    static func check(_ text: String, source: Bool) throws {
        if text.contains("PRIVATE KEY-----") { throw ExtractError.leftOut("holds a private key") }
        guard source else { return }
        let top = text.prefix(1000)
        for mark in ["DO NOT EDIT", "@generated", "Code generated by", "Autogenerated by", "Generated by the protocol"]
        where top.contains(mark) {
            throw ExtractError.leftOut("made by a program (“\(mark)”)")
        }
        // Minified: few lines, and long ones (a bundle can be one line of 100,000 characters).
        let lines = max(1, lineCount(text)), characters = text.count
        if characters / lines > 300,
           text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }).contains(where: { $0.count > 3000 }) {
            throw ExtractError.leftOut("minified (\(characters / lines) characters a line)")
        }
    }

    static func lineCount(_ text: String) -> Int {
        var count = 0
        for byte in text.utf8 where byte == 0x0A { count += 1 }
        return text.utf8.last == 0x0A || text.isEmpty ? count : count + 1
    }

    // MARK: Stretches of lines

    private static let maxContextChars = 100

    private static let docLanguages: Set<String> = ["Markdown", "reStructuredText", "AsciiDoc", "Org"]

    private static let hashCommentLanguages: Set<String> = [
        "Python", "Cython", "Ruby", "Shell", "YAML", "TOML", "Makefile", "Dockerfile", "Perl", "R", "Elixir",
        "Julia", "PowerShell", "CMake", "Nix", "Terraform", "HCL",
    ]

    private static let singleQuoteStringLanguages: Set<String> = [
        "Python", "Cython", "Ruby", "JavaScript", "TypeScript", "PHP", "SQL", "Shell", "Perl", "Lua", "YAML",
        "TOML", "HTML", "CSS", "SCSS", "Sass", "Less", "Vue", "Svelte", "Astro", "R",
    ]

    private static let nestedBlockCommentLanguages: Set<String> = ["Swift", "Rust", "Kotlin"]

    private static let dashCommentLanguages: Set<String> = ["SQL", "Lua", "Haskell", "Elm"]

    private static let definitionModifiers: Set<String> = [
        "public", "private", "internal", "fileprivate", "open", "protected", "static", "final", "override",
        "mutating", "nonmutating", "async", "unsafe", "extern", "export", "default", "abstract", "virtual",
        "inline", "constexpr", "const", "readonly", "sealed", "partial", "suspend", "operator", "infix",
        "tailrec", "pub", "crate", "friend", "synchronized", "native", "transient", "volatile", "declare",
        "nonisolated", "isolated", "convenience", "required", "dynamic", "indirect", "weak", "unowned",
        "consuming", "borrowing", "sending", "get", "set", "new",
    ]

    private static let blockDefiners: Set<String> = [
        "func", "def", "fn", "fun", "function", "function*", "class", "struct", "enum", "protocol", "interface",
        "trait", "actor", "extension", "impl", "module", "namespace", "object", "record", "macro", "macro_rules!",
        "union", "mod", "sub", "@interface", "@implementation", "@protocol", "init", "deinit", "subscript",
        "constructor",
    ]

    private static let nonDefControlKeywords: Set<String> = [
        "if", "else", "elif", "for", "while", "switch", "case", "match", "catch", "try", "finally", "except",
        "return", "await", "yield", "throw", "raise", "new", "delete", "typeof", "sizeof", "guard", "defer",
        "with", "do", "repeat", "assert", "print", "echo", "import", "from", "using", "include", "package",
        "where", "in", "is", "as", "not", "and", "or", "break", "continue", "pass", "goto",
    ]

    private static let preprocessorKeywords: Set<String> = [
        "#include", "#define", "#undef", "#if", "#ifdef", "#ifndef", "#else", "#elif", "#endif", "#pragma",
        "#error", "#warning", "#line", "#region", "#endregion", "#import", "#available", "#unavailable",
        "#selector", "#keyPath", "#expect", "#require", "#sourceLocation", "#file", "#function",
    ]

    /// Lines that close a block (shell, Ruby, Lua, Objective-C, the C preprocessor).
    private static let closers: Set<String> = [
        "end", "fi", "done", "esac", "@end", "#endif", "end;", "end)", "endif", "done;",
    ]

    /// Stretches of whole lines, each at most `size` characters (a longer line is a stretch of its own). Cuts prefer
    /// top-level or indented definitions (keeping leading doc comments and decorators attached) or blank lines in the
    /// last 60%, never cut before closing braces/block-closers, avoid orphan closer tails, and record enclosing
    /// ancestor scopes opened before `first` in `Piece.context`. Forced mid-block splits overlap by 2 lines.
    static func lines(_ text: String, size: Int = 1800, language: String? = nil) -> [Piece] {
        // Swift reads "\r\n" as one character: both end a line, as they do in an editor.
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
        if lines.last?.isEmpty == true { lines.removeLast() }   // the final newline
        let count = lines.count
        guard count > 0 else { return [] }

        var offsets = [0]   // characters before each line (each with its newline)
        offsets.reserveCapacity(count + 1)
        for line in lines { offsets.append(offsets.last! + line.count + 1) }

        let trimmedLines = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        let blankFlags = trimmedLines.map(\.isEmpty)
        let indents: [Int] = lines.map { line in
            var col = 0
            for ch in line {
                if ch == " " { col += 1 }
                else if ch == "\t" { col += 4 }
                else { break }
            }
            return col
        }

        let isDoc = language.map { docLanguages.contains($0) } ?? false
        let isHashLang = language.map { hashCommentLanguages.contains($0) } ?? false
        let isDashLang = language.map { dashCommentLanguages.contains($0) } ?? false
        let allowSingleQuoteStrings = language.map { singleQuoteStringLanguages.contains($0) } ?? false
        let nestedComments = language.map { nestedBlockCommentLanguages.contains($0) } ?? false

        // Single-pass lexical scan: track block comments, triple-quoted strings, Markdown fences, braces, and parens.
        var inBlockCommentBefore = [Bool](repeating: false, count: count)
        var inTripleQuoteBefore = [Bool](repeating: false, count: count)
        var inFenceBefore = [Bool](repeating: false, count: count)
        var isCommentOnly = [Bool](repeating: false, count: count)
        var braceDepthBefore = [Int](repeating: 0, count: count)
        var braceDepthAfter = [Int](repeating: 0, count: count)
        var parenDepthBefore = [Int](repeating: 0, count: count)
        var lineEndsWithSemicolon = [Bool](repeating: false, count: count)
        var lineOpensBrace = [Bool](repeating: false, count: count)

        var blockCommentDepth = 0
        var tripleQuote: Character? = nil
        var fenceChar: Character? = nil
        var fenceLen = 0
        var braceDepth = 0
        var parenDepth = 0

        for i in 0..<count {
            inBlockCommentBefore[i] = blockCommentDepth > 0
            inTripleQuoteBefore[i] = tripleQuote != nil
            inFenceBefore[i] = fenceChar != nil
            braceDepthBefore[i] = braceDepth
            parenDepthBefore[i] = parenDepth

            let line = lines[i]
            let trimmed = trimmedLines[i]

            if isDoc {
                if let fc = fenceChar {
                    if isFenceClose(trimmed, char: fc, minLength: fenceLen) {
                        fenceChar = nil
                        fenceLen = 0
                    }
                } else if let open = parseFenceOpen(trimmed) {
                    fenceChar = open.char
                    fenceLen = open.length
                }
                braceDepthAfter[i] = braceDepth
                continue
            }

            // Track Markdown fences even when language == nil if line starts with ``` at col 0.
            if language == nil, blockCommentDepth == 0, tripleQuote == nil {
                if let fc = fenceChar {
                    if isFenceClose(trimmed, char: fc, minLength: fenceLen) {
                        fenceChar = nil
                        fenceLen = 0
                    }
                    braceDepthAfter[i] = braceDepth
                    continue
                } else if indents[i] <= 3, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~"),
                          let open = parseFenceOpen(trimmed) {
                    fenceChar = open.char
                    fenceLen = open.length
                    braceDepthAfter[i] = braceDepth
                    continue
                }
            }

            let chars = Array(line)
            let n = chars.count
            var j = 0
            var inDoubleQuote = false
            var inSingleQuote = false
            var inBacktick = false
            var sawNonCommentCode = false
            var lastCodeChar: Character? = nil
            var openedBraceHere = false

            while j < n {
                let c = chars[j]
                let next: Character? = (j + 1 < n) ? chars[j + 1] : nil
                let next2: Character? = (j + 2 < n) ? chars[j + 2] : nil

                // Inside triple-quoted string
                if let tq = tripleQuote {
                    if c == "\\", j + 1 < n {
                        j += 2
                        continue
                    }
                    if c == tq && next == tq && next2 == tq {
                        tripleQuote = nil
                        j += 3
                        continue
                    }
                    j += 1
                    continue
                }

                // Inside block comment
                if blockCommentDepth > 0 {
                    if nestedComments && c == "/" && next == "*" {
                        blockCommentDepth += 1
                        j += 2
                        continue
                    }
                    if c == "*" && next == "/" {
                        blockCommentDepth -= 1
                        j += 2
                        continue
                    }
                    j += 1
                    continue
                }

                // Inside single-line string literals
                if inDoubleQuote {
                    if c == "\\" { j += 2; continue }
                    if c == "\"" { inDoubleQuote = false }
                    j += 1
                    continue
                }
                if inSingleQuote {
                    if c == "\\" { j += 2; continue }
                    if c == "'" { inSingleQuote = false }
                    j += 1
                    continue
                }
                if inBacktick {
                    if c == "\\" { j += 2; continue }
                    if c == "`" { inBacktick = false }
                    j += 1
                    continue
                }

                if c.isWhitespace {
                    j += 1
                    continue
                }

                // Line comments
                if c == "/" && next == "/" && !isHashLang {
                    break
                }
                if c == "-" && next == "-" && isDashLang {
                    break
                }
                if c == "#" {
                    if isHashLang {
                        break
                    }
                    if language == nil && !sawNonCommentCode && isLikelyHashComment(trimmed) {
                        break
                    }
                }

                // Block comment start (not in Python/Ruby/Shell)
                if !isHashLang && c == "/" && next == "*" {
                    blockCommentDepth += 1
                    j += 2
                    continue
                }

                // Triple-quoted string start
                if (c == "\"" || c == "'") && next == c && next2 == c {
                    sawNonCommentCode = true
                    tripleQuote = c
                    j += 3
                    continue
                }

                // Regular string literals
                if c == "\"" {
                    sawNonCommentCode = true
                    lastCodeChar = c
                    inDoubleQuote = true
                    j += 1
                    continue
                }
                if c == "`" {
                    sawNonCommentCode = true
                    lastCodeChar = c
                    inBacktick = true
                    j += 1
                    continue
                }
                if c == "'" {
                    sawNonCommentCode = true
                    lastCodeChar = c
                    if allowSingleQuoteStrings || hasNearbyClosingSingleQuote(in: chars, from: j + 1) {
                        inSingleQuote = true
                    }
                    j += 1
                    continue
                }

                sawNonCommentCode = true
                lastCodeChar = c
                switch c {
                case "{":
                    braceDepth += 1
                    openedBraceHere = true
                case "}":
                    braceDepth = max(0, braceDepth - 1)
                case "(", "[":
                    parenDepth += 1
                case ")", "]":
                    parenDepth = max(0, parenDepth - 1)
                default:
                    break
                }
                j += 1
            }

            isCommentOnly[i] = !blankFlags[i] && !sawNonCommentCode
            lineEndsWithSemicolon[i] = (lastCodeChar == ";")
            lineOpensBrace[i] = openedBraceHere
            braceDepthAfter[i] = braceDepth
        }

        // Detect definitions per line.
        var defName = [String?](repeating: nil, count: count)
        var defHeadingLevel = [Int?](repeating: nil, count: count)
        var isDefLine = [Bool](repeating: false, count: count)

        for i in 0..<count {
            guard !blankFlags[i], !inBlockCommentBefore[i], !inTripleQuoteBefore[i], !inFenceBefore[i],
                  !isCommentOnly[i] else { continue }
            let trimmed = trimmedLines[i]
            if isDoc {
                if let heading = parseDocHeading(trimmed) {
                    isDefLine[i] = true
                    defName[i] = heading.text
                    defHeadingLevel[i] = heading.level
                } else if i + 1 < count, !blankFlags[i + 1], let rstLevel = parseRSTUnderline(trimmedLines[i + 1]) {
                    isDefLine[i] = true
                    defName[i] = trimmed
                    defHeadingLevel[i] = rstLevel
                }
            } else {
                if let found = detectDefinition(trimmed: trimmed, lineOpensBrace: lineOpensBrace[i],
                                                endsWithSemicolon: lineEndsWithSemicolon[i],
                                                language: language) {
                    isDefLine[i] = true
                    defName[i] = found
                }
            }
        }

        // Determine whether this file uses indent-based scoping (Python/Ruby/etc.).
        let isPythonLike: Bool = {
            if isDoc { return false }
            if let language {
                if ["Python", "Cython", "Ruby", "Elixir"].contains(language) {
                    // Guard against test fixtures with `.py` extension containing C/Swift `{}` code.
                    let hasBraceDef = (0..<count).contains { isDefLine[$0] && lineOpensBrace[$0] }
                    let hasColonOrRubyDef = (0..<count).contains { i in
                        guard isDefLine[i] else { return false }
                        let t = trimmedLines[i]
                        return t.hasPrefix("def ") || t.hasPrefix("async def ") || t.hasPrefix("class ")
                            || t.hasPrefix("module ")
                    }
                    if hasBraceDef && !hasColonOrRubyDef { return false }
                    return true
                }
                return false
            }
            let hasPythonDef = (0..<count).contains { i in
                guard isDefLine[i] else { return false }
                let t = trimmedLines[i]
                return (t.hasPrefix("def ") || t.hasPrefix("async def ") || t.hasPrefix("class ")) && !lineOpensBrace[i]
            }
            let hasBraceDef = (0..<count).contains { isDefLine[$0] && lineOpensBrace[$0] }
            return hasPythonDef && !hasBraceDef
        }()

        // Compute enclosing scope stack strictly BEFORE each line.
        var enclosingScopeBefore = [[String]](repeating: [], count: count)
        if isDoc {
            var stack: [(level: Int, name: String)] = []
            for i in 0..<count {
                enclosingScopeBefore[i] = stack.map(\.name)
                if let level = defHeadingLevel[i], let name = defName[i] {
                    while let last = stack.last, last.level >= level { stack.removeLast() }
                    stack.append((level, name))
                }
            }
        } else if isPythonLike {
            var stack: [(name: String, indent: Int)] = []
            let isRuby = (language == "Ruby" || language == "Elixir")
            for i in 0..<count {
                if !blankFlags[i], !inTripleQuoteBefore[i], parenDepthBefore[i] == 0 {
                    let lineIndent = indents[i]
                    if isRuby && trimmedLines[i] == "end" {
                        enclosingScopeBefore[i] = stack.map(\.name)
                        if let last = stack.last, last.indent >= lineIndent { stack.removeLast() }
                        continue
                    }
                    while let last = stack.last, last.indent >= lineIndent {
                        stack.removeLast()
                    }
                }
                enclosingScopeBefore[i] = stack.map(\.name)
                if let name = defName[i], !inTripleQuoteBefore[i] {
                    // Single-line Python `def foo(): pass` or `class X: ...` doesn't open a multi-line scope.
                    if isRuby || !isSingleLinePythonDef(trimmedLines[i]) {
                        stack.append((name, indents[i]))
                    }
                }
            }
        } else {
            var stack: [(name: String, openDepth: Int)] = []
            var pendingDef: (name: String, openDepth: Int, ttl: Int)? = nil
            for i in 0..<count {
                enclosingScopeBefore[i] = stack.map(\.name)
                let trimmed = trimmedLines[i]
                if trimmed == "@end" {
                    if let idx = stack.lastIndex(where: { $0.openDepth == -1 }) {
                        stack.remove(at: idx)
                    }
                    pendingDef = nil
                    continue
                }
                if let name = defName[i] {
                    if trimmed.hasPrefix("@interface ") || trimmed.hasPrefix("@implementation ")
                        || trimmed.hasPrefix("@protocol ") {
                        stack.append((name, -1))
                        pendingDef = nil
                    } else if braceDepthAfter[i] > braceDepthBefore[i] {
                        stack.append((name, braceDepthBefore[i]))
                        pendingDef = nil
                    } else if !lineOpensBrace[i] && !lineEndsWithSemicolon[i] {
                        pendingDef = (name, braceDepthBefore[i], 8)
                    } else {
                        pendingDef = nil
                    }
                } else if var pending = pendingDef {
                    if braceDepthAfter[i] > pending.openDepth && lineOpensBrace[i] {
                        stack.append((pending.name, pending.openDepth))
                        pendingDef = nil
                    } else if lineEndsWithSemicolon[i] || pending.ttl <= 1 {
                        pendingDef = nil
                    } else {
                        pending.ttl -= 1
                        pendingDef = pending
                    }
                }
                let afterDepth = braceDepthAfter[i]
                while let last = stack.last, last.openDepth >= 0, last.openDepth >= afterDepth {
                    stack.removeLast()
                }
            }
        }

        // Compute attachedStart[i] for definitions (attaching contiguous leading doc comments & decorators/attributes).
        var attachedStart = Array(0..<count)
        var forbiddenCut = [Bool](repeating: false, count: count)
        var isAttachedDefStart = [Bool](repeating: false, count: count)
        var attachedDefIndent = [Int](repeating: Int.max, count: count)

        for i in 0..<count where isDefLine[i] {
            let defIndent = indents[i]
            var top = i
            var j = i - 1
            while j >= 0 {
                if blankFlags[j] { break }
                if isDefLine[j] { break }
                let jt = trimmedLines[j]
                // Closing of a block comment `/* ... */` or `/** ... */`
                if !isHashLang && !isDoc && (jt.hasSuffix("*/") || inBlockCommentBefore[j]) {
                    var k = j
                    while k > 0 && inBlockCommentBefore[k] { k -= 1 }
                    if trimmedLines[k].hasPrefix("/*") && indents[k] == defIndent {
                        top = k
                        j = k - 1
                        continue
                    }
                    break
                }
                // Single-line doc comment or decorator/attribute at the same indentation
                if indents[j] == defIndent && isAttachingLeadLine(jt, isCommentOnly: isCommentOnly[j],
                                                                  isHashLang: isHashLang, isDoc: isDoc) {
                    top = j
                    j -= 1
                    continue
                }
                break
            }
            attachedStart[i] = top
            isAttachedDefStart[top] = true
            attachedDefIndent[top] = min(attachedDefIndent[top], defIndent)
            if top < i {
                for k in (top + 1)...i { forbiddenCut[k] = true }
            }
        }

        func isCloserLine(_ idx: Int) -> Bool {
            let t = trimmedLines[idx]
            guard let first = t.first else { return false }
            if "})]".contains(first) { return true }
            return closers.contains(t)
        }

        func isPureCloserLine(_ idx: Int) -> Bool {
            let t = trimmedLines[idx]
            guard !t.isEmpty else { return false }
            if closers.contains(t) { return true }
            // Strip optional trailing // or # comment.
            var core = t[...]
            if let r = core.range(of: "//") { core = core[..<r.lowerBound] }
            if isHashLang, let r = core.range(of: "#") { core = core[..<r.lowerBound] }
            let trimmedCore = core.trimmingCharacters(in: .whitespaces)
            guard !trimmedCore.isEmpty else { return false }
            let hasCloserChar = trimmedCore.contains { "})]".contains($0) }
            return hasCloserChar && trimmedCore.allSatisfy { "})],; \t".contains($0) }
        }

        func startsColumnZeroBlock(_ idx: Int) -> Bool {
            guard !blankFlags[idx], indents[idx] == 0, !isCloserLine(idx), !forbiddenCut[idx],
                  !inBlockCommentBefore[idx], !inTripleQuoteBefore[idx], !inFenceBefore[idx] else {
                return false
            }
            // Don't treat a standalone comment/decorator line as an isolated block start unless it's attached to a def.
            if isCommentOnly[idx] && !isAttachedDefStart[idx] { return false }
            let t = trimmedLines[idx]
            if (t.hasPrefix("@") || t.hasPrefix("#[")) && !isAttachedDefStart[idx]
                && !t.hasPrefix("@interface") && !t.hasPrefix("@implementation") && !t.hasPrefix("@protocol") {
                return false
            }
            return true
        }

        var pieces: [Piece] = []
        var start = 0
        while start < count {
            while start < count, blankFlags[start] { start += 1 }
            guard start < count else { break }

            var end = start + 1   // the stretch is lines[start..<end]
            while end < count, offsets[end + 1] - offsets[start] <= size { end += 1 }
            var natural = end >= count

            if !natural {
                let floor = offsets[start] + size * 2 / 5
                func lastBreak(_ isBreak: (Int) -> Bool) -> Int? {
                    var line = end
                    while line > start + 1, offsets[line] >= floor {
                        if !forbiddenCut[line] && !isCloserLine(line) && isBreak(line) {
                            return line
                        }
                        line -= 1
                    }
                    return nil
                }

                // Break priority:
                // 1. Top-level definition (with attached docs/decorators) preceded by a blank line
                // 2. Indented definition (with attached docs/decorators) preceded by a blank line
                // 3. Column-0 block start preceded by a blank line
                // 4. Any definition start (even without a blank line, e.g. adjacent methods)
                // 5. Any blank line (not inside block comment / triple string / fence, not before closer)
                // 6. Any column-0 block start
                let cut =
                    lastBreak({ isAttachedDefStart[$0] && attachedDefIndent[$0] == 0 && blankFlags[$0 - 1] })
                    ?? lastBreak({ isAttachedDefStart[$0] && blankFlags[$0 - 1] })
                    ?? lastBreak({ startsColumnZeroBlock($0) && blankFlags[$0 - 1] })
                    ?? lastBreak({ isAttachedDefStart[$0] })
                    ?? lastBreak({
                        blankFlags[$0 - 1] && !inBlockCommentBefore[$0] && !inTripleQuoteBefore[$0]
                            && !inFenceBefore[$0]
                    })
                    ?? lastBreak({ startsColumnZeroBlock($0) })

                if let cut {
                    end = cut
                    natural = true
                }
            }

            // Closer-tail protection: never strand 1–3 pure closing lines (`}` / `end`) as an orphan tail stretch.
            if end < count {
                var probe = end
                while probe < count, blankFlags[probe] { probe += 1 }
                if probe < count && isPureCloserLine(probe) {
                    var closerEnd = probe
                    while closerEnd < count && closerEnd - probe < 3 && isPureCloserLine(closerEnd) {
                        closerEnd += 1
                    }
                    var afterClosers = closerEnd
                    while afterClosers < count, blankFlags[afterClosers] { afterClosers += 1 }
                    let onlyClosersToEOF = afterClosers >= count
                    let closersBeforeBreak = onlyClosersToEOF
                        || (afterClosers > closerEnd && (isAttachedDefStart[afterClosers] || startsColumnZeroBlock(afterClosers)))

                    if closersBeforeBreak && offsets[closerEnd] - offsets[start] <= size {
                        end = closerEnd
                        if afterClosers >= count { natural = true }
                    } else if onlyClosersToEOF && end > start + 3 {
                        // Current stretch is full and only closer lines remain until EOF: pull back a few lines so
                        // the final stretch holds real code above its closing braces instead of an orphan `}`.
                        let pulled = max(start + 2, end - 3)
                        if !forbiddenCut[pulled] {
                            end = pulled
                            natural = false
                        }
                    }
                }
            }

            var last = end
            while last > start + 1, blankFlags[last - 1] { last -= 1 }   // blank lines at its end don't count
            var body = lines[start..<last].joined(separator: "\n")
            if body.count > longestPiece { body = String(body.prefix(longestPiece)) }
            let context = formatScopeContext(enclosingScopeBefore[start])
            pieces.append(Piece(text: body, first: start + 1, last: last, context: context))
            start = natural ? end : max(end - 2, start + 1)
        }
        return pieces
    }

    private static func formatScopeContext(_ scope: [String]) -> String? {
        guard !scope.isEmpty else { return nil }
        var kept = scope
        var joined = kept.joined(separator: " > ")
        while joined.count > maxContextChars, kept.count > 1 {
            kept.removeFirst()
            joined = kept.joined(separator: " > ")
        }
        if joined.count > maxContextChars {
            return String(joined.prefix(maxContextChars - 1)) + "…"
        }
        return joined
    }

    private static func hasNearbyClosingSingleQuote(in chars: [Character], from start: Int) -> Bool {
        guard start < chars.count else { return false }
        // In non-single-quote-string languages (Rust/Swift/C/Java), `'...'` is only a char literal (`'a'`, `'\n'`,
        // `'\''`, `'\x7f'`, `'\u{...}'`), never a Rust lifetime like `'a` followed later by another `'a`.
        if chars[start] == "\\" {
            let limit = min(chars.count, start + 11)
            var j = start + 2
            while j < limit {
                if chars[j] == "'" { return true }
                j += 1
            }
            return false
        }
        return start + 1 < chars.count && chars[start] != "'" && chars[start + 1] == "'"
    }

    private static func isLikelyHashComment(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("#") else { return false }
        if trimmed.hasPrefix("#[") || trimmed.hasPrefix("#!") { return false }
        let firstWord = String(trimmed.prefix { !$0.isWhitespace && $0 != "(" && $0 != "<" })
        return !preprocessorKeywords.contains(firstWord)
    }

    private static func isAttachingLeadLine(_ trimmed: String, isCommentOnly: Bool, isHashLang: Bool, isDoc: Bool) -> Bool {
        guard !isDoc else { return false }
        if isCommentOnly {
            if trimmed.hasPrefix("///") || trimmed.hasPrefix("//!") || trimmed.hasPrefix("//")
                || trimmed.hasPrefix("--") || trimmed.hasPrefix("/*") {
                return true
            }
            if trimmed.hasPrefix("#") && (isHashLang || isLikelyHashComment(trimmed)) {
                return true
            }
        }
        if trimmed.hasPrefix("@") {
            if trimmed.hasPrefix("@interface") || trimmed.hasPrefix("@implementation")
                || trimmed.hasPrefix("@protocol") || trimmed == "@end" {
                return false
            }
            return true
        }
        if trimmed.hasPrefix("#[") { return true }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && !trimmed.contains("=") { return true }
        if trimmed.hasPrefix("template<") || trimmed.hasPrefix("template <") { return true }
        return false
    }

    private static func parseFenceOpen(_ trimmed: String) -> (char: Character, length: Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let len = trimmed.prefix { $0 == first }.count
        guard len >= 3 else { return nil }
        let rest = trimmed.dropFirst(len)
        if first == "`" && rest.contains("`") { return nil }
        return (first, len)
    }

    private static func isFenceClose(_ trimmed: String, char: Character, minLength: Int) -> Bool {
        let len = trimmed.prefix { $0 == char }.count
        return len >= minLength && trimmed.dropFirst(len).allSatisfy(\.isWhitespace)
    }

    private static func parseDocHeading(_ trimmed: String) -> (level: Int, text: String)? {
        guard trimmed.hasPrefix("#") else { return nil }
        let level = trimmed.prefix { $0 == "#" }.count
        guard level >= 1 && level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (level, title)
    }

    private static func parseRSTUnderline(_ trimmed: String) -> Int? {
        guard trimmed.count >= 3, let first = trimmed.first else { return nil }
        guard trimmed.allSatisfy({ $0 == first }) else { return nil }
        switch first {
        case "=": return 1
        case "-": return 2
        case "~", "^": return 3
        default: return nil
        }
    }

    private static func isSingleLinePythonDef(_ trimmed: String) -> Bool {
        guard let colon = trimmed.lastIndex(of: ":") else { return false }
        let after = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if after.isEmpty || after.hasPrefix("#") { return false }
        return true
    }

    /// Detects a symbol definition on `trimmed` across Swift, Rust, Python, JS/TS, Go, C/C++, Java, Kotlin, C#, Ruby,
    /// PHP, Objective-C, Shell, and SQL; returns the defined symbol's clean name, or `nil`.
    private static func detectDefinition(trimmed: String, lineOpensBrace: Bool, endsWithSemicolon: Bool,
                                         language: String?) -> String? {
        guard !trimmed.isEmpty else { return nil }

        // Objective-C methods: `- (void)foo:` / `+ (instancetype)bar`
        if trimmed.hasPrefix("- (") || trimmed.hasPrefix("+ (") {
            if let closeParen = trimmed.firstIndex(of: ")") {
                let after = trimmed[trimmed.index(after: closeParen)...].trimmingCharacters(in: .whitespaces)
                let name = extractIdentifier(from: after[...])
                if !name.isEmpty { return name }
            }
            return nil
        }

        // SQL CREATE TABLE / VIEW / FUNCTION / PROCEDURE / TRIGGER / INDEX
        let upperPrefix = trimmed.prefix(40).uppercased()
        if upperPrefix.hasPrefix("CREATE ") {
            let words = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).map(String.init)
            let sqlTargets: Set<String> = ["TABLE", "VIEW", "FUNCTION", "PROCEDURE", "TRIGGER", "INDEX"]
            for idx in 1..<min(words.count, 6) {
                if sqlTargets.contains(words[idx].uppercased()) {
                    var nameIdx = idx + 1
                    if nameIdx + 2 < words.count && words[nameIdx].uppercased() == "IF"
                        && words[nameIdx + 1].uppercased() == "NOT" && words[nameIdx + 2].uppercased() == "EXISTS" {
                        nameIdx += 3
                    }
                    if nameIdx < words.count {
                        let raw = words[nameIdx].trimmingCharacters(in: CharacterSet(charactersIn: "`\"[];"))
                        if !raw.isEmpty { return raw }
                    }
                }
            }
        }

        // Tokenize leading words (preserving `pub(crate)` as a single modifier).
        let tokens = splitLeadingTokens(trimmed, maxCount: 8)
        guard !tokens.isEmpty else { return nil }

        // Skip leading access / storage / async modifiers.
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if definitionModifiers.contains(tok) || tok.hasPrefix("pub(") || tok.hasPrefix("extern") {
                idx += 1
            } else {
                break
            }
        }

        // Keyword-introduced definitions (`func`, `def`, `fn`, `class`, `struct`, `impl`, `interface`, ...).
        if idx < tokens.count {
            let rawKeyword = tokens[idx]
            let keyword = rawKeyword.hasPrefix("impl<") ? "impl" : rawKeyword
            if blockDefiners.contains(keyword) {
                if keyword == "init" || keyword == "deinit" || keyword == "subscript" || keyword == "constructor" {
                    return keyword
                }
                // Go receiver method: `func (s *Server) Name(...)`
                if keyword == "func", idx + 1 < tokens.count, tokens[idx + 1].hasPrefix("(") {
                    if let close = trimmed.firstIndex(of: ")") {
                        let after = trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespaces)
                        let methodName = extractIdentifier(from: after[...])
                        if !methodName.isEmpty { return methodName }
                    }
                }
                // Rust `impl<T> Trait for Type` or `impl Type`
                if keyword == "impl" {
                    if let forRange = trimmed.range(of: " for ") {
                        let target = extractIdentifier(from: trimmed[forRange.upperBound...])
                        if !target.isEmpty { return target }
                    }
                    if let afterImpl = trimmed.range(of: "impl") {
                        var rest = trimmed[afterImpl.upperBound...].trimmingCharacters(in: .whitespaces)[...]
                        if rest.hasPrefix("<"), let closeAngle = findMatchingAngleBracket(in: rest) {
                            rest = rest[rest.index(after: closeAngle)...].trimmingCharacters(in: .whitespaces)[...]
                        }
                        let name = extractIdentifier(from: rest)
                        if !name.isEmpty { return name }
                    }
                }
                if idx + 1 < tokens.count {
                    let name = extractIdentifier(from: tokens[idx + 1][...])
                    if !name.isEmpty { return name }
                }
                return keyword
            }

            // Go / TypeScript `type Foo struct {` or `type Foo interface {`
            if keyword == "type", idx + 1 < tokens.count, lineOpensBrace {
                let name = extractIdentifier(from: tokens[idx + 1][...])
                if !name.isEmpty { return name }
            }

            // JS/TS arrow function: `export const fetchUser = async (...) => {`
            if (keyword == "const" || keyword == "let" || keyword == "var"),
               idx + 1 < tokens.count, trimmed.contains("=>"), lineOpensBrace {
                let name = extractIdentifier(from: tokens[idx + 1][...])
                if !name.isEmpty { return name }
            }
        }

        // Shell function: `name() {`
        if (language == "Shell" || language == nil), let paren = trimmed.range(of: "()"),
           trimmed[paren.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix("{") {
            let name = String(trimmed[..<paren.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !name.isEmpty && !name.contains(" ") && !nonDefControlKeywords.contains(name) {
                return name
            }
        }

        // JS/TS/Java/C#/C/C++ method or function definition ending with `{` (not control flow, not call/assignment).
        if lineOpensBrace, !endsWithSemicolon, let openParen = trimmed.firstIndex(of: "(") {
            let beforeParen = trimmed[..<openParen].trimmingCharacters(in: .whitespaces)
            if !beforeParen.isEmpty,
               !beforeParen.contains("="),
               !beforeParen.contains(","),
               !beforeParen.contains("."),
               !beforeParen.contains("->"),
               !beforeParen.contains("?") {
                let firstWord = tokens[0]
                if !nonDefControlKeywords.contains(firstWord) {
                    // Strip trailing generic `<T>` from method name if present.
                    var head = beforeParen[...]
                    if head.hasSuffix(">"), let openAngle = head.lastIndex(of: "<") {
                        head = head[..<openAngle].trimmingCharacters(in: .whitespaces)[...]
                    }
                    let lastWord = head.split(whereSeparator: { $0.isWhitespace || $0 == "*" || $0 == "&" })
                        .last.map(String.init) ?? ""
                    let cleanName = extractIdentifier(from: lastWord[...])
                    if !cleanName.isEmpty && !nonDefControlKeywords.contains(cleanName)
                        && !definitionModifiers.contains(cleanName) {
                        return cleanName
                    }
                }
            }
        }

        return nil
    }

    private static func splitLeadingTokens(_ trimmed: String, maxCount: Int) -> [String] {
        var tokens: [String] = []
        var i = trimmed.startIndex
        while i < trimmed.endIndex, tokens.count < maxCount {
            while i < trimmed.endIndex, trimmed[i].isWhitespace { i = trimmed.index(after: i) }
            guard i < trimmed.endIndex else { break }
            let start = i
            var parenDepth = 0
            while i < trimmed.endIndex {
                let ch = trimmed[i]
                if ch == "(" { parenDepth += 1 }
                else if ch == ")" { parenDepth = max(0, parenDepth - 1) }
                else if ch.isWhitespace && parenDepth == 0 { break }
                i = trimmed.index(after: i)
            }
            tokens.append(String(trimmed[start..<i]))
        }
        return tokens
    }

    private static func findMatchingAngleBracket(in slice: Substring) -> Substring.Index? {
        var depth = 0
        var i = slice.startIndex
        while i < slice.endIndex {
            if slice[i] == "<" { depth += 1 }
            else if slice[i] == ">" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = slice.index(after: i)
        }
        return nil
    }

    private static func extractIdentifier(from raw: Substring) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        var s = trimmed[...]
        while let first = s.first, first == "*" || first == "&" || first == "~" {
            s = s.dropFirst()
        }
        let ident = s.prefix { ch in
            ch.isLetter || ch.isNumber || ch == "_" || ch == "$" || ch == ":"
        }
        var result = String(ident)
        while result.hasSuffix(":") { result.removeLast() }
        return result
    }

    /// A stretch in one line, for result lists: its first line that defines something ("def retry_with_backoff(…"),
    /// else its first line of code (not a comment, an import, a decorator/attribute, a docstring, or a closing brace).
    static func summary(_ text: String) -> String {
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let definition = lines.first { line in
            let first = line.split(whereSeparator: \.isWhitespace).prefix(4).map(String.init)
            return first.contains { CodeLookup.definesSomething($0) }
        }
        var inTriple: String? = nil
        var firstCode: String? = nil
        for line in lines {
            if let delim = inTriple {
                if line.contains(delim) { inTriple = nil }
                continue
            }
            if line.hasPrefix("\"\"\"") || line.hasPrefix("'''") {
                let delim = line.hasPrefix("\"\"\"") ? "\"\"\"" : "'''"
                let rest = line.dropFirst(3)
                if !rest.contains(delim) { inTriple = delim }
                continue
            }
            if line == "\"\"\"" || line == "'''" { continue }
            if (line.hasSuffix("\"\"\"") || line.hasSuffix("'''")) && !line.contains("=") { continue }
            let skipPrefixes = [
                "//", "#", "#[", "/*", "*/", "*", "--", "\"\"\"", "'''",
                "import ", "from ", "#include", "using ", "package ", "}", ")", "]", "@",
            ]
            if !skipPrefixes.contains(where: line.hasPrefix) {
                firstCode = line
                break
            }
        }
        let line = definition ?? firstCode ?? lines.first ?? ""
        return line.count > 160 ? String(line.prefix(160)) + "…" : line
    }

    // MARK: Notebooks

    /// A single notebook cell with its `cell_type` (`"markdown"`, `"code"`, `"raw"`) and joined source text.
    struct TypedCell: Sendable, Equatable {
        let type: String
        let text: String
    }

    /// Minimal Decodable schema so `JSONDecoder` skips huge base64 `outputs` blobs without materializing them.
    private struct NotebookPayload: Decodable {
        let cells: [NotebookCell]?
        let worksheets: [Worksheet]?

        struct Worksheet: Decodable {
            let cells: [NotebookCell]?
        }

        struct NotebookCell: Decodable {
            let cell_type: String?
            let source: TextField?
            let input: TextField?

            var text: String { source?.text ?? input?.text ?? "" }
            var type: String { cell_type?.lowercased() ?? "code" }
        }

        enum TextField: Decodable {
            case lines([String])
            case single(String)

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let list = try? container.decode([String].self) {
                    self = .lines(list)
                } else if let str = try? container.decode(String.self) {
                    self = .single(str)
                } else {
                    self = .single("")
                }
            }

            var text: String {
                switch self {
                case .lines(let list): list.joined()
                case .single(let str): str
                }
            }
        }
    }

    /// The cells of a Jupyter notebook with their `cell_type` (`markdown`, `code`, `raw`). Outputs are never read.
    static func notebookTypedCells(_ data: Data) throws -> [TypedCell] {
        var json = data
        if json.count >= 3,
           json[json.startIndex] == 0xEF,
           json[json.index(json.startIndex, offsetBy: 1)] == 0xBB,
           json[json.index(json.startIndex, offsetBy: 2)] == 0xBF {
            json = json.dropFirst(3)
        }
        guard let notebook = try? JSONDecoder().decode(NotebookPayload.self, from: json) else {
            throw ExtractError.unreadable("not a notebook")
        }
        // nbformat 4 keeps its cells at the top; nbformat 3 inside worksheets, with code in "input".
        let list = notebook.cells ?? notebook.worksheets?.first?.cells ?? []
        return list.map { TypedCell(type: $0.type, text: $0.text) }
    }

    /// The cells of a Jupyter notebook, code and notes alike, as their text. Outputs (pictures, tables, logs) aren't
    /// read: they're results, not what anyone wrote.
    static func notebookCells(_ data: Data) throws -> [String] {
        try notebookTypedCells(data).map(\.text)
    }

    /// Whole cells to a stretch, up to `size` characters; a longer cell is cut into stretches of lines that all point
    /// at it. Empty cells are passed over.
    static func cells(_ cells: [String], size: Int = 1800) -> [Piece] {
        var pieces: [Piece] = []
        var text = "", first = 0, last = 0
        func flush() {
            guard !text.isEmpty else { return }
            pieces.append(Piece(text: text, first: first, last: last))
            text = ""
        }
        for (index, cell) in cells.enumerated() {
            let body = cell.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let number = index + 1
            if body.count > size {
                flush()
                pieces += lines(body, size: size).map { Piece(text: $0.text, first: number, last: number, context: $0.context) }
                continue
            }
            if !text.isEmpty, text.count + 2 + body.count > size { flush() }
            if text.isEmpty {
                first = number
                text = body
            } else {
                text += "\n\n" + body
            }
            last = number
        }
        flush()
        return pieces
    }

    /// `cell_type`-aware notebook chunking: flushes before Markdown `#` heading cells when the buffer is non-empty so
    /// Markdown headings stay paired with the following code cell(s), and carries active Markdown headings in
    /// `Piece.context` for subsequent/overflow stretches.
    static func cells(_ cells: [TypedCell], size: Int = 1800) -> [Piece] {
        var pieces: [Piece] = []
        var text = "", first = 0, last = 0
        var bufferContext: String? = nil
        var headingStack: [(level: Int, text: String)] = []

        func extractMarkdownHeadings(_ body: String) -> [(level: Int, text: String)] {
            let rawLines = body.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
            var out: [(Int, String)] = []
            var inFence: (char: Character, length: Int)? = nil
            for raw in rawLines {
                let t = raw.trimmingCharacters(in: .whitespaces)
                if let f = inFence {
                    if isFenceClose(t, char: f.char, minLength: f.length) { inFence = nil }
                    continue
                }
                if let open = parseFenceOpen(t) {
                    inFence = open
                    continue
                }
                if let h = parseDocHeading(t) { out.append(h) }
            }
            return out
        }

        func firstNonBlankHeading(_ body: String) -> (level: Int, text: String)? {
            for raw in body.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
                let t = raw.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { return parseDocHeading(t) }
            }
            return nil
        }

        func flush() {
            guard !text.isEmpty else { return }
            pieces.append(Piece(text: text, first: first, last: last, context: bufferContext))
            text = ""
            bufferContext = nil
        }

        func combinedContext(_ base: String?, _ sub: String?) -> String? {
            switch (base, sub) {
            case (nil, nil): return nil
            case (let b?, nil): return b
            case (nil, let s?): return s
            case (let b?, let s?): return formatScopeContext([b, s])
            }
        }

        for (index, cell) in cells.enumerated() {
            let body = cell.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let number = index + 1
            let isMarkdown = cell.type == "markdown"
            let leadingHeading = isMarkdown ? firstNonBlankHeading(body) : nil

            // Flush before a Markdown heading cell so headings never orphan at the tail of the previous stretch.
            if leadingHeading != nil, !text.isEmpty {
                flush()
            }

            // Compute ancestor context strictly above this cell before updating the heading stack.
            var ancestorStack = headingStack
            if let lh = leadingHeading {
                while let last = ancestorStack.last, last.level >= lh.level { ancestorStack.removeLast() }
            }
            let contextBeforeCell = formatScopeContext(ancestorStack.map(\.text))

            if isMarkdown {
                for h in extractMarkdownHeadings(body) {
                    while let last = headingStack.last, last.level >= h.level { headingStack.removeLast() }
                    headingStack.append(h)
                }
            }

            if body.count > size {
                flush()
                let cellLang = isMarkdown ? "Markdown" : "Python"
                let subPieces = lines(body, size: size, language: cellLang)
                for sub in subPieces {
                    let ctx = combinedContext(contextBeforeCell, sub.context)
                    pieces.append(Piece(text: sub.text, first: number, last: number, context: ctx))
                }
                continue
            }

            if !text.isEmpty, text.count + 2 + body.count > size {
                flush()
            }
            if text.isEmpty {
                first = number
                text = body
                bufferContext = contextBeforeCell
            } else {
                text += "\n\n" + body
            }
            last = number
        }
        flush()
        return pieces
    }

    // MARK: Where it is

    private final class RepoRootCache: @unchecked Sendable {
        private struct Entry {
            let isRoot: Bool
            let checkedAt: TimeInterval
        }
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func isRepoRoot(_ folder: String) -> Bool {
            let now = Date().timeIntervalSinceReferenceDate
            if let cached = lock.withLock({ entries[folder] }), now - cached.checkedAt < 5 {
                return cached.isRoot
            }
            let isRoot = FileManager.default.fileExists(atPath: folder + "/.git") || Rules.isProjectRoot(folder)
            lock.withLock {
                if entries.count >= 1024 { entries.removeAll(keepingCapacity: true) }
                entries[folder] = Entry(isRoot: isRoot, checkedAt: now)
            }
            return isRoot
        }
    }

    private static let repoRootCache = RepoRootCache()

    /// Title of `path` inside `repo`: its path starting with the repo's own folder name, without clipping root repos.
    static func repoTitle(of path: String, inRepo repo: String) -> String {
        func clean(_ raw: String) -> String {
            var out = raw.replacingOccurrences(of: "\\", with: "/")
            while out.contains("//") { out = out.replacingOccurrences(of: "//", with: "/") }
            while out.count > 1, out.hasSuffix("/") {
                if out.count == 3, out[out.index(after: out.startIndex)] == ":" { break }
                out.removeLast()
            }
            return out
        }
        let normPath = clean(path)
        let normRepo = clean(repo)
        let repoName = (normRepo as NSString).lastPathComponent
        let prefix = normRepo.hasSuffix("/") ? normRepo : normRepo + "/"
        #if os(Windows)
        let matches = normPath.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
        #else
        let matches = normPath.hasPrefix(prefix)
        #endif
        if matches {
            let relative = String(normPath.dropFirst(prefix.count))
            return repoName.isEmpty || repoName == "/" ? relative : "\(repoName)/\(relative)"
        }
        let parent = (normRepo as NSString).deletingLastPathComponent
        let prefixLength = parent.isEmpty ? 0
            : (parent.hasSuffix("/") ? parent.count : parent.count + 1)
        return String(normPath.dropFirst(min(prefixLength, normPath.count)))
    }

    /// The repo (or code project) `path` is in, and the file's title: its path from the repo's folder, the repo's name
    /// first. Outside any: its folder's name and its own.
    static func place(of path: String) -> (repo: String?, title: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var folder = (path as NSString).deletingLastPathComponent
        var repo: String?
        while folder.count > 1, !FolderSelection.samePath(folder, home) {
            let parent = (folder as NSString).deletingLastPathComponent
            guard !FolderSelection.samePath(parent, folder) else { break }
            if repoRootCache.isRepoRoot(folder) {
                repo = folder
                break
            }
            guard !parent.isEmpty else { break }
            folder = parent
        }
        if let repo {
            return (repo, repoTitle(of: path, inRepo: repo))
        }
        let components = (path as NSString).pathComponents
        return (nil, components.suffix(2).joined(separator: "/"))
    }

    /// "Swift", "Python", "Markdown": what a file's extension says it's written in.
    public static func language(of path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        if let language = languages[ext] { return language }
        if Rules.codeFileNames.contains(name) || name.hasPrefix("Dockerfile") { return name }
        return ext.isEmpty ? "Text" : ext.uppercased()
    }

    private static let languages: [String: String] = [
        "py": "Python", "pyi": "Python", "pyx": "Cython", "ipynb": "Notebook", "c": "C", "h": "C header",
        "cc": "C++", "cpp": "C++", "cxx": "C++", "hpp": "C++ header", "hh": "C++ header", "hxx": "C++ header",
        "m": "Objective-C", "mm": "Objective-C++", "swift": "Swift", "ts": "TypeScript", "tsx": "TypeScript",
        "mts": "TypeScript", "cts": "TypeScript", "js": "JavaScript", "jsx": "JavaScript", "mjs": "JavaScript",
        "cjs": "JavaScript", "go": "Go", "rs": "Rust", "java": "Java", "kt": "Kotlin", "kts": "Kotlin",
        "scala": "Scala", "groovy": "Groovy", "rb": "Ruby", "php": "PHP", "cs": "C#", "fs": "F#", "sh": "Shell",
        "bash": "Shell", "zsh": "Shell", "fish": "Shell", "ps1": "PowerShell", "lua": "Lua", "pl": "Perl",
        "pm": "Perl", "r": "R", "jl": "Julia", "dart": "Dart", "sql": "SQL", "vue": "Vue", "svelte": "Svelte",
        "astro": "Astro", "html": "HTML", "htm": "HTML", "css": "CSS", "scss": "SCSS", "sass": "Sass",
        "less": "Less", "gradle": "Gradle", "cmake": "CMake", "mk": "Makefile", "proto": "Protocol Buffers",
        "graphql": "GraphQL", "gql": "GraphQL", "tf": "Terraform", "hcl": "HCL", "nix": "Nix", "zig": "Zig",
        "hs": "Haskell", "ex": "Elixir", "exs": "Elixir", "erl": "Erlang", "clj": "Clojure", "cljs": "ClojureScript",
        "elm": "Elm", "ml": "OCaml", "mli": "OCaml", "vim": "Vim script", "el": "Emacs Lisp", "lisp": "Lisp",
        "asm": "Assembly", "s": "Assembly", "metal": "Metal", "glsl": "GLSL", "hlsl": "HLSL", "wgsl": "WGSL",
        "cu": "CUDA", "cuh": "CUDA", "ino": "Arduino", "v": "Verilog", "sv": "SystemVerilog", "tex": "LaTeX",
        "md": "Markdown", "markdown": "Markdown", "rst": "reStructuredText", "adoc": "AsciiDoc", "org": "Org",
        "txt": "Text", "yaml": "YAML", "yml": "YAML", "toml": "TOML",
    ]
}

/// Names in code: a query that's a name finds it exactly, and the place that defines it rather than every place
/// that uses it; a result opens at the line that matched.
public enum CodeLookup {
    /// The words keyword search keeps a name from code as ("quantize_row_q8_0_ref" → quantize row q8 0 ref, as one
    /// phrase), when the query is one: snake_case, camelCase, dotted, or with digits. Nil for words anyone would say
    /// ("retry", "Renamer"), which are searched as words and by meaning.
    public static func identifier(_ query: String) -> [String]? {
        var name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasSuffix("()") { name.removeLast(2) }
        guard name.range(of: #"^[A-Za-z_$][A-Za-z0-9_$]*(?:(?:\.|::|->|#)[A-Za-z_$][A-Za-z0-9_$]*)*$"#,
                         options: .regularExpression) != nil else { return nil }
        let camel = name.dropFirst().contains(where: \.isUppercase) && name.contains(where: \.isLowercase)
        guard camel || name.contains(where: { "_.:#$".contains($0) || $0.isNumber }) else { return nil }
        let parts = name.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts
    }

    /// The keyword search pattern for an identifier's words: one phrase, so they match only side by side, as written.
    static func phrase(_ words: [String]) -> String {
        "\"" + words.joined(separator: " ") + "\""
    }

    /// Where `name` is defined in `text` (a stretch whose first line is `first`): the line, and how surely. 2 after a
    /// word that defines something (def, func, class, function, struct, #define, @implementation…), a SQL `CREATE …`
    /// statement, or as a C-style definition (a type before it, its parameters after it, no "=" or call around it);
    /// 1 for a declaration (the same, ending in ";"). Nil when the stretch only uses it.
    static func definition(of name: String, in text: String, first: Int) -> (line: Int, strength: Int)? {
        var best: (line: Int, strength: Int)?
        for (offset, line) in lines(text).enumerated() {
            for range in occurrences(of: name, in: line) {
                let rawBefore = line[..<range.lowerBound]
                let rawAfter = line[range.upperBound...]
                let before = rawBefore.trimmingCharacters(in: .whitespaces)
                let after = rawAfter.trimmingCharacters(in: .whitespaces)
                let strength = isSQLDefinition(before: rawBefore, after: rawAfter)
                    ? 2
                    : definitionStrength(before: before, after: after, line: String(line))
                if strength > (best?.strength ?? 0) { best = (first + offset, strength) }
                if strength == 2 { return best }
            }
        }
        return best
    }

    /// Whether `path` points to a test, spec, mock, fixture, or testdata file.
    /// `*Test`/`*Tests` suffix matching requires a delimiter or camelCase boundary so words like `latest.swift`,
    /// `contest.py`, `attest.go`, and `protest.md` are not flagged as tests.
    public static func isTestPath(_ path: String) -> Bool {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: true)
        let hasTrailingSlash = normalized.hasSuffix("/")
        let dirComponents = hasTrailingSlash ? parts[...] : parts.dropLast()
        if dirComponents.contains(where: { testDirectories.contains($0.lowercased()) }) {
            return true
        }
        guard !hasTrailingSlash, let rawFile = parts.last else { return false }
        let stem: Substring
        if let dot = rawFile.lastIndex(of: "."), dot != rawFile.startIndex {
            stem = rawFile[..<dot]
        } else {
            stem = rawFile
        }
        let lowerStem = stem.lowercased()
        if lowerStem.hasPrefix("test_") || lowerStem.hasSuffix("_test")
            || lowerStem.hasSuffix(".test") || lowerStem.hasSuffix(".spec") {
            return true
        }
        for suffix in ["tests", "test"] where stem.count >= suffix.count {
            let rawSuffix = stem.suffix(suffix.count)
            guard rawSuffix.lowercased() == suffix else { continue }
            let before = stem.dropLast(suffix.count)
            guard let prev = before.last else { return true }
            if !prev.isLetter && !prev.isNumber { return true }
            if let first = rawSuffix.first, first.isUppercase,
               prev.isLowercase || prev.isNumber || rawSuffix.dropFirst().contains(where: \.isLowercase) {
                return true
            }
        }
        return false
    }

    /// Whether any search term explicitly asks for tests, specs, mocks, fixtures, stubs, or benchmarks.
    public static func queryHasTestIntent(_ terms: [String]) -> Bool {
        terms.contains { testIntentTerms.contains($0.lowercased()) }
    }

    /// A word that starts a definition ("def", "func", "class", "@implementation"…).
    static func definesSomething(_ word: String) -> Bool { definers.contains(word) && word != "let" && word != "var"
        && word != "const" && word != "val" }

    private static let testDirectories: Set<String> = [
        "test", "tests", "__tests__", "spec", "specs", "fixtures", "mocks", "testdata",
    ]
    private static let testIntentTerms: Set<String> = [
        "test", "tests", "testing", "spec", "specs", "mock", "mocks", "fixture", "fixtures", "stub", "stubs",
        "bench", "benchmark", "benchmarks",
    ]

    private static let definers: Set<String> = [
        "def", "func", "fn", "fun", "function", "class", "struct", "enum", "protocol", "interface", "trait", "type",
        "typealias", "actor", "extension", "impl", "module", "namespace", "object", "record", "macro", "const", "let",
        "var", "val", "union", "mod", "sub", "@interface", "@implementation", "@protocol", "#define", "function*",
    ]
    /// Words before a name that mean it's being used, not defined ("await name(…)", "return name(…)").
    private static let users: Set<String> = [
        "return", "await", "yield", "throw", "new", "else", "case", "print", "echo", "assert", "not", "and", "or", "in",
        "is", "do", "go", "defer", "try", "catch", "if", "while", "for", "typeof", "delete", "raise", "import", "from",
    ]

    private static func sqlClosingDelimiter(for open: Character) -> Character? {
        switch open {
        case "`": return "`"
        case "\"": return "\""
        case "[": return "]"
        default: return nil
        }
    }

    private static func isSQLDefinition(before rawBefore: Substring, after rawAfter: Substring) -> Bool {
        // Fast reject: almost all lines in source files don't start with CREATE.
        var cursor = rawBefore.drop(while: { $0.isWhitespace })
        guard cursor.count >= 12, cursor.prefix(6).lowercased() == "create",
              cursor.dropFirst(6).first?.isWhitespace == true else { return false }

        // Require matching opening/closing identifier delimiters (`name`, "name", [name]).
        let rest: Substring
        if let open = cursor.last, let expectedClose = sqlClosingDelimiter(for: open) {
            guard rawAfter.first == expectedClose else { return false }
            cursor = cursor.dropLast()
            rest = rawAfter.dropFirst()
        } else {
            guard let last = cursor.last, last.isWhitespace || last == "." else { return false }
            rest = rawAfter
        }

        // Reject schema qualifiers ("schema.table") and names jammed against unrelated trailing tokens.
        if let first = rest.first {
            let validEnd = first.isWhitespace || first == "(" || first == ";"
                || rest.hasPrefix("--") || rest.hasPrefix("/*")
            guard validEnd else { return false }
        }

        func consumeWord(_ expected: String) -> Bool {
            let trimmed = cursor.drop(while: { $0.isWhitespace })
            guard trimmed.count != cursor.count,
                  trimmed.count >= expected.count,
                  trimmed.prefix(expected.count).lowercased() == expected else { return false }
            let afterWord = trimmed.dropFirst(expected.count)
            guard afterWord.first?.isWhitespace == true else { return false }
            cursor = afterWord
            return true
        }

        // Consume "CREATE"
        cursor = cursor.dropFirst(6)

        // Optional "OR REPLACE"
        if consumeWord("or") {
            guard consumeWord("replace") else { return false }
        }

        // Optional "TEMP" | "TEMPORARY"
        let hasTemp = consumeWord("temp") || consumeWord("temporary")

        // Required object kind: TABLE | VIEW | MATERIALIZED VIEW | VIRTUAL TABLE | FUNCTION | PROCEDURE | TRIGGER | [UNIQUE] INDEX
        let hasObjectKind: Bool
        if consumeWord("materialized") {
            guard consumeWord("view") else { return false }
            hasObjectKind = true
        } else if !hasTemp && consumeWord("virtual") {
            guard consumeWord("table") else { return false }
            hasObjectKind = true
        } else if consumeWord("unique") {
            guard consumeWord("index") else { return false }
            hasObjectKind = true
        } else {
            hasObjectKind = consumeWord("table") || consumeWord("view") || consumeWord("function")
                || consumeWord("procedure") || consumeWord("trigger") || consumeWord("index")
        }
        guard hasObjectKind else { return false }

        // Optional "IF NOT EXISTS" (reset if "if" was actually a schema qualifier like "CREATE TABLE if . users").
        let beforeIf = cursor
        if consumeWord("if") {
            if consumeWord("not") {
                guard consumeWord("exists") else { return false }
            } else {
                cursor = beforeIf
            }
        }

        // Trailing whitespace plus up to two optional schema qualifiers ("db.schema.").
        cursor = cursor.drop(while: { $0.isWhitespace })
        var qualifiers = 0
        while !cursor.isEmpty {
            guard qualifiers < 2 else { return false }
            if let open = cursor.first, let close = sqlClosingDelimiter(for: open) {
                cursor = cursor.dropFirst()
                let inner = cursor.prefix(while: { $0 != close })
                guard !inner.isEmpty, inner.count < cursor.count else { return false }
                cursor = cursor.dropFirst(inner.count + 1)
            } else {
                let ident = cursor.prefix(while: { isNameCharacter($0) })
                guard let firstChar = ident.first, firstChar.isLetter || firstChar == "_" else { return false }
                cursor = cursor.dropFirst(ident.count)
            }
            cursor = cursor.drop(while: { $0.isWhitespace })
            guard cursor.first == "." else { return false }
            cursor = cursor.dropFirst().drop(while: { $0.isWhitespace })
            qualifiers += 1
        }
        return true
    }

    private static func definitionStrength(before: String, after: String, line: String) -> Int {
        let previous = before.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
        if definers.contains(previous) { return 2 }
        if before.hasPrefix("func ("), before.hasSuffix(")") { return 2 }                     // a Go method
        if before.hasPrefix("- (") || before.hasPrefix("+ (") { return after.hasPrefix(":") || after.isEmpty
            || after.hasPrefix("{") || after.hasPrefix(";") ? 2 : 0 }                          // an Objective-C method
        // C-style: "static void name(…) {", "struct gguf_context * name(…)", not a call or an assignment.
        guard after.hasPrefix("("), !before.isEmpty, !users.contains(previous),
              !before.contains(where: { "=(,.!?".contains($0) }), !before.contains("->"),
              let last = before.last, last.isLetter || last.isNumber || "*&>_]".contains(last) else { return 0 }
        return line.trimmingCharacters(in: .whitespaces).hasSuffix(";") ? 1 : 2
    }

    /// The line (from `first`) to open at for `words`: the first line with one of them that defines something ("def
    /// retry_with_backoff"), else the first such line of code (not a comment), else the first such line. A word counts
    /// as itself or as a part of a name (the "retry" of retryWithBackoff and retry_with_backoff). Nil when none is there.
    static func firstLine(with words: [String], in text: String, first: Int) -> Int? {
        let words = words.filter { $0.count >= 2 }.map { $0.lowercased() }
        guard !words.isEmpty else { return nil }
        var firstCode: Int?, firstAny: Int?
        for (offset, line) in lines(text).enumerated() where words.contains(where: { has($0, line) }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.split(whereSeparator: \.isWhitespace).prefix(4).contains(where: { definesSomething(String($0)) }) {
                return first + offset
            }
            if firstCode == nil, !commentStarts.contains(where: trimmed.hasPrefix) { firstCode = offset }
            if firstAny == nil { firstAny = offset }
        }
        return (firstCode ?? firstAny).map { first + $0 }
    }

    /// How comments and docstrings start.
    private static let commentStarts = ["//", "#", "/*", "*", "--", "\"\"\"", "'''", "<!--", ";"]

    /// Whether `line` has `word` (lowercased) as a word or as the start of a name's part.
    private static func has(_ word: String, _ line: Substring) -> Bool {
        let lower = line.lowercased()
        var searchStart = lower.startIndex
        while let found = lower.range(of: word, range: searchStart..<lower.endIndex) {
            // A word or a name's part starts here: at the line's start, after something that isn't a letter or a
            // digit, or at a capital letter (camelCase).
            let start = line.index(line.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: found.lowerBound),
                                   limitedBy: line.endIndex) ?? line.endIndex
            if found.lowerBound == lower.startIndex
                || !lower[lower.index(before: found.lowerBound)].isLetter
                    && !lower[lower.index(before: found.lowerBound)].isNumber
                || start < line.endIndex && line[start].isUppercase {
                return true
            }
            searchStart = found.upperBound
        }
        return false
    }

    private static func lines(_ text: String) -> [Substring] {
        text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r\n" })
    }

    /// Where `name` is in `line` as a whole name (not a part of a longer one), whatever its case.
    private static func occurrences(of name: String, in line: Substring) -> [Range<Substring.Index>] {
        var found: [Range<Substring.Index>] = []
        var start = line.startIndex
        while let range = line.range(of: name, options: .caseInsensitive, range: start..<line.endIndex) {
            let clearBefore = range.lowerBound == line.startIndex || !isNameCharacter(line[line.index(before: range.lowerBound)])
            let clearAfter = range.upperBound == line.endIndex || !isNameCharacter(line[range.upperBound])
            if clearBefore, clearAfter { found.append(range) }
            start = range.upperBound
        }
        return found
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "$"
    }
}
