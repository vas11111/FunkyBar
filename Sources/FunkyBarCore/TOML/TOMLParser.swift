import Foundation

/// A TOML parser covering the subset the funkybar schema uses.
///
/// Supported: tables, arrays of tables, dotted keys, inline tables, arrays,
/// basic and literal strings (single and multi-line), integers (decimal, hex,
/// octal, binary, with underscore separators), floats, and booleans. Number,
/// escape and string grammar follow TOML 1.0 strictly: what TOML rejects is
/// rejected here, rather than coerced into some nearby value.
///
/// The source is scanned as Unicode scalars, not `Character`s. A grapheme
/// walk fuses a closing quote with a following combining mark into one
/// cluster, so `"\u{301}x"` written with a literal mark never saw its quote.
///
/// Deliberately unsupported: date and time values. They are rejected with an
/// explicit diagnostic rather than coerced, since nothing in the schema uses
/// them and a silently misparsed date is worse than a clear failure.
public struct TOMLParser {
    private let chars: [Unicode.Scalar]
    private var index: Int = 0
    private var line: Int = 1
    private var column: Int = 1
    private var depth: Int = 0

    /// Nesting cap for arrays and inline tables.
    ///
    /// `parseValue` and the collection parsers are mutually recursive, so deep
    /// input overflows the stack and kills the process. No real config nests
    /// anything like this far; the cap converts a crash into a diagnostic.
    private static let maxDepth = 64

    private init(_ source: String) {
        // Normalise line endings so column arithmetic stays honest on CRLF files.
        self.chars = Array(source.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars)
    }

    /// Parses `source` into a table, or throws the first structural error found.
    ///
    /// Strict TOML 1.0.
    public static func parse(_ source: String) throws -> TOMLTable {
        var parser = TOMLParser(source)
        return try parser.run()
    }

    /// Parses `source` the way the bar loads configs: forms that break TOML
    /// 1.0 but that the earlier parser accepted still load, each reported in
    /// `warnings`, so a config that worked is never refused by an upgrade.
    ///
    /// Deliberately lenient, as sketchybar is: a bad line there prints an
    /// error and the rest of the config still applies. Covered: leading
    /// zeros, signs on hex/octal/binary, stray underscores, `.5`, `\0`, raw
    /// control characters, and the table/dotted-key merges the earlier parser
    /// performed. Genuine syntax errors still throw.
    public static func parse(_ source: String, warnings: inout [ConfigDiagnostic]) throws -> TOMLTable {
        var parser = TOMLParser(source)
        parser.leniency = Leniency()
        defer { warnings.append(contentsOf: parser.leniency?.warnings ?? []) }
        return try parser.run()
    }

    /// Collects what lenient parsing let through. A class so the parser's
    /// non-mutating helpers can record into it.
    private final class Leniency {
        var warnings: [ConfigDiagnostic] = []
    }
    private var leniency: Leniency?

    /// In strict mode throws `message`; in lenient mode records it as a
    /// warning, saying what was done instead, and returns.
    private func tolerate(_ message: String, at location: SourceLocation, instead: String) throws {
        guard let leniency else { throw diagnostic(message, at: location) }
        leniency.warnings.append(ConfigDiagnostic(
            severity: .warning, message: message, location: location,
            hint: "\(instead); this is not valid TOML, so other tools may reject the file"))
    }

    // MARK: - Builders

    private final class TableBuilder {
        /// How a table came to exist, which decides what may extend it later.
        ///
        /// Inline tables are not here: they are stored as finished value nodes,
        /// so every attempt to extend one already lands on the `.node` case.
        enum Origin {
            /// An intermediate segment of a `[header]` path. A later header may
            /// still define it once.
            case implicit
            /// Defined by its own `[header]`.
            case header
            /// Created by a dotted key, `a.b = 1`. TOML forbids redefining it
            /// with a header; `[a.b.c]` sub-tables are still allowed.
            case dotted
            /// An element of an array of tables.
            case arrayElement
        }

        var keys: [String] = []
        var values: [String: Entry] = [:]
        var location: SourceLocation
        var origin: Origin

        init(location: SourceLocation, origin: Origin) {
            self.location = location
            self.origin = origin
        }

        func entry(_ key: String) -> Entry? { values[key] }

        func set(_ key: String, _ entry: Entry) {
            if values[key] == nil { keys.append(key) }
            values[key] = entry
        }
    }

    private enum Entry {
        case node(TOMLNode)
        case table(TableBuilder)
        case tableArray([TableBuilder])
    }

