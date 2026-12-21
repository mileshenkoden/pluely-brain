// Native SwiftUI Markdown renderer + LaTeX math formatter + SVG vector renderer + pure-Swift Canvas function plotter.
import SwiftUI
import AppKit
import Foundation
import WebKit

// MARK: - LaTeX Math Formatter (Offline Unicode Renderer)

enum LaTeXMathFormatter {
    private static let symbolMap: [String: String] = [
        "infty": "∞", "approx": "≈", "neq": "≠", "ne": "≠",
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥",
        "pm": "±", "mp": "∓", "cdot": "·", "times": "×", "div": "÷",
        "in": "∈", "notin": "∉", "cup": "∪", "cap": "∩",
        "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "emptyset": "∅", "varnothing": "∅",
        "Rightarrow": "⇒", "implies": "⇒", "Leftarrow": "⇐",
        "Leftrightarrow": "⇔", "iff": "⇔",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔",
        "mapsto": "↦", "nearrow": "↗", "searrow": "↘", "uparrow": "↑", "downarrow": "↓",
        "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "land": "∧", "lor": "∨",
        "partial": "∂", "nabla": "∇", "int": "∫", "iint": "∬", "oint": "∮",
        "sum": "∑", "prod": "∏", "deg": "°", "angle": "∠", "triangle": "△",
        "perp": "⊥", "parallel": "∥", "equiv": "≡", "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝",
        "ldots": "…", "cdots": "⋯", "dots": "…", "mid": " | ",
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "θ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "pi": "π", "varpi": "π", "rho": "ρ", "varrho": "ρ",
        "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ",
        "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "sin": "sin", "cos": "cos", "tan": "tan", "tg": "tg", "cot": "cot", "ctg": "ctg",
        "sec": "sec", "csc": "csc", "arcsin": "arcsin", "arccos": "arccos", "arctan": "arctan",
        "arctg": "arctg", "sinh": "sinh", "cosh": "cosh", "tanh": "tanh",
        "ln": "ln", "log": "log", "lg": "lg", "exp": "exp",
        "lim": "lim", "min": "min", "max": "max", "sup": "sup", "inf": "inf",
        "det": "det", "gcd": "gcd", "arg": "arg", "mod": "mod", "sign": "sign", "sgn": "sgn",
    ]

