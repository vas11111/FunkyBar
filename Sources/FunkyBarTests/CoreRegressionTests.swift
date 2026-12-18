import CoreGraphics
import Foundation
import TestKit
import FunkyBarCore

// Regression tests for the core review fixes. Each case names the input that
// used to misbehave and what it did.

private func parses(_ t: TestContext, _ source: String, file: String = #fileID, line: UInt = #line) throws -> TOMLTable {
    do {
        return try TOMLParser.parse(source)
    } catch {
        t.fail("expected \(source.debugDescription) to parse, got \(error)", file: file, line: line)
        throw error
    }
}

private func rejects(_ t: TestContext, _ source: String, _ needle: String? = nil,
                     file: String = #fileID, line: UInt = #line) {
    do {
        _ = try TOMLParser.parse(source)
        t.fail("expected \(source.debugDescription) to be rejected", file: file, line: line)
    } catch let diagnostics as ConfigDiagnostics {
        if let needle {
            let message = diagnostics.items.first?.message ?? ""
            t.expect(message.contains(needle),
                     "\(source.debugDescription): expected \"\(needle)\" in \"\(message)\"",
                     file: file, line: line)
        }
    } catch {
        t.fail("unexpected error type \(error)", file: file, line: line)
    }
}

private func value(_ table: TOMLTable, _ key: String = "a") -> TOMLValue? { table[key]?.value }

private func stringValue(_ table: TOMLTable, _ key: String = "a") -> String? {
    if case .string(let s)? = table[key]?.value { return s }
    return nil
}

private func scalars(_ s: String?) -> [UInt32] { s.map { $0.unicodeScalars.map(\.value) } ?? [] }

