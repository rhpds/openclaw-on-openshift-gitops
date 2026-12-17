# AGENTS.md

Orientation for any coding agent working in this repo — Claude Code, opencode,
Codex, Cursor, or a human with a terminal. Harness-neutral by design, because
the same work is driven from more than one.

Read this before changing anything. Then read `ADR.md` for the decisions that
are already settled, and `HANDOFF.md` for how to leave work for the next person.

## What this repo is

Two Argo app-of-apps for the **tenant** strategy of the OpenClaw demo: one
shared cluster, one namespace per order. `README.md` has the chart layout.

It is **not** the only deployment of this demo. There are **three**, and they
drift silently:

| | where | model |
| --- | --- | --- |
| scripts fleet | `blues-man/fantaco-redhat-summit-2026`, `clawoperator-openclaw/*.sh` | one cluster, N seats, imperative |
| all-in-one GitOps | same repo, branch `feat/gitops-openclaw-demo`, `clawoperator-openclaw/gitops` | one cluster, N seats, Argo |
| tenant GitOps | **this repo**, `main` | one namespace per RHDP order |

They are deliberately not mirrored — the scripts often solve a problem
differently, and event-day tooling (audience reset, skill contest) has no
meaning in the tenant model. But **anything attendee-visible must match in all
three**, or the same bug gets diagnosed three times. Names agreed across them:
the `maas-api-key` Secret, the `maas` Claw credential, the preview8 image.

### Direction (30 Nov 2026)

The target shape is **one big all-in-one cluster, nodes scaled to user count**,
which is what `feat/gitops-openclaw-demo` builds. The tenant-per-order model is
expected to be retired once an AgnosticV item exists that scales nodes by user
count. Until then all three are maintained.

Multi-cluster was evaluated and rejected: `update-broker-ocp.sh` genuinely
supports it (`clusters.csv`, routes merged into one hub broker), but it needs a
workstation holding a logged-in kubeconfig per cluster and a re-run after every
seat change. Argo cannot do that step, so it is not something to hand a
presenter. Note this repo's `broker-refresh` is an in-cluster PostSync hook
using `oc get route -A` — it can only ever see its own cluster.

Sizing, measured on cluster-h6fnn with 10 tenants: **12 pods per seat**, 0.59
CPU and 2.73 GiB requests, on a ~396-pod platform baseline. **Pods bind before
CPU or memory** — `nodes = ceil((396 + 12 * users) / (250 * 0.85))`, so ~7.5
nodes of 16c/62Gi at 100 users. The cheapest lever is raising kubelet `maxPods`
above the 250 default, not adding nodes.

## Where the truth lives

| Thing | Where |
| --- | --- |
| What gets deployed | this repo, branch `main` — **both** AgnosticV catalog items bootstrap `repo_revision: main`, so a push changes the next order immediately |
| Who orders it | `agd_v2/claws-on-openshift-cluster` and `…-tenant` in the AgnosticV repo |
| Settled decisions | `ADR.md` here |
| In-flight findings | `HANDOFF-*.md` here |
| Cluster reality | the cluster. Not this file, not a handoff, not an agent's memory. |

**There is no pinned release.** `main` is live. Anything you push is what the
next cluster order runs, before anyone has reviewed it.

## The one thing to internalise

**A green Argo Application is not evidence that anything happened.**

This has bitten on five separate occasions in this repo, every one of them a
component reporting `Synced/Healthy` while the thing it exists to do had not
happened:

- a Tekton `Pipeline` reported Synced while `oc get pipeline` returned nothing
- the session broker served an empty pool behind five green tenant Applications
- seats exported no traces with the exporter "enabled"
- a `ServiceMonitor` scraped a path that returned 404 on every seat
- a registration hook announced success after doing nothing

The common cause is hooks that `exit 0` on conditions they cannot actually
distinguish — most often *permission denied* read as *not present*.

**So: verify the object, not the Application.** `./verify.sh` (if present) or
the checks in `HANDOFF.md`. When you write a hook, make the failure loud.

## Gotchas that have cost real hours

- `oc get <resource> NAME -A` is rejected outright: *"a resource cannot be
  retrieved by name across all namespaces"*. Use
  `-A --field-selector metadata.name=NAME`.
- On RHOAI, unqualified `oc get pipeline` resolves to **Kubeflow's** CRD, not
  Tekton's, and returns an empty list with exit 0. Always
  `oc get pipelines.tekton.dev`.
