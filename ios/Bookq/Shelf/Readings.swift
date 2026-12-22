import Foundation

/// Finds works by how their titles are read: "shiokaze", "しおかぜ" and
/// "潮風" all lead to 潮風の町.
struct TitleIndex: Sendable {
    private var entries: [String: [String]] = [:]

    init(_ titles: [String]) {
        for t in titles where entries[t] == nil { entries[t] = [Self.fold(t), Self.kana(t)] }
    }

    func matches(_ title: String, _ query: String) -> Bool {
        let q = Self.fold(query)
        if q.isEmpty { return true }
        return (entries[title] ?? [Self.fold(title)]).contains { $0.contains(q) }
    }

    /// The order of a Japanese bookshelf: by reading, not by the shape of the
    /// characters.
    func comes(_ a: String, before b: String) -> Bool {
        let x = entries[a]?.last ?? a, y = entries[b]?.last ?? b
        let o = x.compare(y, options: .numeric, locale: Locale(identifier: "ja"))
        return o == .orderedSame ? a < b : o == .orderedAscending
    }

    /// Case, width and the two kana scripts make no difference.
    static func fold(_ s: String) -> String {
        let flat = s.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
        let kana = flat.applyingTransform(.hiraganaToKatakana, reverse: true) ?? flat
        return kana.filter { !$0.isWhitespace && !"・ー-–—:：!！?？「」『』()（）、。".contains($0) }
    }

    private static func kana(_ s: String) -> String {
        let text = s as CFString
        let all = CFRange(location: 0, length: CFStringGetLength(text))
        guard let t = CFStringTokenizerCreate(nil, text, all, kCFStringTokenizerUnitWordBoundary,
                                              Locale(identifier: "ja") as CFLocale) else { return fold(s) }
        var out = ""
        while !CFStringTokenizerAdvanceToNextToken(t).isEmpty {
            let r = CFStringTokenizerGetCurrentTokenRange(t)
            let word = (s as NSString).substring(with: NSRange(location: r.location, length: r.length))
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(t, kCFStringTokenizerAttributeLatinTranscription) as? String
            out += latin?.applyingTransform(.latinToHiragana, reverse: false) ?? word
        }
        return fold(out)
    }
}