    private static let blackboardMap: [Character: String] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ",
    ]

    private static let superscriptMap: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "n": "ⁿ", "i": "ⁱ", "x": "ˣ", "y": "ʸ",
    ]

    private static let subscriptMap: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "o": "ₒ", "x": "ₓ", "i": "ᵢ", "j": "ⱼ", "n": "ₙ", "k": "ₖ",
    ]

    /// Replaces inline `$...$`, `$$...$$`, `\(...\)`, `\[...\]` with readable Unicode math,
    /// while preserving inline code spans (`` `...` ``) and currency like `$50`.
    static func formatInlineMarkdown(_ input: String) -> String {
        guard input.contains("$") || input.contains("\\(") || input.contains("\\[") else {
            return input
        }
        let chars = Array(input)
        var out = ""
        out.reserveCapacity(chars.count)
        var i = 0

        while i < chars.count {
            // Preserve inline code spans verbatim
            if chars[i] == "`" {
                let start = i
                var ticks = 0
                while i < chars.count && chars[i] == "`" { ticks += 1; i += 1 }
                while i < chars.count {
                    if chars[i] == "`" {
                        var closeTicks = 0
                        while i < chars.count && chars[i] == "`" { closeTicks += 1; i += 1 }
                        if closeTicks == ticks { break }
                    } else {
                        i += 1
                    }
                }
                out.append(contentsOf: chars[start..<i])
                continue
            }

            // Escaped dollar \$
            if chars[i] == "\\" && i + 1 < chars.count && chars[i + 1] == "$" {
                out.append("$")
                i += 2
                continue
            }

            // \( ... \) or \[ ... \]
            if chars[i] == "\\" && i + 1 < chars.count && (chars[i + 1] == "(" || chars[i + 1] == "[") {
                let closeCh: Character = chars[i + 1] == "(" ? ")" : "]"
                let bodyStart = i + 2
                var j = bodyStart
                var found = false
                while j + 1 < chars.count {
                    if chars[j] == "\\" && chars[j + 1] == closeCh {
                        found = true
                        break
                    }
                    j += 1
                }
                if found {
                    let latex = String(chars[bodyStart..<j])
                    out.append(render(latex))
                    i = j + 2
                    continue
                }
            }

            // $$ ... $$ inline display math
            if chars[i] == "$" && i + 1 < chars.count && chars[i + 1] == "$" {
                let bodyStart = i + 2
                var j = bodyStart
                var found = false
                while j + 1 < chars.count {
                    if chars[j] == "$" && chars[j + 1] == "$" {
                        found = true
                        break
                    }
                    j += 1
                }
                if found && j > bodyStart {
                    let latex = String(chars[bodyStart..<j])
                    out.append(render(latex))
                    i = j + 2
                    continue
                }
            }

            // Single $ ... $ inline math
            if chars[i] == "$" {
                let bodyStart = i + 1
                if bodyStart < chars.count && !chars[bodyStart].isWhitespace {
                    var j = bodyStart
                    var found = false
                    while j < chars.count {
                        if chars[j] == "\\" && j + 1 < chars.count {
                            j += 2
                            continue
                        }
                        if chars[j] == "$" {
                            // Do not treat `$50 and $60` as math when closing `$` is followed by a digit
                            let prevNonSpace = j > bodyStart && !chars[j - 1].isWhitespace
                            let nextIsDigit = (j + 1 < chars.count) && chars[j + 1].isNumber
                            if prevNonSpace && !nextIsDigit {
                                found = true
                            }
                            break
                        }
                        j += 1
                    }
                    if found {
                        let latex = String(chars[bodyStart..<j])
                        out.append(render(latex))
                        i = j + 1
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// Converts a raw LaTeX math expression into clean, readable Unicode math.
    static func render(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("$$") && s.hasSuffix("$$") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix("\\[") && s.hasSuffix("\\]") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        }
        // Decimal comma in Ukrainian/Russian LaTeX: `{,}` -> `,`
        s = s.replacingOccurrences(of: "{,}", with: ",")
        let chars = Array(s)
        var idx = 0
        let rendered = parseSegment(chars, &idx, stopAtBrace: false)
        // Clean redundant spaces around punctuation while keeping readable operator spacing
        var cleaned = rendered
            .replacingOccurrences(of: "  ", with: " ")
            .replacingOccurrences(of: "( ", with: "(")
            .replacingOccurrences(of: " )", with: ")")
            .replacingOccurrences(of: "[ ", with: "[")
            .replacingOccurrences(of: " ]", with: "]")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.contains("  ") {
            cleaned = cleaned.replacingOccurrences(of: "  ", with: " ")
        }
        return cleaned
    }

    private static func parseSegment(_ chars: [Character], _ i: inout Int, stopAtBrace: Bool) -> String {
        var out = ""
        while i < chars.count {
            let ch = chars[i]
            if stopAtBrace && ch == "}" {
                i += 1
                break
            }
            if ch == "{" {
                i += 1
                out.append(parseSegment(chars, &i, stopAtBrace: true))
                continue
            }
            if ch == "}" {
                i += 1
                continue
            }
            if ch == "^" {
                i += 1
                let arg = readArgument(chars, &i)
                out.append(formatSuperscript(arg))
                continue
            }
            if ch == "_" {
                i += 1
                let arg = readArgument(chars, &i)
                out.append(formatSubscript(arg))
                continue
            }
            if ch == "\\" {
                i += 1
                guard i < chars.count else { break }
                let next = chars[i]
                // Single-char escaped commands: \, \; \: \! \{ \} \| \\ \%
                if !next.isLetter {
                    i += 1
                    switch next {
                    case ",", ";", ":", " ": out.append(" ")
                    case "!": break
                    case "{", "}", "|", "%", "#", "&", "$", "_": out.append(next)
                    case "\\": out.append("\n")
                    default: out.append(next)
                    }
                    continue
                }
                var cmd = ""
                while i < chars.count && chars[i].isLetter {
                    cmd.append(chars[i])
                    i += 1
                }
                out.append(handleCommand(cmd, chars, &i))
                continue
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    /// Reads either `{...}` group or a single token (command or char) — handles `\frac1{x-1}`!
    private static func readArgument(_ chars: [Character], _ i: inout Int) -> String {
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return "" }
        if chars[i] == "{" {
            i += 1
            return parseSegment(chars, &i, stopAtBrace: true)
        }
        if chars[i] == "\\" {
            i += 1
            guard i < chars.count else { return "" }
            if !chars[i].isLetter {
                let c = chars[i]; i += 1
                return String(c)
            }
            var cmd = ""
            while i < chars.count && chars[i].isLetter {
                cmd.append(chars[i])
                i += 1
            }
            return handleCommand(cmd, chars, &i)
        }
        let ch = chars[i]
        i += 1
        return String(ch)
    }

    private static func handleCommand(_ cmd: String, _ chars: [Character], _ i: inout Int) -> String {
        switch cmd {
        case "frac", "dfrac", "tfrac", "cfrac":
            let num = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            let den = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            let nWrap = needsParensInFraction(num) ? "(\(num))" : num
            let dWrap = needsParensInFraction(den) ? "(\(den))" : den
            return "\(nWrap)/\(dWrap)"

        case "sqrt":
            while i < chars.count && chars[i].isWhitespace { i += 1 }
            var rootIdx = ""
            if i < chars.count && chars[i] == "[" {
                i += 1
                while i < chars.count && chars[i] != "]" {
                    rootIdx.append(chars[i])
                    i += 1
                }
                if i < chars.count && chars[i] == "]" { i += 1 }
            }
            let body = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            let prefix = rootIdx.isEmpty ? "√" : "\(formatSuperscript(rootIdx))√"
            return body.count <= 1 ? "\(prefix)\(body)" : "\(prefix)(\(body))"

        case "operatorname", "mathrm", "text", "textbf", "textit", "mathbf", "mathit", "mathsf", "mathcal", "boldsymbol":
            let txt = readArgument(chars, &i)
            return cmd == "operatorname" ? "\(txt) " : txt

        case "mathbb":
            let txt = readArgument(chars, &i)
            if txt.count == 1, let ch = txt.first, let mapped = blackboardMap[ch] {
                return mapped
            }
            return txt

        case "left", "right", "big", "Big", "bigg", "Bigg", "displaystyle", "textstyle", "limits", "nolimits":
            while i < chars.count && chars[i].isWhitespace { i += 1 }
            if i < chars.count && chars[i] == "." {
                i += 1 // invisible delimiter `\left.` / `\right.`
            }
            return ""

        case "quad", "qquad", "enspace", "thinspace":
            return " "

        case "boxed":
            let inner = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            return "[ \(inner) ]"

        case "overset":
            let top = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            let base = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            return top.isEmpty ? base : "\(base)(\(top))"

        case "underset":
            let bot = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            let base = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            return bot.isEmpty ? base : "\(base)_\(bot)"

        case "cases":
            return ""

        case "overline", "bar":
            let arg = readArgument(chars, &i)
            return "\(arg)\u{0304}"

        case "hat":
            let arg = readArgument(chars, &i)
            return "\(arg)\u{0302}"

        case "vec":
            let arg = readArgument(chars, &i)
            return "\(arg)\u{20D7}"

        case "begin":
            let env = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            if env == "cases" {
                return "{ "
            }
            if env == "array" {
                _ = readArgument(chars, &i)
            }
            return ""

        case "end":
            let env = readArgument(chars, &i).trimmingCharacters(in: .whitespaces)
            if env == "cases" {
                return " }"
            }
            return ""

        default:
            if let mapped = symbolMap[cmd] {
                return mapped
            }
            return cmd
        }
    }

    private static func needsParensInFraction(_ s: String) -> Bool {
        guard s.count > 1 else { return false }
        if s.hasPrefix("(") && s.hasSuffix(")") {
            var depth = 0
            for (idx, ch) in s.enumerated() {
                if ch == "(" { depth += 1 }
                else if ch == ")" { depth -= 1 }
                if depth == 0 && idx < s.count - 1 {
                    return true
                }
            }
            return false
        }
        return s.contains("+") || s.contains("-") || s.contains(" ") || s.contains("/") || s.contains("·") || s.contains("×")
    }

    private static func formatSuperscript(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        var converted = ""
        var allMapped = true
        for ch in trimmed {
            if let sup = superscriptMap[ch] {
                converted.append(sup)
            } else {
                allMapped = false
                break
            }
        }
        if allMapped { return converted }
        return trimmed.count == 1 ? "^\(trimmed)" : "^(\(trimmed))"
    }

    private static func formatSubscript(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        var converted = ""
        var allMapped = true
        for ch in trimmed {
            if let sub = subscriptMap[ch] {
                converted.append(sub)
            } else {
                allMapped = false
                break
            }
        }
        if allMapped { return converted }
        return "_\(trimmed)"
    }
}

// MARK: - Native Offline LaTeX -> MathML 3 Display Renderer

enum LaTeXToMathML {
    private static let operatorSymbols: [String: String] = [
        "infty": "∞", "approx": "≈", "neq": "≠", "ne": "≠",
        "le": "≤", "leq": "≤", "ge": "≥", "geq": "≥",
        "pm": "±", "mp": "∓", "cdot": "·", "times": "×", "div": "÷",
        "in": "∈", "notin": "∉", "cup": "∪", "cap": "∩",
        "subset": "⊂", "subseteq": "⊆", "supset": "⊃", "supseteq": "⊇",
        "emptyset": "∅", "varnothing": "∅",
        "Rightarrow": "⇒", "implies": "⇒", "Leftarrow": "⇐",
        "Leftrightarrow": "⇔", "iff": "⇔",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔",
        "mapsto": "↦", "nearrow": "↗", "searrow": "↘", "uparrow": "↑", "downarrow": "↓",
        "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "land": "∧", "lor": "∨",
        "partial": "∂", "nabla": "∇", "int": "∫", "iint": "∬", "oint": "∮",
        "sum": "∑", "prod": "∏", "deg": "°", "angle": "∠", "triangle": "△",
        "perp": "⊥", "parallel": "∥", "equiv": "≡", "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝",
        "ldots": "…", "cdots": "⋯", "dots": "…", "mid": "|", "setminus": "∖",
    ]

    private static let greekSymbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ε", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "θ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "pi": "π", "varpi": "π", "rho": "ρ", "varrho": "ρ",
        "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ",
        "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
    ]

    private static let namedOperators: Set<String> = [
        "sin", "cos", "tan", "tg", "cot", "ctg", "sec", "csc",
        "arcsin", "arccos", "arctan", "arctg", "sinh", "cosh", "tanh",
        "ln", "log", "lg", "exp", "det", "gcd", "arg", "mod", "sign", "sgn",
    ]

    private static let underOverOperators: [String: String] = [
        "lim": "lim", "sup": "sup", "inf": "inf", "max": "max", "min": "min",
        "sum": "∑", "prod": "∏", "int": "∫", "iint": "∬", "oint": "∮",
    ]

    private static let blackboardMap: [Character: String] = [
        "R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ",
    ]

    private struct Atom {
        let mathML: String
        let isUnderOver: Bool
    }

    static func convert(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("$$") && s.hasSuffix("$$") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if s.hasPrefix("\\[") && s.hasSuffix("\\]") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        s = s.replacingOccurrences(of: "{,}", with: ",")
        let chars = Array(s)
        var i = 0
        let body = parseSequence(chars, &i, stopAtBrace: false)
        return "<math xmlns=\"http://www.w3.org/1998/Math/MathML\" display=\"block\"><mrow>\(body)</mrow></math>"
    }

    static func estimateHeight(_ raw: String, fontSize: CGFloat) -> CGFloat {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let rowBreaks = s.components(separatedBy: "\\\\").count
        let hasCasesOrArray = s.contains("\\begin{cases}") || s.contains("\\begin{array}") || s.contains("\\begin{aligned}") || s.contains("\\begin{align") || s.contains("\\begin{matrix") || s.contains("\\begin{pmatrix") || s.contains("\\begin{bmatrix")
        let hasFrac = s.contains("\\frac") || s.contains("\\dfrac") || s.contains("\\tfrac") || s.contains("\\cfrac")
        let hasUnderOver = s.contains("\\lim") || s.contains("\\sum") || s.contains("\\int") || s.contains("\\overset") || s.contains("\\underset")
        let hasBoxed = s.contains("\\boxed")

        var h: CGFloat
        if hasCasesOrArray || rowBreaks > 1 {
            let perRow: CGFloat = hasFrac ? (fontSize * 2.55) : (fontSize * 1.95)
            h = CGFloat(max(2, rowBreaks)) * perRow + 22
        } else if hasFrac {
            h = fontSize * 3.1 + (hasUnderOver ? 14 : 0) + (hasBoxed ? 12 : 0)
        } else if hasUnderOver {
            h = fontSize * 2.7 + (hasBoxed ? 10 : 0)
        } else {
            h = fontSize * 2.1 + (hasBoxed ? 12 : 0)
        }
        return min(440, max(44, ceil(h)))
    }

    private static func escapeXML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            default: out.append(ch)
            }
        }
        return out
    }

    private static func parseSequence(_ chars: [Character], _ i: inout Int, stopAtBrace: Bool) -> String {
        var nodes: [String] = []

        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            if stopAtBrace && ch == "}" {
                i += 1
                break
            }
            if ch == "}" {
                i += 1
                continue
            }

            guard let atom = parseAtom(chars, &i) else { continue }
            var currentML = atom.mathML
            let isUO = atom.isUnderOver

            // Check for postfix _ and ^ (in either order: x_a^b or x^b_a)
            var subML: String? = nil
            var supML: String? = nil
            while true {
                let saved = i
                while i < chars.count && chars[i].isWhitespace { i += 1 }
                if i < chars.count && chars[i] == "_" && subML == nil {
                    i += 1
                    subML = wrapMRow(parseArgMathML(chars, &i))
                    continue
                }
                if i < chars.count && chars[i] == "^" && supML == nil {
                    i += 1
                    supML = wrapMRow(parseArgMathML(chars, &i))
                    continue
                }
                i = saved
                break
            }

            if let sub = subML, let sup = supML {
                if isUO {
                    currentML = "<munderover>\(currentML)\(sub)\(sup)</munderover>"
                } else {
                    currentML = "<msubsup>\(currentML)\(sub)\(sup)</msubsup>"
                }
            } else if let sub = subML {
                if isUO {
                    currentML = "<munder>\(currentML)\(sub)</munder>"
                } else {
                    currentML = "<msub>\(currentML)\(sub)</msub>"
                }
            } else if let sup = supML {
                if isUO {
                    currentML = "<mover>\(currentML)\(sup)</mover>"
                } else {
                    currentML = "<msup>\(currentML)\(sup)</msup>"
                }
            }

            nodes.append(currentML)
        }

        return nodes.joined()
    }

    private static func parseAtom(_ chars: [Character], _ i: inout Int) -> Atom? {
        guard i < chars.count else { return nil }
        let ch = chars[i]

        if ch == "{" {
            i += 1
            let inner = parseSequence(chars, &i, stopAtBrace: true)
            return Atom(mathML: "<mrow>\(inner)</mrow>", isUnderOver: false)
        }

        if ch == "\\" {
            return parseCommand(chars, &i)
        }

        // Numbers (including decimal dot)
        if ch.isNumber {
            var num = ""
            while i < chars.count && (chars[i].isNumber || (chars[i] == "." && i + 1 < chars.count && chars[i + 1].isNumber)) {
                num.append(chars[i])
                i += 1
            }
            return Atom(mathML: "<mn>\(escapeXML(num))</mn>", isUnderOver: false)
        }

        // Primes: f', f''
        if ch == "'" {
            var primes = ""
            while i < chars.count && chars[i] == "'" {
                primes.append("′")
                i += 1
            }
            return Atom(mathML: "<mo>\(primes)</mo>", isUnderOver: false)
        }

        // Cyrillic words inside math -> upright <mtext>
        if isCyrillic(ch) {
            var word = ""
            while i < chars.count && (isCyrillic(chars[i]) || chars[i] == "-" || chars[i] == "'") {
                word.append(chars[i])
                i += 1
            }
            return Atom(mathML: "<mtext>\(escapeXML(word))</mtext>", isUnderOver: false)
        }

        // Single Latin letter -> italic variable <mi>
        if ch.isLetter {
            i += 1
            return Atom(mathML: "<mi>\(escapeXML(String(ch)))</mi>", isUnderOver: false)
        }

        // Operators, delimiters, punctuation
        i += 1
        let sym: String
        switch ch {
        case "-": sym = "−"
        default: sym = String(ch)
        }
        return Atom(mathML: "<mo>\(escapeXML(sym))</mo>", isUnderOver: false)
    }

    private static func parseCommand(_ chars: [Character], _ i: inout Int) -> Atom? {
        i += 1 // skip '\'
        guard i < chars.count else { return nil }
        let next = chars[i]

        if !next.isLetter {
            i += 1
            switch next {
            case ",", ";", ":", " ":
                return Atom(mathML: "<mspace width=\"0.22em\"/>", isUnderOver: false)
            case "!":
                return nil
            case "{", "}", "|", "%", "#", "&", "$", "_":
                return Atom(mathML: "<mo>\(escapeXML(String(next)))</mo>", isUnderOver: false)
            case "\\":
                return Atom(mathML: "<mspace linebreak=\"newline\"/>", isUnderOver: false)
            default:
                return Atom(mathML: "<mo>\(escapeXML(String(next)))</mo>", isUnderOver: false)
            }
        }

        var cmd = ""
        while i < chars.count && chars[i].isLetter {
            cmd.append(chars[i])
            i += 1
        }

        switch cmd {
        case "frac", "dfrac", "tfrac", "cfrac":
            let num = wrapMRow(parseArgMathML(chars, &i))
            let den = wrapMRow(parseArgMathML(chars, &i))
            return Atom(mathML: "<mfrac>\(num)\(den)</mfrac>", isUnderOver: false)

        case "sqrt":
            while i < chars.count && chars[i].isWhitespace { i += 1 }
            var rootIdxRaw: String? = nil
            if i < chars.count && chars[i] == "[" {
                i += 1
                var buf = ""
                while i < chars.count && chars[i] != "]" {
                    buf.append(chars[i])
                    i += 1
                }
                if i < chars.count && chars[i] == "]" { i += 1 }
                rootIdxRaw = buf
            }
            let body = wrapMRow(parseArgMathML(chars, &i))
            if let rootIdxRaw, !rootIdxRaw.isEmpty {
                var rIdx = 0
                let idxML = wrapMRow(parseSequence(Array(rootIdxRaw), &rIdx, stopAtBrace: false))
                return Atom(mathML: "<mroot>\(body)\(idxML)</mroot>", isUnderOver: false)
            }
            return Atom(mathML: "<msqrt>\(body)</msqrt>", isUnderOver: false)

        case "overset":
            let topRaw = readRawArgText(chars, &i)
            let baseML = wrapMRow(parseArgMathML(chars, &i))
            let topML: String
            if topRaw.contains("\\") || topRaw.contains("^") || topRaw.contains("_") {
                var tIdx = 0
                topML = wrapMRow(parseSequence(Array(topRaw), &tIdx, stopAtBrace: false))
            } else {
                topML = "<mtext>\(escapeXML(topRaw))</mtext>"
            }
            return Atom(mathML: "<mover>\(baseML)\(topML)</mover>", isUnderOver: false)

        case "underset":
            let botML = wrapMRow(parseArgMathML(chars, &i))
            let baseML = wrapMRow(parseArgMathML(chars, &i))
            return Atom(mathML: "<munder>\(baseML)\(botML)</munder>", isUnderOver: false)

        case "boxed":
            let inner = parseArgMathML(chars, &i)
            return Atom(mathML: "<mrow class=\"boxed\">\(inner)</mrow>", isUnderOver: false)

        case "text", "textbf", "textit", "mathrm", "operatorname", "mathsf", "mathbf":
            let txt = readRawArgText(chars, &i)
            if cmd == "operatorname" {
                return Atom(mathML: "<mo>\(escapeXML(txt))</mo>", isUnderOver: true)
            }
            return Atom(mathML: "<mtext>\(escapeXML(txt))</mtext>", isUnderOver: false)

        case "mathbb":
            let txt = readRawArgText(chars, &i).trimmingCharacters(in: .whitespaces)
            if txt.count == 1, let ch = txt.first, let mapped = blackboardMap[ch] {
                return Atom(mathML: "<mi>\(mapped)</mi>", isUnderOver: false)
            }
            return Atom(mathML: "<mi>\(escapeXML(txt))</mi>", isUnderOver: false)

        case "overline", "bar":
            let inner = wrapMRow(parseArgMathML(chars, &i))
            return Atom(mathML: "<mover>\(inner)<mo>¯</mo></mover>", isUnderOver: false)

        case "hat":
            let inner = wrapMRow(parseArgMathML(chars, &i))
            return Atom(mathML: "<mover>\(inner)<mo>^</mo></mover>", isUnderOver: false)

        case "vec":
            let inner = wrapMRow(parseArgMathML(chars, &i))
            return Atom(mathML: "<mover>\(inner)<mo>→</mo></mover>", isUnderOver: false)

        case "left", "right", "big", "Big", "bigg", "Bigg":
            if let delim = readDelimiter(chars, &i) {
                if delim == "." { return nil }
                return Atom(mathML: "<mo stretchy=\"true\">\(escapeXML(delim))</mo>", isUnderOver: false)
            }
            return nil

        case "displaystyle", "textstyle", "limits", "nolimits":
            return nil

        case "quad":
            return Atom(mathML: "<mspace width=\"1em\"/>", isUnderOver: false)
        case "qquad":
            return Atom(mathML: "<mspace width=\"2em\"/>", isUnderOver: false)
        case "enspace", "thinspace":
            return Atom(mathML: "<mspace width=\"0.35em\"/>", isUnderOver: false)

        case "begin":
            let env = readRawArgText(chars, &i).trimmingCharacters(in: .whitespaces)
            return parseEnvironment(env, chars, &i)

        case "end":
            _ = readRawArgText(chars, &i)
            return nil

        default:
            if let uo = underOverOperators[cmd] {
                return Atom(mathML: "<mo>\(escapeXML(uo))</mo>", isUnderOver: true)
            }
            if namedOperators.contains(cmd) {
                return Atom(mathML: "<mo>\(escapeXML(cmd))</mo>", isUnderOver: false)
            }
            if let g = greekSymbols[cmd] {
                return Atom(mathML: "<mi>\(g)</mi>", isUnderOver: false)
            }
            if let op = operatorSymbols[cmd] {
                return Atom(mathML: "<mo>\(escapeXML(op))</mo>", isUnderOver: false)
            }
            return Atom(mathML: "<mi>\(escapeXML(cmd))</mi>", isUnderOver: false)
        }
    }

    private static func parseEnvironment(_ env: String, _ chars: [Character], _ i: inout Int) -> Atom {
        if env == "array" {
            // Skip column spec like {c|c|c}
            _ = readRawArgText(chars, &i)
        }
        let bodyRaw = readUntilEndEnv(env, chars, &i)
        let rawRows = splitTopLevel(bodyRaw, delimiter: "\\\\")
        var mtrList: [String] = []

        for row in rawRows {
            let trimmedRow = row.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedRow.isEmpty { continue }
            let cells = splitTopLevel(trimmedRow, delimiter: "&")
            var mtdList: [String] = []
            for cell in cells {
                let cleanCell = cell.replacingOccurrences(of: "\\hline", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                var cIdx = 0
                let cellML = parseSequence(Array(cleanCell), &cIdx, stopAtBrace: false)
                mtdList.append("<mtd>\(cellML)</mtd>")
            }
            mtrList.append("<mtr>\(mtdList.joined())</mtr>")
        }

        let tableML = "<mtable>\(mtrList.joined())</mtable>"
        switch env {
        case "cases":
            return Atom(mathML: "<mrow><mo stretchy=\"true\">{</mo>\(tableML)</mrow>", isUnderOver: false)
        case "pmatrix":
            return Atom(mathML: "<mrow><mo stretchy=\"true\">(</mo>\(tableML)<mo stretchy=\"true\">)</mo></mrow>", isUnderOver: false)
        case "bmatrix":
            return Atom(mathML: "<mrow><mo stretchy=\"true\">[</mo>\(tableML)<mo stretchy=\"true\">]</mo></mrow>", isUnderOver: false)
        case "vmatrix":
            return Atom(mathML: "<mrow><mo stretchy=\"true\">|</mo>\(tableML)<mo stretchy=\"true\">|</mo></mrow>", isUnderOver: false)
        default:
            return Atom(mathML: tableML, isUnderOver: false)
        }
    }

    private static func readUntilEndEnv(_ env: String, _ chars: [Character], _ i: inout Int) -> String {
        var out = ""
        var depth = 1
        let beginToken = Array("\\begin{\(env)}")
        let endToken = Array("\\end{\(env)}")

        while i < chars.count {
            if matchesSlice(chars, at: i, pattern: beginToken) {
                depth += 1
                out.append(contentsOf: beginToken)
                i += beginToken.count
                continue
            }
            if matchesSlice(chars, at: i, pattern: endToken) {
                depth -= 1
                if depth == 0 {
                    i += endToken.count
                    break
                }
                out.append(contentsOf: endToken)
                i += endToken.count
                continue
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func matchesSlice(_ chars: [Character], at pos: Int, pattern: [Character]) -> Bool {
        guard pos + pattern.count <= chars.count else { return false }
        for k in 0..<pattern.count where chars[pos + k] != pattern[k] {
            return false
        }
        return true
    }

    private static func splitTopLevel(_ text: String, delimiter: String) -> [String] {
        let chars = Array(text)
        let delimChars = Array(delimiter)
        var parts: [String] = []
        var buf = ""
        var braceDepth = 0
        var envDepth = 0
        var i = 0
        let beginMarker = Array("\\begin{")
        let endMarker = Array("\\end{")

        while i < chars.count {
            if matchesSlice(chars, at: i, pattern: beginMarker) {
                envDepth += 1
                buf.append(contentsOf: beginMarker)
                i += beginMarker.count
                continue
            }
            if matchesSlice(chars, at: i, pattern: endMarker) {
                envDepth = max(0, envDepth - 1)
                buf.append(contentsOf: endMarker)
                i += endMarker.count
                continue
            }
            if chars[i] == "{" { braceDepth += 1 }
            else if chars[i] == "}" { braceDepth = max(0, braceDepth - 1) }

            if braceDepth == 0 && envDepth == 0 && matchesSlice(chars, at: i, pattern: delimChars) {
                parts.append(buf)
                buf = ""
                i += delimChars.count
                continue
            }
            buf.append(chars[i])
            i += 1
        }
        parts.append(buf)
        return parts
    }

    private static func parseArgMathML(_ chars: [Character], _ i: inout Int) -> String {
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return "" }
        if chars[i] == "{" {
            i += 1
            return parseSequence(chars, &i, stopAtBrace: true)
        }
        if let atom = parseAtom(chars, &i) {
            return atom.mathML
        }
        return ""
    }

    private static func readRawArgText(_ chars: [Character], _ i: inout Int) -> String {
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return "" }
        if chars[i] == "{" {
            i += 1
            var depth = 1
            var out = ""
            while i < chars.count && depth > 0 {
                let c = chars[i]
                i += 1
                if c == "{" { depth += 1; out.append(c) }
                else if c == "}" {
                    depth -= 1
                    if depth > 0 { out.append(c) }
                } else {
                    out.append(c)
                }
            }
            return out
        }
        let ch = chars[i]
        i += 1
        return String(ch)
    }

    private static func readDelimiter(_ chars: [Character], _ i: inout Int) -> String? {
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return nil }
        if chars[i] == "\\" && i + 1 < chars.count {
            let next = chars[i + 1]
            if next == "{" || next == "}" || next == "|" {
                i += 2
                return next == "|" ? "∥" : String(next)
            }
            if next.isLetter {
                let saved = i
                i += 1
                var name = ""
                while i < chars.count && chars[i].isLetter {
                    name.append(chars[i])
                    i += 1
                }
                switch name {
                case "langle": return "⟨"
                case "rangle": return "⟩"
                case "lfloor": return "⌊"
                case "rfloor": return "⌋"
                case "lceil": return "⌈"
                case "rceil": return "⌉"
                case "vert": return "|"
                case "Vert": return "∥"
                default:
                    i = saved
                    return nil
                }
            }
        }
        let c = chars[i]
        if "()[]|./\\".contains(c) {
            i += 1
            return String(c)
        }
        return nil
    }

    private static func wrapMRow(_ ml: String) -> String {
        if ml.hasPrefix("<mrow") && ml.hasSuffix("</mrow>") {
            return ml
        }
        return "<mrow>\(ml)</mrow>"
    }

    private static func isCyrillic(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        return (0x0400...0x04FF).contains(scalar.value)
    }
}

private final class NonScrollingMathWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

private struct MathBlockWebRepresentable: NSViewRepresentable {
    let mathML: String
    let colorHex: String
    let fontSize: CGFloat

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = NonScrollingMathWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        loadMath(into: web)
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        loadMath(into: web)
    }

    private func loadMath(into web: WKWebView) {
        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><style>
        html,body{margin:0;padding:0;background:transparent;overflow-x:auto;overflow-y:hidden;width:100%;height:100%;}
        .wrap{display:flex;align-items:center;justify-content:center;min-height:100%;padding:4px 8px;box-sizing:border-box;}
        math{font-family:"STIX Two Math","Cambria Math","Times New Roman",serif;font-size:\(Int(round(fontSize)))px;color:\(colorHex);line-height:1.35;}
        .boxed{border:1.5px solid \(colorHex);border-radius:5px;padding:3px 9px;display:inline-block;}
        mtable{border-spacing:6px 4px;}
        </style></head>
        <body><div class="wrap">\(mathML)</div></body>
        </html>
        """
        web.loadHTMLString(html, baseURL: nil)
    }
}

struct MathBlockWebView: View {
    let latex: String
    let textColor: Color
    var fontSize: CGFloat = 16.5

    var body: some View {
        let mathML = LaTeXToMathML.convert(latex)
        let colorHex = HUDColorHex.hexString(from: textColor, fallback: "#FFFFFF")
        let estHeight = LaTeXToMathML.estimateHeight(latex, fontSize: fontSize)

        MathBlockWebRepresentable(mathML: mathML, colorHex: colorHex, fontSize: fontSize)
            .frame(maxWidth: .infinity)
            .frame(height: estHeight)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(textColor.opacity(0.22), lineWidth: 0.8)
            )
            .shadow(color: .clear, radius: 0)
    }
}

// MARK: - Native Sign-Line Diagram (matching textbook znak-f1.png)

struct SignLinePoint: Equatable {
    let x: String
    let open: Bool
    let top: String
}

struct SignLineInterval: Equatable {
    let sign: String
    let arrow: String
    let concavity: String
}

struct SignLineSpec: Equatable {
    let topLabel: String
    let bottomLabel: String
    let points: [SignLinePoint]
    let intervals: [SignLineInterval]

    static func parse(jsonString: String) -> SignLineSpec? {
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let dict = raw as? [String: Any] else {
            return nil
        }

        let topLabel = ((dict["top_label"] as? String) ?? (dict["topLabel"] as? String) ?? "f'(x)")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bottomLabel = ((dict["bottom_label"] as? String) ?? (dict["bottomLabel"] as? String) ?? "f(x)")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var points: [SignLinePoint] = []
        if let ptArr = dict["points"] as? [[String: Any]] {
            for item in ptArr {
                let xStr: String
                if let s = item["x"] as? String { xStr = s }
                else if let n = item["x"] as? NSNumber { xStr = n.stringValue }
                else { continue }
                let open = (item["open"] as? Bool) ?? (item["hollow"] as? Bool) ?? false
                let top = ((item["top"] as? String) ?? (item["label"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                points.append(SignLinePoint(x: xStr.trimmingCharacters(in: .whitespacesAndNewlines), open: open, top: top))
            }
        }

        var intervals: [SignLineInterval] = []
        if let ivArr = dict["intervals"] as? [[String: Any]] {
            for item in ivArr {
                let sign = (item["sign"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let arrow = (item["arrow"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                let concavity = (item["concavity"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                intervals.append(SignLineInterval(sign: sign, arrow: arrow, concavity: concavity))
            }
        }

        guard !points.isEmpty || !intervals.isEmpty else { return nil }
        return SignLineSpec(
            topLabel: topLabel.isEmpty ? "f'(x)" : topLabel,
            bottomLabel: bottomLabel.isEmpty ? "f(x)" : bottomLabel,
            points: points,
            intervals: intervals
        )
    }
}

struct SignLineView: View {
    let spec: SignLineSpec

    private let blueInk = Color(red: 0x25/255.0, green: 0x63/255.0, blue: 0xEB/255.0)
    private let redInk = Color(red: 0xDC/255.0, green: 0x26/255.0, blue: 0x26/255.0)

    var body: some View {
        Canvas { context, size in
            drawSignLine(context: &context, size: size)
        }
        .frame(height: 112)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.black.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .clear, radius: 0)
    }

    private func drawSignLine(context: inout GraphicsContext, size: CGSize) {
        let axisY = size.height * 0.50
        let leftX: CGFloat = 18
        let rightLabelSpace: CGFloat = 58
        let rightX = max(leftX + 60, size.width - rightLabelSpace)

        // Main horizontal axis with arrowhead
        var axis = Path()
        axis.move(to: CGPoint(x: leftX, y: axisY))
        axis.addLine(to: CGPoint(x: rightX, y: axisY))
        axis.move(to: CGPoint(x: rightX - 7, y: axisY - 4))
        axis.addLine(to: CGPoint(x: rightX, y: axisY))
        axis.addLine(to: CGPoint(x: rightX - 7, y: axisY + 4))
        context.stroke(axis, with: .color(.black), lineWidth: 1.7)

        // Axis x label & right-side top/bottom function labels
        context.draw(
            Text("x").font(.system(size: 12, weight: .bold, design: .serif)).italic().foregroundStyle(.black),
            at: CGPoint(x: rightX + 10, y: axisY),
            anchor: .leading
        )
        context.draw(
            Text(LaTeXMathFormatter.render(spec.topLabel))
                .font(.system(size: 12, weight: .bold, design: .serif)).italic()
                .foregroundStyle(.black.opacity(0.85)),
            at: CGPoint(x: rightX + 10, y: axisY - 26),
            anchor: .leading
        )
        context.draw(
            Text(LaTeXMathFormatter.render(spec.bottomLabel))
                .font(.system(size: 12, weight: .bold, design: .serif)).italic()
                .foregroundStyle(.black.opacity(0.85)),
            at: CGPoint(x: rightX + 10, y: axisY + 28),
            anchor: .leading
        )

        // Compute evenly spaced point X coordinates
        let nPts = spec.points.count
        let usableW = rightX - leftX - 18
        var ptXs: [CGFloat] = []
        if nPts > 0 {
            let slotW = usableW / CGFloat(nPts + 1)
            for idx in 0..<nPts {
                ptXs.append(leftX + slotW * CGFloat(idx + 1))
            }
        }

        // Draw intervals (signs above, arrows or concavity arcs below)
        let intervalCount = max(spec.intervals.count, nPts + 1)
        for k in 0..<min(spec.intervals.count, intervalCount) {
            let iv = spec.intervals[k]
            let segStart: CGFloat = (k == 0) ? leftX : (k - 1 < ptXs.count ? ptXs[k - 1] : leftX)
            let segEnd: CGFloat = (k < ptXs.count) ? ptXs[k] : (rightX - 12)
            let midX = (segStart + segEnd) * 0.5

            // Sign above interval
            let signTrim = iv.sign.trimmingCharacters(in: .whitespaces)
            if !signTrim.isEmpty {
                let isPlus = signTrim.contains("+")
                let isMinus = signTrim.contains("-") || signTrim.contains("−")
                let signColor: Color = isPlus ? blueInk : (isMinus ? redInk : .black)
                let displaySign = isMinus ? "−" : signTrim
                context.draw(
                    Text(displaySign)
                        .font(.system(size: 18, weight: .heavy))
                        .foregroundStyle(signColor),
                    at: CGPoint(x: midX, y: axisY - 24),
                    anchor: .center
                )
            }

            // Arrow or concavity arc below interval
            let arrowY = axisY + 30
            if iv.arrow == "up" || iv.arrow == "↗" || iv.arrow == "increasing" {
                drawDiagonalArrow(context: &context, center: CGPoint(x: midX, y: arrowY), up: true, color: blueInk)
            } else if iv.arrow == "down" || iv.arrow == "↘" || iv.arrow == "decreasing" {
                drawDiagonalArrow(context: &context, center: CGPoint(x: midX, y: arrowY), up: false, color: redInk)
            } else if iv.concavity == "up" || iv.concavity == "∪" || iv.concavity == "convex" {
                drawConcavityArc(context: &context, center: CGPoint(x: midX, y: arrowY), up: true, color: blueInk)
            } else if iv.concavity == "down" || iv.concavity == "∩" || iv.concavity == "concave" {
                drawConcavityArc(context: &context, center: CGPoint(x: midX, y: arrowY), up: false, color: redInk)
            }
        }

        // Draw points on top of axis
        for (idx, pt) in spec.points.enumerated() {
            let px = ptXs[idx]
            let r: CGFloat = 5.0
            let circleRect = CGRect(x: px - r, y: axisY - r, width: r * 2, height: r * 2)
            if pt.open {
                context.fill(Path(ellipseIn: circleRect), with: .color(.white))
                context.stroke(Path(ellipseIn: circleRect), with: .color(.black), lineWidth: 2.0)
            } else {
                context.fill(Path(ellipseIn: circleRect), with: .color(.black))
            }

            // Coordinate label underneath point
            let xLabel = LaTeXMathFormatter.render(pt.x)
            context.draw(
                Text(xLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .serif))
                    .foregroundStyle(.black),
                at: CGPoint(x: px, y: axisY + 14),
                anchor: .center
            )

            // Top label (min / max / перегин)
            if !pt.top.isEmpty {
                context.draw(
                    Text(pt.top)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(redInk),
                    at: CGPoint(x: px, y: axisY - 14),
                    anchor: .center
                )
            }
        }
    }

    private func drawDiagonalArrow(context: inout GraphicsContext, center: CGPoint, up: Bool, color: Color) {
        let dx: CGFloat = 11
        let dy: CGFloat = up ? -8 : 8
        let start = CGPoint(x: center.x - dx, y: center.y - dy)
        let end = CGPoint(x: center.x + dx, y: center.y + dy)

        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        // Arrowhead at end
        let headLen: CGFloat = 6.5
        let angle = atan2(end.y - start.y, end.x - start.x)
        let a1 = angle + .pi * 0.80
        let a2 = angle - .pi * 0.80
        path.move(to: CGPoint(x: end.x + cos(a1) * headLen, y: end.y + sin(a1) * headLen))
        path.addLine(to: end)
        path.addLine(to: CGPoint(x: end.x + cos(a2) * headLen, y: end.y + sin(a2) * headLen))
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
    }

    private func drawConcavityArc(context: inout GraphicsContext, center: CGPoint, up: Bool, color: Color) {
        let hw: CGFloat = 13
        let h: CGFloat = 9
        var path = Path()
        if up {
            // ∪ opening upward
            path.move(to: CGPoint(x: center.x - hw, y: center.y - h * 0.5))
            path.addQuadCurve(
                to: CGPoint(x: center.x + hw, y: center.y - h * 0.5),
                control: CGPoint(x: center.x, y: center.y + h * 1.1)
            )
        } else {
            // ∩ opening downward
            path.move(to: CGPoint(x: center.x - hw, y: center.y + h * 0.5))
            path.addQuadCurve(
                to: CGPoint(x: center.x + hw, y: center.y + h * 0.5),
                control: CGPoint(x: center.x, y: center.y - h * 1.1)
            )
        }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
    }
}

// MARK: - Native SVG Vector Renderer (Static, JS-Disabled WKWebView)

enum SVGHelper {
    static func looksLikeSVG(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("<svg") && lower.contains("</svg>")
    }

    static func sanitize(_ svg: String) -> String {
        var cleaned = svg
        // Strip <script>...</script> blocks
        if let scriptRegex = try? NSRegularExpression(
            pattern: #"<script\b[^>]*>[\s\S]*?</script>"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = scriptRegex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
        }
        // Strip inline event handlers like onclick="..."
        if let eventRegex = try? NSRegularExpression(
            pattern: #"\son[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = eventRegex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
        }
        return cleaned
    }

    static func aspectRatio(of svg: String) -> CGFloat {
        // Try viewBox="minX minY width height"
        if let vbRegex = try? NSRegularExpression(
            pattern: #"viewBox\s*=\s*["']\s*[-0-9.]+\s+[-0-9.]+\s+([0-9.]+)\s+([0-9.]+)\s*["']"#,
            options: [.caseInsensitive]
        ),
           let match = vbRegex.firstMatch(in: svg, options: [], range: NSRange(svg.startIndex..<svg.endIndex, in: svg)),
           let wRange = Range(match.range(at: 1), in: svg),
           let hRange = Range(match.range(at: 2), in: svg),
           let w = Double(svg[wRange]), let h = Double(svg[hRange]), w > 0, h > 0 {
            return CGFloat(max(0.45, min(2.4, w / h)))
        }
        // Fallback width="..." height="..."
        if let wRegex = try? NSRegularExpression(pattern: #"\bwidth\s*=\s*["']([0-9.]+)"#, options: [.caseInsensitive]),
           let hRegex = try? NSRegularExpression(pattern: #"\bheight\s*=\s*["']([0-9.]+)"#, options: [.caseInsensitive]),
           let wm = wRegex.firstMatch(in: svg, options: [], range: NSRange(svg.startIndex..<svg.endIndex, in: svg)),
           let hm = hRegex.firstMatch(in: svg, options: [], range: NSRange(svg.startIndex..<svg.endIndex, in: svg)),
           let wr = Range(wm.range(at: 1), in: svg),
           let hr = Range(hm.range(at: 1), in: svg),
           let w = Double(svg[wr]), let h = Double(svg[hr]), w > 0, h > 0 {
            return CGFloat(max(0.45, min(2.4, w / h)))
        }
        return 1.35
    }

    static func hasDarkBackground(_ svg: String) -> Bool {
        let lower = svg.lowercased()
        // Heuristic: check if an early <rect> fills with a dark hex color or black
        guard let rectRange = lower.range(of: "<rect") else { return false }
        let snippetEnd = lower.index(rectRange.lowerBound, offsetBy: min(220, lower.distance(from: rectRange.lowerBound, to: lower.endIndex)))
        let snippet = String(lower[rectRange.lowerBound..<snippetEnd])
        let darkMarkers = ["#0", "#1", "#2", "black", "rgb(0", "rgb(1", "rgb(2"]
        return darkMarkers.contains { snippet.contains("fill=\"\($0)") || snippet.contains("fill='\($0)") || snippet.contains("fill:\($0)") }
    }
}

private final class NonScrollingSVGWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

private struct SVGWebRepresentable: NSViewRepresentable {
    let svgMarkup: String

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = NonScrollingSVGWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        loadSVG(into: web)
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        loadSVG(into: web)
    }

    private func loadSVG(into web: WKWebView) {
        let safeSVG = SVGHelper.sanitize(svgMarkup)
        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"><style>
        html,body{margin:0;padding:0;background:transparent;overflow:hidden;width:100%;height:100%;display:flex;align-items:center;justify-content:center;}
        svg{max-width:100%;max-height:100%;width:100%;height:auto;display:block;}
        </style></head>
        <body>\(safeSVG)</body>
        </html>
        """
        web.loadHTMLString(html, baseURL: nil)
    }
}

