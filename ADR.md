# Architecture decisions

Decisions settled while getting this chart to run on RHDP, with the reasoning
and the evidence. Harness-neutral: Claude Code, opencode, Codex or a human
should behave the same way.

Append new decisions; do not silently rewrite old ones. If a decision is
reversed, say so in place and keep the history — the reversals here are as
useful as the decisions.

---

### A1 — The MaaS gateway is exposed by a Route, not a LoadBalancer
`maas.gatewayServiceType` defaults to `ClusterIP`, which renders a ConfigMap
pinning the Gateway's Service plus a Route in front of it.

**Why:** the `openshift-default` GatewayClass gives the Gateway a
`type=LoadBalancer` Service. On ROSA that silently becomes an ELB with a
Route53 record, so nobody noticed. On BareMetal/CNV there is no cloud load
balancer and no DNS zone, so it sat `<pending>` forever —
`Programmed=False AddressNotAssigned`, *"No DNS zones are defined"* — the MaaS
sync parked on the Gateway health gate, no model was created, no key could be
minted, and every seat reported `CredentialsResolved=False`. ClusterIP + Route
works on both platforms, which is why it is the default rather than a flag you
must remember. RHOAI already does exactly this for `data-science-gateway`.

`LoadBalancer` remains available for traffic that genuinely deserves its own
LB rather than the shared ingress controller.

### A2 — Storage class defaults to empty, except where the CRD forbids it
`storage.className: ""` and templates omit `storageClassName` entirely when it
is empty, so the cluster's default StorageClass is used.

**Why:** it defaulted to `gp3-csi`, which exists on ROSA and nowhere else. On
RHDP every PVC failed `ProvisioningFailed "storageclass gp3-csi not found"`
(473 times on one cluster). The damage was not the failed PVCs: the Argo sync
parked on a PVC health gate and the LokiStack was never created at all, so it
presented as *"Loki is missing"*.

**Exception:** the LokiStack CRD **requires** `spec.storageClassName` and
rejects the object without it. A PVC may omit it; a LokiStack may not. So
`observability.loki.storageClassName` carries a real value, wrapped in
`required` with a message naming the fix. It defaults to
`ocs-external-storagecluster-ceph-rbd` — the one provider-specific default left
in the chart, deliberate because Argo renders client-side where Helm `lookup`
returns empty, so the chart cannot discover the cluster default. On ROSA, set
`storage.className: gp3-csi`.

### A3 — The chart does not install ODF
`components.odfMcg.enabled: false` by default, and Loki's bucket uses
`openshift-storage.noobaa.io`.

**Why:** every AgnosticV order already installs full ODF into
`openshift-storage`. A second install there is not a degraded mode, it is a
bricked namespace: two OperatorGroups give every CSV `TooManyOperatorGroups`,
and two `mcg-operator` subscriptions on different channels give
`ConstraintsNotSatisfiable`, after which OLM stops resolving anything in that
namespace including Ceph CSI. Observed: 11 ODF CSVs Failed and the CSI drivers
would not come back without rebuilding the cluster.

**Do not try to auto-detect with Helm `lookup`.** Argo CD renders manifests
client-side, `lookup` returns empty, and the chart would conclude "no ODF" and
install the duplicate anyway — while appearing to have checked.

### A4 — Ordering is enforced by hooks that can wait, not by sync waves
Resources whose CRD arrives from an operator are created by a PostSync hook
that polls, not by a manifest in git.

**Why:** sync waves order *applies*; they do not wait for a CRD to be
registered. The Tekton `Pipeline` was at wave 5 with
`SkipDryRunOnMissingResource` and still never existed, while Argo reported it
Synced. The same applies to the logging `UIPlugin`, whose CRD can take 420s to
appear after the Cluster Observability Operator installs.

A hook can block; a wave cannot.

### A5 — Plugins are enabled through `spec.config.raw`, never `spec.plugins`
Both `diagnostics-otel` and `diagnostics-prometheus` are enabled under
`spec.config.raw.plugins.entries`.

**Why:** `spec.plugins` is not an *enable*, it is an npm **install**, and the
operator appends the image tag as the package version when the entry has no
explicit one (`claw_plugins.go`: `if imageVersion != "" && pkgVersion == ""`).
With a custom image tag that produced
`diagnostics-otel@2026.6.35-mlflow-preview7`, "Package not found on npm", and
`init-plugins` took all three seats of a working cluster to
`Init:CrashLoopBackOff`.