- `oc api-resources | grep -q X` makes `oc` die of SIGPIPE on the match; under
  `set -o pipefail` a success is reported as a failure. Ask for the CRD by name.
- Argo owns the objects it renders. Patching a `Claw` CR directly gets reverted
  on the next reconcile — change the chart and sync the Application.
- A sync parked on a resource's health holds the manifests it rendered when it
  *started*. If that resource can never become healthy, pushing a fix changes
  nothing until you terminate the operation.
- Forwarded values exist in **more than one place**. `storage.className` and
  `images.openclaw` each live in `cluster/`, `tenant/` and `components/seat/`.
  Changing one is a silent no-op. Grep for all of them.

OpenShell add-on, all measured on cluster-dm7hf 2026-12-02:

- A Helm chart rendered **from a git tag** can carry a placeholder
  `appVersion`. OpenShell's is `0.0.0` in the tree, so every image tag defaults
  to `0.0.0` and nothing pulls. Set `global.image.tag`. It covers the gateway,
  the sandbox runtime and the supervisor — and the last two only bite when a
  *sandbox* is created, so the gateway looks fine.
- `OPENSHELL_GATEWAY` is a registered gateway's **name**, not a URL. Setting it
  to the endpoint makes every command fail with
  `Unknown gateway 'http://...'` *immediately after* `gateway add` reported
  success, which reads like the registration never happened.
- The `oauth-proxy` imagestream in `openshift` has **only the tag `v4.4`**;
  there is no `latest`. `:latest` fails with `manifest unknown`, which looks
  like a registry problem. Check with
  `oc get imagestream oauth-proxy -n openshift -o jsonpath='{.spec.tags[*].name}'`.
- `oauth-proxy` wants a cookie secret of exactly 16, 24 or 32 bytes when
  `pass_access_token` is on. `head -c 32 | base64` is **44** characters and the
  proxy refuses to start; `head -c 24 | base64` is exactly 32.
- A **host-networked router** (the default on bare metal, so on every RHDP
  order) sends from the node, so its traffic is attributed to
  `openshift-host-network`, not `openshift-ingress`. A NetworkPolicy naming
  `openshift-ingress` by `kubernetes.io/metadata.name` drops it and the Route
  answers **503 with a 2/2 pod and correct Endpoints**. Select on
  `policy-group.network.openshift.io/ingress`, which labels both namespaces.
- **A by-tag manifest read does not give you a pinnable digest.** Quay answers
  by-tag with a deprecated schema-1 rendering even when `Accept` asks only for
  v2/OCI, and that rendering's `docker-content-digest` is a different object:
  pinning it gives `manifest unknown` while the tag pulls fine. Take the digest
  from `/api/v1/repository/.../tag/` and re-fetch it **by digest**, checking the
  content-type is oci/v2.
- A StatefulSet pod stuck in `ImagePullBackOff` is **not** replaced by
  `oc rollout restart` — it never became Ready, so the controller waits. Delete
  the pod.
- `openshell sandbox create` takes `--label`, not `--labels`.
- A hook that needs to tell *forbidden* from *absent* does **not** need `list`.
  A `get` of the named object already distinguishes them (Forbidden vs
  NotFound), and withholding `list` is what makes a create-if-absent hook unable
  to rotate a live secret by construction.
- **An optional value interpolated into a string is a bug waiting for an empty
  default.** `host: "openshell-console.{{ .Values.deployer.domain }}"` renders
  `openshell-console.` when the domain is unset -- not a valid hostname, but
  not empty either, so a `{{ with }}` downstream treats it as authoritative and
  the Route never serves. `openclaw.maasGatewayHost` guards exactly this with
  `else if .Values.deployer.domain`; follow it. Note `cluster.appsDomain` is the
  TENANT chart's key, not the cluster chart's -- the cluster chart uses
  `deployer.domain`.
- **A chart that renders with a required value missing is worse than one that
  fails.** `components/openshell-tenant` without `tenant.namespace` exited 0 and
  produced `mcp-customer-service..svc.cluster.local` in both the policy
  allowlist and the agent config, an empty `metadata.namespace`, and an empty
  workspace name. Everything applies, the Application goes green, and the agent
  has no MCP it can reach. Use `required`, and test the component rendered on
  its own -- the parent chart always forwards the value, so the parent never
  shows you this.
