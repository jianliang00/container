# Packaging an ARM64 Linux EFI disk

Use a powered-off raw disk containing the EFI system partition and the root
filesystem. Convert QCOW2 with `qemu-img convert -f qcow2 -O raw source.img disk.img`
first. Use a new output directory on an APFS volume with room for the archive.

```sh
container vm package --linux-efi --input disk.img --output layout --reference local/efi:build1
COPYFILE_DISABLE=1 tar -C layout -cf efi.tar oci-layout index.json blobs
container image load --input efi.tar
```

The command prints the OCI index digest. The linux/arm64 manifest contains
a disk layout followed by sparse, Zstandard-compressed chunks. Identical
chunks share a blob. The image service must support chunked EFI disks.
Packaging does not check bootability. A standalone Linux guest can boot
with EFI. Kross sandbox use also requires the guest agent protocol over
virtio sockets. Keep archives private if they contain credentials.

## Single-layer compatibility tool

The Python packer targets runtimes that expect one raw disk layer.
From the repository root, select a new output directory and a tagged reference.

```sh
python3 scripts/linux-efi/test_pack.py
python3 scripts/linux-efi/pack.py disk.img layout local/efi:build1 > resolved-image
tar -C layout -cf efi.tar oci-layout index.json blobs
cat resolved-image
```

The layout contains a tagged image index, a linux/arm64 sandbox manifest,
its config and a single raw boot disk. The tag lives on the outer descriptor,
so the same disk produces the same image digest across tags. The raw layer
is a block device and has no filesystem diff ID. The packer copies the input
and hashes the copy. It does not check the partition table or boot the guest.

Use an image service that understands the raw disk media type. Verify that
import succeeds and the reported image digest matches `resolved-image` before
using that reference as the sandbox image. Each sandbox cold boots a private
copy. Machine-state restore and extra boot devices are unsupported for this path.
Treat the layout and archive as sensitive whenever the disk contains credentials.