A fully-qualified, explicitly-versioned entry does install correctly — but it
re-runs the npm fetch on **every pod start**, measured holding a seat at
`Init:4/5` for 4.5 minutes per restart, and makes seat startup depend on
reaching npm. Hence A6.

### A6 — Plugins the demo needs are bundled in the image
`quay.io/bluesman/openclaw:2026.6.35-mlflow-preview8` = preview7 plus
`@openclaw/diagnostics-prometheus@2026.6.35` laid out as a stock extension.

**Why:** the chart has always shipped a `ServiceMonitor` scraping
`/api/diagnostics/prometheus`, and that path returned **404** on every seat
because the plugin serving it was not in the image. Bundling makes it a plain
`config.raw` enable like otel, with no boot-time network dependency.

The npm tarball cannot be dropped in as-is: it declares
`"extensions": ["./index.ts"]` with `"runtimeExtensions": ["./dist/index.js"]`,
pointing at TypeScript that is not shipped, and the plugin is simply not
discovered. Flatten to the stock layout (`api.js`, `index.js`,
`openclaw.plugin.json`, `package.json`) with `"extensions": ["./index.js"]`.

Build **FROM** the previous tag so the MLflow prompt-preview patch is inherited
rather than reapplied, and verify by pulling the pushed image fresh — the
house rule is *run the image, don't trust the tag*.

**Verified end to end on cluster-ssgm2**, all five seats: runtime log reports
`9 plugins: … diagnostics-prometheus …`, the endpoint went 404 → 401 (401 is
the correct answer to an unauthenticated curl; the ServiceMonitor carries a
Bearer token from `instance-gateway-token`), user-workload monitoring selects
the ServiceMonitor, and Thanos holds **82 series / 15 metric names** per seat,
scraped fresh within 30s.

Two things that look like faults and are not. **An idle seat exports exactly
one metric family** — instruments register lazily on the first diagnostics
event, so a seat that has not served a turn since its restart serves only
`openclaw_telemetry_exporter_total`. Measured 1 → 13 families across a single
agent turn. And `diagnostics.otel.metrics: false` **does not disable this
plugin**: it builds its own histograms from the diagnostics event bus rather
than the OTel SDK, so it needs `diagnostics.enabled`, not `otel.metrics`. That
flag must stay `false` — the MLflow collector is rendered with a traces
pipeline only, and enabling it would 404 on `/v1/metrics` every interval.

### A7 — A hook that cannot tell "forbidden" from "absent" must fail
Hooks check stderr for `forbidden` before concluding a dependency is missing,
and exit non-zero when it is a permissions problem.

**Why:** `broker-refresh` gated on `oc get deployment <broker>` without RBAC for
deployments. The call was Forbidden, `if ! oc get` read that as "no broker
here", and it took the benign path and exited 0. Five tenants never registered,
behind five green Applications, while the broker served an empty pool. The
benign path is legitimate — a tenant does work without a broker — which is
exactly why it must not also absorb permission errors.

### A8 — Hook evidence outlives the hook
`ttlSecondsAfterFinished: 86400`, not the default hour.

**Why:** the Jobs deleted themselves before anyone could read why registration
had failed, leaving only a green Application. Diagnosing A7 required
re-triggering a sync purely to recreate a log that had already existed.

### A9 — A forwarded value must be changed everywhere it is pinned
`storage.className` and `images.openclaw` each exist in `cluster/values.yaml`,
`tenant/values.yaml` and `components/seat/values.yaml`.

**Why:** the component default only applies when nothing forwards over it, and
both of these are forwarded. Changing only `components/seat/values.yaml` moved
the image to preview8 and nothing happened — seats stayed on preview7 and the
runtime reported `plugin not installed` while the config said `enabled`. The
same mistake had already been made once with `storage.className`, where an
empty forwarded value arrives as `storage: {}` and Helm falls back to the
component default.

Grep for every copy before assuming a default is live.

### A10 — One central gateway with a workspace per tenant, not a gateway per user
`components/openshell` installs one gateway in `openshell`; every tenant gets a
workspace on it, and every tenant's sandbox pods land in `openshell`.

