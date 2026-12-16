//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import Foundation

/// Turns the bytes a Linux guest writes to its serial console into lines for the log.
///
/// A console rewrites its progress lines in place with carriage returns and colours its text with
/// ANSI escapes. Neither survives being logged line by line: a carriage return ends the line as last
/// written, and the escapes are dropped.
package struct LinuxConsoleLineSplitter: Sendable {
    /// Longest line kept. A longer one is cut here; the rest of it is dropped until its end.
    package static let maximumLineLength = 1024

    private enum State {
        case text
        case escape
        case escapeSequence
    }

    private var state = State.text
    private var line: [UInt8] = []

    package init() {}

    package mutating func feed(_ bytes: [UInt8]) -> [String] {
        var lines: [String] = []
        for byte in bytes {
            switch state {
            case .text:
                if byte == 0x1B {
                    state = .escape
                } else if byte == 0x0A || byte == 0x0D {
                    if let finished = endLine() { lines.append(finished) }
                } else if line.count < Self.maximumLineLength {
                    line.append(byte)
                }
            case .escape:
                state = byte == UInt8(ascii: "[") ? .escapeSequence : .text
            case .escapeSequence:
                // A sequence ends with its final byte, 0x40 to 0x7E
                if (0x40...0x7E).contains(byte) { state = .text }
            }
        }
        return lines
    }

    private mutating func endLine() -> String? {
        defer { line.removeAll(keepingCapacity: true) }
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }
}
