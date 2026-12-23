# M15: Operations features (Mac)

Eight features the owner asked for on 2026-12-23: debug containers, a "what changed" timeline, an upgrade check, certificate expiry, cluster comparison, pod file copy, volume usage and Helm chart updates. Cost features stay out (owner decision).

Logic goes in `WheelhouseKit` (platform-neutral, tested without a cluster). Screens go in `WheelhouseMac/`. All of it works through the API server, so both editions (GitHub and App Store) have it.

## 0. Rules for every part

1. **Reads never start on their own on a heavy path.** A scan runs when its view opens or the person presses Refresh, and is cancelled when the view goes away. Watched kinds use the shared `session.store` / `unstructuredStore`. Periodic work only through `PeriodicTask`, at most once per 60 s, and never a new background read of Secrets.
2. **Every change goes through `ConfirmRequest`**: the server dry-run first where the API has one, typed confirmation on Production, refused on a read-only cluster. Read the cluster's current config through the registry (as `ActionHost.cluster` and `.client` do), not a captured copy.
3. **Secret values never reach the screen, logs, tool output, the activity log or disk.** Only the public certificate (`tls.crt`) of a TLS Secret is parsed; the rest of the object is dropped at once.
4. **Partial permission is normal.** A 403 or a missing API on one part shows a plain line saying what could not be read and why; the other parts still show. Never present "could not check" as "no problems".
5. Paged lists: follow `metadata.continue` with a page limit of 500 and a hard cap; say so when the cap cuts a result. At most 4 requests in flight per cluster.
6. Lists that can exceed 200 rows use an `NSTableView`-backed table. No infinite animations, no timers, no `Task.detached`, no WebKit (`scripts/lint-mac.sh`).
7. Plain, short English in the UI. Every control has an accessibility label; status is never colour alone.
8. Demo mode shows sensible data or a clear "not available in Demo".
9. Pure functions take `now: Date` where time matters.

Shared seams (already in the tree, do not edit unless your part says so): `WorkspaceDestination` cases `.logbook`, `.drydock`, `.spyglass`, `.podFiles` with their payloads in `Destinations.swift`; `FeatureRegistry`; the **Drydock** sidebar group; `ClusterTelemetry` and `KubeClientProtocol.telemetry(_:)` (default: unsupported); `ReadTool` cases `what_changed`, `upgrade_check`, `certificate_expiry`, `volume_usage` with schemas.

## 1. Debug containers (part A)