let coreTOMLRegressionTests = Suite("Core regressions: TOML grammar") { s in

    s.test("a float with a negative exponent is a number, not a date") { t in
        // looksLikeDateTime took any digit-led token with an interior '-'.
        t.expectEqual(value(try parses(t, "a = 1e-5\n")), .double(1e-5))
        t.expectEqual(value(try parses(t, "a = 1.5E-3\n")), .double(1.5e-3))
        t.expectEqual(value(try parses(t, "a = -1e-5\n")), .double(-1e-5))
        t.expectEqual(value(try parses(t, "a = 2.5e+3\n")), .double(2500))
        t.expectEqual(value(try parses(t, "a = 1_0.5e1_0\n")), .double(10.5e10))
        rejects(t, "a = 1979-05-27\n", "date and time")
        rejects(t, "a = 1979-05-27T07:32:00Z\n", "date and time")
        rejects(t, "a = 07:32:00\n", "date and time")
    }

    s.test("multi-line strings may end with one or two content quotes") { t in
        t.expectEqual(stringValue(try parses(t, "a = \"\"\"x\"\"\"\"\n")), "x\"")
        t.expectEqual(stringValue(try parses(t, "a = \"\"\"x\"\"\"\"\"\n")), "x\"\"")
        t.expectEqual(stringValue(try parses(t, "a = '''x''''\n")), "x'")
        t.expectEqual(stringValue(try parses(t, "a = \"\"\"\"x\"\"\"\n")), "\"x")
        // Six quotes is content `""` plus a closing delimiter plus a stray quote.
        rejects(t, "a = \"\"\"x\"\"\"\"\"\"\n")
    }

    s.test("a line-ending backslash may be followed by whitespace") { t in
        t.expectEqual(stringValue(try parses(t, "a = \"\"\"one \\  \t\n   two\"\"\"\n")), "one two")
        t.expectEqual(stringValue(try parses(t, "a = \"\"\"one \\\n\n  two\"\"\"\n")), "one two")
        // A backslash followed by spaces and then text is still an error.
        rejects(t, "a = \"\"\"one \\  two\"\"\"\n", "escape")
    }

    s.test("prefixed integers take no sign and no sign after the prefix") { t in
        rejects(t, "a = 0x+5\n", "not a valid value")
        rejects(t, "a = -0x10\n", "cannot have a sign")
        rejects(t, "a = +0o7\n", "cannot have a sign")
        rejects(t, "a = 0x\n")
        rejects(t, "a = 0x_1\n")
        rejects(t, "a = 0b102\n")
        rejects(t, "a = 0XFF\n")
        t.expectEqual(value(try parses(t, "a = 0xDEAD_beef\n")), .integer(0xDEADBEEF))
        t.expectEqual(value(try parses(t, "a = 0o755\n")), .integer(0o755))
        t.expectEqual(value(try parses(t, "a = 0b1010\n")), .integer(10))
    }

    s.test("decimal numbers follow the TOML 1.0 grammar") { t in
        rejects(t, "a = -+5\n", "not a valid value")
        rejects(t, "a = 0123\n", "leading zeros")
        rejects(t, "a = 00\n", "leading zeros")
        rejects(t, "a = 0_1\n", "leading zeros")
        rejects(t, "a = _1_\n", "not a valid value")
        rejects(t, "a = 1_\n", "underscores")
        rejects(t, "a = 1__0\n", "underscores")
        rejects(t, "a = .5\n", "start with a digit")
        rejects(t, "a = 5.\n", "decimal point")
        rejects(t, "a = 1.e5\n", "decimal point")
        rejects(t, "a = 1e\n", "exponent")
        rejects(t, "a = 1e_5\n", "exponent")
        rejects(t, "a = 99999999999999999999\n", "out of range")
        t.expectEqual(value(try parses(t, "a = 0\n")), .integer(0))
        t.expectEqual(value(try parses(t, "a = -0\n")), .integer(0))
        t.expectEqual(value(try parses(t, "a = +7\n")), .integer(7))
        t.expectEqual(value(try parses(t, "a = 1_000\n")), .integer(1000))
        t.expectEqual(value(try parses(t, "a = 0.5\n")), .double(0.5))
        t.expectEqual(value(try parses(t, "a = 0e0\n")), .double(0))
        t.expectEqual(value(try parses(t, "a = -9223372036854775808\n")), .integer(Int.min))
        t.expectEqual(value(try parses(t, "a = -inf\n")), .double(-.infinity))
    }

    s.test("escapes are the TOML 1.0 set only") { t in
        rejects(t, "a = \"\\0\"\n", "unknown escape")
        rejects(t, "a = \"\\e\"\n", "unknown escape")
        rejects(t, "a = \"\\u\u{FF26}\u{FF26}\u{FF26}\u{FF26}\"\n", "hex digits")
        rejects(t, "a = \"\\uD800\"\n", "unicode scalar")
        t.expectEqual(stringValue(try parses(t, "a = \"\\u00e9\\U0001F600\\b\\f\"\n")),
                      "\u{e9}\u{1F600}\u{08}\u{0C}")
    }

    s.test("raw control characters are rejected in strings and comments") { t in
        rejects(t, "a = \"x\u{01}y\"\n", "control character")
        rejects(t, "a = 'x\u{7F}y'\n", "control character")
        rejects(t, "a = \"\"\"x\u{00}y\"\"\"\n", "control character")
        rejects(t, "a = '''x\ry'''\n", "control character")
        rejects(t, "a = 1 # x\u{01}\n", "control character")
        // Tab is the one control character TOML allows.
        t.expectEqual(stringValue(try parses(t, "a = \"x\ty\" # c\tc\n")), "x\ty")
        t.expectEqual(stringValue(try parses(t, "a = \"\"\"x\ny\"\"\"\n")), "x\ny")
    }

    s.test("a dotted-key table cannot be reopened with a header") { t in
        rejects(t, "[t]\nb.c = 1\n[t.b]\nd = 2\n", "dotted keys")
        rejects(t, "a.b = 1\n[a]\nc = 2\n", "dotted keys")
        // Nor can a dotted key add to a header-defined table or an array of tables.
        rejects(t, "[a.b]\nx = 1\n[a]\nb.c = 1\n", "[header]")
        rejects(t, "[[a.b]]\n[a]\nb.y = 2\n", "array of tables")
        // Sub-tables of a dotted-key table remain allowed, as does defining an
        // implicit parent later.
        let fruit = try parses(t, "[fruit]\napple.color = 1\n[fruit.apple.texture]\nsmooth = true\n")
        guard case .table(let f)? = fruit["fruit"]?.value, case .table(let apple)? = f["apple"]?.value else {
            return t.fail("fruit.apple missing")
        }
        t.expectEqual(apple.keys, ["color", "texture"])
        _ = try parses(t, "[a.b.c]\nx = 1\n[a]\nd = 1\n")
        _ = try parses(t, "a.b = 1\na.c = 2\n")
        _ = try parses(t, "[[item]]\nstyle.color = 1\nstyle.height = 2\n[[item]]\nstyle.color = 3\n")
    }

    s.test("a quote followed by a combining mark still opens a string") { t in
        // A grapheme walk fused `"` and U+0301 into one Character.
        t.expectEqual(scalars(stringValue(try parses(t, "a = \"\u{0301}x\"\n"))), [0x301, 0x78])
        t.expectEqual(scalars(stringValue(try parses(t, "a = '\u{0301}'\n"))), [0x301])
        let table = try parses(t, "e\u{0301} = 1\n")
        t.expectEqual(table.keys.map(scalars), [[0x65, 0x301]])
    }
}