    // MARK: - Main loop

    private mutating func run() throws -> TOMLTable {
        let root = TableBuilder(location: SourceLocation(line: 1, column: 1), origin: .header)
        var current = root

        while true {
            try skipTrivia()
            guard let c = peek() else { break }

            if c == "[" {
                current = try parseTableHeader(root: root)
            } else {
                try parseKeyValue(into: current)
                try expectLineEnd()
            }
        }

        return freeze(root)
    }

    // MARK: - Table headers

    private mutating func parseTableHeader(root: TableBuilder) throws -> TableBuilder {
        let start = location()
        advance() // consume '['

        let isArray = peek() == "["
        if isArray { advance() }

        skipInlineWhitespace()
        let path = try parseKeyPath()
        skipInlineWhitespace()

        try expect("]", context: isArray ? "array-of-tables header" : "table header")
        if isArray {
            try expect("]", context: "array-of-tables header")
        }
        try expectLineEnd()

        guard !path.isEmpty else {
            throw diagnostic("empty table header", at: start)
        }

        let parent = try resolveParent(of: path, from: root)
        let (key, keyLocation) = path[path.count - 1]

        if isArray {
            switch parent.entry(key) {
            case .none:
                let table = TableBuilder(location: start, origin: .arrayElement)
                parent.set(key, .tableArray([table]))
                return table

            case .tableArray(var elements):
                let table = TableBuilder(location: start, origin: .arrayElement)
                elements.append(table)
                parent.set(key, .tableArray(elements))
                return table

            case .table, .node:
                throw diagnostic(
                    "'\(key)' is already defined as a table, so it cannot also be an array of tables",
                    at: keyLocation,
                    hint: "use [[\(key)]] consistently, or rename one of them"
                )
            }
        }

        switch parent.entry(key) {
        case .none:
            let table = TableBuilder(location: start, origin: .header)
            parent.set(key, .table(table))
            return table

        case .table(let existing):
            switch existing.origin {
            case .implicit:
                existing.origin = .header
                existing.location = start
                return existing
            case .dotted where leniency != nil:
                // The earlier parser merged these; lenient loading still does.
                try tolerate(
                    "table '\(key)' was already defined with dotted keys and cannot be redefined with a header",
                    at: keyLocation, instead: "merged into the existing table")
                existing.origin = .header
                existing.location = start
                return existing
            case .dotted:
                // `[t]` / `b.c = 1` / `[t.b]` used to merge silently.
                throw diagnostic(
                    "table '\(key)' was already defined with dotted keys and cannot be redefined with a header",
                    at: keyLocation,
                    hint: "first defined at line \(existing.location.line); add sub-tables as [\(key).name] instead"
                )
            case .header, .arrayElement:
                throw diagnostic(
                    "table '\(key)' is defined more than once",
                    at: keyLocation,
                    hint: "first defined at line \(existing.location.line)"
                )
            }

        case .tableArray:
            throw diagnostic(
                "'\(key)' is an array of tables; use [[\(key)]] to add another element",
                at: keyLocation
            )

        case .node:
            throw diagnostic("'\(key)' is already defined as a value", at: keyLocation)
        }
    }

    /// Walks every path segment except the last, creating implicit tables.
    private func resolveParent(
        of path: [(String, SourceLocation)],
        from root: TableBuilder
    ) throws -> TableBuilder {
        var node = root

        for (key, keyLocation) in path.dropLast() {
            switch node.entry(key) {
            case .none:
                let table = TableBuilder(location: keyLocation, origin: .implicit)
                node.set(key, .table(table))
                node = table

            // Any table may hold a header-defined sub-table, including one
            // created by dotted keys.
            case .table(let existing):
                node = existing

            // A header under an array of tables targets its most recent element.
            case .tableArray(let elements):
                guard let last = elements.last else {
                    throw diagnostic("'\(key)' is an empty array of tables", at: keyLocation)
                }
                node = last

            // An inline table is stored as a value node, so distinguish it here
            // rather than reporting the misleading "is a value" message.
            case .node(let existing):
                if case .table = existing.value {
                    throw diagnostic(
                        "'\(key)' was defined as an inline table and cannot be extended",
                        at: keyLocation,
                        hint: "declare it as [\(key)] instead of an inline { ... }"
                    )
                }
                throw diagnostic(
                    "'\(key)' is a value, so it cannot contain a table",
                    at: keyLocation
                )
            }
        }

        return node
    }

    // MARK: - Key/value pairs