@MainActor
private final class SVGPlotUIState: ObservableObject {
    @Published var showSource = false
    @Published var copied = false
}

struct SVGPlotView: View {
    let svgMarkup: String
    @StateObject private var ui = SVGPlotUIState()

    var body: some View {
        let ratio = SVGHelper.aspectRatio(of: svgMarkup)
        let darkBG = SVGHelper.hasDarkBackground(svgMarkup)
        let cardHeight = min(320, max(190, 420 / ratio))

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chart.xyaxis.line")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0x39/255.0, green: 1.0, blue: 0x14/255.0))
                Text("Графік")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.90))
                Spacer()
                Button {
                    ui.showSource.toggle()
                } label: {
                    Image(systemName: ui.showSource ? "eye" : "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.80))
                }
                .buttonStyle(.plain)
                .help(ui.showSource ? "Показати графік" : "Показати SVG-код")

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(svgMarkup, forType: .string)
                    ui.copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        await MainActor.run { ui.copied = false }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: ui.copied ? "checkmark" : "doc.on.doc")
                        Text(ui.copied ? "Скопійовано" : "SVG")
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
            }

            if ui.showSource {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(svgMarkup)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.9))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            } else {
                SVGWebRepresentable(svgMarkup: svgMarkup)
                    .frame(height: cardHeight)
                    .padding(6)
                    .background(
                        darkBG ? Color.black.opacity(0.65) : Color.white.opacity(0.94),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: .clear, radius: 0)
    }
}