/// Parses leniently, as the bar loads configs, and returns the table with the
/// warning messages.
private func lenient(_ t: TestContext, _ source: String,
                     file: String = #fileID, line: UInt = #line) throws -> (TOMLTable, [String]) {
    var warnings: [ConfigDiagnostic] = []
    do {
        let table = try TOMLParser.parse(source, warnings: &warnings)
        t.expect(warnings.allSatisfy { $0.severity == .warning }, "\(warnings)", file: file, line: line)
        return (table, warnings.map(\.message))
    } catch {
        t.fail("expected \(source.debugDescription) to load leniently, got \(error)", file: file, line: line)
        throw error
    }
}

let coreLenientLoadingTests = Suite("Core regressions: lenient loading") { s in
    // Each form here is refused by strict parse(_:) (see the grammar suite)
    // but loaded before the TOML 1.0 grammar landed, so the bar still loads
    // it, with one warning each, as sketchybar keeps going past a bad line.

    s.test("non-1.0 numbers load as the earlier parser read them") { t in
        let cases: [(String, TOMLValue)] = [
            ("a = 0123\n", .integer(123)),
            ("a = 00\n", .integer(0)),
            ("a = 0_1\n", .integer(1)),
            ("a = 1_\n", .integer(1)),
            ("a = 1__0\n", .integer(10)),
            ("a = -0x10\n", .integer(-16)),
            ("a = +0o7\n", .integer(7)),
            ("a = .5\n", .double(0.5)),
            ("a = 5.\n", .double(5)),
            ("a = 1.e5\n", .double(100_000)),
            // UInt64("+5") accepts the sign, so the earlier parser read -5.
            ("a = -+5\n", .integer(-5)),
            ("a = 1e_5\n", .double(100_000)),
        ]
        for (source, expected) in cases {
            let (table, warnings) = try lenient(t, source)
            t.expectEqual(value(table), expected, source)
            t.expectEqual(warnings.count, 1, "\(source): \(warnings)")
            t.expectContains(warnings.first ?? "", "not a valid TOML number")
        }
        // Valid numbers produce no warning.
        let (table, warnings) = try lenient(t, "a = 1_000\nb = 0xff\nc = 0.5\n")
        t.expectEqual(warnings, [])
        t.expectEqual(value(table, "b"), .integer(255))
    }

    s.test("numbers no parser could read are still errors") { t in
        for source in ["a = 1e\n", "a = 0x\n", "a = 99999999999999999999\n", "a = 0b102\n", "a = 1.2.3\n"] {
            var warnings: [ConfigDiagnostic] = []
            try t.expectThrows({ _ = try TOMLParser.parse(source, warnings: &warnings) }, source)
        }
    }

    s.test("\\0 and raw control characters load with a warning") { t in
        let (nul, nulWarnings) = try lenient(t, "a = \"x\\0y\"\n")
        t.expectEqual(stringValue(nul), "x\u{00}y")
        t.expectEqual(nulWarnings.count, 1)
        let (raw, rawWarnings) = try lenient(t, "a = \"x\u{01}y\" # c\u{01}\n")
        t.expectEqual(stringValue(raw), "x\u{01}y")
        t.expectEqual(rawWarnings.count, 2, "\(rawWarnings)")
        t.expect(rawWarnings.allSatisfy { $0.contains("control character") }, "\(rawWarnings)")
        // `\e` was never accepted, so it stays an error.
        var warnings: [ConfigDiagnostic] = []
        try t.expectThrows({ _ = try TOMLParser.parse("a = \"\\e\"\n", warnings: &warnings) }, "\\e")
    }

    s.test("dotted-key and header tables merge as they used to") { t in
        let (reopened, w1) = try lenient(t, "a.b = 1\n[a]\nc = 2\n")
        guard case .table(let a)? = reopened["a"]?.value else { return t.fail("a missing") }
        t.expectEqual(a.keys, ["b", "c"])
        t.expectEqual(w1.count, 1)

        let (intoHeader, w2) = try lenient(t, "[a.b]\nx = 1\n[a]\nb.c = 1\n")
        guard case .table(let a2)? = intoHeader["a"]?.value, case .table(let b)? = a2["b"]?.value else {
            return t.fail("a.b missing")
        }
        t.expectEqual(b.keys, ["x", "c"])
        t.expectEqual(w2.count, 1)

        let (intoArray, w3) = try lenient(t, "[[a.b]]\nx = 1\n[[a.b]]\nx = 2\n[a]\nb.y = 3\n")
        guard case .table(let a3)? = intoArray["a"]?.value, case .array(let elements)? = a3["b"]?.value,
              elements.count == 2, case .table(let last) = elements[1].value else {
            return t.fail("a.b elements missing")
        }
        t.expectEqual(last.keys, ["x", "y"], "the dotted key lands on the last element")
        t.expectEqual(w3.count, 1)

        // A real redefinition is still an error, located at the header that
        // took the table over, not at the dotted key.
        var redefined: [ConfigDiagnostic] = []
        let error = try t.expectThrows({ _ = try TOMLParser.parse("a.b = 1\n[a]\n[a]\n", warnings: &redefined) })
        t.expectContains((error as? ConfigDiagnostics)?.items.first?.hint ?? "", "line 2")
        var warnings: [ConfigDiagnostic] = []
        try t.expectThrows({ _ = try TOMLParser.parse("[a]\nx = 1\n[a]\ny = 2\n", warnings: &warnings) }, "[a] twice")
    }

    s.test("parser warnings reach the decoder's diagnostics") { t in
        var warnings: [ConfigDiagnostic] = []
        let table = try TOMLParser.parse("[bar]\nheight = 032\n", warnings: &warnings)
        let outcome = ConfigDecoder.decode(table, parserWarnings: warnings)
        t.expectEqual(outcome.diagnostics.errors.count, 0)
        t.expectEqual(outcome.diagnostics.warnings.count, 1)
        t.expectEqual(outcome.config.bar.height, 32)
    }
}

