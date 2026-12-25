import BookqCore
import CoreFoundation
import Foundation
import Observation

/// Folder names by how they are read: しおかぜ, シオカゼ and shiokaze all
/// find 潮風の町, and it stands between さくら and 灯台.
///
/// Readings come from the system's Japanese dictionary, which takes too
/// long for a large library on the main actor: `TitleReadings` builds the
/// index elsewhere. A name the index does not know is matched as it is
/// written and has no place in the order.
///
/// Keyed by `String` on purpose: the NFC and NFD spellings of a name are
/// two folders but have one reading.
struct TitleIndex: Equatable, Sendable {
    private struct Entry: Equatable {
        /// The name as written and as read, both folded.
        var written, read: String
        /// Where the name stands among all names of the index.
        var place: Int
    }
    private var entries: [String: Entry] = [:]

    init(_ names: Set<String>) {
        // One tokenizer for all names: making one costs far more than
        // reading a name does.
        let tokenizer = CFStringTokenizerCreate(
            nil, "" as CFString, CFRange(), kCFStringTokenizerUnitWordBoundary,
            Self.japanese as CFLocale)
        let read = names.map { name in
            let reading = tokenizer.map { Self.kana(name, $0) } ?? name
            return (name: name, reading: reading, order: Self.order(reading))
        }
        // The order of a Japanese bookshelf: by reading, numbers by their
        // size, and names that are read alike as they are written.
        let inOrder = read.sorted { a, b in
            let order = a.order.compare(b.order, options: .numeric, locale: Self.japanese)
            return order == .orderedSame ? a.name < b.name : order == .orderedAscending
        }
        for (place, title) in inOrder.enumerated() {
            entries[title.name] = Entry(written: Self.fold(title.name),
                                        read: Self.fold(title.reading), place: place)
        }
    }

    // MARK: - Finding

    /// What was typed, in every form it is looked for.
    struct Query: Sendable {
        /// Trimmed, and NFC like the names it is looked for in.
        let text: String
        fileprivate let folded: [String]

        var isEmpty: Bool { text.isEmpty }

        init(_ typed: String) {
            text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCanonicalMapping
            let plain = TitleIndex.fold(text)
            var forms = [plain]
            // A single letter stays a letter: as kana, "o" would find every
            // title that is read with an お somewhere.
            if plain.utf8.count > 1, plain.utf8.allSatisfy((UInt8(ascii: "a")...UInt8(ascii: "z")).contains),
               let kana = plain.applyingTransform(.latinToHiragana, reverse: false) {
                forms.append(TitleIndex.fold(kana))
            }
            // Folding leaves nothing of marks alone, and nothing is
            // contained in every name.
            folded = forms.filter { !$0.isEmpty }
        }
    }

    enum Match { case written, read }

    /// How `name` contains the query: as written (ignoring case), or else
    /// as read. An empty query finds nothing.
    func match(_ name: String, _ query: Query) -> Match? {
        guard !query.isEmpty else { return nil }
        // NFC first: a name written with a decomposed "が" (macOS file
        // names often are) must match the precomposed form the keyboard
        // types.
        if name.precomposedStringWithCanonicalMapping
            .range(of: query.text, options: .caseInsensitive) != nil { return .written }
        guard let entry = entries[name] else { return nil }
        let isRead = query.folded.contains { form in
            [entry.written, entry.read].contains { $0.range(of: form, options: .literal) != nil }
        }
        return isRead ? .read : nil
    }

    func matches(_ name: String, _ query: Query) -> Bool { match(name, query) != nil }

    // MARK: - Order

    /// Where `name` stands among the names of the index; nil when it is not
    /// one of them.
    func place(of name: String) -> Int? { entries[name]?.place }

    // MARK: - Forms

    private static let japanese = Locale(identifier: "ja")
    private static let marks = Set("・ー-–—:：!！?？「」『』()（）、。".unicodeScalars)

    /// Case, width, accents, the two kana scripts, voicing, spaces and
    /// marks make no difference to whether a name is found.
    fileprivate static func fold(_ s: String) -> String {
        // The marks go first: as hiragana, スーツ would be すうつ, which
        // すつ does not find.
        keeping(hiragana(unmarked(plain(s))).decomposedStringWithCanonicalMapping) {
            $0 != "\u{3099}" && $0 != "\u{309A}"
        }
    }

    /// The same for the order, where voicing and long vowels count, and
    /// 1・2 is two numbers, not 12.
    private static func order(_ s: String) -> String {
        var out = String.UnicodeScalarView(), isApart = false
        for scalar in hiragana(plain(s)).unicodeScalars {
            if isMark(scalar) {
                isApart = true
                continue
            }
            if isApart, let last = out.last, digits.contains(last), digits.contains(scalar) {
                out.append(" ")
            }
            isApart = false
            out.append(scalar)
        }
        return String(out)
    }

