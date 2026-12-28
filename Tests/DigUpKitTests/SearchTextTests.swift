import Foundation
import Testing
@testable import DigUpKit

@Suite struct SearchTextTests {
    @Test func stubsHaveWordsButNoProse() {
        for stub in ["DEBUG=true", "root = true", "#separator:pipe", "id,name,value", "User-agent: *", "# Ignore logs\n*.log"] {
            #expect(SearchText.hasWords(stub), "\(stub)")
            #expect(!SearchText.hasProse(stub), "\(stub)")
        }
        #expect(SearchText.hasProse("Buy milk, eggs and bread tomorrow"))
        #expect(!SearchText.hasProse("Meeting at 3"))
        #expect(!SearchText.hasProse("12 34 56 78 90"))
    }

    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    @Test func normalizedFoldsWhatIsTypedDifferently() {
        #expect(SearchText.normalized("الْمَكْتَبَةَ") == "المكتبة")              // harakat
        #expect(SearchText.normalized("إلى الأردن") == "الى الاردن")              // alef forms
        #expect(SearchText.normalized("مـــرحبا") == "مرحبا")                      // tatweel
        #expect(SearchText.normalized("\u{FEFB}") == "\u{0644}\u{0627}")           // the lam-alef ligature → lam, alef
        #expect(SearchText.normalized("\u{FB01}le") == "file")                     // ﬁ
        #expect(SearchText.normalized("র\u{200D}্যাব") == "র্যাব")                  // zero-width joiner
        #expect(SearchText.normalized("\u{09C7}\u{09BE}") == "\u{09CB}")           // ে + া → ো
        #expect(SearchText.normalized("a\u{200B}b") == "a b")                      // zero-width space breaks words
    }

    @Test func queryWordsOfLanguagesWithEndingsArePrefixes() {
        #expect(Searcher.ftsQuery("কুমির") == "\"কুমির\"*")
        #expect(Searcher.ftsQuery("مدرسة الأطفال") == "\"مدرسة\"* OR \"الاطفال\"*")
        #expect(Searcher.ftsQuery("মা") == "\"মা\"*")   // a letter and its vowel sign: two, so it counts
        #expect(Searcher.ftsQuery("payment error") == "\"payment\" OR \"error\"")
        #expect(Searcher.kindHints("জেব্রার ভিডিওতে") == [.video])
        #expect(Searcher.kindHints("صورة حمار وحشي") == [.image])
    }