private func decode(_ source: String) throws -> ConfigDecoder.Outcome {
    ConfigDecoder.decode(try TOMLParser.parse(source))
}

private func messages(_ items: [ConfigDiagnostic]) -> [String] { items.map(\.message) }

let coreDiagnosticsRegressionTests = Suite("Core regressions: tokens and diagnostics") { s in

    s.test("a theme token may contain '-'") { t in
        // The token body allowed only alphanumerics, '.', '_', so this
        // rendered literally with no diagnostic.
        let outcome = try decode("""
        [theme]
        accent-dark = "#112233"
        [[item]]
        id = "x"
        label = { text = "hi", color = "$accent-dark" }
        """)
        t.expectEqual(messages(outcome.diagnostics.items), [])
        let item = try t.require(outcome.config.item(withID: "x"))
        t.expectEqual(item.label.color, try Color.parse("#112233").get())
    }

    s.test("an unresolved name with '-' stays text and only warns") { t in
        // Allowing '-' in tokens made "$HOME-dir" an unknown token, an error
        // that refused a config which loaded before.
        let outcome = try decode("""
        [[item]]
        id = "x"
        label = { text = "$HOME-dir" }
        """)
        t.expectEqual(outcome.diagnostics.items.filter { $0.severity == .error }.count, 0)
        t.expectEqual(outcome.diagnostics.items.filter { $0.severity == .warning }.count, 1)
        t.expectEqual(outcome.config.item(withID: "x")?.label.template.source, "$HOME-dir")
    }

    s.test("literal and template strings that start with '$' are not tokens") { t in
        let outcome = try decode("""
        [theme]
        a = "#000000"
        [[item]]
        id = "x"
        label = "$5"
        icon = "${price}"
        [[item]]
        id = "y"
        label = "$-5"
        """)
        t.expectEqual(messages(outcome.diagnostics.items), [])
        t.expectEqual(outcome.config.item(withID: "x")?.label.template.source, "$5")
        t.expectEqual(outcome.config.item(withID: "y")?.label.template.source, "$-5")
    }

    s.test("a theme error does not hide token errors elsewhere") { t in
        // A settle-pass error used to return the raw root, dropping every
        // diagnostic outside the theme.
        let outcome = try decode("""
        [theme]
        a = "$nope"
        [[item]]
        id = "x"
        label = { text = "hi", color = "$missing" }
        """)
        let errors = messages(outcome.diagnostics.errors)
        t.expectEqual(errors.filter { $0.contains("'$nope'") }.count, 1, "\(errors)")
        t.expectEqual(errors.filter { $0.contains("'$missing'") }.count, 1, "\(errors)")
    }

    s.test("inline provider options are not unknown keys") { t in
        let outcome = try decode("""
        [[item]]
        id = "x"
        provider = "clock"
        time = "HH:mm"
        format = "{time}"
        """)
        t.expectEqual(messages(outcome.diagnostics.items), [])
        let options = try t.require(outcome.config.item(withID: "x")?.provider?.options)
        t.expectEqual(options.keys.sorted(), ["format", "time"])
    }

    s.test("a misspelt item key next to an inline provider still warns") { t in
        let outcome = try decode("""
        [[item]]
        id = "x"
        provider = "clock"
        lable = "hi"
        """)
        let warning = try t.require(outcome.diagnostics.warnings.first)
        t.expectContains(warning.message, "item[0].lable")
        t.expectEqual(warning.hint, "did you mean 'label'?")
    }

    s.test("a table-form provider leaves unknown item keys reported") { t in
        let outcome = try decode("""
        [[item]]
        id = "x"
        format = "{time}"
        [item.provider]
        kind = "clock"
        """)
        t.expectEqual(messages(outcome.diagnostics.warnings), ["unknown key 'item[0].format'"])
    }

    s.test("a misspelt popup trigger warns and falls back to a click popup") { t in
        // It used to fall back silently; it still falls back, so the config
        // loads, but now says so.
        let outcome = try decode("""
        [[item]]
        id = "x"
        label = "hi"
        popup = "hovr"
        """)
        t.expectEqual(outcome.diagnostics.errors.count, 0)
        let warning = try t.require(outcome.diagnostics.warnings.first)
        t.expectContains(warning.message, "item[0].popup")
        t.expectContains(try t.require(warning.hint), "\"hover\"")
        t.expectEqual(outcome.config.item(withID: "x")?.popup?.trigger, .click)
        let hover = try decode("[[item]]\nid = \"x\"\npopup = \"hover\"\n")
        t.expectEqual(hover.config.item(withID: "x")?.popup?.trigger, .hover)
    }

    s.test("a fullwidth hex digit is not a colour") { t in
        // isHexDigit accepted it, UInt8(radix:) returned nil, nil became 0.
        t.expectEqual(Color.parse("#\u{FF46}\u{FF46}\u{FF46}\u{FF46}\u{FF46}\u{FF46}"),
                      .failure(.badDigits))
        t.expectEqual(Color.parse("#\u{0661}23"), .failure(.badDigits))
        t.expectEqual(Color.parse("#fff"), .success(.white))
        t.expectEqual(Color.parse("0xFF000000"), .success(.black))
        t.expectEqual(Color.parse("#80ff0000"),
                      .success(Color(red: 1, green: 0, blue: 0, alpha: 128.0 / 255.0)))
        t.expectEqual(Color.parse("#ff"), .failure(.badLength(2)))
    }

    s.test("lengths, insets and offsets are bounded in magnitude") { t in
        // 1e308 per side is finite but sums to infinity, and the NaN frames
        // that follow make CALayer throw.
        let outcome = try decode("""
        [bar]
        height = 20000
        padding = { left = 1e308, right = 1e308 }
        offset = { x = -1e308, y = 0 }
        """)
        // Warned and clamped, not refused: such configs loaded before.
        t.expectEqual(messages(outcome.diagnostics.errors), [])
        let warnings = messages(outcome.diagnostics.warnings)
        t.expectEqual(warnings.count, 4, "\(warnings)")
        t.expect(warnings.allSatisfy { $0.contains("too large") }, "\(warnings)")
        t.expectEqual(outcome.config.bar.height, 10_000)
        t.expectEqual(outcome.config.bar.padding.leading, 10_000)
        t.expectEqual(outcome.config.bar.offset.x, -10_000)

        // Negative insets keep working; sketchybar configs rely on them.
        let negative = try decode("""
        [[item]]
        id = "x"
        label = "hi"
        padding = { left = -4 }
        margin = -2
        """)
        t.expectEqual(messages(negative.diagnostics.items), [])
        t.expectEqual(negative.config.item(withID: "x")?.padding.leading, -4)
    }
}