- **`oauth-proxy --skip-auth-regex` is unanchored.** `^/healthz` exempts every
  path *starting* with `/healthz`. On this console that exempted nothing real:
  it has no health endpoint and serves the SPA shell for any unmatched path, so
  `/healthz` and `/healthzzz` returned the same 743 bytes. The probes are
  `exec`, so no exemption is needed at all. Traversal was tested and does not
  bypass (`/healthz/../v1/workspaces` -> 302 to OAuth).
- **Verify a GitOps change through the GitOps path.** Rendering locally and
  `oc apply`-ing it passes values on the command line that the Application does
  not forward, which hides exactly the bugs above. Render from the *pushed*
  branch with the Application's own `valuesObject`, then compare field-by-field
  against the live object -- every field the chart sets must equal the live
  value, with the server's defaults ignored.
- **The `tenants` AppProject whitelists one repo**, so a tenant Application
  pointed at a FORK sits at `Unknown/Unknown` with no operation at all and the
  only clue is a status condition: `InvalidSpecError: application repo ... is
  not permitted in project 'tenants'`. The platform Applications live in
  `default` (`sourceRepos: *`) and sync from a fork happily, so three apps go
  green and the fourth silently does nothing. Check
  `oc get appproject tenants -n openshift-gitops -o jsonpath='{.spec.sourceRepos}'`
  before concluding the chart is at fault.
- **A DENY assertion passes when the thing under test is simply gone.** The
  egress checks classify curl exit 000 as "the supervisor refused the
  connection", but a dead sandbox, a failed exec and an unreachable gateway all
  exit 000 too. Measured on cluster-dm7hf when a control-plane node went
  NotReady and every sandbox pod was at ContainerStatusUnknown:
  `verify-openshell.sh` reported **PASS** for all three deny-by-default
  assertions -- "api.github.com refused", "pastebin refused" twice -- while
  nothing was running at all. This is the forbidden-versus-absent confusion
  from the top of this file, in the checker rather than in a hook, and it fails
  in the dangerous direction: a dead cluster looks like a well-enforced policy.
  Every refusal is now gated on a POSITIVE CONTROL in the same sandbox (GitLab,
  which both postures allow) and reported as SKIP when the control fails. Do
  not add a deny-check without one.
- **A fix confined to a HOOK does not deploy.** Argo does not count hook
  resources as managed, so changing only the provision Job's script leaves the
  Application trivially `Synced` at the new revision: no sync operation runs,
  the PostSync hook never fires, and the fix sits in git looking shipped.
  Measured: a hook fix synced at the right commit while the sandboxes kept the
  old behaviour, and the Application reported Synced/Healthy/Succeeded
  throughout. The Job-name checksum does not save you -- a new Job name still
  only takes effect during a sync. Something MANAGED has to change, which is
  why both of this chart's ConfigMaps now carry
  `openshell.redhat.com/chart-version`: bump `Chart.yaml` when you touch the
  hook and the ConfigMaps go OutOfSync, which makes Argo sync, which runs the
  hook. Same reason `components/broker-refresh` carries an anchor ConfigMap.
  **This bit twice.** The second time was `components/openshell`: the
  credential-KEK hook landed with values that only the hook reads, the
  Application went `Synced` at the new commit with `status.operationState`
  still pointing at the PREVIOUS revision, and the Secret was never minted.
  Read `op.revision`, not `sync.revision` -- they disagree in exactly this case,
  and `sync.revision` is the one that looks reassuring. That chart now carries
  `openshell-addon-version`, a managed ConfigMap holding the chart version and
  the names of both un-rotatable Secrets.
- **`/sandbox` is mode 2775, and setgid on a directory is INHERITED.** So a
  directory openclaw creates with mode 700 lands as 2700, and openclaw refuses
  its own secret directory: `history failed: Private secret directory ... has
  insecure permissions 2700`. The TUI still starts and then repeats "session
  history not ready" forever, which reads like a gateway fault. `/sandbox`
  itself is root-owned and cannot be chmod'ed from inside, but inheritance is
  only from the immediate parent, so clearing setgid on `/sandbox/.openclaw` is
  enough for everything created under it.
- **A config the OPERATOR accepts is not automatically valid for the CLI.**
  `components/seat/templates/claw.yaml` sets `agents.defaults.memorySearch`,
  and the claw-operator is fine with it. The 2026.9.8 CLI rejects the entire
  file on that one key -- `agents.defaults: Unrecognized key: "memorySearch"`
  -- loads none of it, reports "No key settings detected", and refuses to
  start. Copying a working Claw config into a CLI-driven sandbox needs
  `openclaw config validate`, not an assumption. A two-agent roster also needs
  `agents.ownership: "explicit"`, `agents.list` is legacy (use keyed
  `agents.entries`), and `agents.defaults.systemAgent.agentId` is what gives
  heartbeats and `models list` an owner.