A pod action **Debug Container…** (pod detail, pod row menu, and the shell's "container isn't running" state) adds an ephemeral container and opens a shell in it.

- **Sheet:** image (default `busybox:1.37`; recent images remembered per Mac; validated as an image reference), target container (default: the pod's default container; "None" allowed), access profile, time limit (15 min, 1 h default, 4 h).
- **Profiles:** *Standard*: no security context. *Restricted*: `runAsNonRoot`, `runAsUser: 65532`, `allowPrivilegeEscalation: false`, drop `ALL`, `seccompProfile: RuntimeDefault` (for namespaces with the restricted Pod Security level). No privileged profile. If the dry-run fails because of Pod Security and Standard was chosen, suggest Restricted.
- **Request:** `PATCH pods/<name>` subresource `ephemeralcontainers`, strategic merge, one new entry in `spec.ephemeralContainers`: unique name `wh-debug-<5 chars>`, `imagePullPolicy: IfNotPresent`, `targetContainerName` when chosen, no `stdin` or `tty`, command `["/bin/sh","-c","trap 'exit 0' TERM INT; sleep <seconds> & wait $!"]`. So it stops by itself, and it does not delay the pod's deletion.
- **Confirmation facts:** image, target, profile, time limit, and this sentence: "Kubernetes can't remove a debug container from a pod. It stops after the time limit and stays listed until the pod is deleted." Not for static (mirror) pods or finished pods: say why.
- **After it is accepted:** wait for the container to run (poll that one pod every second, at most 90 s, cancellable; show image-pull errors as they are), then open `.shell(ref, container:)`. `ShellModel.prepareAndConnect` must also look in `ephemeralContainerStatuses` and offer running debug containers in the container menu.
- An image without `/bin/sh` fails with a plain message.
- Audit: record in the activity log like the other actions.

## 2. Pod files, "Cargo" (part A)

`.podFiles(PodFilesRef)`, from a pod's **Browse Files…** action. A table (name, size, modified, mode), a path field, Back/Up, Download, Upload, drag files in, drag files out (file promises).

- **Transport:** a new Kit actor `PodTransfer` over `execWebSocket` with `tty: false`. It must have back-pressure: await each socket send and each write to disk; do not use `ExecSession` or `OrderedFrameWriter` (both buffer without limit). Memory stays below 16 MB for any file size. Read stderr (1 MB tail) and the exit status; a non-zero exit is a failure, also after data arrived.
- **No shell interpolation, ever.** Commands are argument arrays (`["ls", …, "--", path]`, `["tar", …]`). Paths are absolute and normalised; reject NUL. A name starting with `-` must be safe.
- **Listing:** `ls -lAn` with `LC_ALL=C` through `env` when present, tolerant of GNU, BusyBox and toybox formats; at most 5,000 entries. Lines that can't be read are counted and reported.
- **Download:** `tar cf - -C <dir> -- <name>` streamed into a temporary folder next to the destination, then moved into place. **Treat the archive as hostile:** the container controls it. Reject absolute paths, `..`, any entry outside the requested name, links, devices, FIFOs and duplicate paths; skipped links are listed. Cap entries (100,000) and total size (chosen by the person above 1 GB). Never overwrite without asking. No execute bit from the container.
- **Upload:** one or more regular files or folders, streamed as a tar to `tar xf - -C <dir>`; symbolic links are not followed or sent. End the stream with the tar trailer, and close stdin on v5 (`v5.channel.k8s.io` close frame, channel 255). Verify the size by listing afterwards.
- **No `tar` in the image:** say so, and suggest a debug container.
- **Policy:** class `.exec(interactive: false)`. Opening the browser on a cluster asks once per pane (Production: typed, decision 9); every upload asks again with the file list, the total size, the destination and "Files with the same name are replaced." Read-only clusters refuse unless exec is allowed there, and refuse uploads always.
- App Store edition: only user-selected files (panels, drops) with security-scoped access. Uploads and downloads show progress and can be cancelled; a cancelled download leaves nothing behind.

## 3. Logbook, "What Changed" (part B)

`.logbook(LogbookScope)`: a newest-first list with day headers, filters (kind of change, namespace, text), range 1 h / 3 h / 24 h / 7 d, and **What Changed** on a workload's detail and row menu that sets `object`.

- **Entries** (`LogbookEntry`: time, kind, severity, object ref, title, detail, source, stable id), from:
  - rollouts: ReplicaSets and ControllerRevisions with their creation times: "payments-api rolled out revision 7", with the image changes against the previous revision;
  - Helm revisions (metadata only: name, revision, status, time), with a link to the release;
  - GitOps: Flux `Ready`/history conditions and `lastAppliedRevision`, Argo `status.history` and `operationState`;
  - config edits: newest `managedFields` time of ConfigMaps, Secrets (**metadata-only list**), Deployments, StatefulSets, DaemonSets, Services, Ingresses, HPAs. Only the manager and the time, worded "last edited by <manager>", because Kubernetes keeps no history. Skip status-only managers and controllers' own writes;
  - Events (last seen; repeated ones folded with a count), node readiness transitions, container restarts with their reason (`lastState`);
  - changes made from Wheelhouse itself, from the local activity log.
- **Causes:** for a warning (crash loop, failed rollout, unready node), mark the closest earlier change of the same workload, its config or its node within 30 minutes as "Possible cause: …". Always worded as possible. Pure function, tested.
- **Honesty line** at the end of the list: Kubernetes keeps events for about an hour, so older periods show fewer entries.
- Merging, folding, sorting and cause finding are pure Kit code in `WheelhouseKit/Logbook/`. Cap 2,000 entries.
- **`what_changed` tool:** `LogbookToolboxProvider`, through `ReadOnlyKubeAccess`; same loader; the output goes through the redactor.

### MCP prompts (part B)

`MCPSession` gains `prompts/list` and `prompts/get` and the `prompts` capability. Prompts are fixed text with arguments: `diagnose_pod(cluster, namespace, pod)`, `what_broke(cluster, namespace?)`, `review_upgrade(cluster, target_version?)`, `check_certificates(cluster)`, `release_review(cluster, release, namespace)`. Arguments are length-limited, control characters are removed, and they are inserted as quoted data. A prompt names tools to use; it reads nothing itself. Each says that changes need the user's approval in Wheelhouse. They are offered only after the client is approved, like the tools. Same rate limits.

## 4. Drydock (part C)

`.drydock(DrydockScope)` with a section picker: Upgrade Check, Certificates, Volume Usage. Results are kept per cluster in memory with "Checked 2 min ago" and Refresh.

### 4.1 Upgrade check

- `KubeDeprecations`: a table in Kit of removed built-in APIs: group/version/kind, version deprecated, version removed, replacement, note. Cover removals from 1.16 to the newest announced. **Take the data from the official Kubernetes "Deprecated API Migration Guide"** and put the URL and the date in a comment; do not write it from memory. State in the UI up to which version the table is known; for a later target say "not known yet" instead of "OK".
- Target: the next minor by default; the person can choose up to the last known one. Handle vendor versions such as `v1.33.4-gke.100` and `33+`.
- **Checks:** (a) served API versions, from discovery, that the target removes; (b) Helm releases: decode the newest revision's manifest (at most 4 at once) and list objects using removed versions; this matters because such a release can no longer be upgraded; (c) clients still calling removed APIs: `telemetry(.deprecatedAPIRequests)`; (d) `kubectl.kubernetes.io/last-applied-configuration` apiVersions of common workload kinds; read the apiVersion only, never keep the annotation; never for Secrets; (e) kubelet version skew against the target (at most 3 minors behind the control plane); (f) PodDisruptionBudgets with `disruptionsAllowed == 0`, and single-replica workloads as information; (g) webhooks with `failurePolicy: Fail` whose service is missing or has no ready endpoints.
- The API server converts versions, so an object listed through an old version does not mean that anybody uses it. Report (a) only as information unless (b), (c) or (d) shows use.
- Result: "Blocks the upgrade", "Fix first", "For information", each with the object, the replacement and what to do. Copy as Markdown. A failed check shows as "Not checked: <reason>", and then the summary never says "Ready".
- `LiveKubeClient+Telemetry.swift`: `nodeStatsSummary` = `GET /api/v1/nodes/<node>/proxy/stats/summary` (node name validated as a DNS subdomain, 8 MB cap); `deprecatedAPIRequests` = `GET /metrics` streamed line by line, keeping only the `apiserver_requested_deprecated_apis` samples, 64 MB and 20 s cap. Forward it in wrapping clients where that is right (the development safety gate must stay in force).

### 4.2 Certificates

- Sources: TLS Secrets (`fieldSelector: type=kubernetes.io/tls`), cert-manager `Certificate` status when served (preferred: no Secret read), Ingress `spec.tls` and Gateway listeners (which hosts use which Secret; missing Secrets are reported), webhook and APIService `caBundle`s.
- `CertificateInfo` through Security.framework: subject, DNS names, issuer, not before, not after, self-signed, serial. For a chain: the leaf, plus an earlier-ending intermediate. Bad PEM is an entry with an error, never a crash.
- Status: expired; ≤ 7 days critical; ≤ 30 days warning; otherwise good. Also "Host not covered" when an Ingress host does not match the DNS names (wildcards cover one label).
- **Notifications** (`AlertKeys`, on by default, Mac Settings → Notifications, "Certificates about to expire"): the names and end dates (nothing else) of the last check are saved in app support. At most once a day the existing alert monitor looks at the saved dates; before it notifies it re-reads just that one certificate, so a renewed one stays quiet. Notify at 14, 7 and 1 days, once each. Nothing for clusters that were never checked. Crow's Nest lists the soonest-ending ones. iOS behaviour does not change.

### 4.3 Volume usage

- `nodeStatsSummary` of nodes that run pods with PVCs (at most 4 at once, each with a 10 s timeout); take `volume[].pvcRef`, used, capacity, available and inodes. The same claim on several nodes: newest sample. Unmounted claims are listed as "Not mounted, so its use isn't known".
- Table: claim, namespace, used/total bar with a percent, inodes when above 80 %, storage class, pods. ≥ 80 % warning, ≥ 90 % critical, text as well as colour. PVC detail shows the same bar (one node read, only while visible).
- On filesystems shared with the node (hostPath, local-path provisioners) the numbers are the node's disk: when capacity is far larger than the claim's request (more than 1.5 times), add "Shared disk: shows the whole disk".
- No background polling. Alerts for full volumes are not part of this milestone: they would need regular kubelet reads.

### 4.4 Tools

`DrydockToolboxProvider` for `upgrade_check`, `certificate_expiry`, `volume_usage`. It gets results from closures the app supplies (as `SurveyToolboxProvider` does), so `Toolbox/` names no client type. No private key, no Secret data and no annotation content in the output.

## 5. Spyglass, "Compare Clusters" (part D)

`.spyglass(SpyglassScope)`: pick cluster and namespace on each side. **Compare with…** on a workload's detail and row menu starts with that object.

- **Namespace compare:** Deployments, StatefulSets, DaemonSets, CronJobs, Services, Ingresses, ConfigMaps, Secrets (names and keys only), HPAs, NetworkPolicies and Helm releases, matched by kind and name. Status: same, different, only left, only right. "Only differences" is on by default. For workloads a summary column: image tag, replicas, CPU and memory requests, changed environment names.
- **Object compare:** a diff of normalised YAML (`YAMLNormalizer.editable`, then remove defaults that differ only by server version, `last-applied-configuration`, `clusterIP(s)`, node ports, uid-like and rollout-hash labels, status), side-by-side or inline, folded context, plus a short list "What differs" (image, replicas, env, resources, probes).
- Secrets show key names and "same value" or "different value". The comparison is made in memory with a random per-run HMAC key; no hash or length is shown. Plain-text environment values whose name looks secret are masked with the same rule as elsewhere in the app; a masked difference says "different value".
- A normalisation switch: "Ignore namespace, labels Helm adds, and image registry" (on by default), pure and tested.
- Each side fails on its own (unreachable, forbidden) without losing the other. Read only: no "copy to other cluster" in this milestone. Say which side is Production with the environment badge.
- Works when both sides are the same cluster with two namespaces.

## 6. Helm chart updates (part D)

- `ChartUpdates` in Kit: for each release (chart name, version, from the decoded newest revision, cached), find candidates in the **already downloaded** repository indexes. Compare with full semantic versioning; pre-releases only when the installed one is a pre-release; deprecated charts are marked.
- A release does not record its repository. So match on chart name plus corroborating data (home, sources, maintainers, or the installed version existing in that repository). One corroborated match: "18.2.0 → 18.4.1". Several or none: "Possibly 18.4.1 in bitnami", or nothing. Never guess silently.
- Shown as an **Update** column in Chart Room → Releases, a filter "Updates available", and in the release detail with major/minor/patch and **Upgrade…**, which opens the existing Helm upgrade sheet with that version (the existing review and confirmation stay).
- Reading indexes needs no network. "Refresh repositories" is the existing action. When indexes are older than 7 days, say how old they are. Artifact Hub is not asked unless the person turned it on already (off by default), and even then only from the release detail, by a button.
- The same shows for the App Store edition when it has repositories; otherwise the column is hidden.

## 7. Tests and exit

- Unit tests for every pure part, with hostile input for: tar archives, `ls` output, PEM, Prometheus lines, stats JSON, versions, MCP prompt arguments.
- Fixture-client tests for loaders: 403 on each source, paging, cancellation, and that no Secret value ends up in results.
- Policy tests: read-only refused, Production typed, for debug containers and uploads.
- `scripts/lint-mac.sh` and `scripts/check-toolbox-readonly.sh` clean; Kit, Mac, iOS and App Store builds; all suites green.
- Live on the local test cluster only.

## 8. As built: decisions and known limits

- **Masking (Spyglass).** Any sign of a secret in a value or its name hides the whole value; there is no partial masking. The signs are broad on purpose, so harmless values are hidden too. A secret without a telltale name or shape can still be visible; the pane says so.
- **Removed APIs.** `KubeDeprecations+Generated.swift` comes from the Kubernetes lifecycle files through `scripts/gen-kube-deprecations.py <tag>`; run it for each new Kubernetes release. The count of calls to removed APIs covers only the API server that answered, since it started; every output says so.
- **Uploads over the older exec protocol (v4)** can't signal the end of the data. Success is claimed only when the sizes in the pod match and `tar` printed no error. An error that `tar` prints more than 3 s after the end is missed.
- **Logbook causes** are possible causes: the closest related change within 30 minutes. A node that became Ready can only explain a single restart, never a crash loop.
- **Certificate notices** re-read at most 10 due certificates a day and stop after 3 failures in one cluster.
- **Volumes:** some storage drivers (hostPath, for example) report no usage. That is shown as "Mounted, but its storage driver doesn't report usage". When the numbers are those of a whole shared disk, they are labelled so.