private let layoutMeasurer = FixedAdvanceMeasurer(advanceRatio: 0.5, lineHeightRatio: 1.0)
private let layoutFont = FontSpec(family: "Test", size: 10)

private func dynamicConfig(_ source: String) throws -> Config {
    let outcome = try decode(source)
    if outcome.diagnostics.hasErrors {
        throw outcome.diagnostics
    }
    return outcome.config
}

private func flatIDs(_ nodes: [ResolvedNode]) -> [String] {
    nodes.flatMap { node -> [String] in
        switch node {
        case .item(let item): [item.id]
        case .group(let group): [group.id] + group.items.map(\.id)
        }
    }
}

let coreLayoutRegressionTests = Suite("Core regressions: ids and geometry") { s in

    s.test("a dynamic repeat drops duplicate values and declared ids") { t in
        // The layer tree keys by id, so either duplicate made an item vanish.
        let config = try dynamicConfig("""
        [[item]]
        id = "ws.1"
        label = "static"
        [[item]]
        id = "ws"
        provider = "aerospace"
        repeat = "workspace"
        label = "{workspace}"
        """)
        let nodes = ConfigResolver.resolve(
            config, inputs: .init(repeats: ["ws": ["1", "2", "2", "3", "1"]]))
        let ids = flatIDs(nodes)
        t.expectEqual(ids, ["ws.1", "ws", "ws.2", "ws.3"])
        t.expectEqual(Set(ids).count, ids.count)
    }

    s.test("two dynamic templates cannot generate the same id") { t in
        let config = try dynamicConfig("""
        [[item]]
        id = "a"
        provider = "aerospace"
        repeat = "workspace"
        label = "{workspace}"
        [[item]]
        id = "a.b"
        provider = "aerospace"
        repeat = "workspace"
        label = "{workspace}"
        """)
        // "a" + "b.c" and "a.b" + "c" both spell "a.b.c"; and "a" + "b" is the
        // declared template "a.b".
        let nodes = ConfigResolver.resolve(
            config, inputs: .init(repeats: ["a": ["b.c", "b", "x"], "a.b": ["c", "d"]]))
        // "a.b.c" belongs to the longer template "a.b", the owner
        // item(withID:) would route its clicks to, so "a" keeps only "a.x",
        // which is placed as a bare item rather than an implicit group.
        t.expectEqual(flatIDs(nodes), ["a.x", "a.b", "a.b.c", "a.b.d"])
        t.expectEqual(config.item(withID: "a.b.c")?.templateID, "a.b")
    }

    s.test("item(withID:) prefers the longest dynamic template") { t in
        // `ws.extra.1` used to resolve to `ws` with repeat value "extra.1".
        let config = try dynamicConfig("""
        [[item]]
        id = "ws"
        provider = "aerospace"
        repeat = "workspace"
        label = "a"
        [[item]]
        id = "ws.extra"
        provider = "aerospace"
        repeat = "workspace"
        label = "b"
        """)
        let clone = try t.require(config.item(withID: "ws.extra.1"))
        t.expectEqual(clone.repeatTemplateID, "ws.extra")
        t.expectEqual(clone.repeatValue, "1")
        t.expectEqual(clone.label.template.source, "b")
        t.expectEqual(config.item(withID: "ws.dev.ops")?.repeatValue, "dev.ops")
        t.expectEqual(config.item(withID: "ws")?.repeatValue, nil)
        t.expectNil(config.item(withID: "nope"))
    }

    s.test("the id index follows mutation of nodes") { t in
        var config = Config()
        t.expectNil(config.item(withID: "x"))
        config.nodes.append(.item(ItemConfig(id: "x")))
        t.expectEqual(config.item(withID: "x")?.id, "x")
        var group = GroupConfig(id: "g")
        group.items = [ItemConfig(id: "y")]
        config.nodes = [.group(group)]
        t.expectNil(config.item(withID: "x"))
        t.expectEqual(config.item(withID: "y")?.id, "y")
        // Equality ignores the derived index.
        var other = Config()
        other.nodes = config.nodes
        t.expectEqual(other, config)
    }

    s.test("a repeat value starting with a combining mark keeps its template") { t in
        // dropLast(repeatValue.count + 1) counted Characters, and ".\u{301}"
        // is one Character, so the template id lost a letter.
        let config = try dynamicConfig("""
        [[item]]
        id = "ws"
        provider = "aerospace"
        repeat = "workspace"
        label = "{workspace}"
        [[item]]
        id = "m"
        label = "{repeat}"
        repeat = ["\\u0301x"]
        """)
        let value = "\u{301}x"
        let clone = try t.require(config.item(withID: "ws." + value))
        t.expectEqual(clone.repeatTemplateID, "ws")
        t.expectEqual(clone.repeatValue.map(scalars), scalars(value))
        t.expectEqual(clone.templateID, "ws")

        let fields = ConfigResolver.values(for: clone, inputs: .init(values: ["ws": ["shared": "yes"]]))
        t.expectEqual(fields["shared"], "yes")

        let staticClone = try t.require(config.item(withID: "m." + value))
        t.expectEqual(staticClone.templateID, "m")
        let staticFields = ConfigResolver.values(for: staticClone, inputs: .init(values: ["m": ["k": "v"]]))
        t.expectEqual(staticFields["k"], "v")

        // A hand-built clone without the stored id strips on scalars too.
        var manual = ItemConfig(id: "ws." + value)
        manual.repeatValue = value
        t.expectEqual(manual.templateID, "ws")
    }

    s.test("max_chars keeps exactly that many characters and warns on negatives") { t in
        // As sketchybar: a hard cut, no ellipsis.
        t.expectEqual(ItemResolver.truncate("hello world", to: 5), "hello")
        t.expectEqual(ItemResolver.truncate("hello", to: 5), "hello")
        t.expectEqual(ItemResolver.truncate("hello", to: 1), "h")
        t.expectEqual(ItemResolver.truncate("hello", to: nil), "hello")
        t.expectEqual(ItemResolver.truncate("hello", to: -3), "hello")
        for limit in 1 ... 6 {
            t.expectEqual(ItemResolver.truncate("日本語テキスト", to: limit).count, limit, "limit \(limit)")
        }

        let negative = try decode("[[item]]\nid = \"x\"\nlabel = { text = \"hi\", max_chars = -1 }\n")
        t.expectEqual(messages(negative.diagnostics.errors), [])
        t.expectContains(try t.require(negative.diagnostics.warnings.first).message, "must not be negative")
        t.expectNil(negative.config.item(withID: "x")?.label.maxCharacters)
        let inherited = try decode("""
        [defaults.label]
        max_chars = 8
        [[item]]
        id = "x"
        label = { text = "hello world", max_chars = -1 }
        """)
        t.expectNil(inherited.config.item(withID: "x")?.label.maxCharacters, "a negative cap lifts an inherited one")

        let zero = try decode("""
        [defaults.label]
        max_chars = 3
        [[item]]
        id = "x"
        label = { text = "hello", max_chars = 0 }
        """)
        t.expectEqual(messages(zero.diagnostics.items), [])
        t.expectNil(zero.config.item(withID: "x")?.label.maxCharacters, "0 lifts an inherited cap")
    }

    s.test("negative padding cannot produce a negative width") { t in
        var item = ResolvedItem(id: "x")
        item.label = "ab"
        item.labelFont = layoutFont
        item.padding = Insets(top: -100, leading: -50, bottom: -100, trailing: -50)
        item.style.color = .white
        item.style.padding = Insets(top: 0, leading: -100, bottom: 0, trailing: -100)
        let layout = LayoutEngine.layout(nodes: [.item(item)], bar: BarConfig(), width: 500,
                                         measuring: layoutMeasurer)
        let frame = try t.require(layout.item("x"))
        t.expect(frame.frame.width >= 0 && frame.frame.height >= 0, "\(frame.frame)")
        t.expect(frame.background.width >= 0 && frame.background.height >= 0, "\(frame.background)")
        t.expect(frame.frame.minX.isFinite && frame.frame.minY.isFinite)
    }

    s.test("negative padding still pulls the next item left") { t in
        // Clamping measured widths at zero removed the overlap configs build
        // with negative padding.
        var a = ResolvedItem(id: "a")
        a.label = "ab"
        a.labelFont = layoutFont
        a.padding = Insets(top: 0, leading: -50, bottom: 0, trailing: -50)
        var b = ResolvedItem(id: "b")
        b.label = "cd"
        b.labelFont = layoutFont
        let layout = LayoutEngine.layout(nodes: [.item(a), .item(b)], bar: BarConfig(), width: 500,
                                         measuring: layoutMeasurer)
        let first = try t.require(layout.item("a"))
        let second = try t.require(layout.item("b"))
        t.expect(second.frame.origin.x < first.frame.origin.x, "\(first.frame) then \(second.frame)")
    }

    s.test("a popup on a screen narrower than its gap stays finite") { t in
        // insetBy returned CGRect.null, so the frame came back infinite.
        for screen in [CGRect(x: 0, y: 0, width: 6, height: 6), CGRect(x: 10, y: 10, width: 0, height: 0)] {
            let frame = PopupPlacement.frame(size: CGSize(width: 200, height: 100),
                                             anchor: CGRect(x: 0, y: 0, width: 10, height: 10),
                                             screen: screen, edge: .top, gap: 4)
            t.expect(frame.minX.isFinite && frame.minY.isFinite && frame.width.isFinite
                     && frame.height.isFinite, "\(frame)")
        }
    }

    s.test("contentWidth counts dynamic clones on their side") { t in
        let config = try dynamicConfig("""
        [[item]]
        id = "ws"
        position = "right"
        provider = "aerospace"
        repeat = "workspace"
        label = "{workspace}"
        [[item]]
        id = "clock"
        label = "12:00"
        """)
        let nodes = ConfigResolver.resolve(config, inputs: .init(repeats: ["ws": ["1", "2"]]))
        let layout = LayoutEngine.layout(nodes: nodes, bar: config.bar, width: 1000,
                                         measuring: layoutMeasurer)
        let right = layout.items.filter { $0.id.hasPrefix("ws.") }.reduce(0) { $0 + $1.frame.width }
        t.expect(right > 0)
        t.expectEqual(layout.contentWidth(at: .right, in: config), right)
        t.expectEqual(layout.contentWidth(at: .left, in: config), layout.item("clock")?.frame.width ?? -1)
    }
}