    private mutating func parseKeyValue(into table: TableBuilder) throws {
        let path = try parseKeyPath()
        guard !path.isEmpty else {
            throw diagnostic("expected a key", at: location())
        }

        skipInlineWhitespace()
        try expect("=", context: "key/value pair", hint: "keys and values are separated by '='")
        skipInlineWhitespace()

        let node = try parseValue()

        // Dotted keys create intermediate tables implicitly.
        var target = table
        for (key, keyLocation) in path.dropLast() {
            switch target.entry(key) {
            case .none:
                let created = TableBuilder(location: keyLocation, origin: .dotted)
                target.set(key, .table(created))
                target = created

            case .table(let existing):
                switch existing.origin {
                case .dotted:
                    break
                case .implicit:
                    // Only ever reached as a sub-path of a header, so this is
                    // the first definition. Mark it, so a later [header] for
                    // the same table is rejected as a redefinition.
                    existing.origin = .dotted
                // `where` binds only to the last pattern, so it is repeated.
                case .header where leniency != nil, .arrayElement where leniency != nil:
                    try tolerate(
                        "table '\(key)' was defined by a [header], so a dotted key cannot add to it",
                        at: keyLocation, instead: "added to that table")
                case .header, .arrayElement:
                    throw diagnostic(
                        "table '\(key)' was defined by a [header], so a dotted key cannot add to it",
                        at: keyLocation,
                        hint: "put the key under [\(key)] instead (first defined at line \(existing.location.line))"
                    )
                }
                target = existing

            case .tableArray(let elements) where leniency != nil && !elements.isEmpty:
                try tolerate(
                    "'\(key)' is an array of tables, so a dotted key cannot add to it",
                    at: keyLocation, instead: "added to its last [[\(key)]] element")
                target = elements[elements.count - 1]
                continue

            case .tableArray:
                throw diagnostic(
                    "'\(key)' is an array of tables, so a dotted key cannot add to it",
                    at: keyLocation,
                    hint: "put the key under the [[\(key)]] element it belongs to"
                )

            case .node(let existing):
                if case .table = existing.value {
                    throw diagnostic(
                        "'\(key)' was defined as an inline table and cannot be extended",
                        at: keyLocation,
                        hint: "declare it as [\(key)] instead of an inline { ... }"
                    )
                }
                throw diagnostic(
                    "'\(key)' is a value, so it cannot contain a key",
                    at: keyLocation
                )
            }
        }

        let (key, keyLocation) = path[path.count - 1]
        if target.entry(key) != nil {
            throw diagnostic("'\(key)' is defined more than once", at: keyLocation)
        }
        target.set(key, .node(node))
    }

    private mutating func parseKeyPath() throws -> [(String, SourceLocation)] {
        var path: [(String, SourceLocation)] = []

        while true {
            skipInlineWhitespace()
            let start = location()

            guard let c = peek() else {
                throw diagnostic("unexpected end of file while reading a key", at: start)
            }

            let key: String
            if c == "\"" || c == "'" {
                // TOML forbids a multi-line string as a key. parseQuotedString
                // handles both forms, so without this check `"""a""" = 1`
                // parsed as the key `a` rather than being rejected.
                if peek(1) == c && peek(2) == c {
                    throw diagnostic(
                        "a multi-line string cannot be used as a key",
                        at: start,
                        hint: "use a single-quoted or bare key"
                    )
                }
                key = try parseQuotedString().0
            } else if isBareKeyCharacter(c) {
                var scalars = String.UnicodeScalarView()
                while let ch = peek(), isBareKeyCharacter(ch) {
                    scalars.append(ch)
                    advance()
                }
                key = String(scalars)
            } else {
                throw diagnostic(
                    "unexpected character '\(c)' where a key was expected",
                    at: start,
                    hint: "keys are bare words, or quoted with \" or '"
                )
            }

            path.append((key, start))
            guard path.count <= Self.maxDepth else {
                throw diagnostic(
                    "key nested more than \(Self.maxDepth) levels deep",
                    at: start
                )
            }

            skipInlineWhitespace()
            if peek() == "." {
                advance()
                continue
            }
            return path
        }
    }

    // MARK: - Values

    private mutating func parseValue() throws -> TOMLNode {
        let start = location()

        guard let c = peek() else {
            throw diagnostic("expected a value", at: start)
        }

        switch c {
        case "\"", "'":
            let (text, _) = try parseQuotedString()
            return TOMLNode(.string(text), at: start)

        case "[":
            return try parseArray()

        case "{":
            return try parseInlineTable()

        default:
            return try parseBareValue()
        }
    }

