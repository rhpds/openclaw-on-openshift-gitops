# OpenClaw on OpenShift — GitOps (tenant model)

Two Argo app-of-apps for the **tenant** strategy: one shared cluster,
one namespace per order.

| chart | deployed by | what it owns |
| --- | --- | --- |
| `cluster/` | `agd_v2/claws-on-openshift-cluster` | the shared platform — RHOAI, ODF/MCG, MaaS-over-MaaS, the claw operator, observability, the MLflow trace collector, the MCP catalog, the session broker, the OpenShell gateway and the central OpenShell Console |
| `tenant/` | `agd_v2/claws-on-openshift-tenant` | ONE seat — the Claw, its MCP servers, its MaaS key, its audience Route, in-pod setup and its OpenShell workspace with two sandboxes |

`components/` is shared by both and sits at the repo root, which is why
Applications reference `components/<name>` and not a path under
`cluster/` or `tenant/`.

## How a sandboxed seat runs

With `seat.sandboxed: true`, the seat's claw is an OpenShell sandbox rather
than a claw-operator Deployment. That spreads one seat across three
namespaces, and knowing which is which is the difference between debugging
the right layer and the wrong one.

```
                        ns openshell  (platform, one of each)
                     ┌──────────────────────────────────────────┐
  platform admin ───►│  openshell dashboard ──► openshell gw    │
                     └──────────────────────────────────────────┘
                                             │  creates + supervises
                                             ▼
                     ns openshell-openshell-user-1-claws   (driver-owned)
                     ┌──────────────────────────────────────────┐
                     │   claw (sandboxed)   os-supervisor       │
                     └──────────────────────────────────────────┘
                              ▲                    │ every egress, L7 policy
   user 1 ──► route ──► nginx │                    ▼
                     ns user-1-claws  (the seat)
                     ┌──────────────────────────────────────────┐
                     │  route + nginx   fantaco mcps            │
                     │  fantaco services   postgres             │
                     └──────────────────────────────────────────┘

   user 2 gets the same three, with its own driver-owned namespace.
```

**The seat namespace** keeps everything it always had: the MCP servers, the
FantaCo services, postgres, the quota, and the seat's Route. This is where an
attendee's URL terminates.

**The driver-owned namespace** holds only the claw pod, its supervisor and the
workspace PVC. The gateway's Kubernetes driver creates it from the workspace
name as `openshell-<gateway_id>-<workspace>` (`workspace_mode = managed`) and
owns its whole lifecycle, including the ServiceAccount, the RBAC and the
NetworkPolicies. Nothing in this repo pre-creates it, so do not expect to find
it in a chart, and do not delete it by hand while the workspace still exists.

**The platform namespace** holds exactly one gateway and one Console for the
cluster. The Console takes a single `-gateway-url` and has no gateway picker,
which is why there is one central gateway with a workspace per tenant instead
of a gateway per tenant. Namespace placement is invisible to the Console: it
reads the gateway's API, not the Kubernetes API, and its only cluster
permission is `system:auth-delegator` for oauth-proxy.

Three consequences that cost real debugging time:

- **The Route cannot point at the sandbox.** The runtime device-binds every
  listener to loopback, so `Route -> Service -> pod` never reaches it. The path
  is `Route -> nginx (rewrites Host) -> gateway:8080 -> supervisor:5500 ->
  sandbox loopback:18789`, and nginx speaks HTTP/1.1 only, so the gateway's
  gRPC admin API is unreachable through it by protocol.
- **A shell inside the sandbox pod is not inside the sandbox.** `oc exec` lands
  outside the confined network namespace, where `/etc/resolv.conf` points at a
  stub resolver that is not listening. Every host fails there with
  `getaddrinfo EAI_AGAIN`, including hosts the policy allows, so no network
  test run that way means anything. Read the supervisor's OCSF log instead: it
  records every NET:OPEN and HTTP decision with the policy that made it.
- **Deleting the claw pod does not restart it.** The controller latches
  `operatingMode: Suspended` with reason `PodTerminated`, and patching it back
  to `Running` does not recover it. Delete the sandbox and let the provisioning
  hook recreate it.

## This is not the only way the demo is deployed

The **all-in-one cluster** variant — one cluster, N seats, ordered as
Field Sourced Content — lives in the demo repo
(`blues-man/fantaco-redhat-summit-2026`, `clawoperator-openclaw/gitops`)
and is deliberately NOT mirrored here. The two differ in more than
packaging: there, seats are a fleet created by an ApplicationSet and the
platform knows how many there are; here, tenants arrive one order at a
time and the cluster chart knows nothing about them.

Consequences worth knowing before copying anything between them:

- **Per-namespace resources belong to the tenant.** The seat RoleBinding
  and the collector egress NetworkPolicy are rendered by the seat chart,
  not looped over a seat count by the platform.
- **Cluster-scoped names carry the tenant namespace.** One Application
  per tenant means a fixed ClusterRoleBinding name would have each
  tenant replace the previous one's subject and silently strip its
  permissions.
- **The namespace and quota are not ours.** `ocp4_workload_tenant_namespace`
  creates both; the seat chart adopts the namespace to label it
  (`Prune=false`) and leaves the quota alone.

## Vendored content

`components/openshell-tenant/files/claw_skills/`,
`components/openshell-tenant/files/workspace-templates/`, `helm/` and `broker-pg/` are
copied from the demo repo so this repo is self-contained — the skills
injection hook fetches them from *this* repo at the Application's own
revision. They have to be re-synced by hand when the demo repo changes.

`images/openclaw-sandbox/Containerfile` is not vendored — it is the recipe
for the sandbox image the OpenShell add-on runs, kept here so the pinned
digest in `components/openshell-tenant/values.yaml` can be rebuilt. See
`components/openshell/README.md`.

## Working on this

| file | what it holds |
| --- | --- |
| `AGENTS.md` | orientation for any agent or human — gotchas, platform assumptions, what to verify. **Start here.** |
| `ADR.md` | settled architecture decisions, with the evidence for each |
| `HANDOFF.md` | how to contribute, how to verify a cluster, what is still open |
| `CLAUDE.md` | Claude Code wiring only; the substance lives in the three above |
| `HANDOFF-*.md` | in-flight findings, one per topic, deleted once settled |

`main` is live: both AgnosticV catalog items bootstrap `repo_revision: main`,
so a push changes the next cluster order.
