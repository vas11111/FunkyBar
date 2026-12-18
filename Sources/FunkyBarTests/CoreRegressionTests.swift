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

let coreRegressionSuites: [Suite] = [
    coreTOMLRegressionTests,
]
