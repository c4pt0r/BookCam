// BookCam — 用文档摄像头读书（英文书翻译成中文，中文书只做识别）：实时画面 → 检测书页 → OCR（Apple Vision 或 OpenAI 兼容的视觉模型）
// → 逐段翻译（OpenAI 兼容接口，含本地模型）→ 双语对照 / 生词标注。每本书一个项目文件夹。
import AppKit
import AVFoundation
import Vision
import CoreImage

/// app-private files (keys, perf log): ~/Library/Application Support/BookCam
let HOME: URL = {
    let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("BookCam")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}()
/// default place for new projects: ~/Documents/BookCam
let DOCS = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("BookCam")
/// demo / screenshot mode: BOOKCAM_DEMO=/path/page.jpg replaces the camera with a still image
let DEMO_IMAGE: CGImage? = ProcessInfo.processInfo.environment["BOOKCAM_DEMO"].flatMap {
    NSImage(contentsOfFile: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
}
let APP_VERSION = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
/// bundled resources (vocab); when run unbundled from the repo, fall back to ./Resources next to the binary or cwd
func resourceURL(_ name: String) -> URL? {
    let fm = FileManager.default
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    let candidates = [Bundle.main.resourceURL?.appendingPathComponent(name),
                      exe.appendingPathComponent("Resources/\(name)"), exe.appendingPathComponent("../Resources/\(name)"),
                      URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources/\(name)")]
    return candidates.compactMap { $0 }.first { fm.fileExists(atPath: $0.path) }
}
/// A project = one book = one folder: <folder>/pages/*.txt|jpg plus book.md, book.zh.md, book.bilingual.md.
/// A folder that holds page files directly (no pages/ subfolder) also works.
var PROJECT: URL { URL(fileURLWithPath: UserDefaults.standard.string(forKey: "project") ?? DOCS.appendingPathComponent("我的书").path) }
var BOOK_DIR: URL { PROJECT }
var PAGES: URL { Library.pagesDir(PROJECT) }
var CURRENT_BOOK: String { PROJECT.lastPathComponent }

enum Library {
    static let fm = FileManager.default
    static func isPageFile(_ n: String) -> Bool { n.range(of: #"^\d{8}-\d{6}\.txt$"#, options: .regularExpression) != nil }
    static func pagesDir(_ project: URL) -> URL {
        let sub = project.appendingPathComponent("pages")
        if fm.fileExists(atPath: sub.path) { return sub }
        let flat = ((try? fm.contentsOfDirectory(atPath: project.path)) ?? []).contains(where: isPageFile)
        return flat ? project : sub
    }
    static func pageCount(_ project: URL) -> Int {
        ((try? fm.contentsOfDirectory(atPath: pagesDir(project).path)) ?? []).filter(isPageFile).count
    }
    /// recently opened projects that still exist, newest first
    static func recent() -> [URL] {
        (UserDefaults.standard.stringArray(forKey: "recentProjects") ?? []).map { URL(fileURLWithPath: $0) }
            .filter { var d: ObjCBool = false; return fm.fileExists(atPath: $0.path, isDirectory: &d) && d.boolValue }
    }
    static func open(_ url: URL) {
        let u = url.standardizedFileURL
        UserDefaults.standard.set(u.path, forKey: "project")
        var r = UserDefaults.standard.stringArray(forKey: "recentProjects") ?? []
        r.removeAll { $0 == u.path }; r.insert(u.path, at: 0)
        UserDefaults.standard.set(Array(r.prefix(15)), forKey: "recentProjects")
        try? fm.createDirectory(at: pagesDir(u), withIntermediateDirectories: true)
    }
    /// make sure there is a usable project folder (first run: an empty "我的书")
    static func migrateAndEnsure() {
        if UserDefaults.standard.string(forKey: "project") == nil { open(DOCS.appendingPathComponent("我的书")) }
        var d: ObjCBool = false
        if !fm.fileExists(atPath: PROJECT.path, isDirectory: &d) || !d.boolValue {   // project folder vanished
            open(recent().first ?? DOCS.appendingPathComponent("我的书"))
        }
        try? fm.createDirectory(at: PAGES, withIntermediateDirectories: true)
    }
}

/// timing log → ~/Library/Application Support/BookCam/perf.log (one line per tick / OCR / translation)
let perfLogURL = HOME.appendingPathComponent("perf.log")
let perfQ = DispatchQueue(label: "perf")
func perf(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    let line = "\(f.string(from: Date())) \(s)\n"
    perfQ.async {
        if let h = try? FileHandle(forWritingTo: perfLogURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
        else { try? line.write(to: perfLogURL, atomically: false, encoding: .utf8) }
    }
}
func ms(_ since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1000) }

/// paragraphs separated by blank lines — the unit for bilingual display and translation alignment
func paragraphs(_ t: String) -> [String] {
    t.components(separatedBy: "\n").reduce(into: [[String]]([[]])) { acc, line in
        if line.trimmingCharacters(in: .whitespaces).isEmpty { if !(acc.last!.isEmpty) { acc.append([]) } }
        else { acc[acc.count - 1].append(line) }
    }.filter { !$0.isEmpty }.map { $0.joined(separator: "\n") }
}
/// optional: prefer a camera whose name contains this (e.g. BOOKCAM_CAMERA=IPEVO); otherwise external cameras win
let CAMERA_NAME = ProcessInfo.processInfo.environment["BOOKCAM_CAMERA"] ?? ""
let BOOK_LABELS: Set<String> = ["book", "document", "printed_page", "paper", "text", "publication"]

func openAIKey() -> String? {
    if let k = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !k.isEmpty { return k }
    let f = HOME.appendingPathComponent("openai_key")
    if let k = (try? String(contentsOf: f, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty { return k }
    // fall back to `export OPENAI_API_KEY=...` in ~/.zshrc (app may be launched without a login shell)
    let rc = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")
    for line in ((try? String(contentsOf: rc, encoding: .utf8)) ?? "").split(separator: "\n").reversed() {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("export OPENAI_API_KEY=") {
            return String(l.dropFirst("export OPENAI_API_KEY=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")).nilIfEmpty
        }
    }
    return nil
}
extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

// MARK: - tiny grayscale thumbnail for "did the scene change?"
func thumb(_ cg: CGImage) -> [UInt8] {
    let w = 48, h = 36
    var px = [UInt8](repeating: 0, count: w * h)
    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    ctx.interpolationQuality = .medium
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return px
}
func diff(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 255 }
    var s = 0; for i in 0..<a.count { s += abs(Int(a[i]) - Int(b[i])) }
    return Double(s) / Double(a.count)
}

func jpegData(_ cg: CGImage, maxSide: CGFloat? = nil, q: Double = 0.9) -> Data {
    var img = cg
    if let m = maxSide, CGFloat(max(cg.width, cg.height)) > m {
        let s = m / CGFloat(max(cg.width, cg.height))
        let w = Int(CGFloat(cg.width) * s), h = Int(CGFloat(cg.height) * s)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h)); img = ctx.makeImage()!
    }
    return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: q])!
}

// MARK: - Vocabulary: highlight words above CET-4 (Resources/vocab, built from KyleBing/english-vocabulary, BSD-3)
import NaturalLanguage

struct Vocab {
    struct Entry { let level: String; let gloss: String }
    var advanced: [String: Entry] = [:]
    var basic: Set<String> = []
    static let colors: [String: NSColor] = ["六级": .systemBlue, "考研": .systemPurple, "托福": .systemOrange,
                                            "SAT": .systemRed, "超纲": .systemGray]
    static let order = ["六级", "考研", "托福", "SAT", "超纲"]

    init() {
        guard let dir = resourceURL("vocab") else { return }
        if let d = try? Data(contentsOf: dir.appendingPathComponent("advanced.json")),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: String]] {
            for (w, e) in j { advanced[w] = Entry(level: e["l"] ?? "", gloss: e["g"] ?? "") }
        }
        if let d = try? Data(contentsOf: dir.appendingPathComponent("basic.json")),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String] { basic = Set(j) }
    }

    /// short gloss for inline display: first meaning without the part-of-speech tag
    static func short(_ g: String) -> String {
        var s = g.components(separatedBy: "；").first ?? g
        if let dot = s.range(of: ". ") { s = String(s[dot.upperBound...]) }
        s = s.components(separatedBy: CharacterSet(charactersIn: ",，;")).first ?? s
        return String(s.trimmingCharacters(in: .whitespaces).prefix(8))
    }

    /// candidate base forms: refreshingly→refreshing→refresh, equally→equal, booming→boom, studied→study
    static func bases(_ w: String) -> [String] {
        var out: [String] = []
        for suf in ["ingly", "edly", "ness", "ment", "ly", "ing", "ed", "er", "est", "es", "s"] where w.hasSuffix(suf) && w.count > suf.count + 2 {
            let stem = String(w.dropLast(suf.count))
            out += [stem, stem + "e"]
            if stem.hasSuffix("i") { out.append(String(stem.dropLast()) + "y") }            // studied→study
            if let l = stem.last, stem.count > 2, stem.dropLast().last == l { out.append(String(stem.dropLast())) } // running→run
        }
        return out
    }

    func lookup(_ w: String, _ lemma: String) -> Entry?? {   // .some(nil) = basic word, nil = unknown
        if w.count < 3 || basic.contains(w) { return .some(nil) }
        if let e = advanced[w] {
            // list entries like "quickly"/"holding" are just basic words + ly/ing/ed
            let derived = ["ly", "ing", "ed", "ingly", "edly"].contains { w.hasSuffix($0) }
            return derived && Vocab.bases(w).contains(where: basic.contains) ? .some(nil) : .some(e)
        }
        let cands = [lemma] + Vocab.bases(w)
        if cands.contains(where: basic.contains) { return .some(nil) }
        for c in cands { if let e = advanced[c] { return .some(e) } }
        return nil
    }

    func annotate(_ text0: String, font: NSFont, after: [NSAttributedString]? = nil) -> NSAttributedString {
        // re-join words hyphenated across line breaks (Chris-\ntopher → Christopher)
        let text = text0.replacingOccurrences(of: "(\\p{L})-\n(\\p{Ll})", with: "$1$2", options: .regularExpression)
        let out = NSMutableAttributedString()
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        let glossFont = NSFont.systemFont(ofSize: font.pointSize * 0.62)

        // legend
        let legend = NSMutableAttributedString(string: "图例  ", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
        for l in Vocab.order {
            legend.append(NSAttributedString(string: " \(l) ", attributes: [.font: NSFont.systemFont(ofSize: 12),
                .backgroundColor: Vocab.colors[l]!.withAlphaComponent(0.28)]))
            legend.append(NSAttributedString(string: "  "))
        }
        legend.append(NSAttributedString(string: "（悬停看完整释义）\n\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]))
        out.append(legend)

        let tagger = NLTagger(tagSchemes: [.lemma, .nameType])
        tagger.string = text
        var seen = Set<String>(), list: [(String, Entry)] = []
        var cursor = text.startIndex
        let spell = NSSpellChecker.shared
        // emit text between words; at each paragraph break, insert that paragraph's translation
        var para = 0
        func emitGap(_ g: String) {
            guard let zh = after else { return out.append(NSAttributedString(string: g, attributes: base)) }
            var rest = Substring(g)
            while let br = rest.range(of: "\n\\s*\n", options: .regularExpression) {
                out.append(NSAttributedString(string: String(rest[..<br.lowerBound]) + "\n", attributes: base))
                if para < zh.count { out.append(zh[para]) }; para += 1
                out.append(NSAttributedString(string: "\n\n", attributes: base))
                rest = rest[br.upperBound...]
            }
            out.append(NSAttributedString(string: String(rest), attributes: base))
        }
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lemma,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, r in
            emitGap(String(text[cursor..<r.lowerBound]))
            cursor = r.upperBound
            let raw = String(text[r]), w = raw.lowercased(), lemma = tag?.rawValue.lowercased() ?? w
            var entry: Entry? = nil
            // proper nouns: tagged as a name, or capitalized in mid-sentence
            let before = text[..<r.lowerBound].reversed().first { !$0.isWhitespace && $0 != "\"" && $0 != "“" }
            let sentenceStart = before == nil || ".!?:#".contains(before!)
            let nameTag = tagger.tag(at: r.lowerBound, unit: .word, scheme: .nameType).0
            let isName = [.personalName, .placeName, .organizationName].contains(nameTag)
                || (raw.first?.isUppercase == true && !sentenceStart)
            if w.allSatisfy({ $0.isLetter }) && !isName {
                switch lookup(w, lemma) {
                case .some(let e): entry = e                       // advanced entry, or nil for basic
                case .none:
                    // not in any list: long and a real word per the spell checker → beyond the syllabus
                    if w.count >= 6, spell.checkSpelling(of: w, startingAt: 0).location == NSNotFound {
                        entry = Entry(level: "超纲", gloss: "")
                    }
                }
            }
            guard let e = entry else { out.append(NSAttributedString(string: raw, attributes: base)); return true }
            var a = base
            a[.backgroundColor] = Vocab.colors[e.level]!.withAlphaComponent(0.28)
            a[.toolTip] = "\(lemma)  [\(e.level)]  \(e.gloss)"
            out.append(NSAttributedString(string: raw, attributes: a))
            let key = e.level == "超纲" ? w : ([w, lemma] + Vocab.bases(w)).first { advanced[$0] != nil } ?? w
            if !seen.contains(key) {          // gloss only on first occurrence
                seen.insert(key); list.append((key, e))
                if !e.gloss.isEmpty {
                    out.append(NSAttributedString(string: "(\(Vocab.short(e.gloss)))", attributes: [.font: glossFont,
                        .foregroundColor: Vocab.colors[e.level]!, .baselineOffset: font.pointSize * 0.28]))
                }
            }
            return true
        }
        emitGap(String(text[cursor...]))
        if let zh = after, para < zh.count { out.append(NSAttributedString(string: "\n", attributes: base)); out.append(zh[para]) }

        // vocabulary list
        let hdr: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.labelColor]
        out.append(NSAttributedString(string: "\n\n——— 本页生词 \(list.count) 个 ———\n", attributes: hdr))
        let sorted = list.sorted { (Vocab.order.firstIndex(of: $0.1.level) ?? 9, $0.0) < (Vocab.order.firstIndex(of: $1.1.level) ?? 9, $1.0) }
        for (w, e) in sorted {
            out.append(NSAttributedString(string: " \(e.level) ", attributes: [.font: NSFont.systemFont(ofSize: 11),
                .backgroundColor: Vocab.colors[e.level]!.withAlphaComponent(0.28)]))
            out.append(NSAttributedString(string: "  \(w)", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]))
            out.append(NSAttributedString(string: "   \(e.gloss)\n", attributes: [.font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor]))
        }
        return out
    }
}