// MARK: - Math Expression Evaluator (Safe Recursive-Descent Parser)

enum MathExpressionEvaluator {
    private enum Token: Equatable {
        case number(Double)
        case ident(String)
        case plus
        case minus
        case mul
        case div
        case pow
        case lparen
        case rparen
        case comma
    }

    indirect enum ExprNode {
        case number(Double)
        case variable
        case unaryMinus(ExprNode)
        case binary(op: BinaryOp, lhs: ExprNode, rhs: ExprNode)
        case call(name: String, args: [ExprNode])

        enum BinaryOp {
            case add, sub, mul, div, pow
        }

        func eval(x: Double) -> Double {
            switch self {
            case .number(let v):
                return v
            case .variable:
                return x
            case .unaryMinus(let inner):
                return -inner.eval(x: x)
            case .binary(let op, let lhs, let rhs):
                let a = lhs.eval(x: x)
                let b = rhs.eval(x: x)
                if !a.isFinite || !b.isFinite { return .nan }
                switch op {
                case .add: return a + b
                case .sub: return a - b
                case .mul: return a * b
                case .div: return b == 0.0 ? .nan : a / b
                case .pow: return Foundation.pow(a, b)
                }
            case .call(let name, let args):
                let vals = args.map { $0.eval(x: x) }
                guard let first = vals.first, first.isFinite else { return .nan }
                switch name {
                case "sin": return Foundation.sin(first)
                case "cos": return Foundation.cos(first)
                case "tan", "tg": return Foundation.tan(first)
                case "cot", "ctg":
                    let t = Foundation.tan(first)
                    return t == 0.0 ? .nan : 1.0 / t
                case "asin": return Foundation.asin(first)
                case "acos": return Foundation.acos(first)
                case "atan": return Foundation.atan(first)
                case "sinh": return Foundation.sinh(first)
                case "cosh": return Foundation.cosh(first)
                case "tanh": return Foundation.tanh(first)
                case "sqrt": return first < 0 ? .nan : Foundation.sqrt(first)
                case "cbrt": return Foundation.cbrt(first)
                case "abs": return Swift.abs(first)
                case "ln": return first <= 0 ? .nan : Foundation.log(first)
                case "log", "log10": return first <= 0 ? .nan : Foundation.log10(first)
                case "log2": return first <= 0 ? .nan : Foundation.log2(first)
                case "exp": return Foundation.exp(first)
                case "floor": return Foundation.floor(first)
                case "ceil": return Foundation.ceil(first)
                case "round": return Foundation.round(first)
                case "sign":
                    if first > 0 { return 1.0 }
                    if first < 0 { return -1.0 }
                    return 0.0
                case "pow":
                    guard vals.count == 2, vals[1].isFinite else { return .nan }
                    return Foundation.pow(first, vals[1])
                case "min":
                    guard vals.count >= 2, vals.allSatisfy(\.isFinite) else { return .nan }
                    return vals.min() ?? .nan
                case "max":
                    guard vals.count >= 2, vals.allSatisfy(\.isFinite) else { return .nan }
                    return vals.max() ?? .nan
                default:
                    return .nan
                }
            }
        }
    }