**Why:** the Console is one-dashboard-to-one-gateway by design. Its ADR 0001
says so, `backend/cmd/server/main.go` takes a single `-gateway-url`, and there
is no gateway picker in the UI. "Every user's gateway on one dashboard" is not
expressible. The workspace is OpenShell's own tenancy primitive and four list
RPCs accept an all-workspaces scope for platform admins, which is what makes
one central page possible at all.

The cost was written here as unavoidable, and **that part was wrong.** Corrected
below; the one-gateway decision above still stands.

**Amendment — sandbox placement is configurable, in three ways.** The driver key
is `workspace_mode` under `[openshell.drivers.kubernetes]`, not a
`sandboxNamespace` scalar, and upstream documents three values:

| value | placement |
|---|---|
| `shared` (default) | every workspace's sandboxes in one operator-owned namespace |
| `managed` | one namespace per workspace, `openshell-{gateway_id}-{workspace}`, created by the driver |
| `operator` | each workspace maps to a **pre-provisioned** namespace on an allowlist |

This cluster runs the default. Measured in the live gateway's `gateway.toml`:
`workspace_mode = "shared"` and `namespace = "openshell"`, which is why every
sandbox pod lands there and why the paragraph above read as a hard limit.

**`operator` is the mode this repo wants**, because it maps a workspace onto a
namespace that already exists — the tenant's own. Two allowlist keys select it,
and at least one must be set: `operator_namespace_label` (a `key=value`
selector, e.g. `openshell.ai/workspace=true`) and `operator_namespace_file` (a
JSON/YAML path, hot-reloaded). The tenant namespaces already carry
`demo.redhat.com/application=openclaw-on-openshift`, so the selector has
something to match without inventing a label.

That would recover everything the old paragraph gave up: the seat's
`ResourceQuota` would cover its own claw again, the tenant's NetworkPolicies
would apply to it, and the per-seat reservation arithmetic in A20 would be
bounded per namespace instead of pooling 250 seats into one. It also makes the
MCP services same-namespace again, though A15's FQDN rule should stay as it is.

**Not done, and not a small change.** `workspace_mode` is gateway-level, so it
moves all 16 tenants at once, and upstream is explicit that the driver does
**not** migrate existing sandboxes: they have to be deleted first. It also
needs the CNI to enforce ingress and egress `NetworkPolicy` in every sandbox
namespace (OVN-Kubernetes does) and cluster-scoped RBAC, which the chart
already has through its `ClusterRoleBinding` in `managed` and `operator` modes.
One more constraint falls out of it: in `operator` mode the workspace name has
to equal the namespace, and `openshellTenant.workspace` hashes any namespace
over 19 characters, so a longer tenant namespace would stop resolving. RHDP's
`user-xxxxx-claws` is 16, so the standard naming fits and a longer one must not
be introduced without changing that helper.

The three modes are upstream documentation, not yet measured here. `shared` is
the only one this cluster has run.

### A11 — The gateway is unauthenticated, and a NetworkPolicy stands in for auth
`server.auth.allowUnauthenticatedUsers: true`, no Route, and a NetworkPolicy
admitting only this namespace and namespaces labelled
`demo.redhat.com/application: openclaw-on-openshift`.

**Why:** `openshell gateway login` is a browser device flow. No Argo hook can
complete it, so an OIDC-enforcing gateway cannot be provisioned by GitOps —
the tenant hook would have nothing to authenticate with. The reference demo
made the same choice for the same reason. The absence of a Route is therefore
a load-bearing part of the design, not an omission, and `verify-openshell.sh`
asserts it.

**Amended, and the amendment matters more than it reads.** Two things were
measured after this was first written. First, "no Route" is load-bearing to a
degree this entry understated: the gateway serves its full gRPC admin API on
*every* hostname it answers, so Host-based routing does not isolate it. With
zero credentials, `GetCurrentUser` returns `unauthenticated-local-dev` holding
both `openshell-user` and `openshell-admin` with scope `openshell:all`, and
`ListWorkspaces` returns every tenant on the cluster. One Route to that Service
is cluster-wide sandbox admin on the internet, which is why A17 reaches the
sandbox through a proxy that cannot speak gRPC rather than by publishing the
gateway. Second, the claim that an authenticated gateway *cannot* be
provisioned is too strong: the CLI carries `OPENSHELL_OIDC_CLIENT_SECRET`,
`OPENSHELL_NO_BROWSER` and an OAuth2 `client_credentials` grant, none of which
need a browser. The device flow is what the *interactive* login does, not the
only thing available. Turning that into a provisioned, non-interactive
credential is real work and nobody has done it — but it is work, not an
impossibility, and this entry should not be read as closing the question.

