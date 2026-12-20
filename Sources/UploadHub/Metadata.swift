import Foundation

/// Title, description and tags as YouTube gets them, and YouTube's limits for them.
enum Metadata {
    /// YouTube: at most 100 characters, no "<" or ">".
    static let titleLimit = 100
    /// YouTube: at most 5000 bytes (UTF-8), no "<" or ">".
    static let descriptionLimit = 5000
    /// YouTube: all tags together at most 500 characters; tags with spaces count with quotes.
    static let tagsLimit = 500

    static let placeholders: [(key: String, meaning: String)] = [
        ("{titel}", "Titel des Videos"),
        ("{dateiname}", "Dateiname mit Endung"),
        ("{jahr}", "aktuelles Jahr"),
    ]

    /// How a title is made from a file name (or from a title already on YouTube).
    struct TitleRules: Equatable {
        /// "_" becomes a space.
        var underscores = true
        /// Texts taken out regardless of case, e.g. a source tag all file names carry. Matched against
        /// the title as shown, so after the underscores have become spaces.
        var removing: [String] = []
        /// The first date (day, month, year) written out: "02 04 05" and "02.04.05" become "02.04.2005".
        var dates = false
        /// Everything before that date in capitals – the band name: "Abendrot 02 04 05 …" becomes
        /// "ABENDROT 02.04.2005 …". Without a date, a year ("Rost 1999 …") marks the end of the name.
        var bandUppercase = false
    }

    /// File name without extension, with the rules applied. macOS stores names decomposed (ü as u + ¨);
    /// YouTube gets them composed, which is also how it counts.
    static func title(fileName: String, rules: TitleRules) -> String {
        title(base: (fileName as NSString).deletingPathExtension, rules: rules)
    }

    /// The same rules for a title without file extension, e.g. one already on YouTube. Applying them
    /// to their own result changes nothing.
    static func title(base: String, rules: TitleRules) -> String {
        var base = base.precomposedStringWithCanonicalMapping
        if rules.underscores { base = base.replacingOccurrences(of: "_", with: " ") }
        var title = collapseSpaces(base)
        var removed = false
        for text in rules.removing {
            let needle = collapseSpaces(text.precomposedStringWithCanonicalMapping)
            guard !needle.isEmpty, title.range(of: needle, options: .caseInsensitive) != nil else { continue }
            title = collapseSpaces(title.replacingOccurrences(of: needle, with: " ", options: .caseInsensitive))
            removed = true
        }
        // What a removed tag leaves at the ends: "Konzert - +kamera video+" → "Konzert"
        if removed { title = title.trimmingCharacters(in: leftoverSeparators) }
        if rules.dates || rules.bandUppercase { title = applyDate(title, rules: rules) }
        return title
    }

    // MARK: Date and band name

    /// Words between the band name and the date that stay as they are: "Sturmglas am 03.05.04".
    private static let dateConnectors: Set<String> = ["am", "vom", "@", "-", "–", "—"]
    private static let nameEnds: Set<String> = ["-", "–", "—", "|"]

    private static func applyDate(_ title: String, rules: TitleRules) -> String {
        var words = title.split(separator: " ").map(String.init)
        guard let found = findDate(words) else { return title }
        if rules.dates, let text = found.text {
            words.replaceSubrange(found.start..<found.start + found.count, with: [text])
        }
        if rules.bandUppercase {
            var end = found.start
            while end > 0, dateConnectors.contains(words[end - 1].lowercased()) { end -= 1 }
            // A dash ends the name: ABENDROT - "Letzter Sommer" - 2004 - Prag
            end = words[0..<end].firstIndex(where: { nameEnds.contains($0) }) ?? end
            for index in 0..<end { words[index] = words[index].uppercased() }
        }
        return words.joined(separator: " ")
    }