    @Test func bengaliAndArabicWordsStayWhole() throws {
        let store = try IndexStore(directory: folder)
        let id = try store.insert(Candidate(path: "/notes/trip.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1,
                             text: "সুন্দরবনে আমরা কুমিরও দেখেছি। قَالَ إِنَّ الْمَكْتَبَةَ تُغْلَقُ")
        let searcher = try Searcher(store: store, loadVectors: false)
        let bengali = try searcher.search("কুমির", queryVector: nil)
        #expect(bengali.map(\.path) == ["/notes/trip.txt"])
        #expect(bengali.first?.excerpt?.contains("«কুমিরও»") == true)   // the whole word, never a piece of it
        #expect(try searcher.search("المكتبة", queryVector: nil).map(\.path) == ["/notes/trip.txt"])
        #expect(try searcher.search("কলকাতা", queryVector: nil).isEmpty)
    }

    @Test func aWordInNoFileIsFoundAtTheStartOfLongerOnes() throws {
        let store = try IndexStore(directory: folder)
        func add(_ path: String, _ text: String, kind: FileKind = .doc, segment: SegmentKind = .chunk) throws {
            let id = try store.insert(Candidate(path: path, kind: kind, size: 1, mtime: 1, inode: UInt64(path.count),
                                                device: 1))
            try store.addSegment(file: id, kind: segment, modality: .text, loc: 1, text: text)
        }
        try add("/shots/settings.png", "Model picker: Grok4 (default)", kind: .screenshot, segment: .ocr)
        try add("/notes/wiki.txt", "Read the Grokipedia page about rivers.")
        try add("/notes/pets.txt", "The cat sleeps on the sofa.")
        try add("/notes/tags.txt", "Pick a category for each photo.")
        let searcher = try Searcher(store: store, loadVectors: false)
        // "grok" is in no file as a word. While it's typed (the last word as a prefix) and once typing stops, it finds
        // the same files.
        let typing = try searcher.search("grok", queryVector: nil, prefixLast: true)
        let stopped = try searcher.search("grok", queryVector: nil)
        #expect(Set(stopped.map(\.path)) == ["/shots/settings.png", "/notes/wiki.txt"])
        #expect(Set(typing.map(\.path)) == Set(stopped.map(\.path)))
        #expect(stopped.first { $0.path == "/shots/settings.png" }?.excerpt?.contains("«Grok4»") == true)
        // Another word with it: both count.
        #expect(try searcher.search("grok rivers", queryVector: nil).map(\.path) == ["/notes/wiki.txt", "/shots/settings.png"])
        // A word that's in a file as typed stays whole: "cat" isn't "category". So do two letters.
        #expect(try searcher.search("cat", queryVector: nil).map(\.path) == ["/notes/pets.txt"])
        #expect(try searcher.search("gr", queryVector: nil).isEmpty)
    }

    @Test func garbledPageTextIsNoticed() {
        // As PDFKit reads Bengali and Arabic pages made by Quartz/WebKit (testbed/make_lang.swift).
        let glyphOrder = "বািড় ভাড়ার চিপ ধানমি ৭ নর রােডর িতন বডরেমর াট মািসক ২৫,০০০ টাকা ভাড়ায় দওয়া হেলা। ভাড়ায়া দুই মােসর"
        let bengali = "বাড়ি ভাড়ার চুক্তিপত্র। ধানমন্ডি ৭ নম্বর রোডের তিন বেডরুমের ফ্ল্যাটটি মাসিক ২৫,০০০ টাকা ভাড়ায় দেওয়া হলো।"
        let lost = "ارتفعت ا.بيعات بنسبة خمسة عشر با.ئة في الربع الثالث. زرنا مدينة البتراء ا?ثرية في جنوب ا?ردن."
        let arabic = "ارتفعت المبيعات بنسبة خمسة عشر بالمئة في الربع الثالث. زرنا مدينة البتراء الأثرية في جنوب الأردن."
        #expect(PageTextProblem.check(glyphOrder) == .glyphOrder)
        #expect(PageTextProblem.check(bengali) == nil)
        #expect(PageTextProblem.check(lost) == .lostLetters)
        #expect(PageTextProblem.check(arabic) == nil)
        #expect(PageTextProblem.check("Revenue grew 20%. See p.4?No. Done.") == nil)
    }

    @Test func schemaOneMigratesToTheCurrentSchema() throws {
        // An index as schema 1 made it: SQLite's default tokenizer, text as extracted, screenshots' OCR with a vector,
        // its vectors named by the llama.cpp build.
        let built = "google/embeddinggemma-2@bfcd298 llama.cpp-b11461-metal text-q8_0+mmproj-q8_0"
        let db = try Database(path: folder.appendingPathComponent("index.sqlite").path)
        try db.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, kind TEXT NOT NULL,
                size INTEGER NOT NULL, mtime REAL NOT NULL, inode INTEGER NOT NULL, device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending', detail TEXT, info TEXT, indexed_at REAL);
            CREATE TABLE segments(id INTEGER PRIMARY KEY, file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                kind TEXT NOT NULL, modality TEXT NOT NULL, loc REAL, loc_end REAL, excerpt TEXT, vec BLOB);
            CREATE VIRTUAL TABLE fts USING fts5(name, body, tokenize = 'porter unicode61 remove_diacritics 2');
            INSERT INTO files VALUES(1, '/d/notes.txt', 'doc', 1, 1, 1, 1, 'done', NULL, NULL, 1);
            INSERT INTO segments VALUES(1, 1, 'chunk', 'text', 1, NULL, NULL, NULL);
            INSERT INTO fts(rowid, name, body) VALUES(1, '', 'قَالَ إِنَّ الْمَكْتَبَةَ تُغْلَقُ');
            INSERT INTO files VALUES(2, '/d/rent.pdf', 'pdf', 1, 1, 2, 1, 'done', NULL, NULL, 1);
            INSERT INTO segments VALUES(2, 2, 'page', 'text', 1, NULL, NULL, NULL);
            INSERT INTO fts(rowid, name, body) VALUES(2, '', 'বািড় ভাড়ার চিপ ধানমি ৭ নর রােডর িতন বডরেমর াট মািসক ২৫,০০০ টাকা ভাড়ায় দওয়া হেলা।');
            INSERT INTO files VALUES(3, '/d/shot.png', 'screenshot', 1, 1, 3, 1, 'done', NULL, NULL, 1);
            INSERT INTO segments VALUES(3, 3, 'ocr', 'text', NULL, NULL, 'Booking K7Q2LM', zeroblob(1536));
            INSERT INTO fts(rowid, name, body) VALUES(3, '', 'Booking K7Q2LM');
            INSERT INTO meta VALUES('fingerprint', '\(built) | photo140 shot280 page280 frame70/3.0s audio30.0/25.0s');
            INSERT INTO meta VALUES('vector_source', '\(built)');
            PRAGMA user_version = 1;
            """)
        let store = try IndexStore(directory: folder)
        var version: Int64 = 0
        try store.db.query("PRAGMA user_version") { version = $0.int(0) }
        #expect(version == IndexStore.schemaVersion)
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(try searcher.search("المكتبة", queryVector: nil).map(\.path) == ["/d/notes.txt"])
        #expect(try store.pending(limit: nil).map(\.path) == ["/d/rent.pdf"])   // to be read again, as a picture
        // Schema 3: the screenshot's words are for keyword search only.
        var vectors = -1
        try store.db.query("SELECT COUNT(vec) FROM segments WHERE kind = 'ocr'") { vectors = Int($0.int(0)) }
        #expect(vectors == 0)
        #expect(try searcher.search("K7Q2LM", queryVector: nil).map(\.path) == ["/d/shot.png"])
        // Schema 4: the vectors are named by their version, not by the llama.cpp build that made them.
        let named = "google/embeddinggemma-2@bfcd298 llama.cpp-vectors1 text-q8_0+mmproj-q8_0"
        #expect(try store.meta("vector_source") == named)
        #expect(try store.meta("fingerprint")?.hasPrefix(named + " | ") == true)
        // Schema 5 (long files finished later, `LongFilesTests`) leaves short ones as they were.
        #expect(try store.unfinishedCount() == (0, 0))
    }

    @Test func landmarkFindsThePageInPreview() {
        let pages = ["Quarterly business review\nRevenue grew in Japan and Europe.",
                     "Hiking trip to Mount Fuji\nWe took the Yoshida trail from the fifth station in Japan."]
        // A word that's on that page, preferring one that isn't on an earlier page…
        #expect(Landmark.find(page: 2, texts: pages, words: ["japan", "Yoshida"]) == "Yoshida")
        // …else any that is.
        #expect(Landmark.find(page: 2, texts: pages, words: ["japan", "bread"]) == "Japan")
        #expect(Landmark.find(page: 2, texts: pages, words: ["bread"]) == nil)
        #expect(Landmark.find(page: 1, texts: pages, words: ["japan"]) == nil)   // opens there anyway
        // Spelled as the page spells it; a word a garbled text layer lost isn't offered.
        let arabic = ["التقرير الربعي", "رحلة إلى البتراء\nزرنا مدينة البتراء الأثرية في جنوب الأردن"]
        #expect(Landmark.find(page: 2, texts: arabic, words: ["الاردن"]) == "الأردن")
        let garbled = ["التقرير الربعي", "زرنا مدينة البتراء ا?ثرية في جنوب ا?ردن"]
        #expect(Landmark.find(page: 2, texts: garbled, words: ["الاردن"]) == nil)
    }

    @Test func matchesAreFoundAsKeywordSearchFindsThemButShownAsWritten() {
        let arabic = "زرنا مدينة البتراء الأثرية في جنوب الأردن."
        let found = SearchText.matches(of: "الاردن", in: arabic).map { String(arabic[$0]) }
        #expect(found == ["الأردن"])                                     // the hamza is kept: it's how it's written
        let voweled = "إِنَّ الْمَكْتَبَةَ تُغْلَقُ"
        #expect(SearchText.matches(of: "المكتبة", in: voweled).map { String(voweled[$0]) } == ["الْمَكْتَبَةَ"])
        let bengali = "একটি বড় কুমিরের ছবি"
        #expect(SearchText.matches(of: "কুমির", in: bengali).map { String(bengali[$0]) } == ["কুমিরের"])   // never "কুমি"
        let english = "Sunday trip: day two"
        #expect(SearchText.matches(of: "day", in: english).map { String(english[$0]) } == ["day"])   // not in "Sunday"
        let turkish = String(repeating: "İ", count: 60) + " son kelime"
        #expect(SearchText.matches(of: "kelime", in: turkish).map { String(turkish[$0]) } == ["kelime"])
    }

    @Test func snippetsQuoteTheTextAsWritten() {
        let text = "قَالَ مُحَمَّدٌ إِنَّ الْمَكْتَبَةَ الْعَامَّةَ تُغْلَقُ فِي السَّاعَةِ الثَّامِنَةِ مَسَاءً يَوْمَ الْخَمِيسِ"
        let snippet = SearchText.snippet(text, terms: ["المكتبة"])
        #expect(snippet?.contains("«الْمَكْتَبَةَ»") == true)
        #expect(SearchText.snippet(text, terms: ["كلمة"]) == nil)
    }

    @Test func realArabicAbbreviationsAreNotLostLetters() {
        #expect(PageTextProblem.check("أ.د.محمد علي، أستاذ في الجامعة. د.خالد و د.سارة من شركة ذ.م.م للتجارة") == nil)
        let bullets = String(repeating: "\u{F0B7} Item one of the slide\n", count: 6)
        #expect(PageTextProblem.check(bullets) == nil)
    }

    @Test func combiningMarkOnlyQueriesDoNotHangOrMatchAll() throws {
        let marks = "\u{0301}\u{0301}\u{0302}"
        #expect(Searcher.terms(marks).isEmpty)
        #expect(SearchText.matches(of: marks, in: "café naïve résumé").isEmpty)
        #expect(SearchText.snippet("قَالَ الْمَكْتَبَةَ", terms: [marks]) == nil)

        let dir = folder.appendingPathComponent("marks-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let id = try store.insert(Candidate(path: "/notes/arabic.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1, text: "قَالَ الْمَكْتَبَةَ تُغْلَقُ")
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(try searcher.search(marks, queryVector: nil, prefixLast: true).isEmpty)
        #expect(try searcher.search(marks, queryVector: nil, prefixLast: false).isEmpty)
    }

    @Test func nonFiniteVectorsDoNotPoisonMeaningOrSearch() throws {
        let valid = FakeEmbedder.vector(for: "valid")
        var withNaN = valid
        withNaN[0] = .nan
        var withOverflow = valid
        withOverflow[0] = 70_000   // overflows Float16 to +Inf
        #expect(Vectors.isValid(valid))
        #expect(!Vectors.isValid(withNaN))
        #expect(!Vectors.isValid(withOverflow))
        #expect(!Vectors.isValid([]))

        // Meaning normalization isolates NaN/+Inf rows instead of poisoning every row's z-score.
        var scores: [Float] = (0..<30).map { 0.60 + Float($0 % 5) * 0.01 }
        scores[0] = .nan
        scores[1] = .infinity
        scores[29] = 0.95
        let modalities = Array(repeating: Modality.text, count: scores.count)
        let z = Searcher.meaning(scores, modalities)
        #expect(z[0] == -.infinity && z[1] == -.infinity)
        #expect(z[29].isFinite && z[29] > 2.0)
        for row in 2..<scores.count { #expect(z[row].isFinite) }

        // Fallback when zero rows have setsScale == true does not inflate raw cosines 50×.
        let allFalse = Array(repeating: false, count: 10)
        let uniform = Array(repeating: Float(0.75), count: 10)
        let zFallback = Searcher.meaning(uniform, Array(repeating: .text, count: 10), setsScale: allFalse)
        #expect(zFallback.allSatisfy { abs($0) < 1e-6 })

        // Search with NaN or empty query vector skips meaning without loading vectors or throwing.
        let dir = folder.appendingPathComponent("nan-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let id = try store.insert(Candidate(path: "/notes/a.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1, text: "hello world", vector: valid)
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(try searcher.search("", queryVector: withNaN).isEmpty)
        #expect(!searcher.vectorsLoaded)
        #expect(try searcher.search("", queryVector: []).isEmpty)
        #expect(!searcher.vectorsLoaded)
    }

    @Test func unspacedCJKAndThaiCountAsProse() {
        #expect(SearchText.hasProse("今日は東京で美味しいラーメンを食べました"))
        #expect(SearchText.hasProse("今天我们去了北京参观故宫和长城非常开心"))
        #expect(SearchText.hasProse("วันนี้ไปเที่ยวกรุงเทพมหานครกับเพื่อนสนิท"))
        // Very short CJK stubs still stay keyword-only.
        #expect(!SearchText.hasProse("こんにちは"))
        #expect(!SearchText.hasProse("会議メモ"))
    }

    @Test func snippetHandlesSmallWordWindowAndRepeatedWhitespace() {
        let text = "one two target   \n\n\n   three four five six"
        let small = SearchText.snippet(text, terms: ["target"], words: 2)
        #expect(small?.contains("«target»") == true)
        let spaced = SearchText.snippet(text, terms: ["target"], words: 6)
        #expect(spaced?.contains("«target»") == true)
        #expect(spaced?.contains("three") == true)
        #expect(spaced?.contains("four") == true)
    }

    @Test func reloadFilesAndQueryVectorSourcePreventStaleMismatch() throws {
        let dir = folder.appendingPathComponent("reload-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(searcher.vectorSource == nil)

        try store.setMeta("vector_source", "model-v1")
        let id = try store.insert(Candidate(path: "/p/shot.png", kind: .screenshot, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .ocr, modality: .text, text: "Invoice QX99123")
        try store.addSegment(file: id, kind: .image, modality: .image, vector: FakeEmbedder.vector(for: "shot"))

        try searcher.reloadFiles()
        #expect(!searcher.vectorsLoaded)
        #expect(searcher.vectorSource == "model-v1")
        // Keyword search with kind filter finds newly added file without loading vectors.
        let kw = try searcher.search("QX99123", queryVector: nil, kinds: [.screenshot])
        #expect(kw.map(\.path) == ["/p/shot.png"])
        #expect(!searcher.vectorsLoaded)

        // Mismatched queryVectorSource does not mix vector spaces or load vectors.
        let mismatched = try searcher.search("", queryVector: FakeEmbedder.vector(for: "shot"),
                                             queryVectorSource: "model-v2")
        #expect(mismatched.isEmpty)
        #expect(!searcher.vectorsLoaded)
    }

    @Test func ghostAndRequeuedFilesAreFilteredOutOfSearchHits() throws {
        let dir = folder.appendingPathComponent("ghost-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let target = FakeEmbedder.vector(for: "target")
        // Build enough background vectors so `target` exceeds zGate.
        for idx in 0..<25 {
            let id = try store.insert(Candidate(path: "/bg/\(idx).png", kind: .image, size: 1, mtime: 1,
                                                inode: UInt64(idx + 1), device: 1))
            try store.addSegment(file: id, kind: .image, modality: .image, vector: FakeEmbedder.vector(for: "bg-\(idx)"))
        }
        let deletedID = try store.insert(Candidate(path: "/gone.png", kind: .image, size: 1, mtime: 1, inode: 100, device: 1))
        try store.addSegment(file: deletedID, kind: .image, modality: .image, vector: target)
        let requeuedID = try store.insert(Candidate(path: "/edited.png", kind: .image, size: 1, mtime: 1, inode: 101, device: 1))
        try store.addSegment(file: requeuedID, kind: .image, modality: .image, vector: target)
        let liveID = try store.insert(Candidate(path: "/live.png", kind: .image, size: 1, mtime: 1, inode: 102, device: 1))
        try store.addSegment(file: liveID, kind: .image, modality: .image, vector: target)

        let searcher = try Searcher(store: store, loadVectors: true)
        // Mutate DB behind the loaded vector cache: delete one file, requeue another (dropping its segments).
        try store.delete(deletedID)
        try store.requeue(requeuedID, as: Candidate(path: "/edited.png", kind: .image, size: 2, mtime: 2, inode: 101, device: 1))

        let hits = try searcher.search("", queryVector: target, limit: 1)
        #expect(hits.map(\.path) == ["/live.png"])
        #expect(hits.first?.segment == .image)
    }

    @Test func kindsFilterIsPushedIntoSQLBeforeFTSLimit() throws {
        let dir = folder.appendingPathComponent("kinds-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        try store.db.transaction {
            let docID = try store.insert(Candidate(path: "/huge.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
            for idx in 1...1050 {
                try store.addSegment(file: docID, kind: .chunk, modality: .text, loc: Double(idx),
                                     text: "commonword commonword section \(idx)")
            }
            let audioID = try store.insert(Candidate(path: "/clip.mp3", kind: .audio, size: 1, mtime: 1, inode: 2, device: 1))
            try store.addSegment(file: audioID, kind: .audio, modality: .audio, loc: 0, text: "commonword")
        }
        let searcher = try Searcher(store: store, loadVectors: false)
        let hits = try searcher.search("commonword", queryVector: nil, kinds: [.audio])
        #expect(hits.map(\.path) == ["/clip.mp3"])
    }

    @Test func codeSearchKeepsMediaWordsSupportsPrefixAndSkipsCellFocus() throws {
        let dir = folder.appendingPathComponent("code-search-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir, file: IndexStore.codeFile)
        let swiftID = try store.insert(Candidate(path: "/repo/PDFViewer.swift", kind: .code, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: swiftID, kind: .lines, modality: .text, loc: 1, locEnd: 5,
                             text: "// render pdf image\nfunc renderPDFImage() {\n    refreshAccessToken()\n    retry_with_backoff()\n}")
        let nbID = try store.insert(Candidate(path: "/repo/explore.ipynb", kind: .code, size: 1, mtime: 1, inode: 2, device: 1))
        try store.addSegment(file: nbID, kind: .cells, modality: .text, loc: 3, locEnd: 4,
                             text: "x = 1\nrefreshAccessToken()")

        let searcher = try Searcher(store: store, loadVectors: false)
        // Media words like "pdf" and "image" are NOT dropped in code search.
        #expect(Searcher.terms("pdf image file", isCode: true) == ["pdf", "image", "file"])
        #expect(try searcher.search("pdf", queryVector: nil).map(\.path) == ["/repo/PDFViewer.swift"])

        // Live typing prefix on camelCase and snake_case identifiers works.
        #expect(try searcher.search("refreshA", queryVector: nil, prefixLast: true).contains { $0.path == "/repo/PDFViewer.swift" })
        #expect(try searcher.search("retry_with_b", queryVector: nil, prefixLast: false).map(\.path) == ["/repo/PDFViewer.swift"])

        // Notebook `.cells` hit never gets a line-offset focus added to its cell number.
        let nbHit = try searcher.search("refreshAccessToken", queryVector: nil).first { $0.path == "/repo/explore.ipynb" }
        #expect(nbHit?.segment == .cells)
        #expect(nbHit?.focus == nil)
    }

    @Test func exactHalfCoverageDoesNotDropFromFloatDrift() throws {
        let dir = folder.appendingPathComponent("cov-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let id = try store.insert(Candidate(path: "/notes/half.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
        // 6 of 12 terms present: 6 * (1.0 / 12.0) drifted to 0.49999999999999994 < 0.5 with floating addition.
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1,
                             text: "alpha bravo charlie delta echo foxtrot")
        let searcher = try Searcher(store: store, loadVectors: false)
        let query = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima"
        #expect(try searcher.search(query, queryVector: nil).map(\.path) == ["/notes/half.txt"])
    }

    @Test func unspacedCJKSnippetCentersAroundLateMatchAndRespectsBackwardWordCount() {
        // Match past character 400 in an unspaced Japanese chunk must remain centered and highlighted (not truncated).
        let prefix = String(repeating: "あ", count: 500)
        let suffix = String(repeating: "い", count: 500)
        let longCJK = prefix + "東京タワー" + suffix
        let snippet = SearchText.snippet(longCJK, terms: ["東京"])
        #expect(snippet != nil)
        #expect(snippet?.contains("«東京»") == true)
        #expect((snippet?.count ?? 9999) <= 400)

        // Backwards word count off-by-one fix: words=3 allows 1 preceding word (`beforeLimit = 1`).
        let spaced = "alpha beta gamma target delta epsilon"
        let small = SearchText.snippet(spaced, terms: ["target"], words: 3)
        #expect(small?.contains("gamma «target»") == true)
        #expect(small?.contains("alpha") == false)
    }

    @Test func prefixTermsHighlightEvenWhenOriginalDiffersFromNormalized() throws {
        // Non-breaking space or ligature forces `fts.original != nil`; auto-prefix `"grok"` -> `"Grok4"` must still highlight.
        let text = "Model\u{00A0}picker: Grok4 (ﬁnal default)"
        let snippet = SearchText.snippet(text, terms: ["grok"], prefixTerms: ["grok"])
        #expect(snippet?.contains("«Grok4»") == true)

        let dir = folder.appendingPathComponent("orig-prefix-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let id = try store.insert(Candidate(path: "/notes/ligature.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1, text: text)
        let searcher = try Searcher(store: store, loadVectors: false)
        let hits = try searcher.search("grok", queryVector: nil)
        #expect(hits.map(\.path) == ["/notes/ligature.txt"])
        #expect(hits.first?.excerpt?.contains("«Grok4»") == true)
    }

    @Test func singleScalarCJKTermsAndMediaStopwordsWork() throws {
        #expect(Searcher.terms("猫") == ["猫"])
        #expect(Searcher.terms("budget pdfs audio") == ["budget"])
        #expect(Searcher.terms("budget pdfs audio", isCode: true) == ["budget", "pdfs", "audio"])

        let dir = folder.appendingPathComponent("cjk1-\(UUID().uuidString)")
        let store = try IndexStore(directory: dir)
        let id = try store.insert(Candidate(path: "/photos/猫.jpg", kind: .image, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .image, modality: .image)
        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(try searcher.search("猫", queryVector: nil).map(\.path) == ["/photos/猫.jpg"])
    }

    @Test func schemaFiveMigratesToSixPreservingVectorsAndEnablingExtraSearch() throws {
        let dir = folder.appendingPathComponent("v5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try Database(path: dir.appendingPathComponent(IndexStore.mainFile).path)
        var rawVec = [Float](repeating: 0, count: Vectors.dimension)
        rawVec[0] = 0.8
        rawVec[1] = 0.6
        let origBlob = Vectors.half(rawVec)
        let fingerprint = "google/embeddinggemma-2@bfcd298 llama.cpp-vectors1 text-q8_0+mmproj-q8_0 | photo140"

        try db.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, kind TEXT NOT NULL,
                size INTEGER NOT NULL, mtime REAL NOT NULL, inode INTEGER NOT NULL, device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending', detail TEXT, info TEXT, indexed_at REAL);
            CREATE TABLE segments(id INTEGER PRIMARY KEY, file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                kind TEXT NOT NULL, modality TEXT NOT NULL, loc REAL, loc_end REAL, excerpt TEXT, vec BLOB);
            CREATE VIRTUAL TABLE fts USING fts5(name, body, original UNINDEXED, tokenize = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'");
            INSERT INTO meta VALUES('fingerprint', '\(fingerprint)');
            INSERT INTO files VALUES(1, '/v5/billing.txt', 'doc', 100, 1, 1, 1, 'done', NULL, NULL, 1);
            INSERT INTO files VALUES(2, '/v5/library.txt', 'doc', 100, 1, 2, 1, 'done', NULL, NULL, 1);
            INSERT INTO files VALUES(3, '/v5/tokyo.txt', 'doc', 100, 1, 3, 1, 'done', NULL, NULL, 1);
            """)
        try db.run("INSERT INTO segments VALUES(1, 1, 'chunk', 'text', 1, NULL, NULL, ?)", [.blob(origBlob)])
        try db.run("INSERT INTO fts(rowid, name, body, original) VALUES(1, '', 'PaymentDeclined for order Q3Report', NULL)")
        try db.run("INSERT INTO segments VALUES(2, 2, 'chunk', 'text', 1, NULL, NULL, NULL)")
        try db.run("INSERT INTO fts(rowid, name, body, original) VALUES(2, '', 'قال ان المكتبة تغلق', 'قَالَ إِنَّ الْمَكْتَبَةَ تُغْلَقُ')")
        try db.run("INSERT INTO segments VALUES(3, 3, 'chunk', 'text', 1, NULL, NULL, NULL)")
        try db.run("INSERT INTO fts(rowid, name, body, original) VALUES(3, '', '今日は東京タワーに行きました', NULL)")
        try db.execute("PRAGMA user_version = 5;")

        let store = try IndexStore(directory: dir)
        var version: Int64 = 0
        try store.db.query("PRAGMA user_version") { version = $0.int(0) }
        #expect(version == IndexStore.schemaVersion)
        #expect(try store.meta("fingerprint") == fingerprint)

        var migratedBlob: Data?
        try store.db.query("SELECT vec FROM segments WHERE id = 1") { migratedBlob = $0.blob(0) }
        #expect(migratedBlob == origBlob)

        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(try searcher.search("payment declined", queryVector: nil).map(\.path) == ["/v5/billing.txt"])
        #expect(try searcher.search("q3 report", queryVector: nil).map(\.path) == ["/v5/billing.txt"])
        let arHits = try searcher.search("مكتبه", queryVector: nil)
        #expect(arHits.map(\.path) == ["/v5/library.txt"])
        #expect(arHits.first?.excerpt?.contains("«الْمَكْتَبَةَ»") == true)
        #expect(try searcher.search("東京タワー", queryVector: nil).map(\.path) == ["/v5/tokyo.txt"])
    }

