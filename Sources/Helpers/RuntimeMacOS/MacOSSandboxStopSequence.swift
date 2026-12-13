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

import RuntimeMacOSSidecarShared

enum MacOSSandboxStopSequence {
    static func run(
        guestBootstrapped: Bool,
        lifecycleState: MacOSVMRuntimeState?,
        isolation: isolated (any Actor)? = #isolation,
        stopGuest: () async -> Void,
        stopVirtualMachine: () async throws -> Void
    ) async rethrows {
        // Failed bootstrap can leave a handle to a sidecar that has already
        // quit. Retrying guest cleanup there would exhaust the stop RPC timeout.
        // Never resume a paused guest to run cleanup after a checkpoint.
        if guestBootstrapped && lifecycleState != .paused && lifecycleState != .stopped {
            await stopGuest()
        }
        // Callers may release runtime resources only after this verifies VM exit.
        try await stopVirtualMachine()
    }
}