### A12 — The Console runs `AUTH_DISABLED` behind `oauth-proxy`, not its own chart
`components/openshell-console` is hand-rolled: the published image with
`AUTH_DISABLED=true` bound to `127.0.0.1`, behind an OpenShift `oauth-proxy`
sidecar, with only the proxy's port on the Service.

**Why:** the upstream chart cannot render without OIDC — its deployment
template hardcodes `AUTH_DISABLED "false"` and its `_helpers.tpl` fails without
an issuer and a `console-oidc` Secret. Using it would mean standing up a second
IdP for a demo whose viewers already have OpenShift accounts.

What this trades away is per-user identity *inside* the dashboard: everyone who
passes `oauth-proxy` is a platform admin there, so the per-workspace separation
the page shows is data, not enforcement. Fine for a demo of cluster admins; not
fine for a shared environment.

Because the dashboard itself does no authorization, **the SAR is the entire
access control**, so it is verified rather than assumed. `--openshift-sar`
demands `get services` in `openshell`, and measured on cluster-dm7hf:

    admin                                      yes
    a generic system:authenticated user        no
    user-7g4zg / user-bhtwz / user-kpshd       no

So the demo's own tenant users cannot open the Console or reach another
tenant's sandboxes through it. Re-check this with
`oc auth can-i get services -n openshell --as=<user>` on any cluster where the
tenant users are granted more than the default, because that gate is the only
thing standing between an authenticated account and every workspace.

There is deliberately no `--skip-auth-regex`: see the note in
`components/openshell-console/templates/deployment.yaml` for what it exempted
(the SPA shell) and what it did not (any endpoint that exists).

### A13 — A chart rendered from git must pin its image tag explicitly
The gateway Application sets `global.image.tag` from
`components.openshell.gatewayRevision`.

**Why:** the chart in the git tree carries `appVersion: "0.0.0"` — upstream
stamps the real value when it packages a release. Every OpenShell image tag
defaults to the appVersion, so rendering from git gives
`ghcr.io/nvidia/openshell/gateway:0.0.0` and
`reading manifest 0.0.0 ...: manifest unknown`. Measured on cluster-dm7hf
2026-12-02.

`global.image.tag` covers gateway, `sandboxRuntime` and `supervisor` together,
and the last two matter more than the first: they are pulled when a *sandbox*
is created, so leaving them at `0.0.0` yields a healthy gateway whose every
sandbox fails to start. Deriving the tag from the revision keeps the chart and
the images from drifting apart.

### A14 — `valuesObject` cannot carry a null, and this chart needs two
The gateway Application passes a raw `values:` string, like the mlflow one.

**Why:** A9's sibling. Argo's `valuesObject` round-trips through JSON and drops
nulls. The gateway chart defaults to `podSecurityContext.fsGroup: 1000` and
`securityContext.runAsUser: 1000`, both of which `restricted-v2` rejects, and
nulling them in `valuesObject` renders a manifest with the nulls stripped — the
defaults come back and the StatefulSet sits at `ProgressDeadlineExceeded`
behind a green Application. In a values file Helm's coalesce deletes a null key,
and a raw string is passed through as `-f`.

Nulling `runAsUser` alone keeps the rest of the chart's `securityContext`
(`runAsNonRoot`, dropped capabilities, seccompProfile), because coalesce merges
the maps rather than replacing them.

### A15 — The sandbox policy and the agent config must name one host, enforced at render
`components/openshell-tenant` derives both from one helper and `fail`s the
render if an explicitly set `maas.apiBase` names a different host.

**Why:** the policy allowlists the host; the config is what OpenClaw dials. If
they differ, every symptom points away from the cause — the sandbox reaches
Ready, the policy looks right, the config looks right, and every turn dies
inside the supervisor at `connect()` with no mention of a model. Render time is
the only place this can still be made loud.

### A16 — The gateway's credential key-encryption key is ours, minted once, never rotated
`server.credentialStorage.existingSecret` points the gateway chart at
`openshell-credential-kek`, minted by a create-if-absent hook in
`components/openshell` whose Role grants `get` and `create` and not `update`.