    private static let knownFunctions: Set<String> = [
        "sin", "cos", "tan", "tg", "cot", "ctg",
        "asin", "acos", "atan", "sinh", "cosh", "tanh",
        "sqrt", "cbrt", "abs", "ln", "log", "log10", "log2",
        "exp", "floor", "ceil", "round", "sign", "pow", "min", "max",
    ]

    static func compile(_ expression: String) -> ExprNode? {
        let normalized = preprocess(expression)
        guard !normalized.isEmpty else { return nil }
        guard let rawTokens = tokenize(normalized), !rawTokens.isEmpty else { return nil }
        let tokens = insertImplicitMultiplication(rawTokens)
        var parser = Parser(tokens: tokens)
        guard let node = parser.parseExpression(), parser.isAtEnd else { return nil }
        return node
    }

    static func evaluate(_ expression: String, x: Double) -> Double {
        guard let node = compile(expression) else { return .nan }
        return node.eval(x: x)
    }

    private static func preprocess(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip optional "y = " or "f(x) = " prefix from LLM expressions
        if let eqIdx = s.firstIndex(of: "=") {
            let lhs = s[..<eqIdx].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lhs == "y" || lhs == "f(x)" || lhs == "g(x)" || lhs == "h(x)" {
                s = String(s[s.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        s = s.replacingOccurrences(of: "**", with: "^")
        s = s.replacingOccurrences(of: "−", with: "-")
        s = s.replacingOccurrences(of: "–", with: "-")
        s = s.replacingOccurrences(of: "×", with: "*")
        s = s.replacingOccurrences(of: "·", with: "*")
        s = s.replacingOccurrences(of: "÷", with: "/")
        s = s.replacingOccurrences(of: "π", with: "pi")
        return s
    }

    private static func tokenize(_ s: String) -> [Token]? {
        let chars = Array(s)
        var tokens: [Token] = []
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            if ch.isNumber || (ch == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                var numStr = ""
                var hasDot = false
                while i < chars.count {
                    let c = chars[i]
                    if c.isNumber {
                        numStr.append(c)
                        i += 1
                    } else if c == "." && !hasDot {
                        hasDot = true
                        numStr.append(c)
                        i += 1
                    } else {
                        break
                    }
                }
                // Optional scientific notation: e.g. 1e-5, 2.5E3 (only when followed by digits or +/-digits)
                if i < chars.count && (chars[i] == "e" || chars[i] == "E") {
                    let savedI = i
                    var expStr = String(chars[i])
                    i += 1
                    if i < chars.count && (chars[i] == "+" || chars[i] == "-") {
                        expStr.append(chars[i])
                        i += 1
                    }
                    var expDigits = 0
                    while i < chars.count && chars[i].isNumber {
                        expStr.append(chars[i])
                        i += 1
                        expDigits += 1
                    }
                    if expDigits > 0 {
                        numStr += expStr
                    } else {
                        i = savedI
                    }
                }
                guard let val = Double(numStr) else { return nil }
                tokens.append(.number(val))
                continue
            }
            if ch.isLetter || ch == "_" {
                var ident = ""
                while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_") {
                    ident.append(chars[i])
                    i += 1
                }
                tokens.append(.ident(ident.lowercased()))
                continue
            }

            switch ch {
            case "+": tokens.append(.plus)
            case "-": tokens.append(.minus)
            case "*": tokens.append(.mul)
            case "/": tokens.append(.div)
            case "^": tokens.append(.pow)
            case "(": tokens.append(.lparen)
            case ")": tokens.append(.rparen)
            case ",": tokens.append(.comma)
            default:
                return nil
            }
            i += 1
        }
        return tokens
    }

    private static func insertImplicitMultiplication(_ tokens: [Token]) -> [Token] {
        guard tokens.count > 1 else { return tokens }
        var out: [Token] = [tokens[0]]
        for idx in 1..<tokens.count {
            let prev = tokens[idx - 1]
            let curr = tokens[idx]
            if needsImplicitMul(prev: prev, curr: curr) {
                out.append(.mul)
            }
            out.append(curr)
        }
        return out
    }

    private static func needsImplicitMul(prev: Token, curr: Token) -> Bool {
        switch (prev, curr) {
        case (.number, .ident), (.number, .lparen):
            return true
        case (.rparen, .number), (.rparen, .ident), (.rparen, .lparen):
            return true
        case (.ident(let name), .number), (.ident(let name), .ident), (.ident(let name), .lparen):
            // Do not insert '*' between a function name and its argument list '('
            if knownFunctions.contains(name) {
                return false
            }
            return true
        default:
            return false
        }
    }

    private struct Parser {
        let tokens: [Token]
        var pos = 0

        var isAtEnd: Bool { pos >= tokens.count }
        var current: Token? { pos < tokens.count ? tokens[pos] : nil }

        mutating func consume() -> Token? {
            guard pos < tokens.count else { return nil }
            let t = tokens[pos]
            pos += 1
            return t
        }

        // expr := term (('+' | '-') term)*
        mutating func parseExpression() -> ExprNode? {
            guard var left = parseTerm() else { return nil }
            while let tok = current {
                switch tok {
                case .plus:
                    pos += 1
                    guard let right = parseTerm() else { return nil }
                    left = .binary(op: .add, lhs: left, rhs: right)
                case .minus:
                    pos += 1
                    guard let right = parseTerm() else { return nil }
                    left = .binary(op: .sub, lhs: left, rhs: right)
                default:
                    return left
                }
            }
            return left
        }

        // term := unary (('*' | '/') unary)*
        mutating func parseTerm() -> ExprNode? {
            guard var left = parseUnary() else { return nil }
            while let tok = current {
                switch tok {
                case .mul:
                    pos += 1
                    guard let right = parseUnary() else { return nil }
                    left = .binary(op: .mul, lhs: left, rhs: right)
                case .div:
                    pos += 1
                    guard let right = parseUnary() else { return nil }
                    left = .binary(op: .div, lhs: left, rhs: right)
                default:
                    return left
                }
            }
            return left
        }

        // unary := '+' unary | '-' unary | power
        mutating func parseUnary() -> ExprNode? {
            guard let tok = current else { return nil }
            switch tok {
            case .plus:
                pos += 1
                return parseUnary()
            case .minus:
                pos += 1
                guard let inner = parseUnary() else { return nil }
                return .unaryMinus(inner)
            default:
                return parsePower()
            }
        }

        // power := primary ('^' unary)?   (right-associative: 2^3^2 == 2^(3^2) == 512)
        mutating func parsePower() -> ExprNode? {
            guard let base = parsePrimary() else { return nil }
            if current == .pow {
                pos += 1
                guard let exp = parseUnary() else { return nil }
                return .binary(op: .pow, lhs: base, rhs: exp)
            }
            return base
        }

        // primary := number | '(' expr ')' | ident ('(' argList ')')?
        mutating func parsePrimary() -> ExprNode? {
            guard let tok = consume() else { return nil }
            switch tok {
            case .number(let v):
                return .number(v)
            case .lparen:
                guard let inner = parseExpression(), consume() == .rparen else { return nil }
                return inner
            case .ident(let name):
                if current == .lparen {
                    guard MathExpressionEvaluator.knownFunctions.contains(name) else { return nil }
                    pos += 1 // consume '('
                    var args: [ExprNode] = []
                    guard let firstArg = parseExpression() else { return nil }
                    args.append(firstArg)
                    while current == .comma {
                        pos += 1
                        guard let nextArg = parseExpression() else { return nil }
                        args.append(nextArg)
                    }
                    guard consume() == .rparen else { return nil }
                    return .call(name: name, args: args)
                }
                switch name {
                case "x": return .variable
                case "pi": return .number(Double.pi)
                case "e": return .number(M_E)
                default: return nil
                }
            default:
                return nil
            }
        }
    }
}

// MARK: - Plot Spec

struct PlotFunction: Equatable {
    let expr: String
    let label: String
    let colorHex: String
}

struct PlotPoint: Equatable {
    let x: Double
    let y: Double
    let label: String
    let open: Bool

    init(x: Double, y: Double, label: String, open: Bool = false) {
        self.x = x
        self.y = y
        self.label = label
        self.open = open
    }
}

struct PlotAsymptote: Equatable {
    let kind: String
    let x: Double?
    let y: Double?
    let expr: String?
    let label: String
    let colorHex: String
}

struct PlotSpec: Equatable {
    let title: String
    let xMin: Double
    let xMax: Double
    let yMin: Double?
    let yMax: Double?
    let functions: [PlotFunction]
    let points: [PlotPoint]
    let asymptotes: [PlotAsymptote]

    static let defaultPalette = ["#1D4ED8", "#DC2626", "#7C3AED", "#D97706", "#0891B2"]
    static let defaultAsymptoteHex = "#15803D"

    static func parse(jsonString: String) -> PlotSpec? {
        let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let dict = raw as? [String: Any] else {
            return nil
        }

        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var xMin = extractDouble(dict["x_min"] ?? dict["xmin"]) ?? -10.0
        var xMax = extractDouble(dict["x_max"] ?? dict["xmax"]) ?? 10.0
        if !xMin.isFinite || !xMax.isFinite {
            xMin = -10.0
            xMax = 10.0
        }
        if xMax <= xMin {
            xMax = xMin + 20.0
        }

        var yMin = extractDouble(dict["y_min"] ?? dict["ymin"])
        var yMax = extractDouble(dict["y_max"] ?? dict["ymax"])
        if let lo = yMin, let hi = yMax, (!lo.isFinite || !hi.isFinite || hi <= lo) {
            yMin = nil
            yMax = nil
        }

        var functions: [PlotFunction] = []
        if let fnArray = dict["functions"] as? [[String: Any]] {
            for (idx, item) in fnArray.enumerated() {
                let expr = ((item["expr"] as? String)
                    ?? (item["expression"] as? String)
                    ?? (item["fn"] as? String)
                    ?? (item["formula"] as? String)
                    ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !expr.isEmpty else { continue }
                let label = ((item["label"] as? String) ?? (item["name"] as? String) ?? expr)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackColor = defaultPalette[idx % defaultPalette.count]
                let colorHex = ((item["color"] as? String) ?? (item["color_hex"] as? String) ?? fallbackColor)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                functions.append(PlotFunction(
                    expr: expr,
                    label: label.isEmpty ? expr : label,
                    colorHex: colorHex.isEmpty ? fallbackColor : colorHex
                ))
            }
        } else if let shorthand = ((dict["expr"] as? String)
            ?? (dict["expression"] as? String)
            ?? (dict["fn"] as? String)
            ?? (dict["formula"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !shorthand.isEmpty {
            let label = ((dict["label"] as? String) ?? shorthand).trimmingCharacters(in: .whitespacesAndNewlines)
            let colorHex = ((dict["color"] as? String) ?? defaultPalette[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            functions.append(PlotFunction(
                expr: shorthand,
                label: label.isEmpty ? shorthand : label,
                colorHex: colorHex.isEmpty ? defaultPalette[0] : colorHex
            ))
        }

        guard !functions.isEmpty else { return nil }

        var points: [PlotPoint] = []
        if let ptArray = dict["points"] as? [[String: Any]] {
            for item in ptArray {
                guard let px = extractDouble(item["x"]),
                      let py = extractDouble(item["y"]),
                      px.isFinite, py.isFinite else { continue }
                let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let open = (item["open"] as? Bool) ?? (item["hollow"] as? Bool) ?? false
                points.append(PlotPoint(x: px, y: py, label: label, open: open))
            }
        }

        var asymptotes: [PlotAsymptote] = []
        if let asymArray = dict["asymptotes"] as? [[String: Any]] {
            for item in asymArray {
                let rawKind = ((item["kind"] as? String) ?? (item["type"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let xVal = extractDouble(item["x"])
                let yVal = extractDouble(item["y"])
                var exprStr = ((item["expr"] as? String) ?? (item["expression"] as? String))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if (exprStr == nil || exprStr!.isEmpty), let kVal = extractDouble(item["k"]) {
                    let bVal = extractDouble(item["b"]) ?? 0.0
                    exprStr = "\(kVal)*x + (\(bVal))"
                }
                let kind: String
                if !rawKind.isEmpty {
                    kind = rawKind
                } else if xVal != nil {
                    kind = "vertical"
                } else if yVal != nil {
                    kind = "horizontal"
                } else if let e = exprStr, !e.isEmpty {
                    kind = "oblique"
                } else {
                    continue
                }
                let label = (item["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let colorHex = ((item["color"] as? String) ?? (item["color_hex"] as? String) ?? defaultAsymptoteHex)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                asymptotes.append(PlotAsymptote(
                    kind: kind,
                    x: xVal,
                    y: yVal,
                    expr: (exprStr?.isEmpty == false) ? exprStr : nil,
                    label: label,
                    colorHex: colorHex.isEmpty ? defaultAsymptoteHex : colorHex
                ))
            }
        }

        return PlotSpec(
            title: title,
            xMin: xMin,
            xMax: xMax,
            yMin: yMin,
            yMax: yMax,
            functions: functions,
            points: points,
            asymptotes: asymptotes
        )
    }

    private static func extractDouble(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}

// MARK: - Native SwiftUI Canvas Function Plot View

struct FunctionPlotView: View {
    let spec: PlotSpec
    let rawJSON: String

    private struct SampledSeries {
        let function: PlotFunction
        let points: [(x: Double, y: Double)]
        let validCount: Int
    }

    private let sampleCount = 420
    private let crimsonPointColor = Color(red: 0xDC/255.0, green: 0x26/255.0, blue: 0x26/255.0)
    private let greenAsymptoteColor = Color(red: 0x15/255.0, green: 0x80/255.0, blue: 0x3D/255.0)

    var body: some View {
        let prepared = preparePlot()

        VStack(alignment: .leading, spacing: 8) {
            if !spec.title.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(red: 0x1D/255.0, green: 0x4E/255.0, blue: 0xD8/255.0))
                    Text(LaTeXMathFormatter.render(spec.title))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.black)
                        .lineLimit(2)
                }
            }

            if prepared.hasAnyValidCurve {
                Canvas { context, size in
                    drawPlot(context: &context, size: size, prepared: prepared)
                }
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                // Textbook legend row (functions + asymptotes)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(Array(spec.functions.enumerated()), id: \.offset) { idx, fn in
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(plotColor(fn.colorHex, index: idx))
                                    .frame(width: 16, height: 3)
                                Text(LaTeXMathFormatter.render(fn.label))
                                    .font(.system(size: 11, weight: .semibold, design: .serif))
                                    .foregroundStyle(.black.opacity(0.88))
                                    .lineLimit(1)
                            }
                        }
                        ForEach(Array(spec.asymptotes.enumerated()), id: \.offset) { _, asym in
                            if !asym.label.isEmpty {
                                HStack(spacing: 5) {
                                    Rectangle()
                                        .stroke(
                                            HUDColorHex.color(from: asym.colorHex, fallback: PlotSpec.defaultAsymptoteHex),
                                            style: StrokeStyle(lineWidth: 2, dash: [4, 3])
                                        )
                                        .frame(width: 16, height: 2)
                                    Text(LaTeXMathFormatter.render(asym.label))
                                        .font(.system(size: 11, weight: .medium, design: .serif))
                                        .foregroundStyle(HUDColorHex.color(from: asym.colorHex, fallback: PlotSpec.defaultAsymptoteHex))
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Не вдалося побудувати графік (перевірте вираз функції):")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(rawJSON)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.black.opacity(0.85))
                        .textSelection(.enabled)
                }
                .padding(8)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.black.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .clear, radius: 0)
    }

    private struct PreparedPlot {
        let series: [SampledSeries]
        let yMin: Double
        let yMax: Double
        let hasAnyValidCurve: Bool
    }

    private func preparePlot() -> PreparedPlot {
        let step = (spec.xMax - spec.xMin) / Double(max(1, sampleCount - 1))
        var allSeries: [SampledSeries] = []
        var finiteYs: [Double] = []
        var totalValid = 0

        for fn in spec.functions {
            guard let compiled = MathExpressionEvaluator.compile(fn.expr) else {
                allSeries.append(SampledSeries(function: fn, points: [], validCount: 0))
                continue
            }
            var pts: [(Double, Double)] = []
            pts.reserveCapacity(sampleCount)
            var valid = 0
            for i in 0..<sampleCount {
                let x = spec.xMin + Double(i) * step
                let y = compiled.eval(x: x)
                if y.isFinite && abs(y) < 1e9 {
                    pts.append((x, y))
                    finiteYs.append(y)
                    valid += 1
                } else {
                    pts.append((x, .nan))
                }
            }
            totalValid += valid
            allSeries.append(SampledSeries(function: fn, points: pts, validCount: valid))
        }

        for pt in spec.points where pt.y.isFinite {
            finiteYs.append(pt.y)
        }

        let resolvedYMin: Double
        let resolvedYMax: Double
        if let lo = spec.yMin, let hi = spec.yMax, hi > lo {
            resolvedYMin = lo
            resolvedYMax = hi
        } else if !finiteYs.isEmpty {
            let sorted = finiteYs.sorted()
            let count = sorted.count
            // Use 2nd..98th percentile for large samples so vertical asymptotes (1/x, tan(x)) don't squash curves
            let loIdx = count > 25 ? Int(Double(count - 1) * 0.02) : 0
            let hiIdx = count > 25 ? Int(Double(count - 1) * 0.98) : (count - 1)
            var lo = sorted[loIdx]
            var hi = sorted[hiIdx]
            for pt in spec.points where pt.y.isFinite {
                lo = min(lo, pt.y)
                hi = max(hi, pt.y)
            }
            if abs(hi - lo) < 1e-6 {
                lo -= 1.0
                hi += 1.0
            } else {
                let pad = (hi - lo) * 0.14
                lo -= pad
                hi += pad
            }
            resolvedYMin = spec.yMin ?? lo
            resolvedYMax = spec.yMax ?? hi
        } else {
            resolvedYMin = -10.0
            resolvedYMax = 10.0
        }

        let safeYMax = resolvedYMax > resolvedYMin ? resolvedYMax : resolvedYMin + 2.0
        return PreparedPlot(
            series: allSeries,
            yMin: resolvedYMin,
            yMax: safeYMax,
            hasAnyValidCurve: totalValid > 0
        )
    }

    private func drawPlot(context: inout GraphicsContext, size: CGSize, prepared: PreparedPlot) {
        let padL: CGFloat = 42
        let padR: CGFloat = 20
        let padT: CGFloat = 16
        let padB: CGFloat = 26
        let plotW = max(10, size.width - padL - padR)
        let plotH = max(10, size.height - padT - padB)
        let plotRect = CGRect(x: padL, y: padT, width: plotW, height: plotH)

        let xRange = spec.xMax - spec.xMin
        let yRange = prepared.yMax - prepared.yMin

        func mapX(_ x: Double) -> CGFloat {
            padL + CGFloat((x - spec.xMin) / xRange) * plotW
        }
        func mapY(_ y: Double) -> CGFloat {
            padT + CGFloat(1.0 - (y - prepared.yMin) / yRange) * plotH
        }

        // Crisp textbook paper background
        context.fill(Path(plotRect), with: .color(Color.white))
        context.stroke(Path(plotRect), with: .color(Color.black.opacity(0.14)), lineWidth: 0.8)

        // Subtle gray grid lines + dark numeric ticks
        let xStep = niceTickStep(range: xRange, targetTicks: 7)
        let yStep = niceTickStep(range: yRange, targetTicks: 6)

        let xStart = ceil(spec.xMin / xStep) * xStep
        var gx = xStart
        var guardCount = 0
        while gx <= spec.xMax + xStep * 0.001 && guardCount < 40 {
            let px = mapX(gx)
            if px >= plotRect.minX - 1 && px <= plotRect.maxX + 1 {
                var line = Path()
                line.move(to: CGPoint(x: px, y: plotRect.minY))
                line.addLine(to: CGPoint(x: px, y: plotRect.maxY))
                context.stroke(line, with: .color(Color.black.opacity(0.10)), lineWidth: 0.7)

                let label = Text(formatTick(gx))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.76))
                context.draw(label, at: CGPoint(x: px, y: plotRect.maxY + 12), anchor: .center)
            }
            gx += xStep
            guardCount += 1
        }

        let yStart = ceil(prepared.yMin / yStep) * yStep
        var gy = yStart
        guardCount = 0
        while gy <= prepared.yMax + yStep * 0.001 && guardCount < 40 {
            let py = mapY(gy)
            if py >= plotRect.minY - 1 && py <= plotRect.maxY + 1 {
                var line = Path()
                line.move(to: CGPoint(x: plotRect.minX, y: py))
                line.addLine(to: CGPoint(x: plotRect.maxX, y: py))
                context.stroke(line, with: .color(Color.black.opacity(0.10)), lineWidth: 0.7)

                let label = Text(formatTick(gy))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.black.opacity(0.76))
                context.draw(label, at: CGPoint(x: plotRect.minX - 6, y: py), anchor: .trailing)
            }
            gy += yStep
            guardCount += 1
        }

        // Sharp black X axis (y = 0) & Y axis (x = 0) with arrows & x/y labels
        if prepared.yMin <= 0 && prepared.yMax >= 0 {
            let y0 = mapY(0)
            var xAxis = Path()
            xAxis.move(to: CGPoint(x: plotRect.minX, y: y0))
            xAxis.addLine(to: CGPoint(x: plotRect.maxX, y: y0))
            xAxis.move(to: CGPoint(x: plotRect.maxX - 7, y: y0 - 3.5))
            xAxis.addLine(to: CGPoint(x: plotRect.maxX, y: y0))
            xAxis.addLine(to: CGPoint(x: plotRect.maxX - 7, y: y0 + 3.5))
            context.stroke(xAxis, with: .color(Color.black.opacity(0.86)), lineWidth: 1.4)

            context.draw(
                Text("x").font(.system(size: 11.5, weight: .bold, design: .serif)).italic().foregroundStyle(.black),
                at: CGPoint(x: plotRect.maxX + 8, y: y0),
                anchor: .leading
            )
        }

        if spec.xMin <= 0 && spec.xMax >= 0 {
            let x0 = mapX(0)
            var yAxis = Path()
            yAxis.move(to: CGPoint(x: x0, y: plotRect.maxY))
            yAxis.addLine(to: CGPoint(x: x0, y: plotRect.minY))
            yAxis.move(to: CGPoint(x: x0 - 3.5, y: plotRect.minY + 7))
            yAxis.addLine(to: CGPoint(x: x0, y: plotRect.minY))
            yAxis.addLine(to: CGPoint(x: x0 + 3.5, y: plotRect.minY + 7))
            context.stroke(yAxis, with: .color(Color.black.opacity(0.86)), lineWidth: 1.4)

            context.draw(
                Text("y").font(.system(size: 11.5, weight: .bold, design: .serif)).italic().foregroundStyle(.black),
                at: CGPoint(x: x0 + 10, y: plotRect.minY + 4),
                anchor: .leading
            )
        }

        // Clipped layer: dashed green asymptotes + smooth function curves
        context.drawLayer { layerCtx in
            layerCtx.clip(to: Path(plotRect))

            // 1. Asymptotes (dashed green #15803D)
            let dashStyle = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 4])
            for asym in spec.asymptotes {
                let aColor = HUDColorHex.color(from: asym.colorHex, fallback: PlotSpec.defaultAsymptoteHex)
                switch asym.kind {
                case "vertical":
                    guard let ax = asym.x, ax >= spec.xMin && ax <= spec.xMax else { continue }
                    let px = mapX(ax)
                    var p = Path()
                    p.move(to: CGPoint(x: px, y: plotRect.minY))
                    p.addLine(to: CGPoint(x: px, y: plotRect.maxY))
                    layerCtx.stroke(p, with: .color(aColor), style: dashStyle)
                    if !asym.label.isEmpty {
                        let lbl = Text(LaTeXMathFormatter.render(asym.label))
                            .font(.system(size: 10, weight: .semibold, design: .serif))
                            .foregroundStyle(aColor)
                        let anchorX = px + 42 > plotRect.maxX ? px - 5 : px + 5
                        let anchor: UnitPoint = px + 42 > plotRect.maxX ? .topTrailing : .topLeading
                        layerCtx.draw(lbl, at: CGPoint(x: anchorX, y: plotRect.minY + 6), anchor: anchor)
                    }

                case "horizontal":
                    guard let ay = asym.y, ay >= prepared.yMin && ay <= prepared.yMax else { continue }
                    let py = mapY(ay)
                    var p = Path()
                    p.move(to: CGPoint(x: plotRect.minX, y: py))
                    p.addLine(to: CGPoint(x: plotRect.maxX, y: py))
                    layerCtx.stroke(p, with: .color(aColor), style: dashStyle)
                    if !asym.label.isEmpty {
                        let lbl = Text(LaTeXMathFormatter.render(asym.label))
                            .font(.system(size: 10, weight: .semibold, design: .serif))
                            .foregroundStyle(aColor)
                        layerCtx.draw(lbl, at: CGPoint(x: plotRect.maxX - 6, y: py - 8), anchor: .bottomTrailing)
                    }

                case "oblique":
                    guard let expr = asym.expr, let compiled = MathExpressionEvaluator.compile(expr) else { continue }
                    let y1 = compiled.eval(x: spec.xMin)
                    let y2 = compiled.eval(x: spec.xMax)
                    guard y1.isFinite, y2.isFinite else { continue }
                    var p = Path()
                    p.move(to: CGPoint(x: mapX(spec.xMin), y: mapY(y1)))
                    p.addLine(to: CGPoint(x: mapX(spec.xMax), y: mapY(y2)))
                    layerCtx.stroke(p, with: .color(aColor), style: dashStyle)
                    if !asym.label.isEmpty {
                        let labelX = spec.xMin + xRange * 0.78
                        let labelY = compiled.eval(x: labelX)
                        if labelY.isFinite {
                            let ly = min(plotRect.maxY - 14, max(plotRect.minY + 14, mapY(labelY) - 10))
                            let lbl = Text(LaTeXMathFormatter.render(asym.label))
                                .font(.system(size: 10, weight: .semibold, design: .serif))
                                .foregroundStyle(aColor)
                            layerCtx.draw(lbl, at: CGPoint(x: mapX(labelX), y: ly), anchor: .center)
                        }
                    }

                default:
                    continue
                }
            }

            // 2. Smooth curves with asymptote/discontinuity break detection
            let jumpThreshold = 1.5 * yRange
            let clampLo = prepared.yMin - 3.0 * yRange
            let clampHi = prepared.yMax + 3.0 * yRange

            for (idx, series) in prepared.series.enumerated() where series.validCount > 0 {
                let color = plotColor(series.function.colorHex, index: idx)
                var path = Path()
                var prevValidY: Double? = nil

                for pt in series.points {
                    guard pt.y.isFinite, pt.y >= clampLo, pt.y <= clampHi else {
                        prevValidY = nil
                        continue
                    }
                    let screenPt = CGPoint(x: mapX(pt.x), y: mapY(pt.y))
                    if let prevY = prevValidY, abs(pt.y - prevY) <= jumpThreshold {
                        path.addLine(to: screenPt)
                    } else {
                        path.move(to: screenPt)
                    }
                    prevValidY = pt.y
                }

                layerCtx.stroke(
                    path,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round)
                )
            }
        }

        // Key points: crimson solid dot (●) or hollow circle (○) + dark readable label
        for pt in spec.points {
            guard pt.x >= spec.xMin && pt.x <= spec.xMax,
                  pt.y >= prepared.yMin && pt.y <= prepared.yMax else { continue }
            let center = CGPoint(x: mapX(pt.x), y: mapY(pt.y))
            let dotRect = CGRect(x: center.x - 4.2, y: center.y - 4.2, width: 8.4, height: 8.4)
            if pt.open {
                context.fill(Path(ellipseIn: dotRect), with: .color(.white))
                context.stroke(Path(ellipseIn: dotRect), with: .color(crimsonPointColor), lineWidth: 2.1)
            } else {
                let haloRect = CGRect(x: center.x - 5.4, y: center.y - 5.4, width: 10.8, height: 10.8)
                context.fill(Path(ellipseIn: haloRect), with: .color(.white.opacity(0.9)))
                context.fill(Path(ellipseIn: dotRect), with: .color(crimsonPointColor))
            }

            if !pt.label.isEmpty {
                let lbl = Text(LaTeXMathFormatter.render(pt.label))
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.black.opacity(0.88))
                let offsetY: CGFloat = center.y - 16 < plotRect.minY + 4 ? 14 : -13
                let clampedX = min(plotRect.maxX - 28, max(plotRect.minX + 28, center.x))
                context.draw(lbl, at: CGPoint(x: clampedX, y: center.y + offsetY), anchor: .center)
            }
        }
    }

    private func plotColor(_ hex: String, index: Int) -> Color {
        let fallback = PlotSpec.defaultPalette[index % PlotSpec.defaultPalette.count]
        return HUDColorHex.color(from: hex, fallback: fallback)
    }

    private func niceTickStep(range: Double, targetTicks: Int) -> Double {
        let rough = max(1e-9, range / Double(max(1, targetTicks)))
        let mag = pow(10.0, floor(log10(rough)))
        let norm = rough / mag
        let nice: Double
        if norm < 1.5 { nice = 1.0 }
        else if norm < 3.0 { nice = 2.0 }
        else if norm < 7.0 { nice = 5.0 }
        else { nice = 10.0 }
        return nice * mag
    }

    private func formatTick(_ val: Double) -> String {
        if abs(val) < 1e-9 { return "0" }
        if abs(val - round(val)) < 1e-6 && abs(val) < 1e5 {
            return String(Int(round(val)))
        }
        return String(format: "%.2g", val)
    }
}

// MARK: - Markdown Block Parser

enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case mathBlock(latex: String)
    case bulletList(items: [String])
    case numberedList(items: [(number: String, text: String)])
    case blockquote(text: String)
    case codeBlock(language: String, code: String)
    case plot(spec: PlotSpec, raw: String)
    case signLine(spec: SignLineSpec, raw: String)
    case svg(markup: String)
    case table(headers: [String], rows: [[String]])
    case divider

    static func == (lhs: MarkdownBlock, rhs: MarkdownBlock) -> Bool {
        switch (lhs, rhs) {
        case (.heading(let l1, let t1), .heading(let l2, let t2)):
            return l1 == l2 && t1 == t2
        case (.paragraph(let t1), .paragraph(let t2)):
            return t1 == t2
        case (.mathBlock(let m1), .mathBlock(let m2)):
            return m1 == m2
        case (.bulletList(let i1), .bulletList(let i2)):
            return i1 == i2
        case (.numberedList(let i1), .numberedList(let i2)):
            guard i1.count == i2.count else { return false }
            return zip(i1, i2).allSatisfy { $0.number == $1.number && $0.text == $1.text }
        case (.blockquote(let t1), .blockquote(let t2)):
            return t1 == t2
        case (.codeBlock(let l1, let c1), .codeBlock(let l2, let c2)):
            return l1 == l2 && c1 == c2
        case (.plot(let s1, let r1), .plot(let s2, let r2)):
            return s1 == s2 && r1 == r2
        case (.signLine(let s1, let r1), .signLine(let s2, let r2)):
            return s1 == s2 && r1 == r2
        case (.svg(let s1), .svg(let s2)):
            return s1 == s2
        case (.table(let h1, let r1), .table(let h2, let r2)):
            return h1 == h2 && r1 == r2
        case (.divider, .divider):
            return true
        default:
            return false
        }
    }
}

enum MarkdownBlockParser {
    private static let plotLanguages: Set<String> = ["plot", "graph", "chart"]
    private static let signLineLanguages: Set<String> = ["signline", "sign"]

