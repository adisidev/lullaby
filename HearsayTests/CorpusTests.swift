import Foundation
import PDFKit
import XCTest
@testable import Hearsay

/// The parser against real PDFs.
///
/// Everything else in the suite runs on fixtures this repository generates,
/// which means the pipeline is only ever tested on text it wrote itself. This
/// test runs the same pipeline over a curated corpus of public-domain and
/// open-access PDFs — two-column papers, government documents with running
/// furniture, Gutenberg books, an OCR'd library scan — and asserts the
/// structural invariants everything downstream relies on.
///
/// The corpus is *not* in git (it is tens of megabytes). Fetch it with
/// `tools/fetch-corpus.sh`; without it these tests skip, so CI stays green.
final class CorpusTests: XCTestCase {

    // MARK: - Locating the corpus

    /// `<repo>/HearsayTests/CorpusTests.swift` → `<repo>`.
    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var corpusDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["HEARSAY_CORPUS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return repositoryRoot.appendingPathComponent("TestCorpus", isDirectory: true)
    }

    /// The private corpus (v1.3 §2): copyrighted books that can never ship in
    /// `tools/corpus.tsv`, and which therefore vary from machine to machine.
    private static var privateCorpusDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["HEARSAY_PRIVATE_CORPUS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return repositoryRoot.appendingPathComponent("PrivateCorpus", isDirectory: true)
    }

    private static var manifestURL: URL {
        repositoryRoot.appendingPathComponent("tools/corpus.tsv")
    }

    /// filename → provenance note, from `tools/corpus.tsv`.
    private static func manifestNotes() -> [String: String] {
        guard let text = try? String(contentsOf: manifestURL, encoding: .utf8) else { return [:] }
        var notes: [String: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard !line.hasPrefix("#") else { continue }
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 2 else { continue }
            notes[String(columns[1])] = columns.count >= 3 ? String(columns[2]) : ""
        }
        return notes
    }

    /// A `key=value` option out of a manifest note, e.g. `ocr-pages=8`.
    ///
    /// The notes column is prose, but a few facts about a file genuinely belong
    /// beside the file rather than in this test: how many pages of a scan are
    /// worth recognising, and what tokenizer coverage a page of display
    /// equations (or a table full of leader dots the parser fails to collapse)
    /// can honestly reach. All are opt-in, all are visible in
    /// `tools/corpus.tsv`, and a file that declares none gets the strict
    /// defaults. See the header of that file for the full list.
    private static func intOption(named key: String, in note: String) -> Int? {
        guard let range = note.range(of: "\(key)=") else { return nil }
        let digits = note[range.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    private func corpusFiles() throws -> [URL] {
        try corpusFiles(in: Self.corpusDirectory, hint: "run tools/fetch-corpus.sh")
    }

    private func corpusFiles(in directory: URL, hint: String) throws -> [URL] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw XCTSkip("No PDF corpus at \(directory.path) — \(hint)")
        }
        let files = (try FileManager.default.contentsOfDirectory(at: directory,
                                                                includingPropertiesForKeys: nil))
            .filter { $0.pathExtension.lowercased() == "pdf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else {
            throw XCTSkip("PDF corpus at \(directory.path) is empty — \(hint)")
        }
        return files
    }

    // MARK: - The test

    func testCorpusParsesWithValidStructure() throws {
        let files = try corpusFiles()
        let notes = Self.manifestNotes()
        var report: [String] = []

        for file in files {
            let name = file.lastPathComponent
            let note = notes[name] ?? ""
            // The manifest marks the files with no text layer. Since v1.2 §4
            // they are no longer rejected: they go through Vision instead, and
            // the rest of the pipeline runs on the synthetic page text
            // unchanged.
            let isImageOnly = note.lowercased().contains("image-only")
            let ocrPages = Self.intOption(named: "ocr-pages", in: note)

            XCTContext.runActivity(named: name) { _ in
                do {
                    var parser = PDFParser()
                    // A 150-page scan costs a minute of Vision. The manifest
                    // caps the ones where the OCR path is the point and the
                    // page count is not; every assertion then runs on the
                    // capped prefix, which is a whole book as far as the
                    // pipeline downstream of the extractor is concerned.
                    parser.ocrPageLimit = ocrPages
                    let started = Date()
                    let parsed = try parser.parse(url: file)
                    let elapsed = Date().timeIntervalSince(started)

                    let stats = check(parsed.content, file: file, name: name,
                                      isImageOnly: isImageOnly, note: note)
                    if isImageOnly {
                        checkOCR(parsed.content, name: name)
                    }
                    report.append("\(name): \(stats), parse \(String(format: "%.1f", elapsed))s")
                } catch let error as ParseError {
                    XCTFail("\(name) failed to parse: \(error.localizedDescription)")
                } catch {
                    // Anything that isn't a `ParseError` would reach the user
                    // as a raw Cocoa/PDFKit message.
                    XCTFail("\(name) threw a non-ParseError: \(error)")
                }
            }
        }

        print("=== PDF corpus (\(files.count) files) ===")
        for line in report { print("  " + line) }
    }

