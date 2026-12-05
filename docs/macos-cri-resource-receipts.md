# macOS CRI resource receipts

Set `CONTAINER_CRI_RESOURCE_RECEIPTS=true` in the CRI shim's environment to preserve per-sandbox CPU and memory evidence independently of CRI sandbox garbage collection. This is opt-in and intended for a trusted node-local consumer. Set `CONTAINER_CRI_RESOURCE_RECEIPT_LABEL` to a Pod label key to limit receipts to the consumer's workloads on shared nodes.

The shim records the normalized VM configuration after successful sandbox allocation. The version 1 JSON file lives at `resource-receipts/<CRI sandbox UUID>.json` beneath the CRI metadata root. It contains sandbox, Pod and attempt identities, Pod labels, `allocatedAt`, `cpus` and `memoryBytes`; it does not include Pod annotations, image credentials or storage endpoints.

`releaseObservedAt` marks an observation that the sandbox is stopped. `lastRunningAt`, when present, is the lower bound from a running observation before stop. The current stop RPC is idempotent and does not return a VM exit timestamp; these bounds must not be interpreted as `releasedAt`. Timestamps are UTC ISO 8601.

The file is atomically replaced with file and directory synchronization. A consumer may remove a terminal receipt only after it has durably copied the evidence. An interrupted acknowledgment may replay the same sandbox identity. No periodic GC removes unconsumed receipts. Teardown retains a corrupt receipt for repair instead of blocking recovery. These receipts do not describe attached disk capacity or lifetime.