    private mutating func parseArray() throws -> TOMLNode {
        let start = location()
        guard depth < Self.maxDepth else {
            throw diagnostic("array nested more than \(Self.maxDepth) deep", at: start)
        }
        depth += 1
        defer { depth -= 1 }
        advance() // '['

        var elements: [TOMLNode] = []

        while true {
            try skipTrivia() // arrays may span lines and contain comments
            guard let c = peek() else {
                throw diagnostic("unterminated array", at: start, hint: "expected a closing ']'")
            }

            if c == "]" {
                advance()
                return TOMLNode(.array(elements), at: start)
            }

            elements.append(try parseValue())

            try skipTrivia()
            if peek() == "," {
                advance()
                continue
            }
            if peek() == "]" {
                advance()
                return TOMLNode(.array(elements), at: start)
            }
            guard peek() != nil else {
                throw diagnostic("unterminated array", at: start, hint: "expected a closing ']'")
            }

            throw diagnostic(
                "expected ',' or ']' in array",
                at: location(),
                hint: "array elements are separated by commas"
            )
        }
    }

    private mutating func parseInlineTable() throws -> TOMLNode {
        let start = location()
        guard depth < Self.maxDepth else {
            throw diagnostic("inline table nested more than \(Self.maxDepth) deep", at: start)
        }
        depth += 1
        defer { depth -= 1 }
        advance() // '{'

        var table = TOMLTable(location: start)
        var seen = Set<String>()

        skipInlineWhitespace()
        if peek() == "}" {
            advance()
            return TOMLNode(.table(table), at: start)
        }

        while true {
            skipInlineWhitespace()

            let path = try parseKeyPath()
            guard path.count == 1 else {
                throw diagnostic(
                    "dotted keys are not supported inside inline tables",
                    at: path[0].1,
                    hint: "use a nested inline table instead: a = { b = 1 }"
                )
            }
            let (key, keyLocation) = path[0]

            guard seen.insert(key).inserted else {
                throw diagnostic("'\(key)' is defined more than once", at: keyLocation)
            }

            skipInlineWhitespace()
            try expect("=", context: "inline table")
            skipInlineWhitespace()

            table.insert(try parseValue(), for: key)

            skipInlineWhitespace()
            if peek() == "," {
                advance()
                continue
            }
            if peek() == "}" {
                advance()
                return TOMLNode(.table(table), at: start)
            }

            throw diagnostic(
                "expected ',' or '}' in inline table",
                at: location(),
                hint: "inline table entries are separated by commas"
            )
        }
    }

    /// Reads an unquoted token and classifies it as bool, integer or float.
    private mutating func parseBareValue() throws -> TOMLNode {
        let start = location()
        var scalars = String.UnicodeScalarView()

        while let c = peek(), isBareValueCharacter(c) {
            scalars.append(c)
            advance()
        }
        let token = String(scalars)

        guard !token.isEmpty else {
            let found = peek().map { "'\($0)'" } ?? "end of file"
            throw diagnostic("expected a value, found \(found)", at: start)
        }

        if token == "true"  { return TOMLNode(.boolean(true), at: start) }
        if token == "false" { return TOMLNode(.boolean(false), at: start) }

        if looksLikeDateTime(token) {
            throw diagnostic(
                "date and time values are not supported",
                at: start,
                hint: "quote it as a string if you need the literal text"
            )
        }

        switch Self.parseNumber(token) {
        case .integer(let value):
            return TOMLNode(.integer(value), at: start)
        case .double(let value):
            return TOMLNode(.double(value), at: start)
        case .invalid(let reason, let hint):
            if leniency != nil, let legacy = Self.legacyNumber(token) {
                try tolerate("'\(token)' is not a valid TOML number: \(reason)", at: start,
                             instead: "read as \(legacy.description)")
                return TOMLNode(legacy.value, at: start)
            }
            throw diagnostic("'\(token)' is not a valid value: \(reason)", at: start, hint: hint)
        case .notANumber:
            if leniency != nil, let legacy = Self.legacyNumber(token) {
                try tolerate("'\(token)' is not a valid TOML number", at: start,
                             instead: "read as \(legacy.description)")
                return TOMLNode(legacy.value, at: start)
            }
            throw diagnostic(
                "'\(token)' is not a valid value",
                at: start,
                hint: "expected a number, true, false, or a quoted string"
            )
        }
    }

    // MARK: - Strings