    /// The first date in the words: "02.04.05", "30.10.2004" or three numbers "02 04 05", "17 10 2004".
    /// `text` is the date written out as dd.MM.yyyy; nil for a year on its own, which only marks the end
    /// of the band name.
    private static func findDate(_ words: [String]) -> (start: Int, count: Int, text: String?)? {
        func number(_ word: Substring, digits: ClosedRange<Int>) -> Int? {
            guard digits.contains(word.count), word.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(word)
        }
        func date(_ parts: [Substring]) -> String? {
            guard parts.count == 3, let day = number(parts[0], digits: 1...2), let month = number(parts[1], digits: 1...2),
                  let rawYear = parts[2].count == 3 ? nil : number(parts[2], digits: 2...4) else { return nil }
            let year = parts[2].count == 2 ? fullYear(rawYear) : rawYear
            guard (1900...2099).contains(year), (1...12).contains(month), day >= 1 else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let components = DateComponents(year: year, month: month, day: day)
            guard components.isValidDate(in: calendar) else { return nil }
            return String(format: "%02d.%02d.%04d", day, month, year)
        }
        for (index, word) in words.enumerated() {
            if let text = date(word.split(separator: ".", omittingEmptySubsequences: false)) {
                return (index, 1, text)
            }
            // Three numbers; not if a fourth follows ("Kapelle 7 01 05 04": the date is "01 05 04").
            if index + 2 < words.count,
               let text = date(words[index...index + 2].map { Substring($0) }),
               index + 3 == words.count || number(Substring(words[index + 3]), digits: 1...4) == nil {
                return (index, 3, text)
            }
        }
        let thisYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        if let index = words.firstIndex(where: { word in
            number(Substring(word), digits: 4...4).map { (1900...thisYear + 1).contains($0) } ?? false
        }) {
            return (index, 1, nil)
        }
        return nil
    }

    /// "05" → 2005, "98" → 1998: a two-digit year in the future means the last century.
    private static func fullYear(_ twoDigits: Int) -> Int {
        let thisYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        return 2000 + twoDigits <= thisYear ? 2000 + twoDigits : 1900 + twoDigits
    }

    /// The texts of „Aus dem Titel entfernen“: comma-separated.
    static func removals(_ text: String) -> [String] { tags(text) }

    private static let leftoverSeparators = CharacterSet(charactersIn: " -–—_,;:|·/")

    static func description(template: String, title: String, fileName: String, now: Date = Date()) -> String {
        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        return template.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "{titel}", with: title)
            .replacingOccurrences(of: "{dateiname}", with: fileName.precomposedStringWithCanonicalMapping)
            .replacingOccurrences(of: "{jahr}", with: String(year))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func tags(_ text: String) -> [String] {
        text.split(separator: ",").map { collapseSpaces(String($0)) }.filter { !$0.isEmpty }
    }

    /// What YouTube would reject; empty if everything fits.
    static func titleProblems(_ title: String) -> [String] {
        var problems: [String] = []
        if title.isEmpty { problems.append("Titel ist leer") }
        if title.count > titleLimit { problems.append("Titel hat \(title.count) Zeichen, erlaubt sind \(titleLimit)") }
        if title.contains("<") || title.contains(">") { problems.append("Titel enthält < oder >") }
        return problems
    }

    static func descriptionProblems(_ description: String) -> [String] {
        var problems: [String] = []
        let bytes = description.utf8.count
        if bytes > descriptionLimit { problems.append("Beschreibung hat \(bytes) Bytes, erlaubt sind \(descriptionLimit)") }
        if description.contains("<") || description.contains(">") { problems.append("Beschreibung enthält < oder >") }
        return problems
    }

    static func tagProblems(_ tags: [String]) -> [String] {
        var problems: [String] = []
        let length = tags.reduce(0) { $0 + $1.count + ($1.contains(" ") ? 2 : 0) } + max(0, tags.count - 1)
        if length > tagsLimit { problems.append("Tags haben zusammen \(length) Zeichen, erlaubt sind \(tagsLimit)") }
        if tags.contains(where: { $0.contains("<") || $0.contains(">") }) { problems.append("Tags enthalten < oder >") }
        return problems
    }

    private static func collapseSpaces(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline }).joined(separator: " ")
    }
}