    static func parse(_ text: String) -> [MarkdownBlock] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block or plot block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()
                i += 1
                var codeLines: [String] = []
                while i < lines.count {
                    let curTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if curTrimmed.hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                let rawBody = codeLines.joined(separator: "\n")
                if plotLanguages.contains(lang), let spec = PlotSpec.parse(jsonString: rawBody) {
                    blocks.append(.plot(spec: spec, raw: rawBody))
                } else if signLineLanguages.contains(lang), let spec = SignLineSpec.parse(jsonString: rawBody) {
                    blocks.append(.signLine(spec: spec, raw: rawBody))
                } else if (lang == "svg" || lang == "xml" || lang == "html" || lang.isEmpty) && SVGHelper.looksLikeSVG(rawBody) {
                    blocks.append(.svg(markup: rawBody))
                } else {
                    blocks.append(.codeBlock(language: lang, code: rawBody))
                }
                continue
            }

            // 1b. Standalone raw <svg ...>...</svg> block
            if trimmed.lowercased().hasPrefix("<svg") {
                var svgLines: [String] = [line]
                i += 1
                if !line.lowercased().contains("</svg>") {
                    while i < lines.count {
                        svgLines.append(lines[i])
                        let ended = lines[i].lowercased().contains("</svg>")
                        i += 1
                        if ended { break }
                    }
                }
                let rawSVG = svgLines.joined(separator: "\n")
                if SVGHelper.looksLikeSVG(rawSVG) {
                    blocks.append(.svg(markup: rawSVG))
                } else {
                    blocks.append(.codeBlock(language: "svg", code: rawSVG))
                }
                continue
            }