    /// Returns the decoded text and whether it was a literal (single-quoted) string.
    private mutating func parseQuotedString() throws -> (String, Bool) {
        let start = location()
        guard let quote = peek() else {
            throw diagnostic("expected a string", at: start)
        }

        let isLiteral = quote == "'"

        // Detect the multi-line form: three identical quote characters.
        if peek(1) == quote && peek(2) == quote {
            advance(); advance(); advance()
            // A newline immediately after the opening delimiter is trimmed.
            if peek() == "\n" { advance() }
            return (try parseMultilineString(quote: quote, isLiteral: isLiteral, start: start), isLiteral)
        }

        advance() // opening quote
        var out = String.UnicodeScalarView()

        while true {
            guard let c = peek() else {
                throw diagnostic("unterminated string", at: start)
            }
            if c == "\n" {
                throw diagnostic(
                    "unterminated string",
                    at: start,
                    hint: "a single-quoted string cannot span lines; use triple quotes"
                )
            }
            if c == quote {
                advance()
                return (String(out), isLiteral)
            }
            if c == "\\" && !isLiteral {
                advance()
                out.append(try parseEscape())
                continue
            }
            try rejectControlCharacter(c, allowNewline: false)
            out.append(c)
            advance()
        }
    }

    private mutating func parseMultilineString(
        quote: Unicode.Scalar,
        isLiteral: Bool,
        start: SourceLocation
    ) throws -> String {
        var out = String.UnicodeScalarView()

        while true {
            guard let c = peek() else {
                throw diagnostic("unterminated multi-line string", at: start)
            }

            if c == quote && peek(1) == quote && peek(2) == quote {
                // Up to two quotes may sit directly before the closing
                // delimiter and belong to the content: `"""x""""` is `x"`.
                // Anything past five is left for expectLineEnd to reject.
                var run = 3
                while run < 5, peek(run) == quote { run += 1 }
                for _ in 0 ..< run - 3 { out.append(quote) }
                for _ in 0 ..< run { advance() }
                return String(out)
            }

            if c == "\\" && !isLiteral {
                // A line-ending backslash swallows the newline and all
                // following whitespace, which is how TOML folds long lines.
                // Whitespace may sit between the backslash and the newline.
                var ahead = 1
                while peek(ahead) == " " || peek(ahead) == "\t" { ahead += 1 }
                if peek(ahead) == "\n" {
                    for _ in 0 ..< ahead { advance() }
                    while let ch = peek(), ch == "\n" || ch == " " || ch == "\t" { advance() }
                    continue
                }
                advance()
                out.append(try parseEscape())
                continue
            }

            try rejectControlCharacter(c, allowNewline: true)
            out.append(c)
            advance()
        }
    }

    /// TOML forbids raw control characters in strings, tab excepted. They are
    /// invisible in an editor, so a pasted one is never what the user meant.
    private func rejectControlCharacter(_ c: Unicode.Scalar, allowNewline: Bool) throws {
        guard Self.isForbiddenControl(c), !(allowNewline && c == "\n") else { return }
        if leniency != nil {
            return try tolerate(
                "control character U+\(String(format: "%04X", c.value)) is not allowed in a string",
                at: location(), instead: "kept as is")
        }
        throw diagnostic(
            "control character U+\(String(format: "%04X", c.value)) is not allowed in a string",
            at: location(),
            hint: "write it as an escape, for example \\u\(String(format: "%04X", c.value))"
        )
    }

    private static func isForbiddenControl(_ c: Unicode.Scalar) -> Bool {
        (c.value < 0x20 && c != "\t") || c.value == 0x7F
    }

    private mutating func parseEscape() throws -> Unicode.Scalar {
        let start = location()
        guard let c = peek() else {
            throw diagnostic("unterminated escape sequence", at: start)
        }
        advance()

        switch c {
        case "n":  return "\n"
        case "t":  return "\t"
        case "r":  return "\r"
        case "\"": return "\""
        case "\\": return "\\"
        // No `\0` or `\e`: neither is in TOML 1.0. The earlier parser took
        // `\0`, so lenient loading still does.
        case "b":  return "\u{08}"
        case "f":  return "\u{0C}"
        case "u":  return try parseUnicodeEscape(digits: 4, start: start)
        case "U":  return try parseUnicodeEscape(digits: 8, start: start)
        case "0" where leniency != nil:
            try tolerate("'\\0' is not a TOML escape", at: start, instead: "read as U+0000")
            return "\u{00}"
        default:
            throw diagnostic("unknown escape sequence '\\\(c)'", at: start)
        }
    }