/// Counts calls through to a fixed-advance measurer.
private final class CountingMeasurer: TextMeasuring, @unchecked Sendable {
    private let base = FixedAdvanceMeasurer(advanceRatio: 0.5, lineHeightRatio: 1.0)
    private let lock = NSLock()
    private var count = 0

    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

    func size(of text: String, font: FontSpec) -> CGSize {
        lock.lock(); count += 1; lock.unlock()
        return base.size(of: text, font: font)
    }
}

private func textItem(_ id: String, icon: String = "", label: String = "",
                      position: Position = .left) -> ResolvedItem {
    var item = ResolvedItem(id: id, position: position)
    item.icon = icon
    item.label = label
    item.iconFont = layoutFont
    item.labelFont = layoutFont
    return item
}

let corePerfRegressionTests = Suite("Core regressions: layout cost") { s in

    s.test("layout measures each icon and label exactly once") { t in
        // 10 non-empty texts, one empty bare item, one empty group child.
        // Before carrying sizes in Measured this made 20 calls.
        let nodes: [ResolvedNode] = [
            .item(textItem("a", icon: "A", label: "alpha")),
            .item(textItem("b", label: "beta", position: .center)),
            .item(textItem("c", icon: "C", label: "gamma", position: .right)),
            .item(textItem("empty")),
            .group(ResolvedGroup(id: "g", position: .right, spacing: 2, items: [
                textItem("g1", icon: "1", label: "one", position: .right),
                textItem("g2", icon: "2", label: "two", position: .right),
                textItem("g3", icon: "3", position: .right),
                textItem("g4", position: .right),
            ])),
        ]
        let counting = CountingMeasurer()
        let counted = LayoutEngine.layout(nodes: nodes, bar: BarConfig(), width: 1000, measuring: counting)
        t.expectEqual(counting.calls, 10, "measurer calls per layout")

        // Same geometry as measuring through the plain measurer.
        let plain = LayoutEngine.layout(nodes: nodes, bar: BarConfig(), width: 1000, measuring: layoutMeasurer)
        t.expectEqual(counted, plain)
        t.expectEqual(counted.group("g")?.itemIDs, ["g1", "g2", "g3"])
    }
}

