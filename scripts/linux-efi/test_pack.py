#!/usr/bin/env python3
# Copyright © 2026 Apple Inc. and the container project authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from pack import pack


class LayoutTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.disk = Path(tmp.name) / "disk.img"
        self.disk.write_bytes(b"offline disk")
        self.output = Path(tmp.name) / "layout"

    def blob(self, desc):
        data = (self.output / "blobs/sha256" / desc["digest"][7:]).read_bytes()
        self.assertEqual(desc["digest"], "sha256:" + hashlib.sha256(data).hexdigest())
        self.assertEqual(desc["size"], len(data))
        return data

    def test_private_disk_and_descriptor_chain(self):
        ref = "localhost:5000/example/boot:v1"
        pin = pack(self.disk, self.output, ref)
        self.disk.write_bytes(b"changed after packing")
        root, = json.loads((self.output / "index.json").read_bytes())["manifests"]
        self.assertEqual(pin, "localhost:5000/example/boot@" + root["digest"])
        self.assertEqual(root["annotations"]["org.opencontainers.image.ref.name"], ref)
        desc, = json.loads(self.blob(root))["manifests"]
        self.assertEqual(desc["platform"], {"os": "linux", "architecture": "arm64"})
        manifest = json.loads(self.blob(desc))
        self.assertEqual(manifest["annotations"], desc["annotations"])
        self.assertEqual(manifest["annotations"]["org.apple.container.macos.image.role"], "sandbox")
        config = json.loads(self.blob(manifest["config"]))
        self.assertEqual(config["rootfs"]["diff_ids"], [])
        layer, = manifest["layers"]
        self.assertEqual(layer["mediaType"], "application/vnd.apple.container.linux.efi-disk.v1.raw")
        self.assertEqual(self.blob(layer), b"offline disk")

    def test_refuses_reuse_and_invalid_inputs(self):
        for ref in ("example", "example:", "localhost:5000/example", "example@sha256:bad"):
            with self.assertRaises(ValueError):
                pack(self.disk, self.output, ref)
        self.assertFalse(self.output.exists())
        pack(self.disk, self.output, "example:test")
        with self.assertRaises(FileExistsError):
            pack(self.disk, self.output, "example:test")
        self.disk.write_bytes(b"")
        with self.assertRaises(ValueError):
            pack(self.disk, self.output, "example:test")


if __name__ == "__main__":
    unittest.main()
