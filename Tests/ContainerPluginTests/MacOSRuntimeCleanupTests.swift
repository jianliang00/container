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

import ContainerizationError
import Darwin
import Foundation
import Testing

@testable import ContainerPlugin

struct MacOSRuntimeCleanupTests {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func confirmStopped(_ root: URL) throws {
        try MacOSRuntimeCleanup().confirmStopped(
            id: root.lastPathComponent,
            root: root,
            parentLabel: "gui/501/parent",
            sidecarLabel: "gui/501/sidecar"
        )
    }

    private func expectVMFileInUse(_ root: URL) {
        let error = #expect(throws: ContainerizationError.self) { try confirmStopped(root) }
        #expect(error?.code == .invalidState)
    }

    @Test(arguments: ["AuxiliaryStorage", "active.asif"])
    func nativeInspectionDetectsAnUnlinkedVMFileHeldByATestProcess(filename: String) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(filename)
        try Data().write(to: file)
        let output = try FileHandle(forWritingTo: file)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.standardOutput = output
        try child.run()
        defer {
            if child.isRunning {
                child.terminate()
                child.waitUntilExit()
            }
        }
        try output.close()
        try FileManager.default.removeItem(at: file)
        expectVMFileInUse(root)
        child.terminate()
        child.waitUntilExit()
        try confirmStopped(root)
        #expect(!MacOSRuntimeCleanup.isPending(root: root))
    }

    @Test
    func nativeInspectionDetectsAnUnlinkedMappingAfterDescriptorClose() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Disk.img")
        let length = Int(getpagesize())
        try Data(repeating: 1, count: length).write(to: file)

        do {
            let input = try FileHandle(forReadingFrom: file)
            let mapping = try #require(mmap(nil, length, PROT_READ, MAP_SHARED, input.fileDescriptor, 0))
            try #require(mapping != MAP_FAILED)
            defer { munmap(mapping, length) }
            try input.close()
            try FileManager.default.removeItem(at: file)
            #expect(mapping.load(as: UInt8.self) == 1)
            expectVMFileInUse(root)
        }
        try confirmStopped(root)
    }

    @Test(.enabled(if: sysconf(_SC_OPEN_MAX) > 2048))
    func nativeInspectionDetectsDescriptorsAboveTheScannerLimit() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Disk.asif")
        try Data().write(to: file)

        do {
            let input = try FileHandle(forReadingFrom: file)
            let fd = fcntl(input.fileDescriptor, F_DUPFD_CLOEXEC, 2048)
            try #require(fd >= 2048)
            defer { close(fd) }
            try input.close()
            try FileManager.default.removeItem(at: file)
            expectVMFileInUse(root)
        }
        try confirmStopped(root)
    }

    @Test
    func progressingFileScanHasABoundedGracePeriod() {
        var scan = MacOSRuntimeCleanup.FileScanWait()
        var samples = 0
        func advancing() -> Int32? {
            samples += 1
            return Int32(samples)
        }
        for second in 0..<15 {
            let waiting = scan.shouldWait(elapsed: .seconds(second), systemCalls: advancing)
            #expect(waiting)
            if second < 2 { #expect(samples == 0) }
        }
        let expired = !scan.shouldWait(elapsed: .seconds(15), systemCalls: advancing)
        #expect(expired)
        #expect(samples == 3)
    }

    @Test(arguments: [nil, 9, 10] as [Int32?])
    func stalledOrUnreadableFileScanGetsNoExtraTime(calls: Int32?) {
        var scan = MacOSRuntimeCleanup.FileScanWait()
        let initial = scan.shouldWait(elapsed: .seconds(2), systemCalls: { 10 })
        let extended = scan.shouldWait(elapsed: .seconds(5), systemCalls: { calls })
        #expect(initial && !extended)
    }

    @Test
    func aLateOrUnavailableBaselineCannotExtendTheScan() {
        var late = MacOSRuntimeCleanup.FileScanWait()
        let missed = late.shouldWait(elapsed: .seconds(5), systemCalls: { 100 })
        #expect(!missed)

        var unavailable = MacOSRuntimeCleanup.FileScanWait()
        let initial = unavailable.shouldWait(elapsed: .seconds(2), systemCalls: { nil })
        let extended = unavailable.shouldWait(elapsed: .seconds(5), systemCalls: { 100 })
        #expect(initial && !extended)
    }

    @Test
    func fileScanMustContinueMakingProgressForEachExtension() {
        var scan = MacOSRuntimeCleanup.FileScanWait()
        let initial = scan.shouldWait(elapsed: .seconds(2), systemCalls: { 100 })
        let first = scan.shouldWait(elapsed: .seconds(5), systemCalls: { 200 })
        let second = scan.shouldWait(elapsed: .seconds(10), systemCalls: { 200 })
        #expect(initial && first && !second)
    }

    @Test(arguments: [true, false])
    func incompleteFileScanRetainsCleanupRecord(nonzeroExit: Bool) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        var cleanup = MacOSRuntimeCleanup()
        cleanup.run = { executable, _ in
            if executable == .launchctl {
                return .init(status: 113, output: "", error: "Could not find service")
            }
            return .init(status: nonzeroExit ? 1 : 0, output: "", error: nonzeroExit ? "" : "incomplete scan")
        }
        #expect(throws: (any Error).self) {
            try cleanup.stop(id: root.lastPathComponent, root: root, sidecarLabel: "gui/501/sidecar")
        }
        #expect(MacOSRuntimeCleanup.isPending(root: root))
    }

    @Test
    func missingHandleReclaimsTheExactSuppliedSidecarAndWaitsForVM() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let label = "gui/501/com.example.sidecar.persistence-id"
        var registered = true
        var scans = 0
        var bootouts: [String] = []
        var cleanup = MacOSRuntimeCleanup()
        cleanup.sleep = {}
        cleanup.processIdentity = { _ in nil }
        cleanup.run = { executable, args in
            if executable == .fileScan {
                scans += 1
                return .init(
                    status: 0,
                    output:
                        scans == 1
                        ? "p42\nn\(root.path)/Disk.img\n"
                        : "p43\nn/other/normal/Disk.img\n"
                )
            }
            #expect(args.last == label)
            if args[0] == "bootout" {
                #expect(MacOSRuntimeCleanup.isPending(root: root))
                bootouts.append(args[1])
                registered = false
                return .init(status: 0, output: "")
            }
            return registered
                ? .init(status: 0, output: "pid = 42\n")
                : .init(
                    status: 113,
                    output: "",
                    error: "Could not find service"
                )
        }
        try cleanup.stop(
            id: root.lastPathComponent,
            root: root,
            sidecarLabel: label
        )
        try cleanup.stop(
            id: root.lastPathComponent,
            root: root,
            sidecarLabel: label
        )
        #expect(bootouts == [label])
        #expect(scans == 3)
    }

    @Test(arguments: [false, true])
    func gracefulExitBeforeBootoutNeverRemovesAReplacement(replaced: Bool) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let label = "gui/501/sidecar"
        var probes = 0
        var removed = false
        var cleanup = MacOSRuntimeCleanup()
        cleanup.sleep = {}
        cleanup.processIdentity = { _ in nil }
        cleanup.run = { executable, args in
            if executable == .fileScan { return .init(status: 0, output: "") }
            #expect(args.last == label)
            if args[0] == "bootout" {
                removed = true
                return .init(status: 0, output: "")
            }
            if removed { return .init(status: 113, output: "", error: "Could not find service") }
            probes += 1
            if probes == 1 { return .init(status: 0, output: "pid = 42") }
            return .init(status: 0, output: replaced ? "pid = 43" : "state = not running")
        }
        if replaced {
            #expect(throws: (any Error).self) {
                try cleanup.stop(id: root.lastPathComponent, root: root, sidecarLabel: label)
            }
            #expect(!removed)
            #expect(MacOSRuntimeCleanup.isPending(root: root))
        } else {
            try cleanup.stop(id: root.lastPathComponent, root: root, sidecarLabel: label)
            #expect(removed)
        }
    }

    @Test
    func bootoutFailureRetainsRetryRecord() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        var cleanup = MacOSRuntimeCleanup()
        cleanup.attempts = 2
        cleanup.sleep = {}
        cleanup.processIdentity = { .init(pid: $0, startSeconds: 100, startMicroseconds: 0) }
        cleanup.run = { _, args in
            args[0] == "print"
                ? .init(status: 0, output: "pid = 42")
                : .init(status: 5, output: "", error: "Input/output error")
        }
        #expect(throws: (any Error).self) {
            try cleanup.stop(
                id: root.lastPathComponent,
                root: root,
                sidecarLabel: "gui/501/sidecar"
            )
        }
        #expect(MacOSRuntimeCleanup.isPending(root: root))
    }

    @Test
    func absentLaunchdJobDoesNotProveVMExit() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        var cleanup = MacOSRuntimeCleanup()
        cleanup.attempts = 2
        cleanup.sleep = {}
        cleanup.run = { executable, _ in
            executable == .fileScan
                ? .init(
                    status: 0,
                    output: "p42\nn\(root.path)/AuxiliaryStorage (deleted)\n"
                )
                : .init(
                    status: 113,
                    output: "",
                    error: "Could not find service"
                )
        }
        #expect(throws: (any Error).self) {
            try cleanup.stop(
                id: root.lastPathComponent,
                root: root,
                sidecarLabel: "gui/501/sidecar"
            )
        }
        #expect(MacOSRuntimeCleanup.isPending(root: root))
    }

    @Test(arguments: [true, false])
    func parentLivenessRequiresActualProcessExit(running: Bool) throws {
        var cleanup = MacOSRuntimeCleanup()
        cleanup.run = { _, _ in .init(status: 0, output: "pid = 42") }
        cleanup.processIdentity = { running ? .init(pid: $0, startSeconds: 100, startMicroseconds: 0) : nil }
        #expect(
            try cleanup.serviceHasExited(label: "gui/501/parent") == !running
        )
    }

    @Test
    func inspectionFailureNeverMeansAbsent() throws {
        var cleanup = MacOSRuntimeCleanup()
        cleanup.run = {
            _, _ in
            .init(status: 1, output: "", error: "Operation not permitted")
        }
        #expect(throws: (any Error).self) {
            try cleanup.serviceHasExited(label: "gui/501/example")
        }
    }

    @Test
    func concurrentBootoutIsIdempotentAfterConfirmedExit() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = "gui/501/parent"
        let sidecar = "gui/501/sidecar"
        var labels: [String] = []
        var removed: Set<String> = []
        var cleanup = MacOSRuntimeCleanup()
        cleanup.sleep = {}
        cleanup.processIdentity = { _ in nil }
        cleanup.run = { executable, args in
            if executable == .fileScan {
                return .init(status: 0, output: "")
            }
            let label = args[1]
            if args[0] == "bootout" {
                labels.append(label)
                removed.insert(label)
                return .init(status: 3, output: "", error: "No such process")
            }
            return removed.contains(label)
                ? .init(
                    status: 113,
                    output: "",
                    error: "Could not find service"
                )
                : .init(status: 0, output: "pid = 42")
        }
        try cleanup.stop(
            id: root.lastPathComponent,
            root: root,
            parentLabel: parent,
            sidecarLabel: sidecar
        )
        #expect(labels == [parent, sidecar])
    }

    @Test
    func processMustExitEvenAfterJobDisappears() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        var removed = false
        var cleanup = MacOSRuntimeCleanup()
        cleanup.attempts = 2
        cleanup.sleep = {}
        var startSeconds: UInt64 = 100
        var openASIF = false
        cleanup.processIdentity = { .init(pid: $0, startSeconds: startSeconds, startMicroseconds: 0) }
        cleanup.run = { executable, args in
            if executable == .fileScan {
                return .init(status: 0, output: openASIF ? "n\(root.path)/active.asif (deleted)\n" : "")
            }
            if args[0] == "bootout" {
                removed = true
                return .init(status: 0, output: "")
            }
            return removed
                ? .init(
                    status: 113,
                    output: "",
                    error: "Could not find service"
                )
                : .init(status: 0, output: "pid = 42")
        }
        #expect(throws: (any Error).self) {
            try cleanup.stop(
                id: root.lastPathComponent,
                root: root,
                sidecarLabel: "gui/501/sidecar"
            )
        }
        #expect(removed)
        // Marking the same cleanup again must preserve the identity saved before bootout.
        try MacOSRuntimeCleanup.markPending(root: root)
        let retry = cleanup
        #expect(throws: (any Error).self) {
            try retry.stop(id: root.lastPathComponent, root: root, sidecarLabel: "gui/501/sidecar")
        }
        #expect(throws: (any Error).self) {
            try retry.confirmStopped(
                id: root.lastPathComponent, root: root, parentLabel: "gui/501/parent", sidecarLabel: "gui/501/sidecar"
            )
        }
        // The same PID can be reused, but the writable disk must still be closed.
        startSeconds = 200
        openASIF = true
        #expect(throws: (any Error).self) {
            try retry.stop(id: root.lastPathComponent, root: root, sidecarLabel: "gui/501/sidecar")
        }
        openASIF = false
        try retry.stop(id: root.lastPathComponent, root: root, sidecarLabel: "gui/501/sidecar")
    }
}