let coreResolvePathTests = Suite("Core regressions: image path resolution") { s in

    s.test("the image path fast path matches expandingTildeInPath") { t in
        for path in ["icons/a.png", "/abs/a.png", "~/a.png", "~", "icons//a.png", "/a/b/",
                     "a/./b.png", "x~/y.png", "", "a/../b.png", "a..b.png"] {
            var config = ItemConfig(id: "x")
            config.style.image = ImageSpec(path: Template(path))
            let resolved = ItemResolver.resolve(config).style.image?.resolvedPath
            let expected: String? = path.containsDotDotComponent ? nil : (path as NSString).expandingTildeInPath
            t.expectEqual(resolved, expected, path)
        }
    }

    s.test("resolver values inject repeat fields once and keep provider values") { t in
        var clone = ItemConfig(id: "ws.2")
        clone.repeatValue = "2"
        clone.repeatTemplateID = "ws"
        clone.repeatSource = .dynamic("workspace")
        let fields = ConfigResolver.values(
            for: clone, inputs: .init(values: ["ws": ["a": "1", "workspace": "W"], "ws.2": ["b": "2"]]))
        t.expectEqual(fields, ["a": "1", "b": "2", "workspace": "W", "repeat": "2"])
        let own = ConfigResolver.values(for: ItemConfig(id: "x"), inputs: .init(values: ["x": ["k": "v"]]))
        t.expectEqual(own, ["k": "v"])
    }
}

private extension String {
    var containsDotDotComponent: Bool { (self as NSString).pathComponents.contains("..") }
}

let coreRegressionSuites: [Suite] = [
    coreResolvePathTests,
    coreTOMLRegressionTests,
    coreDiagnosticsRegressionTests,
    coreLayoutRegressionTests,
    corePerfRegressionTests,
    coreLenientLoadingTests,
]
