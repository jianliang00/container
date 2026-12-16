# macOS Guest Kubernetes Operator Guide

This guide defines the first-rollout operator contract for using macOS hosts as
Kubernetes worker nodes. The control plane remains Linux.

For bounded validation commands, use the mandatory capacity and installed-CRI
checks in [Storage admission for Mac validation](macos-storage-validation-admission.md).

## Scheduling Contract

macOS workloads must opt in. Ordinary Pods must not land on macOS nodes.

`container-macos-kubeadm join` registers the node labels and taints that match
the selected network mode. Operators should not label or taint the node as a
separate deployment step.

Full-mode nodes are registered with these labels:

```text
kubernetes.io/os=darwin
node.kubernetes.io/macos=true
node.kubernetes.io/macos-network=full
```

Full-mode nodes are registered with this taint:

```text
node.kubernetes.io/macos=true:NoSchedule
```

Compat-mode nodes are registered with these labels:

```text
kubernetes.io/os=darwin
node.kubernetes.io/macos=true
node.kubernetes.io/macos-network=compat
```

Compat-mode nodes are registered with these taints:

```text
node.kubernetes.io/macos=true:NoSchedule
node.kubernetes.io/macos-network=compat:NoSchedule
```

Full-mode nodes use the `macos` RuntimeClass:

```yaml
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: macos
handler: macos
scheduling:
  nodeSelector:
    kubernetes.io/os: darwin
    node.kubernetes.io/macos: "true"
    node.kubernetes.io/macos-network: "full"
  tolerations:
    - key: node.kubernetes.io/macos
      operator: Equal
      value: "true"
      effect: NoSchedule
```

Older macOS hosts joined with `--network-mode compat` use the `macos-compat`
RuntimeClass:

```yaml
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: macos-compat
handler: macos-compat
scheduling:
  nodeSelector:
    kubernetes.io/os: darwin
    node.kubernetes.io/macos: "true"
    node.kubernetes.io/macos-network: "compat"
  tolerations:
    - key: node.kubernetes.io/macos
      operator: Equal
      value: "true"
      effect: NoSchedule
    - key: node.kubernetes.io/macos-network
      operator: Equal
      value: "compat"
      effect: NoSchedule
```

Admission policy should enforce these rules:

- Pods selecting `kubernetes.io/os=darwin` must set an approved macOS
  RuntimeClass, such as `macos`, `macos-compat`, or an administrator-defined
  RuntimeClass generated with `container-macos-kubeadm join --runtime-class`.
- Pods using a macOS RuntimeClass must not set `.spec.os.name`.
- Pods using a macOS RuntimeClass must use a macOS workload image.
- Pods without the macOS RuntimeClass must not tolerate the macOS node taint.

The admission implementation can be the cluster's existing policy engine. The
contract above is the required behavior.

## Pod OS Contract

For the `v1.27.2` production baseline, macOS workload Pods must omit
`.spec.os.name`.

Do not set:

```yaml
spec:
  os:
    name: darwin
```

Do not set `linux` or `windows` for macOS workloads. The supported selection
signals are:

- `runtimeClassName: macos`
- `runtimeClassName: macos-compat`
- administrator-defined macOS RuntimeClasses created with `--runtime-class`
- `kubernetes.io/os=darwin`
- `node.kubernetes.io/macos=true`
- `node.kubernetes.io/macos-network=full`
- `node.kubernetes.io/macos-network=compat`
- the macOS node taint and matching toleration supplied by RuntimeClass
  scheduling

## Pod CPU and Memory

Pod resource sizing requires a Darwin kubelet that emits the macOS sandbox
`v1alpha2` contract and a runtime that consumes it. Upgrade the runtime before
the kubelet. A legacy kubelet continues to use the RuntimeHandler defaults.

For each resource, an enabled Pod-level limit takes precedence over its request.
Without a Pod-level declaration, each container's limit takes precedence over
its request. Kubelet aggregates these capacities using Kubernetes' init-container
and restartable-sidecar rules. If some containers declare a resource and others
have neither a limit nor a request for it, sandbox creation fails rather than
allocating only the declared portion. A resource absent from every container
uses the RuntimeHandler default (4 vCPUs and 8 GiB when not configured).

For example, a single-container Pod can declare:

```yaml
resources:
  requests:
    cpu: "8"
    memory: "16384M"
  limits:
    cpu: "8"
    memory: "16384M"
```

This creates an 8-vCPU VM with 16,384,000,000 bytes of guest RAM. `16G` and
`16Gi` retain their decimal and binary meanings. Memory is rounded up to a
multiple of 1 MiB; fractional CPU values are rounded up to whole vCPUs
(`1500m` becomes 2 vCPUs). Unsupported hardware sizes fail instead of being
silently clamped. vCPU sizing does not implement fractional CPU-time throttling.

Guest RAM is shared by macOS and every container in the Pod; this contract does
not enforce individual container memory limits. Pod overhead remains host-side
resource accounting and is not added to the VM's guest RAM or vCPU count. Use
explicit requests and limits, preferably equal for fixed-size VMs, so scheduler
reservations reflect the intended capacity.

Kubelet computes and overwrites these CRI annotations from the Pod specification;
workload authors should configure `resources`, not set the annotations:

| CRI annotation | Value |
| --- | --- |
| `io.kubernetes.cri.macos/pod-sandbox-config-version` | `v1alpha2` |
| `io.kubernetes.cri.macos/cpu-millis` | Positive decimal integer in millicores; omitted for the default |
| `io.kubernetes.cri.macos/memory-bytes` | Positive decimal integer in bytes; omitted for the default |

Existing VMs retain their configured capacity. Changing CPU or memory requires
recreating the Pod sandbox; both CRI resource-update RPCs reject in-place changes.
An idempotent sandbox retry verifies the existing VM's capacity before reusing it.
Saved machine states require matching CPU and memory; changing capacity does not
permit bypassing snapshot compatibility checks. Inspect the VM configuration to
verify effective capacity after creation.

## Sandbox Image Selection

The default RuntimeClass for a joined node uses the sandbox image configured
with `container-macos-kubeadm join --sandbox-image`. Full-mode nodes expose this
default as `runtimeClassName: macos`; compat-mode nodes expose it as
`runtimeClassName: macos-compat`.

Operators can expose additional administrator-defined sandbox images by
repeating `--runtime-class <name>=<sandbox-image>` during join:

```sh
sudo container-macos-kubeadm join 10.0.0.10:6443 \
  --token abcdef.0123456789abcdef \
  --discovery-token-ca-cert-hash sha256:<hash> \
  --node-name macos-node-1 \
  --network-mode compat \
  --runtime-class macos-15-2=ghcr.io/jianliang00/macos-base:15.2 \
  --runtime-class macos-15-4=ghcr.io/jianliang00/macos-base:15.4
```

Each additional RuntimeClass uses the node's selected network mode. The join
command renders one CRI runtime handler and one
`/usr/local/share/container-macos-node/manifests/runtimeclass-<name>.yaml`
manifest for each entry. Apply the generated manifest from an admin workstation
before scheduling Pods that reference it:

```sh
kubectl apply -f runtimeclass-macos-15-2.yaml
kubectl apply -f runtimeclass-macos-15-4.yaml
```

The preferred selection mechanism is RuntimeClass. Pods select the desired
administrator-defined sandbox image through `spec.runtimeClassName`:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: macos-15-2-check
spec:
  runtimeClassName: macos-15-2
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: main
      image: ghcr.io/jianliang00/macos-base-workload:15.2
      command: ["/bin/sh", "-lc"]
      args: ["sw_vers && echo macos-15-2-ok && sleep 3600"]
```

### Pod-Level Sandbox Image Override

If the cluster admission policy allows Pod-level sandbox image selection, a Pod
can specify the sandbox image directly with the
`container-macos.io/sandbox-image` annotation. The Pod must still set a macOS
`runtimeClassName`; RuntimeClass selects the CRI handler, node scheduling rules,
and node network mode, while the annotation overrides only the sandbox image.

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: macos-sandbox-image-check
  annotations:
    container-macos.io/sandbox-image: ghcr.io/jianliang00/macos-base:15.2
spec:
  runtimeClassName: macos-compat
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: main
      image: ghcr.io/jianliang00/macos-base-workload:15.2
      command: ["/bin/sh", "-lc"]
      args: ["sw_vers && echo macos-sandbox-image-ok && sleep 3600"]
```