    private mutating func parseUnicodeEscape(digits: Int, start: SourceLocation) throws -> Unicode.Scalar {
        var hex = ""
        for _ in 0 ..< digits {
            // ASCII only: Character.isHexDigit also accepts fullwidth digits,
            // which UInt32(_:radix:) then rejects.
            guard let c = peek(), Self.digitValue(c, radix: 16) != nil else {
                throw diagnostic("expected \(digits) hex digits in unicode escape", at: start)
            }
            hex.unicodeScalars.append(c)
            advance()
        }
        guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else {
            throw diagnostic("'\(hex)' is not a valid unicode scalar", at: start)
        }
        return scalar
    }

    // MARK: - Number classification

    private enum NumberParse {
        case integer(Int)
        case double(Double)
        /// Number-shaped, but breaks a TOML rule.
        case invalid(String, hint: String?)
        case notANumber
    }

    /// How the parser before the TOML 1.0 grammar read a number token, for
    /// lenient loading only: strip every underscore, allow a sign anywhere
    /// before a 0x/0o/0b prefix, and fall back to `Double(_:)` for anything
    /// with a '.' or exponent. Kept verbatim in behaviour, including its
    /// quirks (`0123` is decimal 123, not octal), because the point is that a
    /// config which loaded before reads the same now.
    private static func legacyNumber(_ token: String) -> (value: TOMLValue, description: String)? {
        var text = token.replacingOccurrences(of: "_", with: "")
        let floatText = text
        var sign = 1
        if text.hasPrefix("-") { sign = -1; text.removeFirst() }
        else if text.hasPrefix("+") { text.removeFirst() }
        if !text.isEmpty {
            var radix = 10
            if text.hasPrefix("0x") { radix = 16; text.removeFirst(2) }
            else if text.hasPrefix("0o") { radix = 8; text.removeFirst(2) }
            else if text.hasPrefix("0b") { radix = 2; text.removeFirst(2) }
            if !text.isEmpty, let magnitude = UInt64(text, radix: radix) {
                if sign < 0, magnitude == UInt64(Int.max) + 1 { return (.integer(Int.min), "\(Int.min)") }
                if magnitude <= UInt64(Int.max) {
                    let value = sign * Int(magnitude)
                    return (.integer(value), "\(value)")
                }
            }
        }
        guard floatText.contains(where: { $0 == "." || $0 == "e" || $0 == "E" }),
              !floatText.lowercased().hasPrefix("0x"),
              let value = Double(floatText) else { return nil }
        return (.double(value), "\(value)")
    }