- **`openclaw --version` and `openclaw doctor` BOTH pass over a config the
  agent cannot load.** `--version` never reads it, and `doctor` reports gateway
  and channel health but not schema errors -- measured: with the broken config
  in place, grepping doctor's output for `unrecognized|ownership|roster`
  matched nothing. The only check that fails is `openclaw config validate`.
  A hook that verifies the file is present, non-empty and parseable JSON5 is
  verifying the wrong three things.
- **openclaw resolves its config as `$HOME/.openclaw/openclaw.json`, and HOME
  differs by entry path.** The Console's terminal starts with `HOME=/sandbox`;
  a plain `oc exec` lands with `HOME=/`, where `openclaw config file` prints
  `/.openclaw/openclaw.json` and every config check reports the file missing
  rather than checking the one that is there. Two hours of this session went
  into a "fix verified" that was validating a nonexistent file. Pass
  `env HOME=/sandbox` in any check, and set `--env HOME=/sandbox` on the
  sandbox so the two paths agree.
- **A create-if-absent secret hook must be proved across a RE-sync, not a first
  sync.** `hook: Sync` with `hook-delete-policy: BeforeHookCreation` re-runs the
  Job on every sync, so the question is what it does when the secret already
  exists. Measured here: `openshell-jwt-keys` and `openshell-console-cookie`
  kept the same creationTimestamp, resourceVersion and data hash across a full
  Argo sync, and the gateway and all four sandbox pods stayed up with 0
  restarts. The Role grants only `get` and `create` -- no `update` or `patch` --
  so rotation is impossible by RBAC rather than by the script being careful.

- **A chart that uses `lookup` to keep a generated secret stable has no such
  stability under Argo, and fails silently and LATE.** The gateway chart's
  `credential-storage-key-encryption-key-secret.yaml` mints
  `randBytes 32 | b64enc` and reuses the previous value only through
  `lookup "v1" "Secret" ...`. Argo renders Helm client-side, where `lookup`
  always returns empty, so the reuse branch is dead and every sync writes a NEW
  key. Nothing is red: the Secret applies, the Application goes green, the
  gateway pod rolls and reports Healthy. The store the gateway already wrote to
  its PVC is then undecryptable, because the envelope carries
  `key_encryption_key_id = sha256(key)` and the comparison is on that ID. The
  symptom arrives hours later, in a different component, as every
  `sandbox start` returning "default credential storage object was encrypted
  with a different key-encryption key" -- in the CLI and in the Console alike.
  Measured on cluster-dm7hf 2026-12-03: four sandboxes Ready for five hours,
  all unstartable after the gateway pod rolled at 22:36 on a sync that changed
  nothing anyone had asked for. Reproduce the cause without a cluster by
  running `helm template` on the upstream chart three times and diffing the
  Secret: three renders gave three different keys. The fix is the chart's own
  `server.credentialStorage.existingSecret`, which its `_helpers.tpl` labels the
  path "for GitOps / helm-template workflows", plus a create-if-absent hook that
  mints the value once. **Grep any vendored chart for `lookup` before trusting
  it to keep anything stable.**

- **Losing a key-encryption key is not recoverable, so treat the Secret holding
  one as un-rotatable.** There is no re-key path in the gateway: the envelope
  comparison is an equality check on the key ID, not a decrypt attempt with a
  fallback. Recovery means discarding the stored credentials and recreating
  every sandbox that owned one. That is why both key hooks grant `create` and
  not `update` -- the RBAC, not the script, is what makes a re-sync safe.

- **An OpenShell sandbox device-binds every listener to loopback, so a Service
  can never reach one.** A server asking for `0.0.0.0:18789` shows up in the pod
  netns as `0.0.0.0%lo:18789`. The container has a normal `eth0` and normal
  routes, so everything looks reachable and nothing is: `curl` from the router
  exits 7 even with a NetworkPolicy allowing the node CIDR. `Route -> Service ->
  pod`, the way the claw-operator publishes a claw, is **impossible** for a
  sandbox -- the supervisor boundary is the only door. See ADR A17.