            // 1c. Display math block ($$...$$ or \[...\])
            if trimmed.hasPrefix("$$") {
                if trimmed.count > 4 && trimmed.hasSuffix("$$") {
                    let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                    blocks.append(.mathBlock(latex: inner))
                    i += 1
                    continue
                }
                var mathLines: [String] = []
                let firstRest = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !firstRest.isEmpty { mathLines.append(firstRest) }
                i += 1
                while i < lines.count {
                    let cur = lines[i].trimmingCharacters(in: .whitespaces)
                    if cur == "$$" {
                        i += 1
                        break
                    }
                    if cur.hasSuffix("$$") {
                        let before = String(cur.dropLast(2)).trimmingCharacters(in: .whitespaces)
                        if !before.isEmpty { mathLines.append(before) }
                        i += 1
                        break
                    }
                    mathLines.append(lines[i])
                    i += 1
                }
                blocks.append(.mathBlock(latex: mathLines.joined(separator: "\n")))
                continue
            }

            if trimmed.hasPrefix("\\[") {
                if trimmed.count > 4 && trimmed.hasSuffix("\\]") {
                    let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                    blocks.append(.mathBlock(latex: inner))
                    i += 1
                    continue
                }
                var mathLines: [String] = []
                let firstRest = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !firstRest.isEmpty { mathLines.append(firstRest) }
                i += 1
                while i < lines.count {
                    let cur = lines[i].trimmingCharacters(in: .whitespaces)
                    if cur == "\\]" {
                        i += 1
                        break
                    }
                    if cur.hasSuffix("\\]") {
                        let before = String(cur.dropLast(2)).trimmingCharacters(in: .whitespaces)
                        if !before.isEmpty { mathLines.append(before) }
                        i += 1
                        break
                    }
                    mathLines.append(lines[i])
                    i += 1
                }
                blocks.append(.mathBlock(latex: mathLines.joined(separator: "\n")))
                continue
            }