    /// Classifies a bare token against the TOML 1.0 number grammar.
    ///
    /// Hand-written rather than delegated to `Int(_:)`/`Double(_:)`, because
    /// those accept a superset: `UInt64("+5", radix: 16)` takes the sign after
    /// a `0x` prefix, and `Double(".5")` takes a missing integer part.
    private static func parseNumber(_ token: String) -> NumberParse {
        switch token {
        case "inf", "+inf": return .double(.infinity)
        case "-inf":        return .double(-.infinity)
        case "nan", "+nan", "-nan": return .double(.nan)
        default: break
        }

        let s = Array(token.unicodeScalars)
        guard !s.isEmpty else { return .notANumber }

        var i = 0
        var negative = false
        if s[0] == "+" || s[0] == "-" {
            negative = s[0] == "-"
            i = 1
        }
        guard i < s.count, digitValue(s[i], radix: 10) != nil else {
            // `.5`, `+.5`, `-_1`, `yes`: nothing digit-led.
            if i < s.count, s[i] == "." || s[i] == "_" {
                return .invalid("a number must start with a digit",
                                hint: "write 0.5, not .5; underscores go between digits")
            }
            return .notANumber
        }

        // Prefixed integers. TOML gives them no sign at all.
        if s.count - i >= 2, s[i] == "0", let radix = prefixRadix(s[i + 1]) {
            if i > 0 {
                return .invalid("hexadecimal, octal and binary integers cannot have a sign", hint: nil)
            }
            let digits = s[(i + 2)...]
            guard isDigitRun(digits, radix: radix) else {
                return .invalid("malformed \(radixName(radix)) integer",
                                hint: "use digits \(radixDigits(radix)), optionally separated by single underscores")
            }
            guard let magnitude = UInt64(String(String.UnicodeScalarView(digits.filter { $0 != "_" })),
                                         radix: radix),
                  magnitude <= UInt64(Int.max) else {
                return .invalid("integer out of range", hint: "integers must fit in a signed 64-bit value")
            }
            return .integer(Int(magnitude))
        }

        // Decimal: int-part [ "." frac ] [ e [sign] exp ].
        func run(from start: Int) -> Int {
            var end = start
            while end < s.count, digitValue(s[end], radix: 10) != nil || s[end] == "_" { end += 1 }
            return end
        }

        let intEnd = run(from: i)
        let intPart = s[i ..< intEnd]
        guard isDigitRun(intPart, radix: 10) else {
            return .invalid("underscores must sit between two digits", hint: nil)
        }
        guard intPart.count == 1 || intPart.first != "0" else {
            return .invalid("leading zeros are not allowed", hint: "write 123, not 0123")
        }

        var cursor = intEnd
        var isFloat = false

        if cursor < s.count, s[cursor] == "." {
            let fracEnd = run(from: cursor + 1)
            guard isDigitRun(s[(cursor + 1) ..< fracEnd], radix: 10) else {
                return .invalid("a decimal point must have digits on both sides", hint: "write 1.0, not 1.")
            }
            cursor = fracEnd
            isFloat = true
        }

        if cursor < s.count, s[cursor] == "e" || s[cursor] == "E" {
            var expStart = cursor + 1
            if expStart < s.count, s[expStart] == "+" || s[expStart] == "-" { expStart += 1 }
            let expEnd = run(from: expStart)
            guard isDigitRun(s[expStart ..< expEnd], radix: 10) else {
                return .invalid("malformed exponent", hint: "for example 1e-5 or 2.5E+3")
            }
            cursor = expEnd
            isFloat = true
        }

        guard cursor == s.count else { return .notANumber }

        let cleaned = String(String.UnicodeScalarView(s.filter { $0 != "_" }))

        if isFloat {
            guard let value = Double(cleaned) else { return .notANumber }
            return .double(value)
        }

        // Parse the magnitude unsigned: |Int.min| does not fit in a signed Int,
        // so `-9223372036854775808` was rejected as invalid.
        let digits = negative || cleaned.hasPrefix("+") ? String(cleaned.dropFirst()) : cleaned
        guard let magnitude = UInt64(digits, radix: 10) else {
            return .invalid("integer out of range", hint: "integers must fit in a signed 64-bit value")
        }
        if negative {
            if magnitude == UInt64(Int.max) + 1 { return .integer(Int.min) }
            guard magnitude <= UInt64(Int.max) else {
                return .invalid("integer out of range", hint: "integers must fit in a signed 64-bit value")
            }
            return .integer(-Int(magnitude))
        }
        guard magnitude <= UInt64(Int.max) else {
            return .invalid("integer out of range", hint: "integers must fit in a signed 64-bit value")
        }
        return .integer(Int(magnitude))
    }

    /// Digits of `radix`, with single underscores allowed only between digits.
    private static func isDigitRun(_ run: ArraySlice<Unicode.Scalar>, radix: Int) -> Bool {
        guard let first = run.first, let last = run.last,
              digitValue(first, radix: radix) != nil,
              digitValue(last, radix: radix) != nil else { return false }
        var previousWasUnderscore = false
        for c in run {
            if c == "_" {
                if previousWasUnderscore { return false }
                previousWasUnderscore = true
            } else if digitValue(c, radix: radix) != nil {
                previousWasUnderscore = false
            } else {
                return false
            }
        }
        return true
    }

    /// ASCII only, unlike `Character.isHexDigit` / `isNumber`.
    static func digitValue(_ c: Unicode.Scalar, radix: Int) -> Int? {
        let v: Int
        switch c.value {
        case 0x30 ... 0x39: v = Int(c.value - 0x30)
        case 0x41 ... 0x46: v = Int(c.value - 0x41 + 10)
        case 0x61 ... 0x66: v = Int(c.value - 0x61 + 10)
        default: return nil
        }
        return v < radix ? v : nil
    }

    private static func prefixRadix(_ c: Unicode.Scalar) -> Int? {
        switch c {
        case "x": return 16
        case "o": return 8
        case "b": return 2
        default: return nil
        }
    }

    private static func radixName(_ radix: Int) -> String {
        switch radix {
        case 16: return "hexadecimal"
        case 8:  return "octal"
        default: return "binary"
        }
    }

    private static func radixDigits(_ radix: Int) -> String {
        switch radix {
        case 16: return "0-9 and a-f"
        case 8:  return "0-7"
        default: return "0 and 1"
        }
    }

