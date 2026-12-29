enum MathByte {
    static let tab: UInt8 = 0x09, newline: UInt8 = 0x0A, carriageReturn: UInt8 = 0x0D, space: UInt8 = 0x20
    static let dollar = UInt8(ascii: "$"), backslash = UInt8(ascii: "\\"), backtick = UInt8(ascii: "`")
    static let less = UInt8(ascii: "<"), greater = UInt8(ascii: ">"), bang = UInt8(ascii: "!")
    static let openParen = UInt8(ascii: "(")
    static let openBracket = UInt8(ascii: "["), closeBracket = UInt8(ascii: "]"), closeParen = UInt8(ascii: ")")

    static func isSpaceOrTab(_ b: UInt8) -> Bool { b == space || b == tab }
    /// ASCII whitespace: space, tab, LF, VT, FF, CR.
    static func isWhitespace(_ b: UInt8) -> Bool { b == space || (0x09...0x0D).contains(b) }
    static func isDigit(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) }
    static func isASCIIPunctuation(_ b: UInt8) -> Bool {
        (0x21...0x2F).contains(b) || (0x3A...0x40).contains(b) || (0x5B...0x60).contains(b) || (0x7B...0x7E).contains(b)
    }
    /// Characters that can start a construct whose count the structural check compares.
    static let structural: Set<UInt8> = Set("`<[]!*_".utf8)
}

func containsLatexOpener(_ bytes: some Sequence<UInt8>) -> Bool {
    var afterBackslash = false
    for byte in bytes {
        if afterBackslash, byte == MathByte.openParen || byte == MathByte.openBracket { return true }
        afterBackslash = byte == MathByte.backslash
    }
    return false
}

/// Answers "is s[a..<b] longer than the limit (in Unicode scalars)?" in amortised linear time
/// when many ranges share the same end.
struct MathExpressionLengthChecker {
    private var memoEnd = -1
    private var memoStart = 0
    private var memoCount = 0
    private(set) var steps = 0

    mutating func exceedsLimit(_ s: [UInt8], _ start: Int, _ end: Int) -> Bool {
        let limit = MathExtractor.maxExpressionLength
        let bytes = end - start
        if bytes <= limit { return false }
        if bytes > limit * 4 { return true }
        let count: Int
        if memoEnd == end, memoStart <= start {
            count = memoCount - scalars(s, memoStart, start)
        } else {
            count = scalars(s, start, end)
        }
        memoEnd = end
        memoStart = start
        memoCount = count
        return count > limit
    }

    private mutating func scalars(_ s: [UInt8], _ start: Int, _ end: Int) -> Int {
        steps += end - start
        var count = 0
        for position in start..<end where s[position] & 0xC0 != 0x80 { count += 1 }
        return count
    }
}