// MARK: - Apple Vision OCR with page/paragraph reconstruction
// MARK: - Language: English books get translated; Chinese books are only transcribed
func isHan(_ c: Character) -> Bool {
    c.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
}
func hanCount(_ s: String) -> Int { s.reduce(0) { $0 + (isHan($1) ? 1 : 0) } }
/// mostly Chinese: Han characters outnumber the letters of Latin words
func isChineseText(_ s: String) -> Bool {
    let han = hanCount(s); guard han >= 10 else { return false }
    return han > s.filter { $0.isASCII && $0.isLetter }.count / 2
}
/// size of a page in "words": Latin words + Han characters / 2 (≈ a Chinese word)
func wordCount(_ s: String) -> Int {
    s.split { !$0.isLetter || isHan($0) }.filter { $0.contains { $0.isASCII } }.count + hanCount(s) / 2
}
/// every word in the bundled lists (basic + advanced, ~15k): to tell real English from OCR junk
let KNOWN_WORDS: Set<String> = {
    guard let dir = resourceURL("vocab") else { return [] }
    var s = Set<String>()
    if let d = try? Data(contentsOf: dir.appendingPathComponent("basic.json")),
       let a = try? JSONSerialization.jsonObject(with: d) as? [String] { s.formUnion(a) }
    if let d = try? Data(contentsOf: dir.appendingPathComponent("advanced.json")),
       let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { s.formUnion(j.keys) }
    return s
}()
/// share of letter tokens that are English words (plain or with a common ending); English prose ≈ 0.8+, junk ≈ 0.1
func englishScore(_ t: String) -> (score: Double, tokens: Int) {
    let toks = t.lowercased().split { !($0.isASCII && $0.isLetter) }.map(String.init).filter { $0.count >= 2 }
    guard !toks.isEmpty, !KNOWN_WORDS.isEmpty else { return (KNOWN_WORDS.isEmpty ? 1 : 0, toks.count) }
    func known(_ w: String) -> Bool {
        if KNOWN_WORDS.contains(w) { return true }
        for suf in ["s", "es", "ed", "d", "ing", "ly", "er", "est"] where w.hasSuffix(suf) && w.count > suf.count + 2 {
            let stem = String(w.dropLast(suf.count))
            if KNOWN_WORDS.contains(stem) || KNOWN_WORDS.contains(stem + "e") { return true }
        }
        return ["i", "a"].contains(w)
    }
    return (Double(toks.filter(known).count) / Double(toks.count), toks.count)
}
/// the language of the last recognized page; the next page tries it first
var LAST_LANG_ZH = false
/// mean confidence of the last Apple OCR's longer lines: sharp pages ≈ 0.6–0.96, out-of-focus ≈ 0.3–0.4
var LAST_OCR_CONF: Float = 1

