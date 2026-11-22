import AppKit

/// Colours and regex passes for the editor. The language comes from the file extension;
/// types without an entry get no colouring at all, so prose stays plain.
enum Syntax {
    static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let base = NSColor(white: 0.1, alpha: 1)
    static let keyword = NSColor(red: 0.62, green: 0.12, blue: 0.62, alpha: 1)
    static let string = NSColor(red: 0.74, green: 0.2, blue: 0.1, alpha: 1)
    static let number = NSColor(red: 0.1, green: 0.38, blue: 0.75, alpha: 1)
    static let punct = NSColor(red: 0.0, green: 0.45, blue: 0.45, alpha: 1)
    static let comment = NSColor(white: 0.5, alpha: 1)
    static let highlightLimit = 400_000

    enum Comment { case slash, hash, dash, percent }

    struct Lang {
        var keywords: [String] = []
        var comment: Comment?
        var strings = true
        var numbers = true
        var latex = false
    }

    private static let cLike = ["func", "fn", "def", "class", "struct", "enum", "impl", "trait", "protocol", "extension", "interface", "type", "let", "var", "const", "static",
        "if", "else", "guard", "switch", "case", "default", "for", "while", "loop", "in", "do", "try", "catch", "throw", "throws", "return",
        "break", "continue", "import", "from", "use", "mod", "pub", "private", "public", "internal", "async", "await", "self", "super", "this",
        "true", "false", "nil", "null", "match", "where", "as", "is", "new", "package", "export", "function"]
    private static let scripting = ["def", "class", "if", "elif", "else", "for", "while", "in", "return", "import", "from", "as", "try", "except", "finally", "with", "lambda",
        "pass", "break", "continue", "raise", "yield", "async", "await", "and", "or", "not", "is", "None", "True", "False", "self", "fi", "then", "do", "done", "esac", "case", "function"]

    static func language(for ext: String) -> Lang? {
        switch ext {
        case "tex", "sty", "cls", "bib": return Lang(comment: .percent, strings: false, numbers: false, latex: true)
        case "py", "sh", "zsh", "bash": return Lang(keywords: scripting, comment: .hash)
        case "rb", "tf": return Lang(keywords: scripting + ["end", "module", "resource", "variable"], comment: .hash)
        case "yml", "yaml", "toml", "conf", "ini", "env", "gitignore": return Lang(keywords: ["true", "false", "null"], comment: .hash)
        case "sql": return Lang(keywords: ["select", "from", "where", "insert", "into", "update", "delete", "create", "table", "join", "on", "and", "or", "not", "null", "group", "by", "order", "limit", "as"], comment: .dash)
        case "lua", "hs": return Lang(keywords: ["function", "local", "end", "if", "then", "else", "for", "in", "do", "while", "return", "nil", "true", "false", "where", "let", "data", "module", "import"], comment: .dash)
        case "json": return Lang(keywords: ["true", "false", "null"])
        case "swift", "rs", "go", "js", "jsx", "ts", "tsx", "java", "kt", "c", "h", "cpp", "hpp", "cc", "m", "mm", "cs", "php", "dart", "scala", "css", "scss":
            return Lang(keywords: cLike, comment: .slash)
        default: return nil
        }
    }

    private static func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let numbers = re("\\b(0x[0-9a-fA-F]+|\\d+(\\.\\d+)?)\\b")
    private static let strings = re("\"(\\\\.|[^\"\\\\\\n])*\"|'(\\\\.|[^'\\\\\\n])*'")
    private static let slashComments = re("(?<!:)//[^\\n]*|/\\*[\\s\\S]*?\\*/")
    private static let hashComments = re("(?m)(^|\\s)#[^\\n]*")
    private static let dashComments = re("--[^\\n]*")
    private static let percentComments = re("(?<!\\\\)%[^\\n]*")
    private static let texCommands = re("\\\\([A-Za-z@]+\\*?|[^A-Za-z])")
    private static let texBraces = re("[{}\\[\\]]")
    private static let texMath = re("(?<!\\\\)\\$\\$?[^$\\n]*\\$?\\$")
    private static var keywordRegexes: [String: NSRegularExpression] = [:]

    private static func keywordRegex(_ words: [String]) -> NSRegularExpression {
        let p = "\\b(" + words.joined(separator: "|") + ")\\b"
        if let r = keywordRegexes[p] { return r }
        let r = re(p)
        keywordRegexes[p] = r
        return r
    }

    static func apply(to storage: NSTextStorage, ext: String) {
        let all = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: base, .paragraphStyle: ParagraphIndent.style(forIndent: 0)], range: all)
        if storage.length <= highlightLimit {
            let s = storage.string
            func paint(_ r: NSRegularExpression, _ color: NSColor) {
                r.enumerateMatches(in: s, range: all) { m, _, _ in if let x = m?.range { storage.addAttribute(.foregroundColor, value: color, range: x) } }
            }
            ParagraphIndent.apply(to: storage)
            if let lang = language(for: ext) {
                if lang.latex {
                    paint(texMath, number); paint(texBraces, punct); paint(texCommands, keyword)
                } else {
                    if lang.numbers { paint(numbers, number) }
                    if !lang.keywords.isEmpty { paint(keywordRegex(lang.keywords), keyword) }
                    if lang.strings { paint(strings, string) }
                }
                switch lang.comment {
                case .slash: paint(slashComments, comment)
                case .hash: paint(hashComments, comment)
                case .dash: paint(dashComments, comment)
                case .percent: paint(percentComments, comment)
                case nil: break
                }
            }
        }
        storage.endEditing()
    }
}

/// Soft-wrapped continuation lines start at the indent of the line they belong to.
enum ParagraphIndent {
    static let charWidth: CGFloat = Syntax.font.maximumAdvancement.width
    private static var cache: [Int: NSParagraphStyle] = [:]

    static func style(forIndent columns: Int) -> NSParagraphStyle {
        if let s = cache[columns] { return s }
        let p = NSMutableParagraphStyle()
        p.headIndent = CGFloat(columns) * charWidth
        cache[columns] = p
        return p
    }

    static func apply(to storage: NSTextStorage) {
        let s = storage.string as NSString
        var loc = 0
        while loc < s.length {
            let line = s.lineRange(for: NSRange(location: loc, length: 0))
            var cols = 0
            var i = line.location
            while i < NSMaxRange(line) {
                let c = s.character(at: i)
                if c == 0x20 { cols += 1 } else if c == 0x09 { cols += 4 } else { break }
                i += 1
            }
            if cols > 0 { storage.addAttribute(.paragraphStyle, value: style(forIndent: cols), range: line) }
            loc = NSMaxRange(line)
        }
    }
}