**Why:** the chart generates this Secret itself and keeps it stable across
upgrades with `lookup "v1" "Secret" ...`. Argo renders Helm client-side, where
`lookup` always returns empty, so the reuse branch never executes and
`randBytes 32` writes a new key on every sync. Three local `helm template` runs
of the upstream chart produced three different keys and three different
`sha256` key IDs, which is the whole bug in one command.

Nothing about the failure points at the key. The Secret applies, the
Application reports Synced and Healthy, and the gateway pod rolls and goes
Ready. What breaks is the credential store on the gateway's PVC
(`sqlite:/var/openshell/openshell.db`): each envelope records
`key_encryption_key_id = sha256(key)` and `decrypt_envelope` compares that ID
before attempting anything, so a changed key makes every stored credential
permanently unreadable. The error surfaces in a different component, later —
`sandbox start` failing with *"default credential storage object was encrypted
with a different key-encryption key"*, in the CLI and in the Console. Measured
on cluster-dm7hf 2026-12-03: four sandboxes that had been Ready for five hours
were unstartable after the gateway pod rolled at 22:36.

The chart's own `_helpers.tpl` calls `existingSecret` the path "for GitOps /
helm-template workflows", so this is upstream's intended answer rather than a
workaround.

**The cost, stated plainly:** there is no re-key path. The comparison is an
equality check on the key ID, not a decrypt with a fallback, so a lost or
changed key is unrecoverable and recovery means discarding the stored
credentials and recreating every sandbox that owned one. This Secret is
therefore as un-rotatable as the JWT signing key in A11, and is protected the
same way — by RBAC that cannot update it, not by a script that chooses not to.

### A17 — A sandboxed claw is published through a Host-rewriting proxy, never by a Route to the gateway
`components/openshell-tenant/templates/console.yaml`: an edge Route in the
tenant's namespace to a one-container nginx that rewrites `Host` to the
hostname the gateway minted for the sandbox's exposed service, and proxies
nothing else.

**Why a proxy at all:** the OpenShell runtime device-binds every listener to
loopback. A server asking for `0.0.0.0:18789` appears in the pod netns as
`0.0.0.0%lo:18789`, so the ingress router cannot reach it even with a
NetworkPolicy allowing the node CIDR. `Route → Service → pod`, which is how
the claw-operator publishes a claw, is therefore impossible for a sandbox —
not discouraged, impossible. The supervisor boundary is the only way in, and
the gateway's Host-based HTTP proxy is the only published path to it. But that
proxy answers only on `<workspace>--<sandbox>--<service>.openshell.localhost:8080`,
which no browser can send to a public HTTPS URL. Rewriting one header is the
whole job.

**Why this is safe when a Route to the gateway would not be:** four
independent reasons, and the second is the one that does the work. The Route
targets the proxy, so the router never reaches the gateway and A11's
NetworkPolicy is untouched. nginx proxies HTTP/1.1 upstream, which
structurally cannot carry gRPC — a protocol property, not a configuration
one, so the unauthenticated admin API is unreachable rather than merely
unexposed. There is an explicit `403` on `/openshell.v1.*` as belt and braces.
And the proxy pins exactly one `Host`, so one sandbox service is reachable
through it and no other. Measured end to end through the public Route: the
Console loads, and `POST /openshell.v1.OpenShell/ListWorkspaces` returns 403
with zero workspace names in the body.

**Where it lives, and that is not cosmetic:** the tenant namespace, not
`openshell`. The tenant AppProject permits only the tenant namespace pattern
and the Argo namespace, so an Application writing into `openshell` is rejected
with "not permitted in project". Keeping it here also means the tenant's own
ResourceQuota applies to it and Argo prunes it with the rest of the tenant. It
can still reach the gateway because tenant namespaces carry
`demo.redhat.com/application: openclaw-on-openshift`, which is exactly what
A11's policy admits on 8080.

**The cost, stated plainly:** one more Deployment per seat, and a header
rewrite is a thing a reader has to understand before the request path makes
sense. A single shared proxy routing by `Host` would remove the per-seat pod;
per-seat was chosen so a mistake lands on one attendee.

### A18 — The sandboxed claw needs no NetworkPolicy to reach the collector, and must not have one
`components/openshell-tenant` ships an MLflow rule in the sandbox *policy* and
no Kubernetes NetworkPolicy, which is the opposite of
`components/seat/templates/tracing-egress.yaml`.

