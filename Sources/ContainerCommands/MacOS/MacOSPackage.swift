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

import ArgumentParser
import ContainerAPIClient
import Foundation

extension Application {
    public struct MacOSPackage: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "package",
            abstract: "Package a macOS image directory or Linux EFI disk as an OCI image"
        )

        @Option(
            name: .shortAndLong,
            help: "macOS image directory or stopped raw disk with --linux-efi",
            completion: .directory,
            transform: { str in
                URL(fileURLWithPath: str, relativeTo: .currentDirectory()).absoluteURL
            }
        )
        var input: URL

        @Option(
            name: .shortAndLong,
            help: "Output OCI layout tar path, or a new directory with --linux-efi",
            completion: .file(),
            transform: { str in
                URL(fileURLWithPath: str, relativeTo: .currentDirectory()).absoluteURL
            }
        )
        var output: URL

        @Option(name: .long, help: "Optional OCI ref name annotation for index.json")
        var reference: String?

        @Flag(name: .long, help: "Package a raw Linux EFI sandbox disk into a chunked OCI layout directory")
        var linuxEfi = false

        @OptionGroup
        public var logOptions: Flags.Logging

        public func run() async throws {
            if linuxEfi {
                guard let reference, !reference.isEmpty else { throw ValidationError("--linux-efi requires --reference") }
                print(try MacOSImagePackager.packageLinuxEFI(disk: input, output: output, reference: reference))
                return
            }
            try MacOSImagePackager.package(
                imageDirectory: input,
                outputTar: output,
                reference: reference
            )
            print(output.path)
        }
    }
}