    @Test func ftsExtraArabicVariantsAndUnspacedBigrams() {
        let extra = SearchText.ftsExtra(for: "PaymentDeclined PDFViewer Q3Report Grok4", isCode: true)
        let tokens = Set(extra.split(separator: " ").map(String.init))
        #expect(tokens.contains("payment"))
        #expect(tokens.contains("declined"))
        #expect(tokens.contains("pdf"))
        #expect(tokens.contains("viewer"))
        #expect(tokens.contains("q3"))
        #expect(tokens.contains("report"))
        #expect(tokens.contains("grok"))
        #expect(tokens.contains("4"))

        // Hash/base64-like tokens with too many alternating humps are skipped.
        #expect(SearchText.ftsExtra(for: "A1B2C3D4E5F6G7H8I9J0K1L2M3N4").isEmpty)

        let nameExtra = SearchText.ftsNameExtra(name: "Q3Report.pdf", folder: "ClientBilling")
        let nameTokens = Set(nameExtra.split(separator: " ").map(String.init))
        #expect(nameTokens.contains("q3"))
        #expect(nameTokens.contains("report"))
        #expect(nameTokens.contains("client"))
        #expect(nameTokens.contains("billing"))

        // Punctuation `・` splits unspaced runs while prolonged sound mark `ー` stays inside.
        #expect(SearchText.unspacedBigrams("ラーメン・餃子") == ["ラー", "ーメ", "メン", "餃子"])
        #expect(SearchText.unspacedBigrams("東京タワー") == ["東京", "京タ", "タワ", "ワー"])
        // Thai combining marks stay attached to their base Character.
        let thaiBigrams = SearchText.unspacedBigrams("เที่ยว")
        #expect(thaiBigrams.count == 3)
        let allTwoCharBigrams = thaiBigrams.allSatisfy { $0.count == 2 }
        #expect(allTwoCharBigrams)

        // Arabic bidirectional variants and protected stopwords.
        let bare = Set(SearchText.arabicQueryVariants("مكتبة"))
        #expect(bare.contains("مكتبة"))
        #expect(bare.contains("مكتبه"))
        let withAl = Set(SearchText.arabicQueryVariants("المكتبة"))
        #expect(withAl.contains("المكتبة"))
        #expect(withAl.contains("المكتبه"))
        #expect(withAl.contains("مكتبة"))
        #expect(withAl.contains("مكتبه"))
        #expect(SearchText.arabicQueryVariants("الذي") == ["الذي"])
        #expect(SearchText.arabicQueryVariants("الله") == ["الله"])
        #expect(Set(SearchText.arabicQueryVariants("مستشفى")).contains("مستشفي"))
    }