**Why:** a sandbox workload pod has no direct egress at all.
`openshell-sandbox-workloads` declares `policyTypes: [Ingress, Egress]` and
then lists no egress rules, which denies egress outright; the per-pair
`os-control-<uuid>` policy adds exactly one exception, port 5500 to its own
supervisor. Every outbound connection the agent makes is therefore made *by*
the supervisor, and `openshell-sandbox-supervisors` carries `egress: [{}]` —
unrestricted. So the network path to the collector already exists, and the
only thing that ever blocked it was the supervisor's L7 policy. The seat needs
its NetworkPolicy because the operator's claw is an ordinary pod with its own
egress; a sandbox is not.

**Why "must not" rather than "need not":** adding the equivalent here would
select pods whose egress is already fully mediated. It would change nothing,
and it would read to the next person as the thing that makes tracing work —
sending them to the wrong layer the next time a span goes missing. The honest
check for this is a counter on the collector
(`otelcol_receiver_accepted_spans`), never the absence of errors, because a
missing egress rule is silent at every other layer: the model answers happily
and the spans simply never arrive.

### A19 — One claw per seat, and the policy contrast moved from two sandboxes to two seats
`components/openshell-tenant` provisions a single sandbox named `claw`, and
`seat.sandboxed` turns off the claw-operator path for that seat.

**Why:** the earlier shape gave every tenant two sandboxes, `openclaw-open`
and `openclaw-secured`, identical but for their egress policy. That showed the
contrast inside one tenant, but it also meant the sandboxes sat *beside* the
claw the attendee actually used, which was unsandboxed — so the demo's claim
and the demo's substance were different things, and nobody ever chatted with
the sandboxed pair. Making the attendee's own claw the sandboxed one fixes
that; keeping both would have given one attendee three claws.

The contrast did not go away, it moved up a level: seats render different
policies, so two attendees side by side carry it. That is also the truer
story — Developers and Credit are different people, not one person with two
claws — and the layer-7 beat is unchanged, because it lives in the policy
files, which are untouched.

**The cost, stated plainly:** a single-seat demo can no longer show both
postures without a second seat, and the `openclaw-open` / `openclaw-secured`
names that appear in older runbooks are gone. `seat.sandboxed` is a cutover
tool and not a supported two-path configuration: when the default flips, the
flag and the operator path go together.

### A20 — A sandbox's CPU and memory are a reservation, so they are sized as one
`openshell.sandboxCpu` is `1` and `openshell.sandboxMemory` is `1536Mi`, and
both are passed to `sandbox create --cpu/--memory`.

**Why these are not just limits.** `sandbox create --help` calls `--cpu` a "CPU
limit", and that is incomplete. Read back off the Sandbox CR the command
produces, the agent container carries `requests{cpu,memory}` equal to
`limits{cpu,memory}`. One flag sets both, and there is no flag that sets them
apart.

That settles a question this repo previously had open in the other direction.
A sandbox used to get no resources at all — requests and limits both unset on
all four live sandboxes — which is why they all piled onto one control-plane
node while both workers sat idle. These two flags fix that completely, and the
`LimitRange` on the platform namespace that was written down as the follow-up
for requests is **not needed** and should not be added for that reason.

**What it costs.** The claw-operator's Deployment reserves little and allows a
lot: requests 100m / 768Mi against limits 2 / 4Gi. That shape cannot be
expressed here, so one number has to be both a reservation small enough to
repeat per seat and a ceiling large enough to be safe. `--cpu 2` failed the
first half outright: the pod never scheduled on cluster-z5spv, with "0/5 nodes
are available: 2 Insufficient memory, 5 Insufficient cpu", because the nodes
were already 84-96% requested. A claw serving its Console measures 6m CPU and
374Mi, so `1` is roughly 160x observed use and still 10x what the operator
reserved, and `1536Mi` is about 4x observed and 2x the operator's reservation.

**The consequence to accept deliberately,** because it compounds with A10's
single namespace: a reservation per seat is a reservation times the number of
seats. At 250 seats this is 250 cores and ~375Gi requested in one namespace,
for processes that each use a few milli-cores. The number can be lowered, but
only against measured node headroom, and lowering CPU trades startup time —
the image loads 70 extensions — for density. The pod is **Burstable** rather
than Guaranteed in any case, because the two init containers carry no
resources and the CLI offers no way to reach them.