- **A sandbox workload pod has NO direct network egress, so do not go looking
  for a NetworkPolicy to fix.** `openshell-sandbox-workloads` sets
  `policyTypes: [Ingress, Egress]` with no `egress:` key, which denies egress
  outright; the per-pair `os-control-<uuid>` policy allows exactly 5500 to its
  own supervisor. Every outbound connection is made by the SUPERVISOR, which
  has `egress: [{}]`. So a host the agent cannot reach is an L7 **policy** gap,
  not a NetworkPolicy gap, and the gateway's policy advisor is where the
  evidence is. See ADR A18.

- **The OpenClaw config schema is not a superset across versions -- it moves in
  both directions.** Measured by adding one key at a time to an otherwise-valid
  config in a live sandbox: 2026.6.35 rejects `agents.ownership`,
  `agents.entries` and `agents.defaults.systemAgent` (all of which 9.8
  required), while 9.8 rejects `agents.defaults.memorySearch` (which 6.35
  accepts). 6.35 wants `agents.list` with an explicit `id` per entry and does
  **not** migrate `entries` -- it refuses the whole file, so the agent starts
  with no config at all. **Changing `openshell.sandboxImage` means changing the
  agents block in the same commit.** The only check that catches this is
  `openclaw config validate`: `--version` never reads the config and
  `openclaw doctor` does not report schema errors either.

- **`openclaw` reads both of its secrets from the environment, so neither
  belongs in a file.** `${MAAS_API_KEY}` is interpolated into
  `models.providers.openai.apiKey`, and the gateway token is read straight from
  `OPENCLAW_GATEWAY_TOKEN` -- the operator's own config sets only
  `gateway.auth.mode` and takes the value from a Secret. Both travel via
  `sandbox create --env-from`, which reads this process's environment, so
  neither ever appears in argv, in `ps`, or in the gateway's access log.

- **`openshell sandbox create` has the flags that fix the things people assume
  are missing.** `--cpu` / `--memory` (a sandbox otherwise has NO requests and
  NO limits), `--restart-policy never|on-failure|always` (the default is
  `never`, which is exactly why every sandbox pod reads
  `restartPolicy: Never` -- it is an unset option, not a limitation), `--expose`,
  and a trailing `-- <command>` that becomes the canonical main process. Use the
  trailing command for anything that must survive a pod recreate: the controller
  REPLACES the pod rather than restarting the container, so a process started
  afterwards with `sandbox exec` is gone for good. `--upload` cannot be combined
  with a trailing command, which rules out using it for a long-running workload.

- **`sandbox upload` cannot work from the hook pod at all.** It uses an SSH
  transport and needs an ssh client in the *calling* pod; `openshift/cli` has
  none, so it fails with `upload SSH transport failed: No such file or directory
  (os error 2)` and, at create time, with the more misleading `failed to inspect
  upload destination`. Neither is about the destination. Use base64 over
  `sandbox exec` -- `put_file()` in `provision-job.yaml` already does it, with
  an exact byte-count check because a truncated redirect leaves a short but
  non-empty file that `test -s` happily passes.

- **There is no `openshell sandbox logs`.** The subcommands in CLI 0.1.9 are
  create/get/list/delete/stop/start/suspend/resume/exec/connect/upload/download/
  ssh-config/provider/template. When the main process misbehaves, diagnose from
  inside with `sandbox exec` (`ps -eo pid,comm`, `openclaw config validate`) and
  from `sandbox get -o json`.

- **A cross-namespace Service must be named the same way in the policy and in
  the agent config, and the operator's config is NOT a template for a
  sandbox's.** The claw-operator builds MCP URLs as bare `http://<service>:<port>/mcp`
  because its claw is in the same namespace as the MCP Services. A sandbox runs
  in the platform namespace, so a bare name does not even resolve -- it needs
  the `<service>.<namespace>.svc.cluster.local` form, and the policy must
  allowlist that exact string. Copying the operator's config into a sandbox
  produces denials that name the bare host and point straight at the wrong
  layer. ADR A15 is the rule; this is the way it gets broken.

- **The default `*.apps` wildcard certificate covers ONE label.** A host like
  `x.openshell.apps.<domain>` is served and every browser marks it Not Secure,
  which reads as a TLS misconfiguration. Single-label hosts need no
  `pkiInitJob` and no cert-manager *for ingress*, which is why this repo has
  never run a `pkiInitJob`.

  **It does now install cert-manager, for an unrelated reason.** RHOAI 3.6
  made it a hard dependency: `mcp-lifecycle-operator` mounts two
  cert-manager-issued secrets and hangs in ContainerCreating without them.
  Those are internal webhook and metrics certificates, nothing to do with
  Route TLS, and the reasoning above about `*.apps` wildcards is unchanged.
  See `components/rhoai/templates/cert-manager-operator.yaml`.