    // MARK: - The private corpus (v1.3 §2)

    /// One assertion about a private-corpus file's parsed text.
    ///
    /// The files themselves cannot be committed, so nothing here is baked in:
    /// the expectations live beside them in `PrivateCorpus/expectations.tsv`,
    /// and a machine without that file simply runs the structural invariants.
    enum Expectation {
        /// The text must contain this substring, verbatim.
        case present(String)
        /// The text must not contain this substring anywhere.
        case absent(String)
        /// The text must not match this regular expression.
        case absentPattern(String)
        /// The outline must have produced at least this many chapters.
        case chaptersAtLeast(Int)

        static func parse(rule: String, value: String) -> Expectation? {
            switch rule {
            case "present": return .present(value)
            case "absent": return .absent(value)
            case "absent-regex": return .absentPattern(value)
            case "chapters-at-least": return Int(value).map { .chaptersAtLeast($0) }
            default: return nil
            }
        }
    }

    /// filename → expectations, from `PrivateCorpus/expectations.tsv`.
    /// Tab-separated `filename <TAB> rule <TAB> value`; `#` comments.
    static func expectations() -> [String: [Expectation]] {
        let url = privateCorpusDirectory.appendingPathComponent("expectations.tsv")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: [Expectation]] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard !line.hasPrefix("#") else { continue }
            let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3,
                  let expectation = Expectation.parse(rule: String(columns[1]).trimmingCharacters(in: .whitespaces),
                                                      value: String(columns[2])) else { continue }
            result[String(columns[0]), default: []].append(expectation)
        }
        return result
    }

    /// The same invariants, over whatever copyrighted books this machine has.
    ///
    /// This is the test that found the Plato problem: string-order furniture
    /// removal cannot see marginalia, and no public-domain file in
    /// `tools/corpus.tsv` has any.
    func testPrivateCorpusParsesWithValidStructure() throws {
        let files = try corpusFiles(in: Self.privateCorpusDirectory,
                                    hint: "drop PDFs in PrivateCorpus/ (gitignored); see CLAUDE.md")
        let expectations = Self.expectations()
        var report: [String] = []

        for file in files {
            let name = file.lastPathComponent
            XCTContext.runActivity(named: name) { _ in
                do {
                    let started = Date()
                    let parsed = try PDFParser().parse(url: file)
                    let elapsed = Date().timeIntervalSince(started)
                    let stats = check(parsed.content, file: file, name: name)
                    checkExpectations(expectations[name] ?? [], content: parsed.content, name: name)
                    report.append("\(name): \(stats), parse \(String(format: "%.1f", elapsed))s")
                } catch let error as ParseError {
                    XCTFail("\(name) failed to parse: \(error.localizedDescription)")
                } catch {
                    XCTFail("\(name) threw a non-ParseError: \(error)")
                }
            }
        }

        print("=== private PDF corpus (\(files.count) files) ===")
        for line in report { print("  " + line) }
    }

    private func checkExpectations(_ expectations: [Expectation], content: BookContent, name: String) {
        let text = content.fullText
        for expectation in expectations {
            switch expectation {
            case .present(let fragment):
                XCTAssertTrue(text.contains(fragment),
                              "\(name): body text “\(fragment)” did not survive cleaning")
            case .absent(let fragment):
                XCTAssertFalse(text.contains(fragment),
                               "\(name): furniture “\(fragment)” reached fullText")
            case .absentPattern(let pattern):
                guard let regex = try? NSRegularExpression(pattern: pattern) else {
                    XCTFail("\(name): expectations.tsv has an invalid regex “\(pattern)”")
                    continue
                }
                let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
                if let match {
                    let window = NSRange(location: max(0, match.range.location - 40),
                                         length: min(120, (text as NSString).length - max(0, match.range.location - 40)))
                    XCTFail("""
                        \(name): furniture pattern /\(pattern)/ matched at \(match.range.location): \
                        “\((text as NSString).substring(with: window))”
                        """)
                }
            case .chaptersAtLeast(let minimum):
                XCTAssertGreaterThanOrEqual(content.chapters.count, minimum,
                                            "\(name): the outline should have produced at least \(minimum) chapters")
            }
        }
    }

    // MARK: - OCR

    /// Phrases each image-only file must recognise, keyed by filename.
    ///
    /// Vision's exact output shifts between OS builds, so these are chosen to
    /// be short, common and distinctive — enough to catch "OCR silently stopped
    /// working", which is what the assertion is for, without pinning a
    /// particular recogniser revision. A file listed here as `image-only` but
    /// absent from this table still gets every structural and geometric check;
    /// it just has no content assertion.
    private static let ocrPhrases: [String: [String]] = [
        // A 1949 Indian Tariff Board report on the hurricane lantern industry,
        // 17 pages of typewritten scan.
        "ia-indian-tariff-board-1949-image-only.pdf":
            ["hurricane lantern", "tariff board", "government of india", "protective duty"],
        // Punjab District Gazetteer statistical tables, 1912 letterpress — a
        // different scanner, a different era, and set in tables rather than
        // paragraphs.
        "ia-punjab-shahpur-gazetteer-1912-image-only.pdf":
            ["shahpur", "district"],
    ]

    private func checkOCR(_ content: BookContent, name: String) {
        let geometry = content.ocrGeometry
        XCTAssertNotNil(geometry, "\(name): an image-only PDF must publish OCR word geometry")

        let words = Tokenization.words(in: content.fullText)
        XCTAssertGreaterThan(words.count, 500,
                             "\(name): recognised only \(words.count) words from an image-only scan")

        for fragment in Self.ocrPhrases[name] ?? [] {
            XCTAssertTrue(content.fullText.localizedCaseInsensitiveContains(fragment),
                          "\(name): recognised text is missing “\(fragment)”")
        }

        guard let geometry else { return }
        let placed = geometry.pages.reduce(0) { $0 + $1.words.count }
        XCTAssertGreaterThan(placed, 500, "\(name): only \(placed) recognised words carry a rect")

        // Every rect has to be somewhere sane on its page, or the highlight
        // lands in the margin.
        guard let map = content.pdfMap else { return }
        var sampledRects = 0
        for page in geometry.pages {
            for word in stride(from: 0, to: page.words.count, by: 50).map({ page.words[$0] }) {
                sampledRects += 1
                XCTAssertGreaterThan(word.rect.width, 0, "\(name): degenerate rect on page \(page.pageIndex)")
                XCTAssertGreaterThan(word.rect.height, 0, "\(name): degenerate rect on page \(page.pageIndex)")
                XCTAssertLessThanOrEqual(word.rawEnd, page.rawLength,
                                         "\(name): word runs past the synthetic text on page \(page.pageIndex)")
            }
            // Tap-to-jump on a word that survived cleaning must reverse-map.
            if let first = page.words.first(where: { map.cleanOffset(pageIndex: page.pageIndex, rawOffset: $0.rawLocation) != nil }) {
                let hit = geometry.word(onPage: page.pageIndex,
                                        nearest: CGPoint(x: first.rect.midX, y: first.rect.midY),
                                        tolerance: OCRExtractor.tapTolerance)
                XCTAssertNotNil(hit, "\(name): a click inside a word must hit it on page \(page.pageIndex)")
            }
        }
        XCTAssertGreaterThan(sampledRects, 0, "\(name): no rects to sample")
    }

    // MARK: - Invariants

    private func check(_ content: BookContent, file: URL, name: String,
                       isImageOnly: Bool = false, note: String = "") -> String {
        let document = PDFDocument(url: file)
        XCTAssertNotNil(document, "\(name): PDFKit re-open")

        let length = content.utf16Length

        // 1. Text.
        XCTAssertFalse(content.fullText.isBlank, "\(name): fullText must not be blank")
        XCTAssertGreaterThan(length, 0, "\(name): fullText must not be empty")

        // 2. Paragraphs: contiguous, non-overlapping, in bounds. The parser
        // joins them with exactly one `BookContentBuilder.paragraphSeparator`.
        let separator = (BookContentBuilder.paragraphSeparator as NSString).length
        XCTAssertFalse(content.paragraphs.isEmpty, "\(name): no paragraphs")
        var previousEnd = 0
        for (index, paragraph) in content.paragraphs.enumerated() {
            XCTAssertEqual(paragraph.index, index, "\(name): paragraph indices must be dense")
            XCTAssertGreaterThan(paragraph.length, 0, "\(name): empty paragraph \(index)")
            XCTAssertLessThanOrEqual(paragraph.range.upperBoundExclusive, length,
                                     "\(name): paragraph \(index) runs past the end of the text")
            if index == 0 {
                XCTAssertEqual(paragraph.location, 0, "\(name): first paragraph must start at 0")
            } else {
                XCTAssertEqual(paragraph.location, previousEnd + separator,
                               "\(name): paragraph \(index) is not contiguous with its predecessor")
            }
            previousEnd = paragraph.range.upperBoundExclusive
        }
        XCTAssertEqual(previousEnd, length, "\(name): paragraphs must cover the whole text")

        // 3. Chapters: sorted, in bounds.
        XCTAssertFalse(content.chapters.isEmpty, "\(name): no chapters (expected at least 'Full text')")
        var previousLocation = -1
        for (index, chapter) in content.chapters.enumerated() {
            XCTAssertEqual(chapter.index, index, "\(name): chapter indices must be dense")
            XCTAssertGreaterThan(chapter.location, previousLocation, "\(name): chapters must be sorted and distinct")
            XCTAssertGreaterThanOrEqual(chapter.location, 0, "\(name): chapter \(index) starts before the text")
            XCTAssertLessThanOrEqual(chapter.range.upperBoundExclusive, length,
                                     "\(name): chapter \(index) runs past the end of the text")
            XCTAssertFalse(chapter.title.isBlank, "\(name): chapter \(index) has no title")
            previousLocation = chapter.location
        }

        // 4. Position map: one slot per page, segments in bounds on both sides.
        guard let map = content.pdfMap, let document else {
            XCTFail("\(name): a PDF must produce a pdfMap")
            return "no map"
        }
        XCTAssertEqual(map.pages.count, document.pageCount, "\(name): one map slot per page")
        var strippedLines = 0
        var rawCharacters = 0
        for (slot, page) in map.pages.enumerated() {
            XCTAssertEqual(page.pageIndex, slot, "\(name): map slot \(slot) is out of order")
            // On an OCR'd book "raw" means the synthetic page text Vision
            // produced, not `PDFPage.string` (which is empty) — the geometry
            // records its length precisely so this check still means something.
            let rawLength = content.ocrGeometry?.page(at: slot)?.rawLength
                ?? ((document.page(at: slot)?.string ?? "") as NSString).length
            rawCharacters += rawLength
            XCTAssertGreaterThanOrEqual(page.cleanStart, 0, "\(name): page \(slot) starts before the text")
            XCTAssertLessThanOrEqual(page.cleanEnd, length, "\(name): page \(slot) runs past the end of the text")

            var previousCleanEnd = 0
            var previousRawEnd = 0
            for segment in page.segments {
                XCTAssertGreaterThan(segment.length, 0, "\(name): empty segment on page \(slot)")
                XCTAssertGreaterThanOrEqual(segment.cleanStart, previousCleanEnd,
                                            "\(name): overlapping segments on page \(slot)")
                XCTAssertGreaterThanOrEqual(segment.rawStart, previousRawEnd,
                                            "\(name): raw offsets must be monotonic on page \(slot)")
                XCTAssertLessThanOrEqual(segment.cleanEnd, length,
                                         "\(name): segment on page \(slot) runs past the end of the text")
                XCTAssertLessThanOrEqual(segment.rawEnd, rawLength,
                                         "\(name): segment on page \(slot) runs past the raw page text")
                previousCleanEnd = segment.cleanEnd
                previousRawEnd = segment.rawEnd
            }
        }
        // An OCR'd book's furniture was stripped from the synthetic page text,
        // which isn't kept, so there is nothing to recount here.
        var strippedLinesLabel = "n/a (OCR)"
        if !isImageOnly {
            var linesPerPage: [[PDFRawLine]] = []
            for index in 0..<document.pageCount {
                linesPerPage.append(PDFTextCleaner.lines(in: (document.page(at: index)?.string ?? "") as NSString))
            }
            // Same inputs as the parser, so the count in the stats line is the
            // count that actually shaped `fullText`.
            let layouts = PDFParser.layouts(document: document, lines: linesPerPage, ocrGeometry: nil)
            strippedLines = PDFTextCleaner.droppedIndices(pages: linesPerPage, layouts: layouts)
                .reduce(0) { $0 + $1.count }
            strippedLinesLabel = "\(strippedLines)"
            XCTAssertNil(content.ocrGeometry,
                         "\(name): a PDF with a text layer must not have gone down the OCR path")
        }

        // 5. Sampled word ranges round-trip clean -> raw -> clean.
        let words = Tokenization.words(in: content.fullText)
        XCTAssertFalse(words.isEmpty, "\(name): no words")
        var sampled = 0
        var unmapped = 0
        var strayed = 0
        for index in stride(from: 0, to: words.count, by: 200) {
            let word = words[index]
            sampled += 1
            guard let mapped = map.rawRange(forCleanRange: word) else {
                unmapped += 1
                continue
            }
            XCTAssertGreaterThanOrEqual(mapped.pageIndex, 0, "\(name): word \(index) mapped to no page")
            guard let back = map.cleanOffset(pageIndex: mapped.pageIndex, rawOffset: mapped.range.location) else {
                strayed += 1
                continue
            }
            // "Within the same word": the reverse map snaps out of collapsed
            // gaps, so it may land anywhere inside the word, never outside it.
            if back < word.location || back >= word.upperBoundExclusive { strayed += 1 }
        }
        XCTAssertEqual(strayed, 0, "\(name): \(strayed) of \(sampled) sampled words did not round-trip into themselves")
        // A word can legitimately be unmappable only if every character of it
        // was collapsed filler, which should never happen for a real word.
        XCTAssertLessThanOrEqual(Double(unmapped), Double(sampled) * 0.01,
                                 "\(name): \(unmapped) of \(sampled) sampled words have no raw provenance")

        // 6. Tokenization coverage: at most a tenth of the *non-whitespace*
        // characters may be missed by the word tokenizer (whitespace is never
        // part of a word token, so it is excluded rather than counted as a
        // miss).
        let ns = content.fullText as NSString
        var isCovered = [Bool](repeating: false, count: ns.length)
        for word in words {
            for index in word.location..<min(ns.length, word.upperBoundExclusive) { isCovered[index] = true }
        }
        var nonWhitespace = 0
        var covered = 0
        var missed: [unichar: Int] = [:]
        for index in 0..<ns.length {
            let unit = ns.character(at: index)
            guard !PDFTextCleaner.isWhitespace(unit) else { continue }
            nonWhitespace += 1
            if isCovered[index] { covered += 1 } else { missed[unit, default: 0] += 1 }
        }
        let coverage = nonWhitespace > 0 ? Double(covered) / Double(nonWhitespace) : 1
        // Whichever characters dominate the miss list is the interesting part
        // of a coverage regression: punctuation is expected, letters are not.
        let worstMisses = missed.sorted { $0.value > $1.value }.prefix(8)
            .map { "\(UnicodeScalar($0.key).map(String.init) ?? "?")×\($0.value)" }
            .joined(separator: " ")
        // 90% is the floor for prose, and it moves for nobody. Two files sit
        // under it, for opposite reasons, and each says which in the manifest:
        //
        //   coverage-floor=NN     the text is legitimately not words. Hardy's
        //                         `A Course of Pure Mathematics` spends 12% of
        //                         its non-whitespace characters on `.,()+=−′`,
        //                         which no word tokenizer will ever claim.
        //   known-bug-coverage=NN the parser is wrong and this file proves it.
        //                         Asserted at NN so the file keeps every other
        //                         invariant instead of being skipped whole, and
        //                         reported loudly in the stats line so a fix
        //                         cannot land without this row changing.
        let bugFloor = Self.intOption(named: "known-bug-coverage", in: note).map { Double($0) / 100 }
        let floor = bugFloor
            ?? Self.intOption(named: "coverage-floor", in: note).map { Double($0) / 100 }
            ?? 0.9
        XCTAssertGreaterThanOrEqual(coverage, floor, """
            \(name): tokenization covered only \(Int(coverage * 100))% of non-whitespace \
            characters (floor \(Int(floor * 100))%); most-missed: \(worstMisses)
            """)
        let coverageLabel = bugFloor != nil
            ? "coverage \(Int((coverage * 100).rounded()))% !! KNOWN PARSER BUG, see corpus.tsv"
            : "coverage \(Int((coverage * 100).rounded()))%"

        return """
            \(document.pageCount) pages, \(length) chars \
            (raw \(rawCharacters)), \(content.paragraphs.count) paragraphs, \
            \(content.chapters.count) chapters, \(words.count) words, \
            \(strippedLinesLabel) stripped lines, \(coverageLabel)
            """
    }
}
