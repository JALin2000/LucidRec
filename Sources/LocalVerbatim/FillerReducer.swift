import Foundation

/// A deterministic presentation filter for fillers and spoken restarts.
enum FillerReducer {
    private static let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()
    private static let leadingPunctuation = try! NSRegularExpression(pattern: #"^[\s,，。.!！?？;；:：、]+"#)
    private static let repeatedSpaces = try! NSRegularExpression(pattern: #"[ \t]{2,}"#)
    private static let repeatedPunctuation = try! NSRegularExpression(pattern: #"([。.!！?？])[ \t]*[。.,，、]+"#)
    private static let commaBeforePunctuation = try! NSRegularExpression(pattern: #"[,，、][ \t]*([。.!！?？])"#)

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    static func reduce(_ input: String, reduceRepetitions: Bool = false) -> String {
        let key = "\(reduceRepetitions ? 1 : 0)|\(input)" as NSString
        if let cached = cache.object(forKey: key) { return cached as String }
        var text = input
        while true {
            let cleaned = transformOutsideQuotes(text) { fragment in
                guard !fragment.isEmpty else { return fragment }
                let withoutFillers = removeIsolatedFillers(fragment)
                return normalizeSpacing(reduceRepetitions ? reduceRepeatedFragments(withoutFillers) : withoutFillers)
            }
            let next = replace(leadingPunctuation, in: cleaned, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Each rule only removes characters, so cascades converge.
            if next == text {
                cache.setObject(next as NSString, forKey: key)
                return next
            }
            text = next
        }
    }

    // Explicit token boundaries protect words such as album and human.
    private static let isolatedFillers = [
        try! NSRegularExpression(pattern: #"(?i)(?<![\p{L}\p{N}\"'“‘])(?:u+h+|u+m+|erm+|hmm+)(?![\p{L}\p{N}\"'”’])(?:[\t ]*[,，、][\t ]*)?"#),
        try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}\"'“‘])(?:[嗯呃额唔]+|啊+|唉+|哎+)(?=$|[\s,，。.!！?？;；:：、])[\t ,，、]*"#)
    ]

    private static func removeIsolatedFillers(_ input: String) -> String {
        isolatedFillers.reduce(input) { replace($1, in: $0, with: "") }
    }

    private static func normalizeSpacing(_ input: String) -> String {
        var text = replace(repeatedSpaces, in: input, with: " ")
        text = replace(repeatedPunctuation, in: text, with: "$1")
        return replace(commaBeforePunctuation, in: text, with: "$1")
    }

    private static let naturalReduplications = Set(
        "研究 考虑 讨论 商量 检查 测试 整理 休息 沟通 交流 了解 熟悉 学习 练习 确认 核对 收拾 清理 琢磨 活动 打听 核算 看看 想想 试试 说说 问问 听听 算算 找找 聊聊 走走 坐坐 等等 转转 逛逛 比比 尝尝"
            .split(separator: " ").map(String.init)
    )
    private static let chineseAdjacent = try! NSRegularExpression(pattern: #"([\u3400-\u9fff]{2,4})\1+"#)
    private static let englishWord = #"[A-Za-z]+(?:['’][A-Za-z]+)?"#
    private static let englishRestarts = try! NSRegularExpression(
        pattern: #"(?i)\b("# + englishWord + #"[\t ]+"# + englishWord + #")(?:[\t ]*,[\t ]*\1|[\t ]+\1)+\b"#
    )
    private static let englishRepeats = try! NSRegularExpression(
        pattern: #"(?i)\b("# + englishWord + #")(?:[\t ]*,[\t ]*\1|[\t ]+\1)+\b"#
    )

    private static let repetitionRules: [(NSRegularExpression, String)] = [
        // Longer pronoun stutters are clearer than two-word emphasis.
        (try! NSRegularExpression(pattern: #"([我你他她它])\1{2,}(?!\1)(?=[\t ]*\p{L})"#), "$1"),
        // A short list of common continuations avoids treating arbitrary
        // repeated Chinese characters as stutters (人人/好好/一一, etc.).
        (try! NSRegularExpression(pattern: #"([我你他她它])\1+(?=[这那是想说觉认要会能跟和也就可已不没很把先再来去在用有对给让做看打按操们])"#), "$1"),
        // Repeated abandoned deictic starts: 我这我这我跟… → 我跟… .
        (try! NSRegularExpression(pattern: #"([我你他她它])(?:这\1)+(?=[跟想说觉认要会是])"#), "$1"),
        (try! NSRegularExpression(pattern: #"(我们|你们|他们|她们|它们|这个|那个|就在)(?:\1)+(?=[\t ]*[\p{L}\p{N}])"#), "$1"),
        (try! NSRegularExpression(pattern: #"(我是|你是|他是|她是|它是)(?:\1)+(?=[\t ]*[\p{L}\p{N}])"#), "$1"),
        (try! NSRegularExpression(pattern: #"(就是|首先|然后|应该|你看|我们先)(?:\1)+(?!\1)(?=[\t ]*[\p{L}\p{N}])"#), "$1"),
        (try! NSRegularExpression(pattern: #"(放到这个|放到那个)(?:[\t ]*[,，]?[\t ]*\1)+(?=[\t ]*[\p{L}\p{N}])"#), "$1"),
        // Keep the ordinary verb reduplication 看看, and limit 再 cleanup
        // to the specific directional restart 再再往上.
        (try! NSRegularExpression(pattern: #"看{3,}(?!看)(?=[\t ]*[\p{L}\p{N}])"#), "看看"),
        (try! NSRegularExpression(pattern: #"再{2,}(?=往上)"#), "再"),
        // Standalone repeated acknowledgements retain one utterance.
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])([哦噢])\1+(?=$|[\s,，。.!！?？;；:：、])"#), "$1"),
        (try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])行{3,}(?=$|[\s,，。.!！?？;；:：、])"#), "行"),
        // Keep normal agreement/emphasis such as 对对 and 对对对.
        (try! NSRegularExpression(pattern: #"对{4,}"#), "对"),
        (try! NSRegularExpression(pattern: #"([\u3400-\u9fff]{2,6})(?:[\t ]*[,，、][\t ]*\1)+"#), "$1")
    ]

    private static func reduceRepeatedFragments(_ input: String) -> String {
        var text = input
        for (regex, replacement) in repetitionRules {
            text = replace(regex, in: text, with: replacement)
        }
        text = collapseMatches(chineseAdjacent, in: text) { phrase, _, following in
            !naturalReduplications.contains(phrase) && !(phrase == "可能" && following == "性")
        }
        text = collapseMatches(englishRestarts, in: text) { phrase, match, _ in
            let words = phrase.lowercased().split(whereSeparator: \.isWhitespace)
            return !hasProtectedEnglishWord(match) && words != ["had", "had"] && words != ["that", "that"]
        }
        return collapseMatches(englishRepeats, in: text) { word, match, _ in
            guard !hasProtectedEnglishWord(match) else { return false }
            return match.contains(",") || match.split(whereSeparator: \.isWhitespace).count != 2
                || !["had", "that"].contains(word.lowercased())
        }
    }

    private static func hasProtectedEnglishWord(_ text: Substring) -> Bool {
        text.split { $0.isWhitespace || $0 == "," }.contains { word in
            if word.count == 1 { return word.lowercased() != "i" }
            return word != "OK" && word.allSatisfy(\.isUppercase)
        }
    }

    private static func collapseMatches(_ pattern: NSRegularExpression, in text: String,
                                        shouldCollapse: (String, Substring, Character?) -> Bool) -> String {
        var output = ""
        var start = text.startIndex
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let full = Range(match.range, in: text), let group = Range(match.range(at: 1), in: text) else { continue }
            let phrase = String(text[group])
            let following = full.upperBound == text.endIndex ? nil : text[full.upperBound]
            guard shouldCollapse(phrase, text[full], following) else { continue }
            output += text[start..<full.lowerBound]
            output += phrase
            start = full.upperBound
        }
        guard start != text.startIndex else { return text }
        output += text[start...]
        return output
    }

    private static let quoteClosers: [Character: Character] = [
        "\"": "\"", "'": "'", "“": "”", "‘": "’", "「": "」", "『": "』", "`": "`"
    ]
    private static let quoteOpeners = CharacterSet(charactersIn: String(quoteClosers.keys))

    private static func transformOutsideQuotes(_ input: String, transform: (String) -> String) -> String {
        guard input.rangeOfCharacter(from: quoteOpeners) != nil else { return transform(input) }

        // Protect complete quoted examples, including their filler words,
        // spacing and punctuation. An unfinished quote protects the rest too.
        var output = ""
        var fragment = ""
        var closingQuote: Character?
        var previous: Character?
        var escaped = false
        for character in input {
            if let closer = closingQuote {
                fragment.append(character)
                if character == closer && !escaped {
                    output += fragment
                    fragment = ""
                    closingQuote = nil
                }
            } else if let closer = quoteClosers[character],
                      character != "'" || !(previous?.isLetter == true || previous?.isNumber == true) {
                output += transform(fragment)
                fragment = String(character)
                closingQuote = closer
                escaped = false
                previous = character
                continue
            } else {
                fragment.append(character)
            }
            escaped = character == "\\" && !escaped
            previous = character
        }
        output += closingQuote == nil ? transform(fragment) : fragment
        return output
    }
}
