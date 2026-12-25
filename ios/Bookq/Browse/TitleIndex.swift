import BookqCore
import CoreFoundation
import Foundation
import Observation

/// Folder names by how they are read: しおかぜ, シオカゼ and shiokaze all
/// find 潮風の町, and it stands between さくら and 灯台.
///
/// Readings come from the system's Japanese dictionary, which takes too
/// long for a large library on the main actor: `TitleReadings` builds the
/// index elsewhere. A name the index does not know is matched and compared
/// as it is written.
///
/// Keyed by `String` on purpose: the NFC and NFD spellings of a name are
/// two folders but have one reading.
struct TitleIndex: Sendable {
    private struct Entry {
        /// The name as written and as read, both folded.
        var folded: [String]
        /// The reading names are ordered by: か before が, スーツ as すうつ.
        var reading: String
        /// Where the name stands among all names of the index.
        var place = 0
    }
    private var entries: [String: Entry] = [:]

    init(_ names: Set<String>) {
        // One tokenizer for all names: making one costs far more than
        // reading a name does.
        let tokenizer = CFStringTokenizerCreate(
            nil, "" as CFString, CFRange(), kCFStringTokenizerUnitWordBoundary,
            Self.japanese as CFLocale)
        for name in names {
            let reading = tokenizer.map { Self.kana(name, $0) } ?? name
            entries[name] = Entry(folded: [Self.fold(name), Self.fold(reading)],
                                  reading: Self.order(reading))
        }
        let order = entries.sorted {
            Self.compare($0.value.reading, $0.key, $1.value.reading, $1.key) == .orderedAscending
        }
        for (place, entry) in order.enumerated() { entries[entry.key]?.place = place }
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

    /// Whether `name` contains the query as written (ignoring case) or as
    /// read. An empty query finds nothing.
    func matches(_ name: String, _ query: Query) -> Bool {
        guard !query.isEmpty else { return false }
        // NFC first: a name written with a decomposed "が" (macOS file
        // names often are) must match the precomposed form the keyboard
        // types.
        if name.precomposedStringWithCanonicalMapping
            .range(of: query.text, options: .caseInsensitive) != nil { return true }
        guard let entry = entries[name] else { return false }
        return query.folded.contains { form in
            entry.folded.contains { $0.range(of: form, options: .literal) != nil }
        }
    }

    // MARK: - Order

    /// The order of a Japanese bookshelf: by reading, numbers by their
    /// size, and names that are read alike as they are written.
    func compare(_ a: String, _ b: String) -> ComparisonResult {
        let x = entries[a], y = entries[b]
        if let x, let y {
            return x.place == y.place ? .orderedSame
                : x.place < y.place ? .orderedAscending : .orderedDescending
        }
        return Self.compare(x?.reading ?? a, a, y?.reading ?? b, b)
    }

    private static func compare(_ readingA: String, _ a: String,
                                _ readingB: String, _ b: String) -> ComparisonResult {
        let order = readingA.compare(readingB, options: .numeric, locale: japanese)
        guard order == .orderedSame else { return order }
        return a == b ? .orderedSame : a < b ? .orderedAscending : .orderedDescending
    }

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

    /// The same for the order, where voicing and long vowels count.
    private static func order(_ s: String) -> String {
        unmarked(hiragana(plain(s)))
    }

    private static func plain(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func hiragana(_ s: String) -> String {
        s.applyingTransform(.hiraganaToKatakana, reverse: true) ?? s
    }

    private static func unmarked(_ s: String) -> String {
        keeping(s) { !$0.properties.isWhitespace && !marks.contains($0) }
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

/// The `TitleIndex` of the folders a library shows. It is built off the
/// main actor whenever a folder name comes in that it does not have; until
/// that is done the index before it stays in use.
///
/// It holds the names of hidden folders too: whoever asks it judges first
/// which folders may be shown.
@MainActor
@Observable
final class TitleReadings {
    private(set) var index = TitleIndex([])
    /// A new `index` is in place.
    @ObservationIgnored var changed: () -> Void = {}

    @ObservationIgnored private var names: Set<String> = []
    @ObservationIgnored private var building: Task<Void, Never>?
    /// Injectable for tests, which hold it back.
    @ObservationIgnored private let build: @Sendable (Set<String>) async -> TitleIndex

    init(build: @escaping @Sendable (Set<String>) async -> TitleIndex = { names in
        await Task.detached(priority: .userInitiated) { TitleIndex(names) }.value
    }) {
        self.build = build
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
        building = Task { [weak self, build] in
            let index = await build(names)
            guard !Task.isCancelled, let self else { return }
            self.index = index
            self.changed()
        }
    }
}