    private static let digits: ClosedRange<Unicode.Scalar> = "0"..."9"

    private static func plain(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func hiragana(_ s: String) -> String {
        s.applyingTransform(.hiraganaToKatakana, reverse: true) ?? s
    }

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || marks.contains(scalar)
    }

    private static func unmarked(_ s: String) -> String {
        keeping(s) { !isMark($0) }
    }

    private static func keeping(_ s: String, _ isKept: (Unicode.Scalar) -> Bool) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter(isKept)))
    }

    /// `name` as it is read, word by word. Kana are their own reading (the
    /// dictionary would spell the ー of リベンジャーズ out), and a word it has
    /// no reading for stays as it is. Latin words become kana, so that they
    /// stand among the Japanese titles.
    private static func kana(_ name: String, _ tokenizer: CFStringTokenizer) -> String {
        let text = name.precomposedStringWithCanonicalMapping as NSString
        CFStringTokenizerSetString(tokenizer, text, CFRange(location: 0, length: text.length))
        var out = ""
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let word = text.substring(with: NSRange(location: range.location, length: range.length))
            if word.unicodeScalars.allSatisfy(isKana) {
                out += word
                continue
            }
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
            out += latin?.applyingTransform(.latinToHiragana, reverse: false) ?? word
        }
        return out
    }

    private static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        ("\u{3040}"..."\u{30FF}").contains(scalar) || ("\u{FF66}"..."\u{FF9F}").contains(scalar)
    }
}

/// `[name, written, read]` for every name, in the order of the titles.
extension TitleIndex: Codable {
    init(from decoder: Decoder) throws {
        let titles = try decoder.singleValueContainer().decode([[String]].self)
        for (place, title) in titles.enumerated() where title.count == 3 {
            entries[title[0]] = Entry(written: title[1], read: title[2], place: place)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries.sorted { $0.value.place < $1.value.place }
            .map { [$0.key, $0.value.written, $0.value.read] })
    }
}

/// The `TitleIndex` of the folders a library shows. It is built off the
/// main actor, once per run and whenever a folder name comes in that it
/// does not have; until that is done the index before it stays in use.
///
/// The device keeps it, and like the tree it is read before the first
/// screen: titles that found their places only later would move a tile away
/// from under a finger.
///
/// It holds the names of hidden folders too, as the kept tree does: whoever
/// asks it judges first which folders may be shown.
@MainActor
@Observable
final class TitleReadings {
    private(set) var index: TitleIndex
    /// Counts the indexes that were in place.
    @ObservationIgnored private(set) var revision = 0
    /// A new `index` is in place.
    @ObservationIgnored var changed: () -> Void = {}

    /// What the index of this run is built from.
    @ObservationIgnored private var names: Set<String> = []
    @ObservationIgnored private var building: Task<Void, Never>?
    @ObservationIgnored private let files: ScopedFiles?
    @ObservationIgnored private let scope: String
    /// Injectable for tests, which hold it back.
    @ObservationIgnored private let build: @Sendable (Set<String>) async -> TitleIndex

    private nonisolated static let fileName = "readings.json"

    /// Keeps the index in `files` for `scope`, the server and account;
    /// without `files` nowhere.
    init(files: ScopedFiles? = nil, scope: String = "",
         build: @escaping @Sendable (Set<String>) async -> TitleIndex = { names in
             await Task.detached(priority: .userInitiated) { TitleIndex(names) }.value
         }) {
        self.files = files
        self.scope = scope
        self.build = build
        index = files?.read(TitleIndex.self, from: Self.fileName, scope: scope) ?? TitleIndex([])
    }

    func follow(_ roots: [TreeNode]) {
        var names: Set<String> = []
        func walk(_ nodes: [TreeNode]) {
            for node in nodes where node.isFolder {
                names.insert(node.name)
                walk(node.children ?? [])
            }
        }
        walk(roots)
        guard !names.isSubset(of: self.names) else { return }
        self.names = names
        building?.cancel()
        let old = index
        building = Task { [weak self, build, files, scope] in
            let new = await build(names)
            // Usually it is the one the device kept.
            let isNew = await Task.detached { new != old }.value
            guard isNew, !Task.isCancelled, let self else { return }
            self.index = new
            self.revision += 1
            self.changed()
            await Task.detached { files?.write(new, to: Self.fileName, scope: scope) }.value
        }
    }
}
