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

#if os(macOS)
import Foundation
import Testing

@testable import container_runtime_macos_sidecar

struct MacOSGuestColdBootStageTests {
    @Test(arguments: [1, 3, 6])
    func guestHostNameRetriesAreBounded(firstSuccess: Int) throws {
        let command = "/usr/sbin/scutil --set LocalHostName \"$1\""
        let script = MacOSSidecarService.guestLocalHostNameScript
        try #require(script.contains(command))
        let mock = """
            calls=0
            set_name() {
                calls=$((calls + 1))
                echo "$calls"
                [ "$calls" -ge \(firstSuccess) ] || return 7
            }
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let output = Pipe()
        process.standardOutput = output
        let testScript = script.replacingOccurrences(of: command, with: "set_name")
            .replacingOccurrences(of: "/bin/sleep 1", with: ":")
        process.arguments = ["-c", mock + "\n" + testScript, "guest-local-hostname", "mac-test", "managed"]
        try process.run()
        process.waitUntilExit()
        let calls = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(calls.split(separator: "\n").count == min(5, firstSuccess))
        #expect(process.terminationStatus == (firstSuccess > 5 ? 7 : 0))
    }

    @Test
    func guestReadinessPrecedesNetworkActivation() throws {
        let stages = MacOSGuestColdBootStage.orderedStages
        let guestReady = try #require(stages.firstIndex(of: .guestAgentReady))
        let networkActivation = try #require(stages.firstIndex(of: .networksActivated))

        #expect(guestReady < networkActivation)
        #expect(
            stages == [
                .socketDeviceAvailable,
                .guestAgentReady,
                .networksActivated,
                .guestClockSynchronized,
                .guestNetworkingConfigured,
                .networkAttachmentsValidated,
            ])
    }
}
#endif
