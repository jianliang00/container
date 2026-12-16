# Packing an EFI sandbox disk

Start with a trusted, powered-off, raw Linux arm64 EFI disk. The guest must
provide the runtime's guest agent protocol over virtio sockets. On macOS,
use an APFS volume with enough space for the disk and any exported archive.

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
