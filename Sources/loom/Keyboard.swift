import Foundation

/// What the user does in the window.
enum Key: Equatable {
    /// Typed or pasted.
    case text(String)
    /// Without any text, as when a picture is in the clipboard.
    case paste
    case enter, newLine, tab, backTab, escape, interrupt, leave, now
    case left, right, up, down, wordLeft, wordRight, lineStart, lineEnd, pageUp, pageDown
    case backspace, delete, deleteWord, deleteToStart, deleteToEnd
    /// By this many rows, up when negative.
    case scroll(Int)
    case press(column: Int, row: Int)
    case drag(column: Int, row: Int)
    case release
    case redraw
    /// Not from the user: what the terminal answers when it is asked for its background.
    case background(isLight: Bool)
}

/// Reads the keys and the mouse from the terminal, which sends both as text.
struct Keyboard {
    private var bytes = ArraySlice<UInt8>()

    /// Waits for the next key. Returns nil when the terminal is gone.
    mutating func next() -> Key? {
        while let first = byte() {
            if let key = key(from: first) { return key }
        }
        return nil
    }

    /// Returns nil for keys that the window has no use for.
    private mutating func key(from first: UInt8) -> Key? {
        switch first {
        case 0x01: return .lineStart
        case 0x02: return .left
        case 0x03: return .interrupt
        case 0x04: return .leave
        case 0x05: return .lineEnd
        case 0x06: return .right
        case 0x08, 0x7F: return .backspace
        case 0x09: return .tab
        case 0x0A: return .newLine
        case 0x0B: return .deleteToEnd
        case 0x0C: return .redraw
        case 0x0D: return .enter
        case 0x0E: return .down
        case 0x10: return .up
        case 0x13: return .now
        case 0x15: return .deleteToStart
        case 0x16: return .paste
        case 0x17: return .deleteWord
        case 0x1B: return keyAfterEscape()
        case 0x00..<0x20: return nil
        default: return .text(text(from: first))
        }
    }

    private mutating func keyAfterEscape() -> Key? {
        // The terminal sends a sequence at once. When nothing follows, it was the key itself.
        guard let next = byte(within: 30) else { return .escape }
        switch next {
        case UInt8(ascii: "["), UInt8(ascii: "O"): return sequence()
        case UInt8(ascii: "]"): return background()
        case UInt8(ascii: "b"): return .wordLeft
        case UInt8(ascii: "f"): return .wordRight
        case 0x0D: return .newLine
        case 0x7F: return .deleteWord
        default: return key(from: next)
        }
    }

    /// Numbers, and then a letter that says what they are about.
    private mutating func sequence() -> Key? {
        var numbers = ""
        while let byte = byte(within: 30) {
            let letter = Character(UnicodeScalar(byte))
            guard (0x40...0x7E).contains(byte) else {
                numbers.append(letter)
                continue
            }
            switch (letter, numbers) {
            case ("A", "1;2"): return .scroll(-3)
            case ("B", "1;2"): return .scroll(3)
            case ("A", _): return .up
            case ("B", _): return .down
            case ("C", ""): return .right
            case ("D", ""): return .left
            // With Option or Control.
            case ("C", _): return .wordRight
            case ("D", _): return .wordLeft
            case ("H", _), ("~", "1"): return .lineStart
            case ("F", _), ("~", "4"): return .lineEnd
            case ("Z", _): return .backTab
            case ("~", "3"): return .delete
            case ("~", "5"): return .pageUp
            case ("~", "6"): return .pageDown
            case ("~", "200"):
                let text = paste()
                return text.isEmpty ? .paste : .text(text)
            case ("M", _): return mouse(numbers, isDown: true)
            case ("m", _): return mouse(numbers, isDown: false)
            default: return nil
            }
        }
        return nil
    }

    /// `numbers` are the button, the column and the row, such as <0;12;5.
    private func mouse(_ numbers: String, isDown: Bool) -> Key? {
        let values = numbers.dropFirst().split(separator: ";").compactMap { Int($0) }
        guard values.count == 3 else { return nil }
        switch values[0] {
        case 0: return isDown ? .press(column: values[1] - 1, row: values[2] - 1) : .release
        case 32: return .drag(column: values[1] - 1, row: values[2] - 1)
        case 64: return .scroll(-3)
        case 65: return .scroll(3)
        default: return nil
        }
    }

    /// The answer is 11 and the color, such as 11;rgb:ffff/ffff/ffff.
    private mutating func background() -> Key? {
        var answer = ""
        while let byte = byte(within: 30), byte != 0x07 {
            // It can also end with an escape and a backslash.
            if byte == 0x1B {
                _ = self.byte(within: 30)
                break
            }
            answer.append(Character(UnicodeScalar(byte)))
        }
        guard answer.hasPrefix("11;rgb:") else { return nil }
        let color = answer.dropFirst(7).split(separator: "/").compactMap { Int($0.prefix(2), radix: 16) }
        guard color.count == 3 else { return nil }
        // To the eye, green is the brightest of the three and blue the darkest.
        return .background(isLight: color[0] * 299 + color[1] * 587 + color[2] * 114 > 127_500)
    }

    private mutating func paste() -> String {
        let end = Array("\u{1B}[201~".utf8)
        var text: [UInt8] = []
        while text.suffix(end.count) != end[...], let byte = byte() { text.append(byte) }
        // Which one a line break arrives as depends on the terminal app.
        return String(decoding: text.dropLast(end.count), as: UTF8.self)
            .replacing("\r\n", with: "\n").replacing("\r", with: "\n")
    }

    /// Takes everything that came together, because an emoji can have several parts.
    private mutating func text(from first: UInt8) -> String {
        var text = [first]
        while let next = bytes.first, next >= 0x20, next != 0x7F { text.append(bytes.removeFirst()) }
        while String(validating: text, as: UTF8.self) == nil, let next = byte(within: 30) {
            text.append(next)
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// Returns nil when nothing comes in time.
    private mutating func byte(within milliseconds: Int32 = -1) -> UInt8? {
        if bytes.isEmpty {
            var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&input, 1, milliseconds) > 0 else { return nil }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            guard count > 0 else { return nil }
            bytes = buffer[..<count]
        }
        return bytes.removeFirst()
    }
}