    /// A date or time literal, which this parser rejects explicitly.
    ///
    /// Only real date shapes count. An earlier "digit-led with an interior
    /// dash" rule took `1e-5` and `1.5E-3` for dates while `-1e-5` parsed.
    private func looksLikeDateTime(_ token: String) -> Bool {
        if token.contains(":") { return true }
        let s = Array(token.unicodeScalars.prefix(10))
        guard s.count == 10, s[4] == "-", s[7] == "-" else { return false }
        return [0, 1, 2, 3, 5, 6, 8, 9].allSatisfy { Self.digitValue(s[$0], radix: 10) != nil }
    }

    // MARK: - Character classes

    private static func isASCIIAlphanumeric(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A: return true
        default: return false
        }
    }

    /// ASCII bare keys per TOML 1.0, plus non-ASCII letters, digits and
    /// combining marks, which the parser has always accepted (and TOML 1.1
    /// allows).
    private func isBareKeyCharacter(_ c: Unicode.Scalar) -> Bool {
        if Self.isASCIIAlphanumeric(c) || c == "_" || c == "-" { return true }
        guard c.value > 0x7F else { return false }
        let p = c.properties
        switch p.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber,
             .letterNumber, .otherNumber:
            return true
        default:
            return p.isAlphabetic
        }
    }

    private func isBareValueCharacter(_ c: Unicode.Scalar) -> Bool {
        if Self.isASCIIAlphanumeric(c) { return true }
        switch c {
        case "+", "-", ".", "_", ":": return true
        default: return c.value > 0x7F && c.properties.isAlphabetic
        }
    }

    // MARK: - Cursor

    private func peek(_ offset: Int = 0) -> Unicode.Scalar? {
        let i = index + offset
        return i < chars.count ? chars[i] : nil
    }

    private mutating func advance() {
        guard index < chars.count else { return }
        if chars[index] == "\n" {
            line += 1
            column = 1
        } else {
            column += 1
        }
        index += 1
    }

    private func location() -> SourceLocation {
        SourceLocation(line: line, column: column)
    }

    private mutating func expect(_ c: Unicode.Scalar, context: String, hint: String? = nil) throws {
        guard peek() == c else {
            let found = peek().map { "'\($0)'" } ?? "end of file"
            throw diagnostic(
                "expected '\(c)' in \(context), found \(found)",
                at: location(),
                hint: hint
            )
        }
        advance()
    }

    /// Consumes to the end of the current line, rejecting trailing junk.
    private mutating func expectLineEnd() throws {
        skipInlineWhitespace()

        if peek() == "#" { try skipComment() }

        guard let c = peek() else { return }
        guard c == "\n" else {
            throw diagnostic(
                "unexpected '\(c)' after the end of this entry",
                at: location(),
                hint: "each key/value pair goes on its own line"
            )
        }
        advance()
    }

    private mutating func skipInlineWhitespace() {
        while let c = peek(), c == " " || c == "\t" { advance() }
    }

    /// Skips whitespace, newlines and comments.
    private mutating func skipTrivia() throws {
        while let c = peek() {
            if c == " " || c == "\t" || c == "\n" {
                advance()
            } else if c == "#" {
                try skipComment()
            } else {
                return
            }
        }
    }

    /// Consumes a comment up to its newline. TOML forbids control characters
    /// other than tab here too.
    private mutating func skipComment() throws {
        while let c = peek(), c != "\n" {
            if Self.isForbiddenControl(c) {
                try tolerate(
                    "control character U+\(String(format: "%04X", c.value)) is not allowed in a comment",
                    at: location(), instead: "ignored with the rest of the comment")
            }
            advance()
        }
    }

    private func diagnostic(
        _ message: String,
        at location: SourceLocation,
        hint: String? = nil
    ) -> ConfigDiagnostics {
        ConfigDiagnostics([
            ConfigDiagnostic(severity: .error, message: message, location: location, hint: hint)
        ])
    }

    // MARK: - Freeze

    private func freeze(_ builder: TableBuilder) -> TOMLTable {
        var table = TOMLTable(location: builder.location)

        for key in builder.keys {
            guard let entry = builder.values[key] else { continue }
            switch entry {
            case .node(let node):
                table.insert(node, for: key)

            case .table(let child):
                table.insert(TOMLNode(.table(freeze(child)), at: child.location), for: key)

            case .tableArray(let elements):
                let nodes = elements.map { TOMLNode(.table(freeze($0)), at: $0.location) }
                let location = elements.first?.location ?? builder.location
                table.insert(TOMLNode(.array(nodes), at: location), for: key)
            }
        }

        return table
    }
}
