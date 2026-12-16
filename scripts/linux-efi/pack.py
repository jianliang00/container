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

"""Create a linux/arm64 sandbox OCI layout from an offline raw EFI disk."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

OCI = "application/vnd.oci.image."
DISK = "application/vnd.apple.container.linux.efi-disk.v1.raw"
ROLE = {"org.apple.container.macos.image.role": "sandbox"}
PLATFORM = {"architecture": "arm64", "os": "linux"}


def encode(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":")).encode()


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(8 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def pack(disk, output, reference):
    repo, _, tag = reference.rpartition(":")
    if not repo or not re.fullmatch(r"[\w.-]+(?::[0-9]+)?(?:/[\w.-]+)*", repo, re.ASCII):
        raise ValueError("expected a repository and tag")
    if not re.fullmatch(r"[\w][\w.-]{0,127}", tag, re.ASCII):
        raise ValueError("invalid image tag")
    if not disk.is_file() or not disk.stat().st_size:
        raise ValueError("expected a non-empty regular disk file")

    # Only publish index.json after all blobs are complete. Never reuse a partial layout.
    output.mkdir(mode=0o700)
    blobs = output / "blobs/sha256"
    blobs.mkdir(parents=True)
    raw = output / "disk.tmp"
    if sys.platform == "darwin":
        subprocess.run(["/bin/cp", "-c", str(disk.resolve()), str(raw.resolve())], check=True)
    else:
        shutil.copyfile(disk, raw)
    digest = file_digest(raw)
    layer = {"mediaType": DISK, "digest": "sha256:" + digest, "size": raw.stat().st_size}
    raw.rename(blobs / digest)

    def store(kind, obj):
        data = encode(obj)
        key = hashlib.sha256(data).hexdigest()
        (blobs / key).write_bytes(data)
        return {"mediaType": OCI + kind + ".v1+json", "digest": "sha256:" + key, "size": len(data)}

    config = store("config", {
        **PLATFORM, "config": {"WorkingDir": "/"},
        "rootfs": {"type": "layers", "diff_ids": []},
    })
    manifest = store("manifest", {
        "schemaVersion": 2, "mediaType": OCI + "manifest.v1+json",
        "annotations": ROLE, "config": config, "layers": [layer],
    })
    manifest.update(platform=PLATFORM, annotations=ROLE)

    def index(descriptor):
        return {"schemaVersion": 2, "mediaType": OCI + "index.v1+json", "manifests": [descriptor]}

    image = store("index", index(manifest))
    image["annotations"] = {"org.opencontainers.image.ref.name": reference}
    (output / "oci-layout").write_bytes(encode({"imageLayoutVersion": "1.0.0"}))
    (output / "index.json").write_bytes(encode(index(image)))
    return repo + "@" + image["digest"]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("disk", type=Path, help="stopped VM's raw disk")
    parser.add_argument("output", type=Path, help="new OCI layout directory")
    parser.add_argument("reference", help="repository:tag")
    args = parser.parse_args()
    try:
        print(pack(args.disk, args.output, args.reference))
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
