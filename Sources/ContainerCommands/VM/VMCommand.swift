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
    public struct VMCommand: AsyncParsableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "vm",
            abstract: "Manage virtual machine images",
            subcommands: [VMPackage.self]
        )
    }

    public struct VMPackage: AsyncLoggableCommand {
        public init() {}

        public static let configuration = CommandConfiguration(
            commandName: "package",
            abstract: "Package a VM image for OCI distribution",
            discussion: "By default, archive a native macOS image directory as a tar file. With --linux-efi, write an OCI layout directory and print its index digest."
        )

        @Flag(name: .long, help: "Package an offline Linux arm64 EFI raw disk. Requires --reference and a new output directory.")
        var linuxEfi = false

        @OptionGroup var options: VMPackageOptions
        @OptionGroup public var logOptions: Flags.Logging

        public func run() async throws {
            guard linuxEfi else {
                try options.packageMacOS()
                return
            }
            guard let reference = options.reference, !reference.isEmpty else {
                throw ValidationError("--linux-efi requires --reference")
            }
            print(try VMImagePackager.packageLinuxEFI(disk: options.input, output: options.output, reference: reference))
        }
    }

    struct VMPackageOptions: ParsableArguments {
        @Option(
            name: .shortAndLong,
            help: "Path to the source image",
            transform: { str in
                URL(fileURLWithPath: str, relativeTo: .currentDirectory()).absoluteURL
            }
        )
        var input: URL

        @Option(
            name: .shortAndLong,
            help: "Destination for the OCI archive or layout",
            transform: { str in
                URL(fileURLWithPath: str, relativeTo: .currentDirectory()).absoluteURL
            }
        )
        var output: URL

        @Option(name: .long, help: "OCI image reference")
        var reference: String?

        func packageMacOS() throws {
            try MacOSImagePackager.package(
                imageDirectory: input,
                outputTar: output,
                reference: reference
            )
            print(output.path)
        }
    }
}