The annotation can also be used with an administrator-defined RuntimeClass:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: macos-runtimeclass-sandbox-image-check
  annotations:
    container-macos.io/sandbox-image: ghcr.io/jianliang00/macos-base:15.4
spec:
  runtimeClassName: macos-15-2
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: main
      image: ghcr.io/jianliang00/macos-base-workload:15.2
      command: ["/bin/sh", "-lc"]
      args: ["sw_vers && echo macos-runtimeclass-sandbox-image-ok && sleep 3600"]
```

Clusters that expose this annotation to ordinary workload authors should enforce
their own admission policy for accepted sandbox images and callers.

Treat the node package and sandbox image as one release unit. Before a canary,
verify the package checksum and signature, pin the sandbox by digest, and check
the package-embedded guest-agent checksum against release metadata and against
the guest-agent checksum inside the sandbox. Required guest capabilities are
part of the pairing; PortForward fails closed when the sandbox does not
advertise `tcpConnectV1`.

## Compat Validation Notes

Compat-mode Pods use Virtualization.framework NAT and do not provide Pod CNI,
kube-proxy, ClusterIP Service semantics, NetworkPolicy, or inbound Service
reachability. Treat a compat node as a single-VM validation target unless the
host capacity has been validated for parallel macOS VMs.

For validation Pods that only check image pull, VM start, logs, and exec, set
`automountServiceAccountToken: false`. Omit this field only when the workload
needs Kubernetes API credentials or when the validation explicitly covers the
projected ServiceAccount token volume.

### Cold boot after moving a Full disk to Compat

Use a sidecar and guest agent that negotiate `natRecoveryV1`. Full mode records
the network settings it owns in the same preferences transaction that writes
them. On a Compat cold boot the agent matches the virtual NIC by MAC and the
network service by service ID. If the saved static IPv4 settings still match,
it switches to DHCP, restores automatic IPv6 and clears managed DNS. It keeps
independently edited IPv6 and DNS settings. A failed DHCP check rolls back the
preferences. Memory-state restores retain their existing compatibility checks.

For older disks, an administrator can add `natRecovery` to the node's CRI shim
JSON. Each listed address authorizes migration of an unmarked static service
with that exact address, including its IPv6 and DNS configuration. Scope this
list to the migration window and remove it afterwards. The optional nameservers
apply when resetting DNS. Omit them to accept the DHCP resolver.

```json
{
  "natRecovery": {
    "legacyStaticIPv4Addresses": ["10.42.12.7"],
    "dnsServers": ["fd00::53"]
  }
}
```

An explicit recovery policy requires an updated agent inside the disk. Without
that policy, older agents retain their existing boot behavior.

### Optional tunnel egress on dedicated Compat nodes

On a dedicated `virtualizationNAT` host, the root CRI shim can share the host's
VPN identity with a VM. Each entry translates **all IPv4 traffic** from the
selected VM NIC that the host routes through the selected tunnel, across all
destinations, ports and protocols. The host keeps its existing routes. IPv6
and traffic leaving through other interfaces are unaffected.

This option defaults to off. Enable it only on a trusted, single-tenant host
where the VM is authorized to use the full VPN exit. DHCP and ARP identify a
NIC by MAC and cannot authenticate a tenant.

Add `tunnelNAT` to the node's CRI shim JSON. Copy up to 64 locally administered
guest MAC addresses from the sidecar network preparation log. Omit `tunnel`
or set it to `"auto"` to follow the host VPN across reconnects.

```json
{
  "tunnelNAT": [
    {"guestMAC": "02:00:01:02:03:04"}
  ]
}
```

Automatic selection requires a single active point-to-point `utun` with
usable IPv4 addressing and an unscoped route beyond its own address. Split
VPNs can leave the default route on the physical network. A `/32` interface
also requires a macOS IPv4 service with the same name and address to exclude
unregistered overlay tunnels. When selection is ambiguous or unavailable,
the shim withdraws automatic rules until it can select a tunnel again.

Use automatic selection only if every eligible tunnel on this host is trusted.
It identifies a network interface and cannot verify the VPN provider.
An explicit `"tunnel": "utun4"` pins the rule to that interface name, even
if macOS later reuses it. Remove the pin to enable discovery.
The shim rejects entries with extra fields, including `destination` or `port`.
Leave `tunnelNAT` unset if the VM requires destination restrictions.

PF must already be active with the standard `com.apple/*` NAT anchor. The shim
refreshes automatic rules on macOS interface and service changes and again
one second later to catch delayed routes. It also rechecks routes, unexpired
DHCP leases and matching bridge neighbours every ten seconds. Update the
configuration if the guest MAC changes.

After reconnecting the VPN, compare `route -n get <destination>` with
`pfctl -a com.apple/container-compat-tunnel -s nat`. Check that the old
interface and unlisted VMs have no automatic rules. Open new connections
from the guest to two VPN destinations on different ports. If the VPN address
changes, reconnect existing sessions. A UDP client that reuses the same
source port and destination can retain the previous translation until the
PF state expires. Opening a new local port creates a fresh mapping.

Remove the setting and restart the shim during maintenance to withdraw the
rules. Keep its state directory until cleanup completes. If the shim exits
abruptly, the next start reconciles its anchor. To withdraw new connections
while the shim is stopped, use `pfctl -a com.apple/container-compat-tunnel -F nat`.
Existing PF connection states can outlive rule removal.

## API-Backed Pod

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: macos-check
  labels:
    app: macos-check
spec:
  runtimeClassName: macos
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: main
      image: ghcr.io/example/macos-workload:26.3
      command: ["/bin/sh", "-lc"]
      args: ["sw_vers && sleep 3600"]
```

The Pod intentionally omits `.spec.os.name`; RuntimeClass scheduling carries the
node selector and taint toleration. Remove `automountServiceAccountToken: false`
when the workload needs to call the Kubernetes API with its ServiceAccount.

Compat-mode Pods use `runtimeClassName: macos-compat` and the same Pod OS
contract:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: macos-compat-check
  labels:
    app: macos-compat-check
spec:
  runtimeClassName: macos-compat
  automountServiceAccountToken: false
  restartPolicy: Never
  containers:
    - name: main
      image: ghcr.io/jianliang00/macos-base-workload:15.2
      command: ["/bin/sh", "-lc"]
      args: ["sw_vers && sleep 3600"]
```

Compat-mode Pods have NAT egress only. They do not have a real Pod IP, ClusterIP
Service semantics, NetworkPolicy, or inbound Service reachability.

## Full-Mode Dual-Stack Rollout

Dual stack is an explicit full-mode feature. Join must use
`--enable-dual-stack`, and the selected Flannel ConfigMap must enable both
families. Kubelet can register a new Node before the control plane allocates its
PodCIDRs; before creating validation Pods or uncordoning, the Node must have one
IPv4 and one IPv6 PodCIDR.

Automatic node reboot after a vmnet helper disconnect is a separate explicit
feature. Add `--vmnet-disconnect-recovery reboot-node` to join when the node pool
requires it; the default is disabled. Canary and rollback commands must preserve
the selected recovery mode.

Keep the node cordoned until all of the following pass for the exact package and
sandbox digest pair:

- Pod status contains one IPv4 and one IPv6 address from the Node PodCIDRs
- the guest has both addresses, an IPv6 default route through the host-only
  gateway, and the expected inner MTU
- same-node and cross-node Mac traffic works in both families
- Mac and Linux Pods communicate in both directions
- IPv4 and IPv6 ClusterIP, EndpointSlice updates, and DNS A/AAAA work
- both controlled external IPv6 endpoints are reachable on TCP 443
- host reboot recreates the network and Pods, and Service endpoints converge
- `container-macos-node-status` reports fresh Flannel and kube-proxy status, and
  fresh recovery status when reboot-node recovery is enabled

A host reboot recreates each macOS VM. The Pod UID and allocated IPv4 can stay
stable while the container attempt increments and the IPv6 interface identifier
changes with the new VM MAC. Do not uncordon until Kubernetes Pod status and
EndpointSlices contain the new IPv6 address and bidirectional traffic succeeds.
Windows Flannel IPv6 remains unsupported. Mac↔Windows IPv4 must be a separate
release gate; Linux↔Windows success does not prove that path.

## Static Pod

Static Pods are placed directly on a macOS node by the local kubelet. They are
not scheduled by the control plane, so the macOS node label and RuntimeClass
scheduling rules do not select them.

Use a manifest like this in the kubelet static Pod path:

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: macos-static-check
  namespace: default
spec:
  containers:
    - name: main
      image: ghcr.io/example/macos-workload:26.3
      command: ["/bin/sh", "-lc"]
      args: ["sw_vers && sleep 3600"]
```

When the kubelet is connected to the API server and the RuntimeClass object is
available, static Pod manifests may set `runtimeClassName: macos` on full-mode
nodes or `runtimeClassName: macos-compat` on compat-mode nodes. Standalone
static Pod validation tests should omit it and rely on the macOS-only CRI shim
configuration.

## First Rollout Workload Surface

The first production rollout supports a conservative macOS worker-node surface:

| Area | First rollout support |
| --- | --- |
| Control plane | Linux control plane only |
| Node role | macOS worker nodes only |
| Pod sources | API-backed Pods and kubelet static Pods |
| Pod shape | One macOS workload container per Pod for the production validation gate |
| Images | `darwin/arm64` macOS workload images |
| Logs | `kubectl logs` through CRI log adaptation |
| Exec | `kubectl exec` and CRI exec streaming |
| Port-forward | `kubectl port-forward` through the loopback streaming server |
| Probes | exec, HTTP, and TCP kubelet probes |
| Mounts | Supported CRI mount subset backed by boot-time `virtiofs` shares |
| Service | Full mode supports the release-validated IPv4/IPv6 ClusterIP and EndpointSlice surface. Compat mode does not provide ClusterIP or inbound Service semantics |
| NetworkPolicy | Disabled in the first rollout for both modes; enable only after a separately validated controller and enforcement rollout |

Unsupported in the first production rollout:

- NodePort and LoadBalancer
- Windows Pod IPv6 and any mixed-OS path not passed by the release canary
- session affinity
- Kubernetes NetworkPolicy
- Linux mount namespaces, cgroups, seccomp, user namespaces, and mount
  propagation semantics

This restricted surface is not a multi-tenant NetworkPolicy boundary. Run it in
dedicated namespaces and node pools with cluster admission requiring approved
macOS RuntimeClasses. Service selectors must use an administratively controlled
backend label admitted only for release-validated macOS or Linux workloads.
Admission must reject EndpointSlices that introduce a Windows or unapproved
backend, and monitoring must alert on drift. If the cluster cannot enforce and
continuously verify those boundaries, do not use the restricted rollout.

The release streaming gate uses a real guest TCP listener and payload. It must
cover a closed target port, 64 active PortForward pairs in one SPDY session,
rejection of the 65th pair, quota release and reconnect, pending-byte limits,
concurrent exec, cancellation, and file-descriptor recovery. A successful local
TCP connect without a guest payload is not a passing PortForward result.

## Sandbox Image Storage

CRI pins the sandbox images configured by the default profile and runtime
handlers, images used by persisted or runtime sandboxes, and images being
prepared by `RunPodSandbox`. Protection applies to every tag sharing the same
digest. Stopped sandboxes retain protection until removal. If sandbox references
cannot be read, image deletion fails without removing data.

Sandbox images with no remaining references are eligible for kubelet image GC.
Image removal and new sandbox-image reservations are coordinated so removal
cannot race the gap before sandbox metadata is persisted. Workload images remain
subject to kubelet's normal in-use checks.

Disk rebuilds for the same cached manifest are serialized across processes.
Waiters reuse the completed disk instead of decompressing it again. Cache GC
skips entries whose rebuild lock is held. Interrupted `.rebuild-<UUID>.tmp`
outputs are reclaimed under that lock during rebuild, cache reuse, or cache GC,
including entries whose completed disk is still referenced. Lock files stay
outside cache entries so pruning cannot invalidate a waiting process's lock.

Chunk extraction uses unlinked temporary files, which the operating system
reclaims when the owning process exits. Named `rebuild-chunk-*.tar` files left
by older releases require a one-time maintenance cleanup: first isolate the
node, confirm that no process has the files open or is still rebuilding, and
remove only verified stale files. Do not delete the complete temporary directory
or lower disk-pressure thresholds to hide storage exhaustion.