func appleOCR(_ cg: CGImage) -> String {
    struct Line { let s: String; let b: CGRect; var slope: CGFloat = 0 }   // slope of the text baseline (dy/dx)
    func recognize(_ langs: [String]) -> (lines: [Line], conf: Float) {
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate; r.usesLanguageCorrection = true; r.recognitionLanguages = langs
        try? VNImageRequestHandler(cgImage: cg).perform([r])
        let cands = (r.results ?? []).compactMap { o in o.topCandidates(1).first.map { c -> (Line, Float) in
            let dx = o.bottomRight.x - o.bottomLeft.x
            return (Line(s: c.string, b: o.boundingBox, slope: dx > 0.01 ? (o.bottomRight.y - o.bottomLeft.y) / dx : 0), c.confidence)
        } }
        let long = cands.filter { $0.0.s.count > 10 }.map(\.1)
        let conf = long.isEmpty ? (cands.isEmpty ? 0 : cands.map(\.1).reduce(0, +) / Float(cands.count)) : long.reduce(0, +) / Float(long.count)
        return (cands.map(\.0), conf)
    }
    // English recognizer on a Chinese page yields a few junk lines at ~0.3 confidence; the Chinese
    // recognizer drops lines of English text. Try the last page's language first, switch if it looks wrong.
    let en = ["en-US"], zh = ["zh-Hans", "zh-Hant", "en-US"]
    var res = recognize(LAST_LANG_ZH ? zh : en)
    let text0 = res.lines.map(\.s).joined(separator: " ")
    if LAST_LANG_ZH, !isChineseText(text0) || englishScore(text0).score > 0.7 && englishScore(text0).tokens > 30 {
        let e = recognize(en); if wordCount(e.lines.map(\.s).joined(separator: " ")) > wordCount(text0) / 2 { res = e }
    } else if !LAST_LANG_ZH, res.conf < 0.45 || englishScore(text0).score < 0.5 || englishScore(text0).tokens < 15 {
        let z = recognize(zh); if isChineseText(z.lines.map(\.s).joined(separator: " ")) { res = z }
    }
    let lines = res.lines
    LAST_OCR_CONF = res.conf
    guard !lines.isEmpty else { return "" }
    let zhPage = isChineseText(lines.map(\.s).joined(separator: " "))
    LAST_LANG_ZH = zhPage

    // find the gutter between two pages: the x in 0.3…0.7 crossed by the fewest lines
    var gutter: CGFloat? = nil, best = Int.max
    for i in 30...70 {
        let x = CGFloat(i) / 100
        let n = lines.filter { $0.b.minX < x && $0.b.maxX > x }.count
        if n < best { best = n; gutter = x }
    }
    if best > lines.count / 5 { gutter = nil }                       // text runs across: single page
    let columns: [[Line]] = gutter.map { g in [lines.filter { $0.b.midX < g }, lines.filter { $0.b.midX >= g }] } ?? [lines]

    // header text without page numbers (arabic or roman, incl. OCR'd "XIlI")
    func norm(_ s: String) -> String {
        s.split(separator: " ").filter { t in !t.allSatisfy { "0123456789ivxlcIVXLC|".contains($0) } }
            .joined(separator: " ").lowercased().filter(\.isLetter)
    }
    // running header: both pages start with the same line (e.g. the chapter name)
    // drop page furniture at the top and bottom: page numbers, "PLAY BIGGER", "8 PLAY BIGGER", "XII"
    func isFurniture(_ l: Line) -> Bool {
        let t = l.s.filter { !$0.isNumber }.trimmingCharacters(in: .whitespaces)
        let words = t.split(separator: " ").count
        let latinCaps = hanCount(t) == 0 && t.contains { $0.isLetter } && t == t.uppercased()
        return t.isEmpty || (latinCaps && words <= 3 && t.count < 30) || (hanCount(l.s) == 0 && l.s.count <= 3)
    }
    var cols = columns.map { c -> [Line] in
        var col = c.sorted { $0.b.midY > $1.b.midY }
        while let f = col.first, isFurniture(f) { col.removeFirst() }
        while let l = col.last, isFurniture(l) { col.removeLast() }
        return col
    }
    if cols.count == 2, let a = cols[0].first, let b = cols[1].first,
       norm(a.s) == norm(b.s), !norm(a.s).isEmpty {
        cols[0].removeFirst(); cols[1].removeFirst()
    }
    // per-page header ("Foreword", "Creation Wins"): short, unpunctuated, and the body continues mid-sentence below it
    func median(_ v: [CGFloat]) -> CGFloat { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
    // per-page running header ("Foreword", "Creation Wins"): Title Case, short, unpunctuated,
    // and the body below continues mid-sentence (starts lowercase). Chapter titles are followed by a capital.
    let small: Set<String> = ["a", "an", "the", "and", "or", "of", "to", "in", "on", "for", "from", "with", "at", "by"]
    func isTitleCase(_ t: String) -> Bool {
        let ws = t.split(separator: " ").map(String.init).filter { !small.contains($0.lowercased()) }
        return !ws.isEmpty && ws.allSatisfy { $0.first?.isUppercase == true || $0.first?.isNumber == true }
    }
    for i in cols.indices where cols[i].count >= 2 {
        let t = cols[i][0].s.trimmingCharacters(in: .whitespaces), next = cols[i][1].s
        if hanCount(t) == 0, t.split(separator: " ").count <= 8, let e = t.last, e.isLetter, isTitleCase(t), next.first?.isLowercase == true {
            cols[i].removeFirst()
        }
    }
    func _unusedMedian(_ v: [CGFloat]) -> CGFloat { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
    var pages: [String] = []
    for col0 in cols where !col0.isEmpty {
        // tilted page: level the boxes with the column's median baseline slope (long lines measure it best),
        // otherwise a page number at the right edge sorts a row above the title it belongs to
        // Vision's per-line quads are too noisy to measure it, so search the tilt that lines up the most
        // side-by-side pieces (title ⟷ page number). Prose lines span the column, so prose pages stay at 0.
        func aligned(_ t: CGFloat) -> Int {
            let bs = col0.map { $0.b.offsetBy(dx: 0, dy: -t * ($0.b.midX - 0.5)) }
            var n = 0
            for i in bs.indices { for j in bs.indices where j > i {
                let p = bs[i], q = bs[j]
                guard p.maxX < q.minX - 0.02 || q.maxX < p.minX - 0.02 else { continue }
                if min(p.maxY, q.maxY) - max(p.minY, q.minY) > 0.6 * min(p.height, q.height) { n += 1 }
            } }
            return n
        }
        var tilt: CGFloat = 0, bestN = aligned(0)
        for k in -14...14 where k != 0 {
            let t = CGFloat(k) * 0.005, n = aligned(t)
            if n > bestN || (n == bestN && abs(t) < abs(tilt)) { bestN = n; tilt = t }
        }
        var level = col0.map { l in Line(s: l.s, b: l.b.offsetBy(dx: 0, dy: -tilt * (l.b.midX - 0.5)), slope: 0) }
                        .sorted { $0.b.midY > $1.b.midY }

        // pieces of one printed line ("第二十五章" + its title, words split by a wide gap) → one row, left to right
        func mergeRows(_ ls: [Line]) -> [Line] {
            var out: [Line] = []
            for l in ls {
                if let last = out.last {
                    let ov = min(last.b.maxY, l.b.maxY) - max(last.b.minY, l.b.minY)
                    if ov > 0.5 * min(last.b.height, l.b.height), l.b.minX >= last.b.maxX - 0.005 || last.b.minX >= l.b.maxX - 0.005 {
                        let (a, b) = l.b.minX >= last.b.minX ? (last, l) : (l, last)
                        out[out.count - 1] = Line(s: a.s + " " + b.s, b: last.b.union(l.b)); continue
                    }
                }
                out.append(l)
            }
            return out
        }
        var tocDone = false
        // table of contents: page numbers form a right-hand column. Geometry can't pair them on a curved page
        // (a number may sit a full row below its title), but order can: the i-th number belongs to a title at or
        // below the previous one. Monotonic matching (DP, min Σ|Δy|) where every number gets a title and titles
        // may go without one (wrapped title lines).
        let numRe = #"^[\s.…⋯·•：:—-]*[(（]?\d{1,4}[)）9]?$"#
        let isNum = level.map { $0.s.range(of: numRe, options: .regularExpression) != nil && $0.b.width < 0.12 }
        let numLines = level.indices.filter { isNum[$0] }.map { level[$0] }
        if numLines.count >= 5 { level = mergeRows(level.indices.filter { !isNum[$0] }.map { level[$0] }) + numLines
                                         level.sort { $0.b.midY > $1.b.midY } }
        let isNum2 = level.map { $0.s.range(of: numRe, options: .regularExpression) != nil && $0.b.width < 0.12 }
        let nums = level.indices.filter { isNum2[$0] }, titles = level.indices.filter { !isNum2[$0] }
        if nums.count >= 5, nums.count <= titles.count,
           let numLeft = nums.map({ level[$0].b.minX }).min(), titles.filter({ level[$0].b.minX < numLeft }).count >= nums.count {
            let m = titles.count, k = nums.count, inf = CGFloat.greatestFiniteMagnitude
            var dp = [[CGFloat]](repeating: [CGFloat](repeating: inf, count: k + 1), count: m + 1)
            var take = [[Bool]](repeating: [Bool](repeating: false, count: k + 1), count: m + 1)
            for i in 0...m { dp[i][0] = 0 }
            for i in stride(from: 1, through: m, by: 1) { for j in stride(from: 1, through: min(i, k), by: 1) {
                let skip = dp[i - 1][j]
                let pair = dp[i - 1][j - 1] == inf ? inf : dp[i - 1][j - 1] + abs(level[titles[i - 1]].b.midY - level[nums[j - 1]].b.midY)
                if pair <= skip { dp[i][j] = pair; take[i][j] = true } else { dp[i][j] = skip }
            } }
            if dp[m][k] < inf {
                var pairOf = [Int: Int](), i = m, j = k
                while j > 0 { if take[i][j] { pairOf[titles[i - 1]] = nums[j - 1]; j -= 1 }; i -= 1 }
                level = titles.map { t in
                    guard let n = pairOf[t] else { return level[t] }
                    let num = level[n].s.trimmingCharacters(in: CharacterSet(charactersIn: " .…⋯·•：:—-"))
                    return Line(s: level[t].s + " " + num, b: level[t].b, slope: 0)
                }
                tocDone = true
            }
        }
        let col = tocDone ? level : mergeRows(level)
        guard !col.isEmpty else { continue }

        let left = median(col.map { $0.b.minX })
        let right = col.map { $0.b.maxX }.sorted()[Int(Double(col.count - 1) * 0.9)]
        let lineH = median(col.map { $0.b.height })
        let charW = median(col.map { $0.b.width / CGFloat(max(1, $0.s.count)) })

        var paras: [String] = [], cur = ""
        for (i, l) in col.enumerated() {
            var newPara = i == 0
            if i > 0 {
                let p = col[i - 1]
                let indented = l.b.minX - left > 1.5 * charW
                let prevShort = p.b.maxX < right - 5 * charW
                let gap = p.b.minY - l.b.maxY > 1.2 * lineH
                // curved/tilted pages make indent & line length noisy: only trust them after a sentence end
                let prevEnds = p.s.trimmingCharacters(in: .whitespaces).last.map { ".!?:\"”'’)。！？：」』）…".contains($0) } ?? false
                // a table-of-contents entry ends with its page number: one entry per line
                let tocEntry = p.s.range(of: #"[.…⋯·•\s]\s*[(（]?\d{1,4}[)）]?$"#, options: .regularExpression) != nil
                    && l.s.range(of: #"^[(（]?\d{1,4}[)）]?$"#, options: .regularExpression) == nil
                // Chinese headings ("绪论", "第一章 …") are short lines without end punctuation
                let zhHeading = zhPage && p.b.maxX - p.b.minX < 0.5 * (right - left) && !prevEnds
                newPara = gap || tocEntry || zhHeading || ((indented || prevShort) && prevEnds)
            }
            if newPara {
                if !cur.isEmpty { paras.append(cur) }
                cur = l.s
            } else if cur.hasSuffix("-"), l.s.first?.isLowercase == true {
                cur = String(cur.dropLast()) + l.s                     // re-join hyphenated word
            } else if zhPage, let a = cur.last, let b = l.s.first, !(a.isASCII && b.isASCII) {
                cur += l.s                                             // Chinese lines join without a space
            } else {
                cur += " " + l.s
            }
        }
        if !cur.isEmpty { paras.append(cur) }
        pages.append(paras.joined(separator: "\n\n"))
    }
    return pages.joined(separator: "\n\n")
}

// MARK: - OpenAI transcription
/// x (0…1) of the gap between two pages: the position crossed by the fewest text boxes; nil = single page
func gutter(of boxes: [CGRect]) -> CGFloat? {
    guard boxes.count >= 10 else { return nil }
    var best = Int.max, g: CGFloat = 0.5
    for i in 30...70 {
        let x = CGFloat(i) / 100, n = boxes.filter { $0.minX < x && $0.maxX > x }.count
        if n < best { best = n; g = x }
    }
    let left = boxes.filter { $0.midX < g }.count, right = boxes.count - left
    return best <= boxes.count / 10 && min(left, right) >= 4 ? g : nil
}

/// AI OCR of a two-page spread as two parallel requests (output-token bound, so ~2x faster)
func aiTranscribeSpread(_ cg: CGImage, _ e: Endpoint, gutter g: CGFloat?, completion: @escaping (Result<String, Error>) -> Void) {
    guard let g = g else { return aiTranscribe(cg, e, completion: completion) }
    let w = CGFloat(cg.width), h = cg.height, pad: CGFloat = 0.02
    guard let l = cg.cropping(to: CGRect(x: 0, y: 0, width: Int((g + pad) * w), height: h)),
          let r = cg.cropping(to: CGRect(x: Int((g - pad) * w), y: 0, width: Int((1 - g + pad) * w), height: h)) else {
        return aiTranscribe(cg, e, completion: completion)
    }
    var parts = [Result<String, Error>?](repeating: nil, count: 2)
    let grp = DispatchGroup(), lock = NSLock()
    for (i, img) in [l, r].enumerated() {
        grp.enter()
        aiTranscribe(img, e) { res in lock.lock(); parts[i] = res; lock.unlock(); grp.leave() }
    }
    grp.notify(queue: .global()) {
        do { completion(.success(try parts.map { try $0!.get() }.joined(separator: "\n\n"))) }
        catch { completion(.failure(error)) }
    }
}

func aiTranscribe(_ cg: CGImage, _ e: Endpoint, completion: @escaping (Result<String, Error>) -> Void) {
    let b64 = jpegData(cg, maxSide: 2048, q: 0.85).base64EncodedString()
    let prompt = """
    This is a photo of a book page (or an open two-page spread), English or Chinese, taken by a document camera; it may be slightly out of focus.
    Transcribe it in its original language — do not translate.
    Transcribe all body text in reading order (if two pages are visible: left page first, then right page). Rules:
    - Output only the transcription, no commentary.
    - Keep paragraph breaks as blank lines; join words hyphenated across line breaks.
    - Put chapter titles/headings on their own line prefixed with "## ".
    - Skip running headers and page numbers. Ignore objects that are not the book.
    - If a word is genuinely unreadable write [?] instead of guessing.
    """
    chatCompletion(e, content: [
        ["type": "text", "text": prompt],
        ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)", "detail": "high"]],
    ], completion: completion)
}

/// translates paragraph by paragraph; the result has exactly one entry per source paragraph
func translateText(_ text: String, completion: @escaping (Result<[String], Error>) -> Void) {
    let src = paragraphs(text)
    let numbered = src.enumerated().map { "[[\($0 + 1)]]\n\($1)" }.joined(separator: "\n\n")
    let prompt = """
    把下面的英文书籍内容逐段翻译成流畅、准确的简体中文。原文共 \(src.count) 段，每段以 [[编号]] 开头。要求：
    - 输出同样的 \(src.count) 段，每段以相同的 [[编号]] 开头，后接该段译文；不要合并、拆分或遗漏段落，不要任何说明。
    - 以 "## " 开头的标题保留 "## " 前缀。人名、公司名首次出现时可在括号内保留英文原文。
    - 文本来自 OCR，可能有个别错字，请按上下文理解；[?] 原样保留。
    - 若某段只是页眉、页码等残留，该段译文写「（页眉）」。

    \(numbered)
    """
    chatCompletion(Settings.translate, content: [["type": "text", "text": prompt]]) { r in
        completion(r.map { out in
            // parse [[n]] blocks; anything missing stays empty so alignment is kept
            var zh = [String](repeating: "", count: src.count)
            let re = try! NSRegularExpression(pattern: "\\[\\[(\\d+)\\]\\]")
            let ns = out as NSString
            let ms = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for (i, m) in ms.enumerated() {
                guard let n = Int(ns.substring(with: m.range(at: 1))), n >= 1, n <= src.count else { continue }
                let end = i + 1 < ms.count ? ms[i + 1].range.location : ns.length
                let body = ns.substring(with: NSRange(location: m.range.upperBound, length: end - m.range.upperBound))
                zh[n - 1] = body.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n\n", with: "\n")
            }
            if ms.isEmpty { return paragraphs(out) }          // model ignored the markers: best effort
            return zh.map { $0.isEmpty ? "（未译）" : $0 }
        })
    }
}

/// OpenAI-compatible /chat/completions; works for api.openai.com and local servers (vLLM, llama.cpp, …)
func chatCompletion(_ e: Endpoint, content: [[String: Any]], maxTokens: Int = 16384,
                    completion: @escaping (Result<String, Error>) -> Void) {
    func fail(_ m: String, _ code: Int = 0) { completion(.failure(NSError(domain: "bookcam", code: code, userInfo: [NSLocalizedDescriptionKey: m]))) }
    guard !e.model.isEmpty else { return fail("未设置模型") }
    guard let url = URL(string: e.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else { return fail("Base URL 无效") }
    var body: [String: Any] = ["model": e.model, "messages": [["role": "user", "content": content]]]
    body[e.isOpenAI ? "max_completion_tokens" : "max_tokens"] = maxTokens
    if !e.effort.isEmpty { body["reasoning_effort"] = e.effort }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"; req.timeoutInterval = 300
    if !e.apiKey.isEmpty { req.setValue("Bearer \(e.apiKey)", forHTTPHeaderField: "Authorization") }
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        if let err = err { return completion(.failure(err)) }
        guard let data = data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fail("无效响应（HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)）")
        }
        if let er = j["error"] { return fail((er as? [String: Any])?["message"] as? String ?? "\(er)", 1) }
        guard let text = ((j["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String else {
            return fail("响应中没有内容", 2)
        }
        // drop inline reasoning some local models emit
        completion(.success(text.replacingOccurrences(of: "(?s)<think>.*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
    }.resume()
}


// MARK: - Selection translation (划词翻译): select text in the page panel → popover with its meaning
/// a short selection (≤ 3 words) is explained in the context of its paragraph; anything longer is translated
func translateSelection(_ sel: String, context: String, completion: @escaping (Result<String, Error>) -> Void) {
    let ctx = context.isEmpty || context == sel ? "" : "所在段落（仅供理解语境，不要翻译）：\n\(context)\n\n"
    let prompt: String
    if sel.split(whereSeparator: { $0.isWhitespace }).count <= 3 {
        prompt = """
        下面的英文词语选自一本英文书，文本来自 OCR，可能有个别错字。用简体中文说明它在所在段落中的意思，严格按以下格式，不要其他内容：
        第 1 行：词语原形，单个单词加音标，再写词性
        第 2 行：在本段中的意思（简短）
        第 3 行（可选）：一句话补充常见用法或其他义项

        \(ctx)词语：\(sel)
        """
    } else {
        prompt = """
        把下面选自英文书籍的一段文字翻译成流畅、准确的简体中文。文本来自 OCR，可能有个别错字，请按上下文理解。只翻译「要翻译的文字」本身，不要补译段落里的其他内容；只输出译文，不要任何说明。

        \(ctx)要翻译的文字：
        \(sel)
        """
    }
    chatCompletion(Settings.translate, content: [["type": "text", "text": prompt]], maxTokens: 4000, completion: completion)
}

/// the page text view; reports selections made with the mouse (NSTextView tracks the drag inside mouseDown)
final class PageTextView: NSTextView {
    var onMouseSelection: (() -> Void)?
    var extraMenuItems: (() -> [NSMenuItem])?
    override func mouseDown(with e: NSEvent) {
        super.mouseDown(with: e)            // returns once the mouse is released
        onMouseSelection?()
    }
    override func menu(for e: NSEvent) -> NSMenu? {
        let m = super.menu(for: e) ?? NSMenu()
        let items = extraMenuItems?() ?? []
        if !items.isEmpty { m.insertItem(.separator(), at: 0); items.reversed().forEach { m.insertItem($0, at: 0) } }
        return m
    }
}

final class SelectionPopoverController: NSViewController {
    let head = NSTextField(labelWithString: ""), dict = NSTextField(wrappingLabelWithString: "")
    let body = NSTextField(wrappingLabelWithString: "")
    let copyBtn = NSButton(title: "复制译文", target: nil, action: nil)
    var width: NSLayoutConstraint!
    override func loadView() {
        head.font = .boldSystemFont(ofSize: 14); head.lineBreakMode = .byTruncatingTail; head.maximumNumberOfLines = 2
        head.cell?.wraps = true; head.cell?.truncatesLastVisibleLine = true
        dict.font = .systemFont(ofSize: 12); dict.textColor = .secondaryLabelColor
        body.font = .systemFont(ofSize: 14)
        for l in [head, dict, body] { l.preferredMaxLayoutWidth = 340; l.isSelectable = false }
        copyBtn.bezelStyle = .inline; copyBtn.controlSize = .small; copyBtn.refusesFirstResponder = true
        copyBtn.target = self; copyBtn.action = #selector(copyBody)
        let st = NSStackView(views: [head, dict, body, copyBtn])
        st.orientation = .vertical; st.alignment = .leading; st.spacing = 6
        st.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 10, right: 14)
        width = st.widthAnchor.constraint(equalToConstant: 200); width.isActive = true
        view = st
    }
    func set(head h: String, dict d: String, body b: String, ready: Bool, error: Bool = false) {
        _ = view
        head.stringValue = h; dict.stringValue = d; dict.isHidden = d.isEmpty
        body.stringValue = b; body.textColor = error ? .systemRed : ready ? .labelColor : .secondaryLabelColor
        copyBtn.isHidden = !ready || error
        // as wide as the longest line needs, at most 340pt; wrapping labels then take their height from that width
        let lines = [head, dict, body].filter { !$0.isHidden }.flatMap { l in
            l.stringValue.components(separatedBy: "\n").map { ($0 as NSString).size(withAttributes: [.font: l.font!]).width }
        }
        let w = min(340, max(120, ceil(lines.max() ?? 0) + 4))
        for l in [head, dict, body] { l.preferredMaxLayoutWidth = w }
        width.constant = w + 28
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }
    @objc func copyBody() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(body.stringValue, forType: .string)
    }
}

// MARK: - Settings: endpoints for AI OCR and translation (OpenAI or any OpenAI-compatible local server)
/// API keys in ~/Library/Application Support/BookCam/keys.json (mode 600). Not the Keychain: every rebuild of this unsigned binary
/// counts as a new app there, so macOS would block the UI with an access prompt after each build.
enum KeyStore {
    static let url = HOME.appendingPathComponent("keys.json")
    static func all() -> [String: String] {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
    }
    static func get(_ account: String) -> String? { all()[account] }
    static func set(_ account: String, _ value: String) {
        var d = all(); d[account] = value.isEmpty ? nil : value
        if let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted]) {
            FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

struct Endpoint {
    var preset: String, baseURL: String, apiKey: String, model: String
    var effort: String          // "" = don't send reasoning_effort
    var isOpenAI: Bool { baseURL.contains("api.openai.com") }
    var hostLabel: String { URL(string: baseURL)?.host ?? baseURL }
}

enum Preset: String, CaseIterable {
    case openai = "OpenAI"
    case local = "本地 AI（vLLM / llama.cpp / Ollama 等）"
    case custom = "自定义（OpenAI 兼容）"
    func values(role: String) -> Endpoint {
        switch self {
        case .openai: return Endpoint(preset: rawValue, baseURL: "https://api.openai.com/v1", apiKey: openAIKey() ?? "",
                                      model: "gpt-5.4-mini", effort: "")
        case .local:  return Endpoint(preset: rawValue, baseURL: "http://localhost:8080/v1", apiKey: "local",
                                      model: "", effort: "")
        case .custom: return Endpoint(preset: rawValue, baseURL: "http://localhost:8000/v1", apiKey: "", model: "", effort: "")
        }
    }
}

enum Settings {
    static let d = UserDefaults.standard
    static func defaults(_ role: String) -> Endpoint {
        Preset.openai.values(role: role)
    }
    static func load(_ role: String) -> Endpoint {
        let def = defaults(role)
        func v(_ k: String, _ fallback: String) -> String { d.string(forKey: "\(role).\(k)") ?? fallback }
        let preset = v("preset", def.preset)
        let presetDefaults = Preset(rawValue: preset)?.values(role: role) ?? def
        return Endpoint(preset: preset, baseURL: v("baseURL", def.baseURL),
                        apiKey: KeyStore.get(role) ?? presetDefaults.apiKey,
                        model: v("model", def.model), effort: v("effort", def.effort))
    }
    static func save(_ role: String, _ e: Endpoint) {
        d.set(e.preset, forKey: "\(role).preset"); d.set(e.baseURL, forKey: "\(role).baseURL")
        d.set(e.model, forKey: "\(role).model"); d.set(e.effort, forKey: "\(role).effort")
        KeyStore.set(role, e.apiKey)
        cache[role] = e
    }
    /// read once, refreshed on save — the UI asks for these on every redraw
    static var cache: [String: Endpoint] = [:]
    static func cached(_ role: String) -> Endpoint {
        if let e = cache[role] { return e }
        let e = load(role); cache[role] = e; return e
    }
    static var ocr: Endpoint { cached("ocr") }
    static var translate: Endpoint { cached("translate") }
}

func listModels(_ e: Endpoint, completion: @escaping (Result<[String], Error>) -> Void) {
    guard let url = URL(string: e.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/models") else {
        return completion(.failure(NSError(domain: "bookcam", code: 0, userInfo: [NSLocalizedDescriptionKey: "Base URL 无效"])))
    }
    var req = URLRequest(url: url); req.timeoutInterval = 15
    if !e.apiKey.isEmpty { req.setValue("Bearer \(e.apiKey)", forHTTPHeaderField: "Authorization") }
    URLSession.shared.dataTask(with: req) { data, _, err in
        if let err = err { return completion(.failure(err)) }
        let j = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if let e = j?["error"] { return completion(.failure(NSError(domain: "bookcam", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(e)"]))) }
        let ids = (j?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String }.sorted() ?? []
        completion(ids.isEmpty ? .failure(NSError(domain: "bookcam", code: 2, userInfo: [NSLocalizedDescriptionKey: "没有返回模型列表"])) : .success(ids))
    }.resume()
}

// MARK: - Settings window
final class SettingsWindow: NSObject, NSWindowDelegate, NSComboBoxDataSource {
    final class Section {
        let role: String, title: String
        let preset = NSPopUpButton(), url = NSTextField(), key = NSSecureTextField(), keyPlain = NSTextField()
        let model = NSComboBox(), effort = NSPopUpButton(), showKey = NSButton(checkboxWithTitle: "显示", target: nil, action: nil)
        let result = NSTextField(wrappingLabelWithString: "")
        var models: [String] = []
        init(role: String, title: String) { self.role = role; self.title = title }
        var keyValue: String { showKey.state == .on ? keyPlain.stringValue : key.stringValue }
    }
    static let efforts = ["默认（不发送）", "none", "minimal", "low", "medium", "high"]
    let sections = [Section(role: "ocr", title: "AI OCR 模型（OCR 引擎选「AI 识别」时使用，需支持图片输入）"),
                    Section(role: "translate", title: "翻译")]
    var window: NSWindow!
    let onSave: () -> Void
    let engineSeg = NSSegmentedControl(labels: ["Apple 本地识别", "AI 识别"], trackingMode: .selectOne, target: nil, action: nil)
    let engineHint = NSTextField(labelWithString: "")
    @objc func engineSegChanged() {
        engineHint.stringValue = engineSeg.selectedSegment == 0
            ? "离线、约 0.6 秒/页；模糊画面下准确率较低"
            : "用下方「AI OCR」的模型；更准，约 3–5 秒/页，需联网"
    }

    init(onSave: @escaping () -> Void) {
        self.onSave = onSave; super.init()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 620), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        window.title = "BookCam 设置"; window.isReleasedWhenClosed = false; window.delegate = self
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        let engTitle = NSTextField(labelWithString: "OCR 引擎"); engTitle.font = .boldSystemFont(ofSize: 13)
        engineSeg.target = self; engineSeg.action = #selector(engineSegChanged)
        engineHint.font = .systemFont(ofSize: 11); engineHint.textColor = .secondaryLabelColor
        let engRow = NSStackView(views: [engineSeg, engineHint]); engRow.spacing = 12
        let sep0 = NSBox(); sep0.boxType = .separator; sep0.widthAnchor.constraint(equalToConstant: 600).isActive = true
        stack.addArrangedSubview(engTitle); stack.addArrangedSubview(engRow); stack.addArrangedSubview(sep0)
        for (i, s) in sections.enumerated() {
            let t = NSTextField(labelWithString: s.title); t.font = .boldSystemFont(ofSize: 13)
            s.preset.addItems(withTitles: Preset.allCases.map(\.rawValue)); s.preset.tag = i
            s.preset.target = self; s.preset.action = #selector(presetChanged(_:))
            s.effort.addItems(withTitles: SettingsWindow.efforts)
            s.model.usesDataSource = true; s.model.dataSource = self; s.model.completes = true; s.model.numberOfVisibleItems = 15
            s.key.placeholderString = "sk-…（本地服务可填任意值，如 local）"; s.keyPlain.placeholderString = s.key.placeholderString
            s.keyPlain.isHidden = true
            s.showKey.tag = i; s.showKey.target = self; s.showKey.action = #selector(toggleKey(_:))
            s.url.placeholderString = "https://api.openai.com/v1"
            let refresh = NSButton(title: "获取列表", target: self, action: #selector(refreshModels(_:))); refresh.tag = i
            let test = NSButton(title: "测试", target: self, action: #selector(testEndpoint(_:))); test.tag = i
            s.result.textColor = .secondaryLabelColor; s.result.font = .systemFont(ofSize: 11)
            let keyBox = NSStackView(views: [s.key, s.keyPlain, s.showKey]); keyBox.spacing = 6
            let modelBox = NSStackView(views: [s.model, refresh]); modelBox.spacing = 6
            let effortBox = NSStackView(views: [s.effort, test]); effortBox.spacing = 12
            let grid = NSGridView(views: [
                [NSTextField(labelWithString: "预设"), s.preset],
                [NSTextField(labelWithString: "Base URL"), s.url],
                [NSTextField(labelWithString: "API Key"), keyBox],
                [NSTextField(labelWithString: "模型"), modelBox],
                [NSTextField(labelWithString: "推理强度"), effortBox],
                [NSGridCell.emptyContentView, s.result],
            ])
            grid.column(at: 0).xPlacement = .trailing; grid.rowSpacing = 8; grid.columnSpacing = 10
            for v in [s.url, keyBox, modelBox, s.result] as [NSView] { v.widthAnchor.constraint(equalToConstant: 480).isActive = true }
            s.key.widthAnchor.constraint(equalToConstant: 420).isActive = true
            s.keyPlain.widthAnchor.constraint(equalToConstant: 420).isActive = true
            s.model.widthAnchor.constraint(equalToConstant: 390).isActive = true
            stack.addArrangedSubview(t); stack.addArrangedSubview(grid)
            if i == 0 { let sep = NSBox(); sep.boxType = .separator; stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalToConstant: 600).isActive = true }
        }
        let note = NSTextField(wrappingLabelWithString: "API Key 保存在 ~/Library/Application Support/BookCam/keys.json（仅本人可读写）。OpenAI 用 max_completion_tokens，其他服务用 max_tokens；推理强度为「默认」时不发送该参数。")
        note.font = .systemFont(ofSize: 11); note.textColor = .tertiaryLabelColor
        note.widthAnchor.constraint(equalToConstant: 600).isActive = true
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel)); cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(save)); save.keyEquivalent = "\r"
        let btns = NSStackView(views: [cancel, save]); btns.spacing = 8
        stack.addArrangedSubview(note); stack.addArrangedSubview(btns)
        btns.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 450).isActive = true
        window.contentView = stack
    }

    func show() {
        for s in sections { fill(s, Settings.load(s.role)); s.result.stringValue = "" }
        engineSeg.selectedSegment = UserDefaults.standard.string(forKey: "ocrEngine") == "openai" ? 1 : 0; engineSegChanged()
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func fill(_ s: Section, _ e: Endpoint) {
        s.preset.selectItem(withTitle: e.preset); if s.preset.indexOfSelectedItem < 0 { s.preset.selectItem(withTitle: Preset.custom.rawValue) }
        s.url.stringValue = e.baseURL; s.key.stringValue = e.apiKey; s.keyPlain.stringValue = e.apiKey
        s.model.stringValue = e.model
        s.effort.selectItem(withTitle: e.effort.isEmpty ? SettingsWindow.efforts[0] : e.effort)
    }
    func endpoint(_ s: Section) -> Endpoint {
        let eff = s.effort.titleOfSelectedItem ?? ""
        return Endpoint(preset: s.preset.titleOfSelectedItem ?? Preset.custom.rawValue,
                        baseURL: s.url.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                        apiKey: s.keyValue.trimmingCharacters(in: .whitespacesAndNewlines),
                        model: s.model.stringValue.trimmingCharacters(in: .whitespaces),
                        effort: eff == SettingsWindow.efforts[0] ? "" : eff)
    }

    @objc func presetChanged(_ sender: NSPopUpButton) {
        let s = sections[sender.tag]
        guard let p = Preset(rawValue: sender.titleOfSelectedItem ?? "") else { return }
        fill(s, p.values(role: s.role)); s.models = []; s.result.stringValue = "已填入「\(p.rawValue)」的默认值，可修改后保存"
    }
    @objc func toggleKey(_ sender: NSButton) {
        let s = sections[sender.tag]
        if sender.state == .on { s.keyPlain.stringValue = s.key.stringValue } else { s.key.stringValue = s.keyPlain.stringValue }
        s.key.isHidden = sender.state == .on; s.keyPlain.isHidden = sender.state != .on
    }
    @objc func refreshModels(_ sender: NSButton) {
        let s = sections[sender.tag]; s.result.stringValue = "正在获取模型列表…"
        listModels(endpoint(s)) { r in DispatchQueue.main.async {
            switch r {
            case .success(let ids):
                // hide obviously non-chat models
                s.models = ids.filter { id in !["embedding", "tts", "whisper", "dall-e", "moderation", "audio", "realtime", "transcribe", "image"].contains { id.contains($0) } }
                s.model.reloadData(); s.result.stringValue = "共 \(s.models.count) 个模型，点模型框右侧箭头选择"
            case .failure(let e): s.result.stringValue = "获取失败：\(e.localizedDescription)"
            }
        } }
    }
    @objc func testEndpoint(_ sender: NSButton) {
        let s = sections[sender.tag], e = endpoint(s), t0 = Date()
        s.result.stringValue = "测试中…"
        chatCompletion(e, content: [["type": "text", "text": "Reply with exactly: OK"]], maxTokens: 2000) { r in DispatchQueue.main.async {
            let dt = String(format: "%.1fs", Date().timeIntervalSince(t0))
            switch r {
            case .success(let t): s.result.stringValue = "✓ 连接成功（\(dt)）：\(t.prefix(60))"
            case .failure(let err): s.result.stringValue = "✗ 失败（\(dt)）：\(err.localizedDescription)"
            }
        } }
    }
    @objc func save() {
        for s in sections { Settings.save(s.role, endpoint(s)) }
        UserDefaults.standard.set(engineSeg.selectedSegment == 1 ? "openai" : "apple", forKey: "ocrEngine")
        onSave(); window.close()
    }
    @objc func cancel() { window.close() }

    // NSComboBoxDataSource
    func section(for c: NSComboBox) -> Section? { sections.first { $0.model === c } }
    func numberOfItems(in c: NSComboBox) -> Int { section(for: c)?.models.count ?? 0 }
    func comboBox(_ c: NSComboBox, objectValueForItemAt i: Int) -> Any? { section(for: c)?.models[i] }
    func comboBox(_ c: NSComboBox, completedString s: String) -> String? {
        section(for: c)?.models.first { $0.lowercased().hasPrefix(s.lowercased()) }
    }
    func comboBox(_ c: NSComboBox, indexOfItemWithStringValue s: String) -> Int {
        section(for: c)?.models.firstIndex(of: s) ?? NSNotFound
    }
}

// MARK: - Camera preview view with text-box overlay
final class PreviewView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    let overlay = CAShapeLayer()
    let still = CALayer()                                   // demo mode: the still image instead of video
    let banner = CATextLayer()
    var frameSize = CGSize(width: 4, height: 3)

    init(session: AVCaptureSession) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer(); layer!.backgroundColor = NSColor.black.cgColor
        preview.videoGravity = .resizeAspect
        layer!.addSublayer(preview)
        if let demo = DEMO_IMAGE { still.contents = demo; still.contentsGravity = .resizeAspect; layer!.addSublayer(still) }
        overlay.strokeColor = NSColor.systemGreen.cgColor; overlay.fillColor = NSColor.systemGreen.withAlphaComponent(0.12).cgColor
        overlay.lineWidth = 1.5
        layer!.addSublayer(overlay)
        banner.fontSize = 18; banner.alignmentMode = .left; banner.contentsScale = 2
        banner.backgroundColor = NSColor.black.withAlphaComponent(0.6).cgColor; banner.cornerRadius = 6
        layer!.addSublayer(banner)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        preview.frame = bounds; overlay.frame = bounds; still.frame = bounds
        banner.frame = CGRect(x: 12, y: bounds.height - 44, width: min(bounds.width - 24, 560), height: 32)
        CATransaction.commit()
    }

    /// aspect-fit rect of the video inside the view (layer coords, origin bottom-left)
    var videoRect: CGRect {
        let s = min(bounds.width / frameSize.width, bounds.height / frameSize.height)
        let w = frameSize.width * s, h = frameSize.height * s
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    func show(boxes: [CGRect], color: NSColor) {   // boxes in Vision normalized coords (origin bottom-left)
        let vr = videoRect, path = CGMutablePath()
        for b in boxes {
            path.addRect(CGRect(x: vr.minX + b.minX * vr.width, y: vr.minY + b.minY * vr.height,
                                width: b.width * vr.width, height: b.height * vr.height))
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        overlay.path = path; overlay.strokeColor = color.cgColor
        overlay.fillColor = color.withAlphaComponent(0.12).cgColor
        CATransaction.commit()
    }
    func setBanner(_ s: String, _ color: NSColor) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        banner.string = "  " + s; banner.foregroundColor = color.cgColor
        CATransaction.commit()
    }
}

// MARK: - App
final class App: NSObject, NSApplicationDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    var window: NSWindow!
    let session = AVCaptureSession()
    var device: AVCaptureDevice?
    var previewView: PreviewView!
    let textView = PageTextView()
    let status = NSTextField(labelWithString: "")
    let ciContext = CIContext()
    let lock = NSLock()
    var latest: CIImage?
    var lastFrameAt = Date.distantPast
    var busy = false, ocrBusy = false
    var prevThumb: [UInt8] = [], lastSavedThumb: [UInt8] = []
    var stableCount = 0
    var lastSavedWords: Set<String> = []
    let started = Date()
    // right panel state
    let vocab = Vocab()
    var bilingual = UserDefaults.standard.object(forKey: "bilingual") as? Bool ?? true
    let bilingualBox = NSButton(checkboxWithTitle: "显示译文", target: nil, action: nil)
    var showVocab = UserDefaults.standard.bool(forKey: "showVocab")
    let vocabBox = NSButton(checkboxWithTitle: "标注生词", target: nil, action: nil)
    let selectionBox = NSButton(checkboxWithTitle: "划词翻译", target: nil, action: nil)
    let autoTranslateBox = NSButton(checkboxWithTitle: "自动翻译", target: nil, action: nil)
    let translateBtn = NSButton(title: "翻译本页", target: nil, action: nil)
    let prevBtn = NSButton(), nextBtn = NSButton()
    let pageLabel = NSTextField(labelWithString: "")
    let engineButton = NSButton(title: "", target: nil, action: nil)
    @objc func vocabChanged() {
        showVocab = vocabBox.state == .on; UserDefaults.standard.set(showVocab, forKey: "showVocab")
        renderRight(keepScroll: true)
    }
    @objc func toggleVocab() { vocabBox.state = showVocab ? .off : .on; vocabChanged() }
    @objc func autoTranslateChanged() {
        manualTranslate = autoTranslateBox.state == .off
        UserDefaults.standard.set(manualTranslate, forKey: "manualTranslate")
        setStatus(manualTranslate ? "自动翻译已关闭：点「翻译本页」才翻译" : "自动翻译已开启：每页保存后自动翻译")
        if !manualTranslate && currentZh == nil { translateCurrent() }
        updateControls()
    }

    // MARK: page history
    func pageIDs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: PAGES.path)) ?? [])
            .filter(Library.isPageFile).map { String($0.dropLast(4)) }.sorted()
    }
    func showPage(_ id: String) {
        guard let t = try? String(contentsOf: PAGES.appendingPathComponent("\(id).txt"), encoding: .utf8) else { return }
        currentTs = id; currentText = t; previewing = false; translateError = nil
        currentZh = try? String(contentsOf: PAGES.appendingPathComponent("\(id).zh.txt"), encoding: .utf8)
        renderRight()
    }
    @objc func prevPage() { let ids = pageIDs(); if let i = ids.firstIndex(of: currentTs), i > 0 { showPage(ids[i - 1]) } }
    @objc func nextPage() { let ids = pageIDs(); if let i = ids.firstIndex(of: currentTs), i < ids.count - 1 { showPage(ids[i + 1]) } }
    @objc func lastPage() { if let l = pageIDs().last { showPage(l) } }

    /// keep labels/enabled-state of the text-panel controls in sync with the current page
    func updateControls() {
        let ids = pageIDs(), i = ids.firstIndex(of: currentTs)
        if let i = i {
            let t = currentTs.split(separator: "-").last.map { s in "\(s.prefix(2)):\(s.dropFirst(2).prefix(2))" } ?? ""
            pageLabel.stringValue = "第 \(i + 1) / \(ids.count) 页 · \(t)" + (i == ids.count - 1 ? "（最新）" : "")
        } else {
            pageLabel.stringValue = previewing ? "识别中…" : ids.isEmpty ? "还没有保存的页面" : "共 \(ids.count) 页"
        }
        lockBtn.state = locked ? .on : .off
        lockBtn.image = NSImage(systemSymbolName: locked ? "lock.fill" : "lock.open", accessibilityDescription: "锁定")
        lockBtn.title = locked ? "已锁定" : "锁定"; lockBtn.imagePosition = .imageLeading; lockBtn.imageHugsTitle = true
        lockBtn.contentTintColor = locked ? .systemOrange : nil
        if locked { pageLabel.stringValue = "🔒 " + pageLabel.stringValue }
        prevBtn.isEnabled = (i ?? 0) > 0
        nextBtn.isEnabled = i.map { $0 < ids.count - 1 } ?? false
        let zhPage = isChineseText(currentText)
        translateBtn.title = zhPage ? "中文无需翻译" : translating ? "翻译中…" : (currentZh == nil ? "翻译本页" : "重新翻译")
        translateBtn.isEnabled = !zhPage && !translating && !currentText.isEmpty && !previewing
        let o = Settings.ocr, t = Settings.translate
        engineButton.title = (ocrEngine == "openai" ? "OCR: \(o.model)" : "OCR: Apple 本地") + "  ·  翻译: \(t.model)"
    }
    @objc func bilingualChanged() {
        bilingual = bilingualBox.state == .on; UserDefaults.standard.set(bilingual, forKey: "bilingual")
        if bilingual && currentZh == nil && !manualTranslate { translateCurrent() }
        renderRight(keepScroll: true)
    }
    @objc func toggleBilingual() { bilingualBox.state = bilingual ? .off : .on; bilingualChanged() }
    /// clean text for the clipboard: English, interleaved with the translation when 双语对照 is on
    @objc func copyText() {
        guard !currentText.isEmpty else { return }
        let en = paragraphs(currentText), zh = currentZh.map(paragraphs) ?? []
        var out = en.joined(separator: "\n\n")
        if bilingual && !zh.isEmpty {
            out = zh.count == en.count ? zip(en, zh).map { "\($0)\n\($1)" }.joined(separator: "\n\n")
                                       : out + "\n\n" + zh.joined(separator: "\n\n")
        }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(out, forType: .string)
        setStatus("已复制\(bilingual && !zh.isEmpty ? "双语" : "原文")文本（\(out.count) 字符）")
    }
    var currentTs = "", currentText = "", currentZh: String? = nil
    var translating = false, translateError: String? = nil
    let videoQueue = DispatchQueue(label: "video")
    let work = DispatchQueue(label: "vision", qos: .userInitiated)

    func applicationDidFinishLaunching(_ n: Notification) {
        Library.migrateAndEnsure()
        // debug: `kill -USR1 <pid>` renders the window (incl. toolbar) to ~/Library/Application Support/BookCam/.ui-snapshot.png
        signal(SIGUSR1, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sig.setEventHandler { [weak self] in self?.snapshotWindow() }
        sig.resume(); signalSource = sig
        // remember the last saved page across restarts so it isn't saved again
        if let last = (try? FileManager.default.contentsOfDirectory(atPath: PAGES.path))?.filter(Library.isPageFile).sorted().last,
           let t = try? String(contentsOf: PAGES.appendingPathComponent(last), encoding: .utf8) {
            lastSavedWords = Set(t.lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count > 3 })
            currentTs = String(last.dropLast(4)); currentText = t
            currentZh = try? String(contentsOf: PAGES.appendingPathComponent("\(currentTs).zh.txt"), encoding: .utf8)
        }
        loadPageWords()
        if DEMO_IMAGE == nil { setupCamera() }
        setupUI()
        if !currentText.isEmpty { setStatus("已载入上次保存的页面") }
        renderRight()
        session.startRunning()
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func allCameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera, .deskViewCamera],
                                         mediaType: .video, position: .unspecified).devices
    }
    /// the camera the user picked last time, else a document camera (IPEVO), else any external, else built-in
    func findCamera() -> AVCaptureDevice? {
        let found = allCameras()
        if let id = UserDefaults.standard.string(forKey: "cameraID"), let d = found.first(where: { $0.uniqueID == id }) { return d }
        return (CAMERA_NAME.isEmpty ? nil : found.first(where: { $0.localizedName.contains(CAMERA_NAME) }))
            ?? found.first(where: { $0.deviceType == .external }) ?? found.first
    }
    let cameraPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    func reloadCameraMenu() {
        let m = NSMenu()
        let cams = allCameras()
        for d in cams {
            let it = NSMenuItem(title: d.localizedName, action: #selector(cameraChosen(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = d.uniqueID
            it.image = NSImage(systemSymbolName: d.deviceType == .external ? "web.camera" : d.deviceType == .continuityCamera ? "iphone" : "camera",
                               accessibilityDescription: nil)
            m.addItem(it)
        }
        if cams.isEmpty { m.addItem(withTitle: "没有可用的摄像头", action: nil, keyEquivalent: "") }
        cameraPopup.menu = m
        if let i = m.items.firstIndex(where: { ($0.representedObject as? String) == device?.uniqueID }) { cameraPopup.selectItem(at: i) }
        cameraPopup.toolTip = "选择摄像头（会记住选择）"
    }
    @objc func cameraChosen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let d = allCameras().first(where: { $0.uniqueID == id }) else { return }
        UserDefaults.standard.set(id, forKey: "cameraID")
        if d.uniqueID != device?.uniqueID {
            prevThumb = []; stableCount = 0
            attach(d); setStatus("已切换摄像头：\(d.localizedName)")
        }
    }

    func setupCamera() {
        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        out.setSampleBufferDelegate(self, queue: videoQueue)
        session.beginConfiguration()
        if session.canAddOutput(out) { session.addOutput(out) }
        session.commitConfiguration()
        if let dev = findCamera() { attach(dev) }
        // survive unplug / replug of the document camera
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice, d.hasMediaType(.video) else { return }
            self.reloadCameraMenu()
            // re-attach when the chosen camera (or, with no choice yet, the document camera) comes back
            let wanted = UserDefaults.standard.string(forKey: "cameraID")
            guard d.uniqueID == wanted || (wanted == nil && d.deviceType == .external) || self.device == nil else { return }
            self.setStatus("摄像头已连接：\(d.localizedName)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.attach(d); self.reloadCameraMenu() }
        }
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice else { return }
            DispatchQueue.main.async { self.reloadCameraMenu() }
            guard d.uniqueID == self.device?.uniqueID else { return }
            self.setStatus("摄像头已断开，请重新插上")
            self.previewView?.setBanner("摄像头已断开", .systemRed)
        }
    }

    func attach(_ dev: AVCaptureDevice) {
        device = dev
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        if let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) { session.addInput(input) }
        // largest resolution the camera offers — more pixels = better OCR
        if let best = dev.formats.max(by: {
            let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription), b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
            return Int(a.width) * Int(a.height) < Int(b.width) * Int(b.height) }), (try? dev.lockForConfiguration()) != nil {
            dev.activeFormat = best; dev.unlockForConfiguration()
        }
        session.commitConfiguration()
        if !session.isRunning { work.async { self.session.startRunning() } }
        previewView?.preview.connection?.automaticallyAdjustsVideoMirroring = false
        previewView?.preview.connection?.isVideoMirrored = false
        reloadCameraMenu()
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let img = CIImage(cvPixelBuffer: pb)
        lock.lock(); latest = img; lastFrameAt = Date(); lock.unlock()
    }

    var ocrEngine: String = UserDefaults.standard.string(forKey: "ocrEngine") ?? "apple"
    lazy var settingsWindow: SettingsWindow = {
        let w = SettingsWindow { [weak self] in
            guard let self else { return }
            self.ocrEngine = UserDefaults.standard.string(forKey: "ocrEngine") ?? "apple"
            self.updateControls(); self.setStatus("设置已保存")
        }
        return w
    }()
    @objc func showSettings() { settingsWindow.show() }
    func updateEngineLabel() { updateControls() }
    var fontSize: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "fontSize"); return v > 0 ? CGFloat(v) : 15 }()

    func setupUI() {
        setupMenu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 860),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "BookCam"; window.subtitle = device?.localizedName ?? ""
        window.minSize = NSSize(width: 760, height: 420)
        window.setFrameAutosaveName("BookCamWindow")
        if window.frame.origin == .zero { window.center() }
        let tb = NSToolbar(identifier: "BookCamToolbar"); tb.delegate = self; tb.displayMode = .iconAndLabel
        window.toolbar = tb; window.toolbarStyle = .unified

        previewView = PreviewView(session: session)
        previewView.preview.connection?.automaticallyAdjustsVideoMirroring = false
        previewView.preview.connection?.isVideoMirrored = false

        // text
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.documentView = textView
        scroll.borderType = .noBorder
        textView.isEditable = false; textView.isSelectable = true
        textView.textContainerInset = NSSize(width: 7, height: 12)   // + 5pt line padding ≈ header's 12pt inset
        textView.autoresizingMask = [.width]; textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.onMouseSelection = { [weak self] in self?.selectionChanged() }
        textView.extraMenuItems = { [weak self] in
            guard let self = self, self.textView.selectedRange().length > 0 else { return [] }
            let i = NSMenuItem(title: "翻译所选文字", action: #selector(self.translateSelectionNow), keyEquivalent: ""); i.target = self
            return [i]
        }
        selPopover.behavior = .transient; selPopover.animates = false
        selPopover.contentViewController = selVC

        func sym(_ name: String, _ desc: String) -> NSImage? { NSImage(systemSymbolName: name, accessibilityDescription: desc) }
        func small(_ b: NSButton) -> NSButton { b.controlSize = .small; return b }

        // row 1: which page
        for (b, img, tip, sel) in [(prevBtn, "chevron.left", "上一页 ⌘[", #selector(prevPage)), (nextBtn, "chevron.right", "下一页 ⌘]", #selector(nextPage))] {
            b.image = sym(img, tip); b.bezelStyle = .texturedRounded; b.toolTip = tip; b.target = self; b.action = sel
        }
        pageLabel.font = .systemFont(ofSize: 13, weight: .medium); pageLabel.lineBreakMode = .byTruncatingTail
        let copyBtn = NSButton(title: "复制", image: sym("doc.on.doc", "复制")!, target: self, action: #selector(copyText))
        copyBtn.bezelStyle = .texturedRounded; copyBtn.toolTip = "复制本页文本（显示译文时含译文）⇧⌘C"
        lockBtn.bezelStyle = .texturedRounded; lockBtn.setButtonType(.pushOnPushOff)
        lockBtn.target = self; lockBtn.action = #selector(toggleLock)
        lockBtn.toolTip = "锁定本页（⌘K）：停留在这一页，识别切换为手动，新页不会顶替它"
        let pageRow = NSStackView(views: [prevBtn, pageLabel, nextBtn, NSView(), lockBtn, copyBtn]); pageRow.spacing = 6
        pageRow.alignment = .centerY
        for b in [prevBtn, nextBtn] { b.widthAnchor.constraint(equalToConstant: 28).isActive = true }
        lockBtn.widthAnchor.constraint(equalToConstant: 82).isActive = true

        // row 2: what to show + translation
        bilingualBox.state = bilingual ? .on : .off
        bilingualBox.target = self; bilingualBox.action = #selector(bilingualChanged); bilingualBox.toolTip = "每段原文下显示中文译文（⌘3）"
        vocabBox.state = showVocab ? .on : .off
        vocabBox.target = self; vocabBox.action = #selector(vocabChanged); vocabBox.toolTip = "高亮四级以上词汇并标注释义（⌘2）"
        selectionBox.state = selectionTranslate ? .on : .off
        selectionBox.target = self; selectionBox.action = #selector(toggleSelectionTranslate)
        selectionBox.toolTip = "在原文中选中词句即显示释义；关闭后可右键「翻译所选文字」"
        autoTranslateBox.state = manualTranslate ? .off : .on
        autoTranslateBox.target = self; autoTranslateBox.action = #selector(autoTranslateChanged)
        autoTranslateBox.toolTip = "开启：每页保存后自动翻译；关闭：点「翻译本页」才翻译"
        translateBtn.target = self; translateBtn.action = #selector(translateNow); translateBtn.toolTip = "翻译当前页（⌘T）"
        translateBtn.bezelStyle = .rounded
        let sep = NSBox(); sep.boxType = .separator
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true; sep.heightAnchor.constraint(equalToConstant: 16).isActive = true
        translateBtn.widthAnchor.constraint(equalToConstant: 104).isActive = true   // title changes don't shift the row
        let viewRow = NSStackView(views: [bilingualBox, vocabBox, selectionBox, NSView(), autoTranslateBox, translateBtn]); viewRow.spacing = 14
        // a panel dragged narrow hides this box (the menu item stays); both priorities must be below a divider drag (490)
        viewRow.setVisibilityPriority(.init(400), for: selectionBox)
        viewRow.setClippingResistancePriority(.init(450), for: .horizontal)
        viewRow.alignment = .centerY

        // bottom status bar
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingTail
        engineButton.isBordered = false; engineButton.font = .systemFont(ofSize: 11); engineButton.contentTintColor = .secondaryLabelColor
        engineButton.target = self; engineButton.action = #selector(showSettings); engineButton.toolTip = "点击更改 OCR / 翻译模型（⌘,）"
        engineButton.lineBreakMode = .byTruncatingMiddle
        let fontSeg = NSSegmentedControl(labels: ["A−", "A+"], trackingMode: .momentary, target: self, action: #selector(fontSeg(_:)))
        fontSeg.controlSize = .small; fontSeg.toolTip = "字号 ⌘− / ⌘="
        let statusBar = NSStackView(views: [status, NSView(), engineButton, fontSeg]); statusBar.spacing = 8
        statusBar.alignment = .centerY

        let headerBox = NSStackView(views: [pageRow, viewRow]); headerBox.orientation = .vertical; headerBox.spacing = 8
        headerBox.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        let line1 = NSBox(); line1.boxType = .separator; let line2 = NSBox(); line2.boxType = .separator
        let footer = NSStackView(views: [statusBar]); footer.edgeInsets = NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        let right = NSStackView(views: [headerBox, line1, scroll, line2, footer])
        right.orientation = .vertical; right.alignment = .leading; right.spacing = 0
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        for v in [headerBox, line1, scroll, line2, footer, pageRow, viewRow, statusBar] as [NSView] {
            v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for v in [headerBox, line1, scroll, line2, footer] as [NSView] { v.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true }
        for v in [pageRow, viewRow] as [NSView] { v.widthAnchor.constraint(equalTo: headerBox.widthAnchor, constant: -24).isActive = true }
        statusBar.widthAnchor.constraint(equalTo: footer.widthAnchor, constant: -24).isActive = true
        for v in [status, pageLabel, engineButton] as [NSView] { v.setContentCompressionResistancePriority(.init(100), for: .horizontal) }
        right.setClippingResistancePriority(.defaultLow, for: .horizontal)
        right.setHuggingPriority(.defaultLow, for: .horizontal)
        right.widthAnchor.constraint(greaterThanOrEqualToConstant: 412).isActive = true   // fits viewRow without selectionBox
        previewView.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true

        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .paneSplitter   // thicker, easy to grab
        split.addArrangedSubview(previewView); split.addArrangedSubview(right)
        split.setHoldingPriority(.init(250), forSubviewAt: 0)   // window resizes go to the video, text panel keeps its width
        split.setHoldingPriority(.init(260), forSubviewAt: 1)
        window.contentView = split
        split.autosaveName = "BookCamSplit"                     // remembers where you dragged the divider
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames BookCamSplit") == nil {
            split.setPosition(1000, ofDividerAt: 0)
        }
        window.makeKeyAndOrderFront(nil)
        window.subtitle = "《\(CURRENT_BOOK)》"
        reloadBookMenu()
        updateControls()
        setStatus("正在启动摄像头…")
    }
    @objc func fontSeg(_ s: NSSegmentedControl) { s.selectedSegment == 0 ? fontSmaller() : fontBigger() }

    func setStatus(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        status.stringValue = "\(f.string(from: Date()))  \(s)"
        print(status.stringValue); fflush(stdout)
    }

    func currentFrame() -> CGImage? {
        if let demo = DEMO_IMAGE { return demo }
        lock.lock(); let img = latest, at = lastFrameAt; lock.unlock()
        guard let img = img else { return nil }
        if Date().timeIntervalSince(at) > 3 {          // no fresh frames: camera gone or stalled
            previewView?.setBanner("没有画面 — 摄像头断开了？", .systemRed)
            previewView?.show(boxes: [], color: .systemGray)
            return nil
        }
        return ciContext.createCGImage(img, from: img.extent)
    }

    // every second: look at the scene
    var lastTickAt = Date()
    func tick(force: Bool = false) {
        if busy { perf("tick skipped: previous tick still running"); return }
        let t0 = Date()
        guard let cg = currentFrame() else { perf("tick: no frame"); return }
        let tFrame = ms(t0)
        let gapSinceLast = ms(lastTickAt); lastTickAt = t0
        busy = true
        previewView.frameSize = CGSize(width: cg.width, height: cg.height)
        work.async { [self] in
            let handler = VNImageRequestHandler(cgImage: cg)
            let cls = VNClassifyImageRequest()
            let txt = VNRecognizeTextRequest()
            txt.recognitionLevel = .fast; txt.recognitionLanguages = ["en-US"]   // fast pass: detection only
            let tv = Date()
            let rects = VNDetectTextRectanglesRequest()                          // script-agnostic (finds Chinese too)
            try? handler.perform([cls, txt, rects])
            let tVision = ms(tv)
            let labels = (cls.results ?? []).filter { $0.confidence > 0.3 }.map { $0.identifier }
            let latin = (txt.results ?? []).map { $0.boundingBox }, any = (rects.results ?? []).map { $0.boundingBox }
            let boxes = latin.count >= 6 || any.count <= latin.count ? latin : any
            let words = App.wordSet((txt.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " "))
            let th = thumb(cg)
            DispatchQueue.main.async { [self] in
                busy = false
                let prevThumbForLog = prevThumb
                var decision = "?"
                defer {
                    perf("tick gap=\(gapSinceLast)ms frame=\(tFrame)ms vision=\(tVision)ms total=\(ms(t0))ms | lines=\(boxes.count) grams=\(words.count) labels=\(labels.prefix(2)) motion=\(String(format: "%.1f", diff(th, prevThumbForLog))) stable=\(stableCount) → \(decision)")
                }
                let isBook = boxes.count >= 6 || (labels.contains { BOOK_LABELS.contains($0) } && boxes.count >= 2)
                let motion = diff(th, prevThumb); prevThumb = th
                stableCount = motion < 4 ? stableCount + 1 : 0
                // fast-pass text vs saved pages: same page measured 0.14–0.75, other pages ~0.01
                let sameAsSaved = diff(th, lastSavedThumb) < 6
                    || (words.count >= 30 && duplicate(of: words, threshold: 0.08, minGrams: 30) != nil)
                if Date().timeIntervalSince(started) < 3 { decision = "warmup"; previewView.setBanner("摄像头预热中…", .white); return }
                previewView.show(boxes: boxes, color: isBook ? .systemGreen : .systemOrange)

                if ocrBusy { decision = "ocr busy"; previewView.setBanner("正在识别…", .systemYellow); return }
                if force || pendingForce { decision = "FORCED OCR"; pendingForce = false; return startOCR(cg, thumb: th, words: words, boxes: boxes, forced: true) }
                decision = manualMode ? "manual" : !isBook ? "no book" : sameAsSaved ? "already saved (\(diff(th, lastSavedThumb) < 6 ? "thumb" : "text"))" : stableCount < 2 ? "waiting stable" : "START OCR"
                if locked {
                    previewView.setBanner("🔒 已锁定本页 — 点「识别本页」仍可保存新页，但不会切换", .systemOrange)
                } else if manualMode {
                    previewView.setBanner(isBook ? "手动模式 — 点「识别」或按空格 / ⌘R"
                                                 : "手动模式 — 未检测到书页（\(boxes.count) 行文字）", isBook ? .systemTeal : .white)
                } else if !isBook {
                    previewView.setBanner("未检测到书页", .white)
                } else if sameAsSaved {
                    previewView.setBanner("✓ 本页已保存，可以翻页", .systemGreen)
                } else if stableCount < 2 {
                    previewView.setBanner("检测到书页，请保持不动…", .systemYellow)
                } else if Date() < ocrCooldownUntil {
                    decision = "blurry cooldown"
                } else {
                    startOCR(cg, thumb: th, words: words, boxes: boxes)
                }
            }
        }
    }

    var manualTranslate = UserDefaults.standard.bool(forKey: "manualTranslate")
    let translateControl = NSSegmentedControl(labels: ["自动翻译", "手动翻译"], trackingMode: .selectOne, target: nil, action: nil)
    @objc func translateModeChanged() {
        manualTranslate = translateControl.selectedSegment == 1
        UserDefaults.standard.set(manualTranslate, forKey: "manualTranslate")
        setStatus(manualTranslate ? "手动翻译：只有点「翻译」才翻译" : "自动翻译：每页保存后自动翻译")
        if !manualTranslate && currentZh == nil { translateCurrent() }
    }
    @objc func translateNow() {
        if translating { setStatus("正在翻译中…"); return }
        currentZh = nil; translateError = nil          // also re-translates a page that already has a translation
        if !bilingual { bilingualBox.state = .on; bilingual = true; UserDefaults.standard.set(true, forKey: "bilingual") }
        translateCurrent(); renderRight(keepScroll: true)
    }
    var pendingForce = false
    var previewing = false
    var manualMode = UserDefaults.standard.bool(forKey: "manualMode")
    let autoControl = NSSegmentedControl(labels: ["自动", "手动"], trackingMode: .selectOne, target: nil, action: nil)
    // MARK: lock — pin the page being read; capture drops to manual so nothing replaces it
    var signalSource: DispatchSourceSignal?
    func snapshotWindow() {
        let views = [window.contentView?.superview].compactMap { $0 } + NSApp.windows.filter { $0 != window && $0.isVisible }.compactMap { $0.contentView?.superview }
        for (i, v) in views.enumerated() {
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { continue }
            v.cacheDisplay(in: v.bounds, to: rep)
            let name = i == 0 ? ".ui-snapshot.png" : ".ui-snapshot-\(i).png"
            try? rep.representation(using: .png, properties: [:])?.write(to: HOME.appendingPathComponent(name))
        }
    }
    var ocrCooldownUntil = Date.distantPast, blurryWarned = false
    // MARK: sounds — 新页 Glass · 替换为更清晰版本 Pop · 手动识别但已存过 Tink · 模糊/字太少未保存 Funk
    var soundsOn: Bool { UserDefaults.standard.object(forKey: "sounds") as? Bool ?? true }
    func sound(_ name: String) { if soundsOn { NSSound(named: name)?.play() } }
    @objc func toggleSounds(_ sender: NSMenuItem) {
        UserDefaults.standard.set(!soundsOn, forKey: "sounds"); sender.state = soundsOn ? .on : .off
        setStatus(soundsOn ? "提示音已开启" : "提示音已关闭"); sound("Glass")
    }
    var locked = false
    var manualBeforeLock = false
    let lockBtn = NSButton()
    @objc func toggleLock() {
        if !locked {
            locked = true; manualBeforeLock = manualMode
            manualMode = true; autoControl.selectedSegment = 1
            setStatus("已锁定本页并切换到手动识别；再点 🔒 解锁")
        } else {
            locked = false
            manualMode = manualBeforeLock; autoControl.selectedSegment = manualMode ? 1 : 0
            setStatus(manualMode ? "已解锁" : "已解锁，恢复自动识别")
        }
        updateControls()
    }
    @objc func autoModeChanged() {
        if locked && autoControl.selectedSegment == 0 { locked = false }   // choosing 自动 releases the lock
        manualMode = autoControl.selectedSegment == 1
        if locked { updateControls(); return }                              // temporary: don't persist
        UserDefaults.standard.set(manualMode, forKey: "manualMode")
        updateControls()
        setStatus(manualMode ? "手动模式：只有点「识别」才会识别" : "自动模式：书页放稳后自动识别")
    }
    @objc func forceOCR() {
        if ocrBusy { setStatus("上一页还在识别中…"); return }
        if busy { pendingForce = true } else { tick(force: true) }   // never drop a click
    }

    /// word trigrams: distinct pages share almost none (measured ≤0.46, usually ~0.01); re-captures of one page share >0.9
    static func wordSet(_ t: String) -> Set<String> {
        let han = t.filter(isHan)
        if han.count >= 20 && isChineseText(t) {
            let c = Array(han).map(String.init)
            return Set((0..<(c.count - 2)).map { c[$0..<$0 + 3].joined() })
        }
        let w = t.lowercased().split { !$0.isLetter }.map(String.init)
        guard w.count >= 3 else { return Set(w) }
        return Set((0..<(w.count - 2)).map { w[$0..<$0 + 3].joined(separator: " ") })
    }
    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(min(a.count, b.count))
    }
    /// ts → word set of every saved page (English .txt only)
    var pageWords: [String: Set<String>] = [:]
    func loadPageWords() {
        for f in (try? FileManager.default.contentsOfDirectory(atPath: PAGES.path)) ?? []
        where Library.isPageFile(f) {
            if let t = try? String(contentsOf: PAGES.appendingPathComponent(f), encoding: .utf8) {
                pageWords[String(f.dropLast(4))] = App.wordSet(t)
            }
        }
    }
    /// an already-saved page with (nearly) the same words, if any
    func duplicate(of w: Set<String>, threshold: Double = 0.6, minGrams: Int = 10) -> String? {
        pageWords.filter { _, pw in
            min(w.count, pw.count) >= minGrams ? App.overlap(w, pw) > threshold : w == pw
        }.max { App.overlap(w, $0.value) < App.overlap(w, $1.value) }?.key
    }
    /// book.md / book.zh.md are regenerated from pages/ so replaced pages never leave duplicates behind
    func rebuildMD() {
        let fm = FileManager.default
        let ids = ((try? fm.contentsOfDirectory(atPath: PAGES.path)) ?? [])
            .filter(Library.isPageFile).map { String($0.dropLast(4)) }.sorted()
        for (name, ext) in [("book.md", ".txt"), ("book.zh.md", ".zh.txt")] {
            let body = ids.compactMap { id -> String? in
                guard let t = try? String(contentsOf: PAGES.appendingPathComponent(id + ext), encoding: .utf8) else { return nil }
                return "<!-- page \(id) -->\n\n\(t.trimmingCharacters(in: .whitespacesAndNewlines))\n"
            }.joined(separator: "\n\n")
            try? body.write(to: BOOK_DIR.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        // bilingual edition: each English paragraph followed by its translation
        let bi = ids.compactMap { id -> String? in
            guard let en = try? String(contentsOf: PAGES.appendingPathComponent(id + ".txt"), encoding: .utf8) else { return nil }
            let zh = (try? String(contentsOf: PAGES.appendingPathComponent(id + ".zh.txt"), encoding: .utf8)).map(paragraphs) ?? []
            let ep = paragraphs(en)
            let body = zh.count == ep.count ? zip(ep, zh).map { "\($0)\n\n> \($1)" }.joined(separator: "\n\n")
                                            : ep.joined(separator: "\n\n") + (zh.isEmpty ? "" : "\n\n> " + zh.joined(separator: "\n>\n> "))
            return "<!-- page \(id) -->\n\n\(body)\n"
        }.joined(separator: "\n\n")
        try? bi.write(to: BOOK_DIR.appendingPathComponent("book.bilingual.md"), atomically: true, encoding: .utf8)
    }



    // MARK: selection translation (划词翻译)
    var selectionTranslate = UserDefaults.standard.object(forKey: "selectionTranslate") as? Bool ?? true
    let selPopover = NSPopover(), selVC = SelectionPopoverController()
    var selCache: [String: String] = [:], selPending: Set<String> = [], selKey = ""
    var selectionMenuItem: NSMenuItem?
    /// shared by the panel checkbox and the 显示 menu item
    @objc func toggleSelectionTranslate() {
        selectionTranslate.toggle()
        selectionBox.state = selectionTranslate ? .on : .off; selectionMenuItem?.state = selectionBox.state
        UserDefaults.standard.set(selectionTranslate, forKey: "selectionTranslate")
        if !selectionTranslate { selPopover.close() }
        setStatus(selectionTranslate ? "划词翻译已开启：在原文中选中词句即显示释义" : "划词翻译已关闭：可右键「翻译所选文字」")
    }
    func selectionChanged() { if selectionTranslate { showSelectionTranslation(auto: true) } }
    @objc func translateSelectionNow() { showSelectionTranslation(auto: false) }
    /// the selected English text, without inline glosses, translations and banners (only body-text runs are kept)
    func selectedEnglish(_ r: NSRange) -> String {
        guard let ts = textView.textStorage, NSMaxRange(r) <= ts.length else { return "" }
        var s = ""
        ts.enumerateAttribute(.foregroundColor, in: r) { v, rr, _ in
            if (v as? NSColor) == NSColor.labelColor { s += (ts.string as NSString).substring(with: rr) }
        }
        return s.replacingOccurrences(of: "(\\p{L})-\n(\\p{Ll})", with: "$1$2", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols).subtracting(CharacterSet(charactersIn: "'’")))
    }
    func contextParagraph(for sel: String) -> String {
        func norm(_ t: String) -> String {
            t.replacingOccurrences(of: "(\\p{L})-\n(\\p{Ll})", with: "$1$2", options: .regularExpression)
                .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        return paragraphs(currentText).map(norm).first { $0.contains(sel) } ?? ""
    }
    /// local dictionary line for a single word (the vocab lists only cover words above CET-4)
    func dictLine(_ sel: String) -> String {
        let w = sel.lowercased()
        guard !w.isEmpty, w.allSatisfy({ $0.isLetter }) else { return "" }
        let tagger = NLTagger(tagSchemes: [.lemma]); tagger.string = w
        let lemma = tagger.tag(at: w.startIndex, unit: .word, scheme: .lemma).0?.rawValue.lowercased() ?? w
        guard case .some(.some(let e)) = vocab.lookup(w, lemma), !e.gloss.isEmpty else { return "" }
        return "[\(e.level)] \(e.gloss)"
    }
    func showSelectionTranslation(auto: Bool) {
        let r = textView.selectedRange()
        guard r.length > 0 else { return }
        let sel = selectedEnglish(r)
        let latin = sel.filter { $0.isASCII && $0.isLetter }.count
        guard latin >= 2, hanCount(sel) * 2 < latin, sel.count <= 3000 else {
            if !auto { setStatus(sel.count > 3000 ? "所选文字太长（最多 3000 字符）" : "所选内容没有英文，无需翻译") }
            return
        }
        let ctx = contextParagraph(for: sel), key = sel + "\u{1}" + ctx
        if auto && selPopover.isShown && key == selKey { return }          // clicked inside the same selection
        selKey = key
        let head = sel.count > 120 ? String(sel.prefix(120)) + "…" : sel, dict = dictLine(sel)
        if let t = selCache[key] { selVC.set(head: head, dict: dict, body: t, ready: true) }
        else { selVC.set(head: head, dict: dict, body: "翻译中…（\(Settings.translate.model)）", ready: false) }
        // anchor on the last line of the selection, where the mouse usually is
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            let g = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            var rect = lm.boundingRect(forGlyphRange: g, in: tc)
            let last = lm.lineFragmentRect(forGlyphAt: max(g.location, NSMaxRange(g) - 1), effectiveRange: nil)
            rect = rect.intersection(last).isEmpty ? rect : rect.intersection(last)
            rect = rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
            rect = rect.intersection(textView.visibleRect).isEmpty ? NSRect(x: textView.visibleRect.midX, y: textView.visibleRect.midY, width: 1, height: 1) : rect.intersection(textView.visibleRect)
            if selPopover.isShown { selPopover.positioningRect = rect }
            else { selPopover.show(relativeTo: rect, of: textView, preferredEdge: .maxY) }
        }
        guard selCache[key] == nil, !selPending.contains(key) else { return }
        selPending.insert(key)
        let t0 = Date()
        translateSelection(sel, context: ctx) { [self] res in
            DispatchQueue.main.async { [self] in
                selPending.remove(key)
                perf("selection translate \(sel.count) chars \(ms(t0))ms")
                switch res {
                case .success(let t): selCache[key] = t
                    if selKey == key { selVC.set(head: head, dict: dict, body: t, ready: true) }
                case .failure(let e):
                    if selKey == key { selVC.set(head: head, dict: dict, body: "翻译失败：\(e.localizedDescription)", ready: true, error: true) }
                }
                if selKey == key && selPopover.isShown { selPopover.contentSize = selVC.preferredContentSize }
            }
        }
    }

    func renderRight(keepScroll: Bool = false) {
        let font = NSFont(name: "Georgia", size: fontSize) ?? .systemFont(ofSize: fontSize)
        let plain: (String, NSColor) -> NSAttributedString = { s, c in
            NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: c]) }
        let attr: NSAttributedString
        if currentText.isEmpty {
            attr = plain("Waiting for a book page…", .secondaryLabelColor)
        } else {
            let en = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            let enParas = paragraphs(en), zhBook = isChineseText(en)
            let zhParas = currentZh.map(paragraphs) ?? []
            let zhAttr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.secondaryLabelColor]
            let aligned = bilingual && zhParas.count == enParas.count
            let out = NSMutableAttributedString()
            if previewing {
                out.append(NSAttributedString(string: "⚡️ 快速预览（Apple OCR）— AI 识别中，完成后自动替换并翻译\n\n",
                    attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.systemOrange]))
            } else if bilingual && currentZh == nil && !zhBook {     // translation state banner
                let note = translating ? "⏳ 正在翻译…" : translateError.map { "⚠️ 翻译失败：\($0)（点「翻译」/ ⌘T 重试）" }
                    ?? (manualTranslate ? "本页尚未翻译 — 点「翻译」或按 ⌘T" : "本页尚未翻译")
                out.append(NSAttributedString(string: note + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: translateError == nil ? NSColor.secondaryLabelColor : NSColor.systemRed]))
            }
            if zhBook {                                   // Chinese book: just the text, nothing to translate or gloss
                out.append(NSAttributedString(string: enParas.joined(separator: "\n\n"),
                    attributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.labelColor]))
            }
            let zhInline = aligned ? zhParas.map { NSAttributedString(string: $0, attributes: zhAttr) } : nil
            if zhBook {
            } else if showVocab {
                out.append(vocab.annotate(en, font: font, after: zhInline))
            } else if let zi = zhInline {
                for (i, p) in enParas.enumerated() {
                    out.append(plain(p + "\n", .labelColor)); out.append(zi[i])
                    if i < enParas.count - 1 { out.append(plain("\n\n", .labelColor)) }
                }
            } else {
                out.append(plain(enParas.joined(separator: "\n\n"), .labelColor))
            }
            if bilingual && !aligned && !zhParas.isEmpty {   // old whole-page translation: show it after the text
                out.append(NSAttributedString(string: "\n\n——— 译文（段落未对齐，点「翻译」可重新逐段翻译）———\n\n",
                                              attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.tertiaryLabelColor]))
                out.append(NSAttributedString(string: zhParas.joined(separator: "\n\n"), attributes: zhAttr))
            }
            attr = out
        }
        if !keepScroll { selPopover.close() }   // new page: the popover's text is gone
        defer { updateControls() }
        let pos = textView.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let docH = max(1, textView.frame.height)
        // one fixed line height for every line (glosses and CJK otherwise make rows uneven)
        let styled = NSMutableAttributedString(attributedString: attr)
        func style(_ h: CGFloat) -> NSParagraphStyle {
            let ps = NSMutableParagraphStyle(); ps.minimumLineHeight = round(h); ps.maximumLineHeight = round(h); return ps
        }
        let fs = fontSize, body = style(fs * 1.6), gap = style(fs * 0.55)
        let ns = styled.string as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byParagraphs, .substringNotRequired]) { _, r, er, _ in
            let st: NSParagraphStyle
            if r.length == 0 { st = gap }                                   // blank line between paragraphs
            else {
                let f = (styled.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont)?.pointSize ?? fs
                st = f < fs * 0.9 ? style(f * 1.7) : body                 // small banner/legend lines keep their own height
            }
            styled.addAttribute(.paragraphStyle, value: st, range: er)
        }
        textView.textStorage?.setAttributedString(styled)
        if keepScroll {   // keep roughly the same place in the text after a font change
            textView.layoutManager?.ensureLayout(for: textView.textContainer!)
            textView.scroll(NSPoint(x: 0, y: pos / docH * textView.frame.height))
        } else { textView.scrollToBeginningOfDocument(nil) }
    }

    /// translate in parallel chunks of 2 paragraphs and show each chunk as soon as it arrives
    func translateCurrent() {
        guard !translating, currentZh == nil, !currentText.isEmpty, !previewing else { return }
        if isChineseText(currentText) { setStatus("中文页面，无需翻译"); return }
        translating = true; translateError = nil
        let ts = currentTs, src = paragraphs(currentText)
        let chunkSize = 2
        let chunks = stride(from: 0, to: src.count, by: chunkSize).map { Array(src[$0..<min($0 + chunkSize, src.count)]) }
        var parts = [[String]?](repeating: nil, count: chunks.count)
        var failed: String? = nil, remaining = chunks.count
        let tTr = Date(); perf("translate start \(ts) via \(Settings.translate.model): \(src.count) paras in \(chunks.count) parallel chunks")
        setStatus("正在翻译（\(Settings.translate.model)）…")
        func assemble() -> String {
            zip(chunks, parts).flatMap { c, p in p ?? c.map { _ in "⏳ …" } }.joined(separator: "\n\n")
        }
        for (i, c) in chunks.enumerated() {
            translateText(c.joined(separator: "\n\n")) { [self] r in
                DispatchQueue.main.async { [self] in
                    remaining -= 1
                    switch r {
                    case .success(let z) where z.count == c.count: parts[i] = z
                    case .success(let z): parts[i] = (z + Array(repeating: "（未译）", count: c.count)).prefix(c.count).map { $0 }
                    case .failure(let e): failed = e.localizedDescription; parts[i] = c.map { _ in "（翻译失败）" }
                    }
                    perf("translate chunk \(i + 1)/\(chunks.count) at \(ms(tTr))ms\(failed.map { " error: \($0)" } ?? "")")
                    guard ts == currentTs else { if remaining == 0 { translating = false }; return }
                    currentZh = assemble()
                    if remaining == 0 {
                        translating = false
                        perf("translate done \(ts) in \(ms(tTr))ms \(src.count) paras\(failed == nil ? "" : " (with errors)")")
                        if let f = failed { translateError = f; setStatus("部分段落翻译失败：\(f)") }
                        else { setStatus("翻译完成（\(String(format: "%.1f", Date().timeIntervalSince(tTr))) 秒）") }
                        try? (assemble() + "\n").write(to: PAGES.appendingPathComponent("\(ts).zh.txt"), atomically: true, encoding: .utf8)
                        rebuildMD()
                    }
                    if bilingual { renderRight(keepScroll: true) }
                }
            }
        }
        if chunks.isEmpty { translating = false }
        if bilingual { renderRight(keepScroll: true) }
    }

    func startOCR(_ cg: CGImage, thumb th: [UInt8], words: Set<String>, boxes: [CGRect] = [], forced: Bool = false) {
        ocrBusy = true
        let tOCR = Date()
        perf("ocr start engine=\(ocrEngine == "openai" ? "AI \(Settings.ocr.model)" : "apple")")
        previewView.setBanner("正在识别…", .systemYellow)
        let newTs = { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
        let finish: (String, String) -> Void = { [self] text, engine in
            perf("ocr done via \(engine) in \(ms(tOCR))ms, \(wordCount(text)) words\(isChineseText(text) ? " [zh]" : "")")
            let conf = LAST_OCR_CONF
            DispatchQueue.main.async { [self] in
                // out of focus (camera still hunting, page moving): don't save junk; retry shortly with a new frame
                if engine.contains("Apple") && conf < 0.5 && !forced && wordCount(text) >= 15 {
                    ocrBusy = false; previewing = false; ocrCooldownUntil = Date().addingTimeInterval(2)
                    perf("ocr rejected: blurry (confidence \(String(format: "%.2f", conf)))")
                    if !blurryWarned { sound("Funk"); blurryWarned = true }          // once per blurry spell, not every retry
                    setStatus("画面模糊（识别置信度 \(Int(conf * 100))%），未保存 — 稍候自动重试，或点「识别本页」强制保存")
                    previewView.setBanner("画面模糊，等待对焦…", .systemOrange)
                    return
                }
                ocrBusy = false; previewing = false; lastSavedThumb = th; lastSavedWords = words; blurryWarned = false
                let ws = App.wordSet(text), nWords = wordCount(text)
                if nWords < 15 && !forced {    // a hand, a cover, clutter — not a page worth saving
                    lastSavedThumb = th
                    setStatus("只识别到 \(nWords) 个词，未保存（可点「识别本页」强制保存）"); sound("Funk")
                    previewView.setBanner("文字太少，未保存", .systemOrange)
                    return
                }
                let shown = (currentTs, currentText, currentZh)      // restored if the page is locked
                var ts = newTs, msg: String
                if let dup = duplicate(of: ws) {
                    ts = dup
                    let old = (try? String(contentsOf: PAGES.appendingPathComponent("\(dup).txt"), encoding: .utf8)) ?? ""
                    if ws.count > (pageWords[dup]?.count ?? 0) {          // better capture of the same page → replace it
                        try? jpegData(cg).write(to: PAGES.appendingPathComponent("\(dup).jpg"))
                        try? (text + "\n").write(to: PAGES.appendingPathComponent("\(dup).txt"), atomically: true, encoding: .utf8)
                        try? FileManager.default.removeItem(at: PAGES.appendingPathComponent("\(dup).zh.txt"))
                        pageWords[dup] = ws; currentText = text; currentZh = nil
                        msg = "这页之前存过，已替换为更清晰的版本（\(nWords) 词）"; sound("Pop")
                    } else {
                        currentText = old
                        currentZh = try? String(contentsOf: PAGES.appendingPathComponent("\(dup).zh.txt"), encoding: .utf8)
                        msg = "这页之前已保存过，保留原来的版本"; if forced { sound("Tink") }
                    }
                } else {
                    try? jpegData(cg).write(to: PAGES.appendingPathComponent("\(ts).jpg"))
                    try? (text + "\n").write(to: PAGES.appendingPathComponent("\(ts).txt"), atomically: true, encoding: .utf8)
                    pageWords[ts] = ws; currentText = text; currentZh = nil
                    msg = "已保存新页面（\(nWords) 词，\(engine)）"
                    sound("Glass")
                }
                rebuildMD(); reloadBookMenu()
                if locked {
                    (currentTs, currentText, currentZh) = shown
                    updateControls()
                    setStatus(msg + "（已锁定，仍显示当前页；解锁或用 ▶ 查看新页）")
                    previewView.setBanner("✓ 已保存（锁定中，未切换）", .systemGreen)
                    return
                }
                currentTs = ts; translateError = nil
                renderRight()
                if !manualTranslate { translateCurrent() }
                setStatus(msg)
                previewView.setBanner("✓ 已保存，可以翻页", .systemGreen)
            }
        }
        if ocrEngine == "openai" {
            let ep = Settings.ocr, g = gutter(of: boxes)
            setStatus("正在识别（\(ep.model)\(g != nil ? "，左右页并行" : "")）…")
            // show a quick Apple OCR preview while the AI result is on its way
            work.async { [self] in
                let tp = Date(), preview = localOCR(cg)
                perf("preview (apple) in \(ms(tp))ms")
                DispatchQueue.main.async { [self] in
                    guard ocrBusy, !locked else { return }    // AI already finished, or page is locked
                    previewing = true; currentText = preview; currentZh = nil; translateError = nil
                    renderRight()
                }
            }
            aiTranscribeSpread(cg, ep, gutter: g) { [self] r in
                switch r {
                case .success(let t): finish(t.trimmingCharacters(in: .whitespacesAndNewlines), ep.model)
                case .failure(let e):
                    DispatchQueue.main.async { self.setStatus("AI 识别失败（\(e.localizedDescription)），改用 Apple 识别") }
                    work.async { finish(self.localOCR(cg), "Apple Vision") }
                }
            }
        } else {
            setStatus("正在识别（Apple）…")
            work.async { [self] in finish(localOCR(cg), "Apple Vision") }
        }
    }

    func localOCR(_ cg: CGImage) -> String { appleOCR(cg) }

    @objc func doFocus() {
        guard let d = device else { return }
        if d.isFocusModeSupported(.autoFocus), (try? d.lockForConfiguration()) != nil {
            d.focusMode = .autoFocus; d.unlockForConfiguration()
            setStatus("已触发自动对焦")
        } else {
            setStatus("这个摄像头不支持软件对焦，请按镜头上的对焦键")
        }
    }
    func setFont(_ v: CGFloat) {
        fontSize = min(36, max(10, v)); UserDefaults.standard.set(Double(fontSize), forKey: "fontSize")
        renderRight(keepScroll: true); setStatus("字号 \(Int(fontSize))")
    }
    @objc func fontBigger() { setFont(fontSize + 1) }
    @objc func fontSmaller() { setFont(fontSize - 1) }
    @objc func fontReset() { setFont(15) }

    func setupMenu() {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title); items.forEach(m.addItem)
            let it = NSMenuItem(); it.submenu = m; main.addItem(it)
        }
        func item(_ t: String, _ a: Selector, _ k: String, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.target = target; return i
        }
        sub("BookCam", [item("关于 BookCam", #selector(showAbout), "", target: self), .separator(),
                        item("设置…", #selector(showSettings), ",", target: self), .separator(),
                        item("退出 BookCam", #selector(NSApplication.terminate(_:)), "q")])
        sub("项目", [item("新建项目…", #selector(newProject), "n", target: self), item("打开文件夹…", #selector(openProject), "o", target: self),
                   item("在 Finder 中显示", #selector(revealLibrary), "", target: self)])
        var cam = [item("识别本页", #selector(forceOCR), "r", target: self), item("翻译本页", #selector(translateNow), "t", target: self)]
        if device?.isFocusModeSupported(.autoFocus) == true { cam += [.separator(), item("自动对焦", #selector(doFocus), "", target: self)] }
        sub("识别", cam)
        let copyAll = item("复制全部文本", #selector(copyText), "c", target: self); copyAll.keyEquivalentModifierMask = [.command, .shift]
        // the standard editing items: without 粘贴/剪切 in the menu, ⌘V/⌘X do nothing in text fields (API key, URL)
        let redo = item("重做", Selector(("redo:")), "z"); redo.keyEquivalentModifierMask = [.command, .shift]
        sub("编辑", [item("撤销", Selector(("undo:")), "z"), redo, .separator(),
                     item("剪切", #selector(NSText.cut(_:)), "x"), item("拷贝", #selector(NSText.copy(_:)), "c"),
                     item("粘贴", #selector(NSText.paste(_:)), "v"), item("删除", #selector(NSText.delete(_:)), ""),
                     item("全选", #selector(NSText.selectAll(_:)), "a"), .separator(), copyAll])
        sub("显示", [item("放大字号", #selector(fontBigger), "=", target: self), { let i = item("放大字号", #selector(fontBigger), "+", target: self); i.isHidden = true; return i }(),
                     item("缩小字号", #selector(fontSmaller), "-", target: self), item("默认字号", #selector(fontReset), "0", target: self),
                     .separator(),
                     item("标注生词", #selector(toggleVocab), "2", target: self),
                     { let it = item("提示音", #selector(toggleSounds(_:)), "", target: self); it.state = soundsOn ? .on : .off; return it }(),
                     item("显示译文", #selector(toggleBilingual), "3", target: self),
                     { let it = item("划词翻译", #selector(toggleSelectionTranslate), "", target: self); it.state = selectionTranslate ? .on : .off; selectionMenuItem = it; return it }(),
                     .separator(),
                     item("上一页", #selector(prevPage), "[", target: self), item("下一页", #selector(nextPage), "]", target: self),
                     item("最新一页", #selector(lastPage), "l", target: self), .separator(),
                     item("锁定 / 解锁本页", #selector(toggleLock), "k", target: self)])
        NSApp.mainMenu = main
    }


    @objc func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "BookCam", .applicationVersion: APP_VERSION,
            .credits: NSAttributedString(string: "用文档摄像头读英文书：自动识别、逐段翻译、双语对照、生词标注。\nhttps://github.com/c4pt0r/BookCam",
                                         attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]),
        ])
    }
    @objc func openFolder() { NSWorkspace.shared.open(PROJECT) }

    /// called after the save folder changed in Settings
    func dataDirChanged() {
        try? FileManager.default.createDirectory(at: PAGES, withIntermediateDirectories: true)
        pageWords = [:]; loadPageWords()
        currentTs = ""; currentText = ""; currentZh = nil; lastSavedThumb = []
        if let last = (try? FileManager.default.contentsOfDirectory(atPath: PAGES.path))?
            .filter(Library.isPageFile).sorted().last,
           let t = try? String(contentsOf: PAGES.appendingPathComponent(last), encoding: .utf8) {
            currentTs = String(last.dropLast(4)); currentText = t
            currentZh = try? String(contentsOf: PAGES.appendingPathComponent("\(currentTs).zh.txt"), encoding: .utf8)
        }
        renderRight()
        window?.subtitle = "《\(CURRENT_BOOK)》"
        reloadBookMenu()
    }

    // MARK: projects (one folder per book)
    let bookPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    func reloadBookMenu() {
        let m = NSMenu()
        for u in Library.recent() {
            let it = NSMenuItem(title: u.lastPathComponent, action: #selector(projectChosen(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = u
            let a = NSMutableAttributedString(string: "📖 \(u.lastPathComponent)")
            a.append(NSAttributedString(string: "   \(Library.pageCount(u)) 页", attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 11)]))
            it.attributedTitle = a; it.toolTip = u.path
            m.addItem(it)
        }
        m.addItem(.separator())
        for (t, sel) in [("新建项目…", #selector(newProject)), ("打开文件夹…", #selector(openProject)), ("在 Finder 中显示", #selector(revealLibrary))] {
            let it = NSMenuItem(title: t, action: sel, keyEquivalent: ""); it.target = self; m.addItem(it)
        }
        bookPopup.menu = m
        if let i = m.items.firstIndex(where: { ($0.representedObject as? URL)?.path == PROJECT.path }) { bookPopup.selectItem(at: i) }
        bookPopup.toolTip = "当前项目：\(PROJECT.path)"
    }
    func switchProject(_ u: URL, note: String? = nil) {
        guard !ocrBusy else { setStatus("正在识别，请稍后再切换"); reloadBookMenu(); return }
        Library.open(u)
        dataDirChanged()
        setStatus(note ?? "已打开《\(u.lastPathComponent)》（\(Library.pageCount(u)) 页）")
    }
    @objc func projectChosen(_ sender: NSMenuItem) {
        guard let u = sender.representedObject as? URL else { return }
        if u.path != PROJECT.path { switchProject(u) } else { reloadBookMenu() }
    }
    @objc func newProject() {
        defer { reloadBookMenu() }
        let p = NSSavePanel(); p.title = "新建项目"; p.message = "为这本书新建一个文件夹，识别的书页会保存在里面"
        p.nameFieldLabel = "书名："; p.nameFieldStringValue = "新书"; p.prompt = "创建"; p.canCreateDirectories = true
        p.directoryURL = PROJECT.deletingLastPathComponent()
        guard p.runModal() == .OK, let u = p.url else { return }
        try? FileManager.default.createDirectory(at: u.appendingPathComponent("pages"), withIntermediateDirectories: true)
        switchProject(u, note: "已新建《\(u.lastPathComponent)》，开始识别吧")
    }
    @objc func openProject() {
        defer { reloadBookMenu() }
        let p = NSOpenPanel(); p.title = "打开文件夹"; p.message = "选择一本书的文件夹（含 pages/），或直接选存放书页的文件夹"
        p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = "打开"
        p.directoryURL = PROJECT.deletingLastPathComponent()
        guard p.runModal() == .OK, let u = p.url else { return }
        let n = Library.pageCount(u)
        switchProject(u, note: n > 0 ? "已打开《\(u.lastPathComponent)》，载入 \(n) 页" : "《\(u.lastPathComponent)》里还没有书页，识别的页面会保存到 pages/")
        if n > 0 { rebuildMD() }
    }
    @objc func revealLibrary() { reloadBookMenu(); NSWorkspace.shared.activateFileViewerSelecting([PROJECT]) }
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--translate-test" {
    let t = try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8), t0 = Date()
    translateText(t) { r in
        let zh = try! r.get(), en = paragraphs(t)
        print("en paras \(en.count), zh paras \(zh.count), untranslated \(zh.filter { $0 == "（未译）" }.count), \(String(format: "%.1fs", Date().timeIntervalSince(t0)))")
        for (e, z) in zip(en, zh).prefix(3) { print("EN:", e.prefix(90)); print("ZH:", z.prefix(50)) }
        let a = Vocab().annotate(t.trimmingCharacters(in: .whitespacesAndNewlines), font: .systemFont(ofSize: 15),
                                 after: zh.map { NSAttributedString(string: "《\($0.prefix(12))》") }).string
        print("--- annotated+bilingual view ---"); print(a.prefix(900))
        exit(0)
    }
    dispatchMain()
}
if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--select-test" {   // --select-test "word" [context]
    let t0 = Date()
    translateSelection(CommandLine.arguments[2], context: CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "") { r in
        print(String(format: "%.1fs", Date().timeIntervalSince(t0))); print((try? r.get()) ?? "\(r)"); exit(0)
    }
    dispatchMain()
}
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--endpoint-test" {
    let g = DispatchGroup()
    for role in ["ocr", "translate"] {
        let e = Settings.load(role); g.enter(); g.enter(); let t0 = Date()
        chatCompletion(e, content: [["type": "text", "text": "Reply with exactly: OK"]], maxTokens: 2000) { r in
            print(role, e.preset, e.model, "@", e.hostLabel, "effort=\(e.effort.isEmpty ? "-" : e.effort)", "key=\(e.apiKey.isEmpty ? "none" : "set")",
                  String(format: "%.1fs", Date().timeIntervalSince(t0)), r); g.leave() }
        listModels(e) { r in print(role, "models:", (try? r.get().count).map(String.init) ?? "\(r)"); g.leave() }
    }
    g.notify(queue: .main) { exit(0) }; dispatchMain()
}
if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--ocr-test" {   // several images: in order, like page turns
    for (i, path) in CommandLine.arguments.dropFirst(2).enumerated() {
        let img = NSImage(contentsOfFile: path)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
        let t = appleOCR(img)
        if CommandLine.arguments.count > 3 { print("=== \(path) [\(isChineseText(t) ? "zh" : "en")]") }
        print(t); if i < CommandLine.arguments.count - 3 { print() }
    }
    exit(0)
}
if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--vocab-test" {
    let t = try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
    let a = Vocab().annotate(t, font: .systemFont(ofSize: 15)).string
    print(a.components(separatedBy: "——— 本页生词").last!); exit(0)
}
// MARK: - Toolbar: how pages get captured (the main action) + folder / settings
extension NSToolbarItem.Identifier {
    static let book = Self("book"), camera = Self("camera")
    static let captureMode = Self("captureMode"), capture = Self("capture"), folder = Self("folder"), settings = Self("settings")
}
extension App: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [.book, .camera, .space, .captureMode, .capture, .flexibleSpace, .folder, .settings] }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(t) }
    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar f: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case .book:
            bookPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
            item.view = bookPopup; item.label = "当前项目"
        case .camera:
            reloadCameraMenu()
            cameraPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
            item.view = cameraPopup; item.label = "摄像头"
        case .captureMode:
            autoControl.selectedSegment = manualMode ? 1 : 0
            autoControl.target = self; autoControl.action = #selector(autoModeChanged)
            autoControl.toolTip = "自动：书页放稳后自动识别并保存\n手动：只有点「识别本页」才识别"
            item.view = autoControl; item.label = "识别方式"
        case .capture:
            let b = NSButton(title: "识别本页", image: NSImage(systemSymbolName: "text.viewfinder", accessibilityDescription: nil)!,
                             target: self, action: #selector(forceOCR))
            b.imagePosition = .imageLeading; b.bezelColor = .controlAccentColor; b.keyEquivalent = " "
            b.toolTip = "立即识别镜头下的页面（空格 / ⌘R）"
            item.view = b; item.label = "识别"
        case .folder:
            item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil); item.label = "打开文件夹"
            item.target = self; item.action = #selector(openFolder); item.toolTip = "在 Finder 中打开当前项目的文件夹"
        case .settings:
            item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil); item.label = "设置"
            item.target = self; item.action = #selector(showSettings); item.toolTip = "OCR 引擎、模型、API Key、保存位置（⌘,）"
        default: return nil
        }
        return item
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