    @Test func snippetRelaxedFallbackHandlesSubwordsArabicAndUnspacedSafely() {
        #expect(SearchText.snippet("Customer saw PaymentDeclined at checkout", terms: ["payment"], relaxedFallback: false) == nil)
        #expect(SearchText.snippet("Customer saw PaymentDeclined at checkout", terms: ["payment"], relaxedFallback: true)?.contains("«Payment»Declined") == true)
        #expect(SearchText.snippet("Customer saw PaymentDeclined at checkout", terms: ["payment"], prefixTerms: ["payment"], relaxedFallback: true)?.contains("«PaymentDeclined»") == true)
        #expect(SearchText.snippet("Customer saw PaymentDeclined at checkout", terms: ["declined"], relaxedFallback: true)?.contains("Payment«Declined»") == true)
        #expect(SearchText.snippet("Open PDFViewer now", terms: ["pdf"], relaxedFallback: true)?.contains("«PDF»Viewer") == true)
        #expect(SearchText.snippet("Open Q3Report now", terms: ["q3"], relaxedFallback: true)?.contains("«Q3»Report") == true)
        #expect(SearchText.snippet("Model Grok4 active", terms: ["grok"], relaxedFallback: true)?.contains("«Grok»4") == true)
        #expect(SearchText.snippet("إِنَّ الْمَكْتَبَةَ تُغْلَقُ", terms: ["مكتبه"], relaxedFallback: true)?.contains("«الْمَكْتَبَةَ»") == true)
        #expect(SearchText.snippet("今日は東京タワーです", terms: ["東京タワー"], relaxedFallback: true)?.contains("«東京タワー»") == true)
        #expect(SearchText.snippet("วันนี้ไปเที่ยวกรุงเทพ", terms: ["เที่ยว"], relaxedFallback: true)?.contains("«เที่ยว»") == true)
        // Never matches mid-lowercase word even when `relaxedFallback` is enabled.
        #expect(SearchText.snippet("Sunday trip planned", terms: ["day"], relaxedFallback: true) == nil)
    }
}
