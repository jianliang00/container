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
import Testing

@testable import RuntimeMacOSSidecarShared

struct LinuxConsoleLineSplitterTests {
    @Test
    func splitsLinesAcrossFeedsAndDropsTerminalControls() {
        var splitter = LinuxConsoleLineSplitter()

        #expect(splitter.feed(Array("[  OK  ] Mounted /boot.\r\n".utf8)) == ["[  OK  ] Mounted /boot."])
        #expect(splitter.feed(Array("\u{1B}[1;32m".utf8)) == [])
        #expect(splitter.feed(Array("active\u{1B}[0m".utf8)) == [])
        #expect(splitter.feed(Array("\r\n".utf8)) == ["active"])
    }

    @Test
    func rewritesOfAProgressLineBecomeSeparateLines() {
        var splitter = LinuxConsoleLineSplitter()

        #expect(splitter.feed(Array("Loading 10%\rLoading 90%\r".utf8)) == ["Loading 10%", "Loading 90%"])
    }

    @Test
    func keepsALineAtMostTheMaximumLength() {
        var splitter = LinuxConsoleLineSplitter()
        let text = String(repeating: "a", count: LinuxConsoleLineSplitter.maximumLineLength + 50)

        #expect(splitter.feed(Array((text + "\n").utf8)) == [String(repeating: "a", count: LinuxConsoleLineSplitter.maximumLineLength)])
    }
}