- **`sandbox create --cpu/--memory` set a REQUEST as well as a limit, and the
  help text does not say so.** `--help` calls `--cpu` a "CPU limit"; read back
  off the Sandbox CR it produced, the agent container has
  `requests{cpu,memory} == limits{cpu,memory}`. Two consequences. Good: these
  flags fix the no-resources-at-all regression on their own, with no LimitRange
  needed. Bad: there is no way to express the operator's shape (reserve 100m,
  allow 2), so the number is a reservation, and `--cpu 2` could not schedule at
  all on a cluster whose nodes were 84-96% requested -- "0/5 nodes are
  available: 2 Insufficient memory, 5 Insufficient cpu". Size it as a
  reservation, and measure node headroom before raising it. The pod still comes
  out **Burstable**, not Guaranteed, because the two init containers
  (`openshell-sandbox-bootstrap`, `workspace-init`) carry no resources and
  nothing in the CLI reaches them.

- **When a sandbox's main process exits, the POD IS DESTROYED, so its log goes
  with it.** `--restart-policy always` does not restart the container in place:
  the pod is replaced with a new UID (kubelet `restartCount` stays 0) and the
  init containers run again. There is no `openshell sandbox logs`, and
  `oc logs --previous` has no previous container to read because the pod itself
  is gone. The only post-mortem is `sandbox get`: **`Last exit code` with a
  climbing `Restart count`** means the process started and quit, which is a
  completely different bug from one that never started. Do not plan a diagnosis
  around `sandbox exec` either -- for most of the recreate cycle it refuses with
  "sandbox is not ready (phase: Starting)".

- **A sandboxed `openclaw gateway` exits 1 when `OPENCLAW_GATEWAY_TOKEN` is
  empty**, with the config otherwise byte-identical. Measured both ways: no
  variable, exit 1 on every restart; variable set via `--env-from`, 200 on
  `127.0.0.1:18789`. So a token secret that mints empty looks exactly like a bad
  config, and the symptom is a silent restart loop. Check the secret first.

- **With the DEFAULT `--restart-policy never`, a sandbox that loses its main
  process stays down for good.** It is not a crash-recovery setting that happens
  to be off; it is the difference between a seat that comes back and a seat that
  does not. The sandboxes created without it sit in `PodTerminated` / "Pod has
  been terminated. Sandbox is not operational." and never return.

- **An exposed service survives the recreate; the window it opens is a 502, not
  a 404.** `service expose` registration lives in gateway state, not pod state,
  so after a pod replacement it is still listed against the same minted
  `<workspace>--<sandbox>--<service>` host and nothing has to re-expose it.
  Measured through the gateway's HTTP proxy during a recreate: 502, 502, then
  200 within about 15 seconds. A 404 there means the service NAME is wrong, so
  the two failures are worth telling apart.

- **The Console URL answers 200 with no credential at all, and that is not a
  hole.** `openclaw gateway` is a *WebSocket* gateway: `/` and `/chat` are the
  static Control UI, and guessed `/api/...` paths genuinely 404 rather than
  being protected. Auth happens inside the socket -- the server's first frame is
  `connect.challenge` with a nonce, and a client that cannot answer it is closed
  with **1008**. So "200 with a token, non-200 without" is the wrong shape for a
  health check; accept 200/401/403 and test the admin API separately.

- **`--env` and `--env-from` print a credential warning, and it is accurate.**
  The CLI flags any value that looks like a secret and points at `providers`
  instead, because anything passed this way is readable by the agent inside the
  sandbox. The chart accepts that for the MaaS key and the gateway token -- the
  claw it replaces also had both in its pod environment -- but a provider is the
  upstream answer if that ever needs to stop being true.

## Target platform

RHDP orders are `platform=BareMetal` (CNV): **no cloud LoadBalancer, no DNS
zones, ODF already installed, `gp3-csi` does not exist.** Anything that assumes
AWS will fail here. See `ADR.md` entries 1–4.

## Before you push

1. `helm template` every chart you touched, in **both** states of any flag you
   added.
2. If it is a hook, decide what it does when its precondition is missing — and
   make sure "cannot tell" fails loudly rather than exiting 0.
3. Say in the commit message what you *measured*, not what you expect. Commit
   messages here carry the evidence; they are the reason the next person does
   not repeat the diagnosis.