            // 2. Horizontal divider
            if isDivider(trimmed) {
                blocks.append(.divider)
                i += 1
                continue
            }

            // 3. Heading (# .. ####)
            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // 4. Markdown pipe table
            if i + 1 < lines.count,
               line.contains("|"),
               isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                    rows.append(splitTableRow(lines[i]))
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // 5. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var content = String(qt.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    i += 1
                }
                blocks.append(.blockquote(text: quoteLines.joined(separator: "\n")))
                continue
            }

            // 6. Bullet list (- / * / •)
            if parseBulletItem(trimmed) != nil {
                var items: [String] = []
                while i < lines.count {
                    let bt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let item = parseBulletItem(bt) else { break }
                    items.append(item)
                    i += 1
                }
                blocks.append(.bulletList(items: items))
                continue
            }

            // 7. Numbered list (1. / 2))
            if parseNumberedItem(trimmed) != nil {
                var items: [(number: String, text: String)] = []
                while i < lines.count {
                    let nt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let item = parseNumberedItem(nt) else { break }
                    items.append(item)
                    i += 1
                }
                blocks.append(.numberedList(items: items))
                continue
            }

            // 8. Paragraph (collect contiguous lines until blank or next block starter)
            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let nextLine = lines[i]
                let nt = nextLine.trimmingCharacters(in: .whitespaces)
                if nt.isEmpty
                    || nt.hasPrefix("```")
                    || nt.hasPrefix("$$")
                    || nt.hasPrefix("\\[")
                    || nt.lowercased().hasPrefix("<svg")
                    || isDivider(nt)
                    || parseHeading(nt) != nil
                    || nt.hasPrefix(">")
                    || parseBulletItem(nt) != nil
                    || parseNumberedItem(nt) != nil
                    || (i + 1 < lines.count && nextLine.contains("|") && isTableSeparator(lines[i + 1])) {
                    break
                }
                paraLines.append(nextLine)
                i += 1
            }
            blocks.append(.paragraph(text: paraLines.joined(separator: "\n")))
        }

        return blocks
    }

    private static func isDivider(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        let unique = Set(stripped)
        return unique.count == 1 && (unique.contains("-") || unique.contains("*") || unique.contains("_"))
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard (1...4).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        let content = rest.trimmingCharacters(in: .whitespaces)
        guard !content.isEmpty else { return nil }
        return (hashes, content)
    }

    private static func parseBulletItem(_ trimmed: String) -> String? {
        for prefix in ["- ", "* ", "• "] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func parseNumberedItem(_ trimmed: String) -> (number: String, text: String)? {
        var digits = ""
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx].isNumber {
            digits.append(trimmed[idx])
            idx = trimmed.index(after: idx)
        }
        guard !digits.isEmpty, idx < trimmed.endIndex else { return nil }
        let sep = trimmed[idx]
        guard sep == "." || sep == ")" else { return nil }
        let afterSep = trimmed.index(after: idx)
        guard afterSep < trimmed.endIndex, trimmed[afterSep] == " " else { return nil }
        let body = String(trimmed[trimmed.index(after: afterSep)...]).trimmingCharacters(in: .whitespaces)
        return ("\(digits)\(sep)", body)
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("|"), t.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: \t")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

// MARK: - Rich Markdown SwiftUI View

@MainActor
private final class CodeBlockCopyUIState: ObservableObject {
    @Published var copied = false
}

private struct MarkdownCodeBlockView: View {
    let language: String
    let code: String
    let baseFontSize: CGFloat

    @StateObject private var ui = CodeBlockCopyUIState()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    ui.copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        await MainActor.run {
                            ui.copied = false
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: ui.copied ? "checkmark" : "doc.on.doc")
                        Text(ui.copied ? "Скопійовано" : "Копіювати")
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                }
                .buttonStyle(.plain)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: max(11.5, baseFontSize - 2), design: .monospaced))
                    .foregroundStyle(.white.opacity(0.95))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .clear, radius: 0)
    }
}

struct RichMarkdownView: View {
    let markdown: String
    let textColor: Color
    var baseFontSize: CGFloat = 14.5
    var compact: Bool = false

    private var blocks: [MarkdownBlock] {
        MarkdownBlockParser.parse(markdown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 9) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                renderBlock(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func renderBlock(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            inlineText(text)
                .font(.system(size: headingSize(level), weight: .bold))
                .foregroundStyle(textColor)
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 3 : 1)

        case .paragraph(let text):
            inlineText(text)
                .font(.system(size: baseFontSize, weight: .medium))
                .lineSpacing(3)
                .foregroundStyle(textColor)
                .textSelection(.enabled)

        case .mathBlock(let latex):
            MathBlockWebView(latex: latex, textColor: textColor, fontSize: baseFontSize + 2.0)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 7) {
                        Text("•")
                            .font(.system(size: baseFontSize, weight: .bold))
                            .foregroundStyle(textColor.opacity(0.85))
                        inlineText(item)
                            .font(.system(size: baseFontSize, weight: .medium))
                            .lineSpacing(2)
                            .foregroundStyle(textColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

        case .numberedList(let items):
            VStack(alignment: .leading, spacing: compact ? 3 : 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 7) {
                        Text(item.number)
                            .font(.system(size: baseFontSize, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(textColor.opacity(0.85))
                        inlineText(item.text)
                            .font(.system(size: baseFontSize, weight: .medium))
                            .lineSpacing(2)
                            .foregroundStyle(textColor)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

        case .blockquote(let text):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(textColor.opacity(0.55))
                    .frame(width: 3)
                inlineText(text)
                    .font(.system(size: baseFontSize - 0.5, weight: .regular))
                    .italic()
                    .foregroundStyle(textColor.opacity(0.90))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 2)

        case .codeBlock(let language, let code):
            MarkdownCodeBlockView(language: language, code: code, baseFontSize: baseFontSize)

        case .plot(let spec, let raw):
            FunctionPlotView(spec: spec, rawJSON: raw)

        case .signLine(let spec, _):
            SignLineView(spec: spec)

        case .svg(let markup):
            SVGPlotView(svgMarkup: markup)

        case .table(let headers, let rows):
            markdownTableView(headers: headers, rows: rows)

        case .divider:
            Rectangle()
                .fill(textColor.opacity(0.30))
                .frame(height: 1)
                .padding(.vertical, 2)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return baseFontSize + 4.5
        case 2: return baseFontSize + 2.5
        case 3: return baseFontSize + 1.0
        default: return baseFontSize
        }
    }

    private func inlineText(_ raw: String) -> Text {
        let formatted = LaTeXMathFormatter.formatInlineMarkdown(raw)
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attr = try? AttributedString(markdown: formatted, options: opts) {
            return Text(attr)
        }
        return Text(formatted)
    }

    private func markdownTableView(headers: [String], rows: [[String]]) -> some View {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        return VStack(alignment: .leading, spacing: 0) {
            if !headers.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(0..<colCount, id: \.self) { col in
                        let cell = col < headers.count ? headers[col] : ""
                        inlineText(cell)
                            .font(.system(size: max(11.5, baseFontSize - 1.5), weight: .bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.14))
            }

            ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                Rectangle()
                    .fill(Color.white.opacity(0.14))
                    .frame(height: 0.7)
                HStack(alignment: .top, spacing: 8) {
                    ForEach(0..<colCount, id: \.self) { col in
                        let cell = col < row.count ? row[col] : ""
                        inlineText(cell)
                            .font(.system(size: max(11.5, baseFontSize - 1.5), weight: .regular))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(rIdx % 2 == 1 ? Color.white.opacity(0.04) : Color.clear)
            }
        }
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.20), lineWidth: 1)
        )
        .shadow(color: .clear, radius: 0)
    }
}
