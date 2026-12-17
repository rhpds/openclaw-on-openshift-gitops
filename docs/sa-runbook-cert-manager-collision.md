# SA runbook — "my cluster has no MaaS, no MCP, and dead tenants"

Everything here is read-only until the section marked **FIX**. Copy-paste as
cluster-admin. Nothing needs a local checkout of this repo.

```bash
oc login --insecure-skip-tls-verify=true -u admin -p '<password from the order>' \
  https://api.<cluster>.dyn.redhatworkshops.io:6443
```

## Does this runbook apply to me?

One command. If it prints `2`, yes:

```bash
oc get og -n cert-manager-operator --no-headers | wc -l
```

OLM allows exactly **one** OperatorGroup per namespace. RHDP's base cluster
installs cert-manager before Argo CD exists; a chart older than the fix added
a second one under a different name.

Confirm the consequence:

```bash
oc get csv -n cert-manager-operator
# cert-manager-operator.v1.21.0 ... Failed   (TooManyOperatorGroups)

oc get subscription -n cert-manager-operator -o jsonpath='{.items[0].status.conditions}' | python3 -m json.tool | grep -A2 Resolution
# ResolutionFailed ... "expected 1 OperatorGroup in the namespace, found 2"
```

## Why it takes out things that look unrelated

That Subscription is at **sync-wave 2**. Argo stops the rhoai Application
there, so nothing in a later wave is applied — including the
**DataScienceCluster at wave 10**. Everything downstream of the DSC dies:
MaaS, MCP lifecycle, MLflow, model registry, OGX, and every tenant seat.

```bash
oc get applications.argoproj.io -A | grep -v 'Synced.*Healthy'
```

> **`oc get applications` is a trap on this cluster.** It resolves to
> `app.k8s.io`, not Argo, and prints "No resources found". Always use
> `applications.argoproj.io`.

### The DSC lies to you

```bash
oc get dsc
# default-dsc   True        <-- do not believe this
```

It reports `Ready=True` because of
`ComponentsReady: NoManagedComponents` — it is RHDP's generic DSC with
everything switched off, not this chart's. Check what is actually on:

```bash
oc get dsc default-dsc -o jsonpath='{.status.conditions}' | python3 -m json.tool \
  | grep -E '"(type|reason)"' | paste - - | grep -i 'removed\|false'
```

`AIGatewayReady False | Removed`, `MCPLifecycleOperatorReady False | Removed`
and friends mean the chart's DSC was never applied.

Two more confirmations that it is this and not something else:

```bash
# the MaaS CRDs do not exist, because they ship with the DSC's aigateway module
oc get maasmodelref -A        # "the server doesn't have a resource type"

# the DSC predates Argo, so it is not the chart's
oc get dsc default-dsc -o jsonpath='{.metadata.creationTimestamp}{"\n"}'
oc get application.argoproj.io bootstrap-infra-rhoai -n openshift-gitops \
  -o jsonpath='{.metadata.creationTimestamp}{"\n"}'
```

## FIX

### 1. Make sure the chart is fixed first, or it comes straight back

Argo has `selfHeal: true`. Delete the duplicate while the Application still
wants it and it is recreated within minutes.

```bash
oc get application.argoproj.io bootstrap-infra -n openshift-gitops \
  -o jsonpath='{.spec.source.targetRevision}{"\n"}'
```

The fix is the commit that renames the chart's OperatorGroup to
`cert-manager-operator-og`. If the cluster tracks `main`, it is already
there once that is merged — force a refresh:

```bash
oc annotate application.argoproj.io bootstrap-infra-rhoai -n openshift-gitops \
  argocd.argoproj.io/refresh=hard --overwrite
```

### 2. Delete the Argo-created duplicate

Keep RHDP's (`cert-manager-operator-og`, the older one, untracked by Argo).
Delete the one Argo added. **Check which is which before deleting** — on a
cluster where the chart ran first, the names may be the other way round:

```bash
oc get og -n cert-manager-operator \
  -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp,ARGO:.metadata.annotations.argocd\.argoproj\.io/tracking-id'
```

Delete the one with an ARGO tracking-id **and** the later timestamp:

```bash
oc delete og openshift-cert-manager-operator -n cert-manager-operator
```

### 3. Let OLM re-resolve

```bash
oc get csv -n cert-manager-operator -w     # Failed -> Succeeded, ~1 min
```

If it stays Failed, nudge the Subscription:

```bash
oc delete subscription openshift-cert-manager-operator -n cert-manager-operator
# Argo recreates it on the next sync; the CSV resolves against the single OG
```

### 4. Re-sync, and let the DSC finally apply

```bash
oc patch application.argoproj.io bootstrap-infra-rhoai -n openshift-gitops \
  --type=merge -p '{"operation":{"initiatedBy":{"username":"sa-runbook"},"sync":{"syncStrategy":{"hook":{}}}}}'
```

Watch it get past wave 2:

```bash
oc get application.argoproj.io bootstrap-infra-rhoai -n openshift-gitops -w
```

### 5. Verify — on the cluster, not on Argo's colour

```bash
# the chart's DSC is now applied: these should say Managed, not Removed
oc get dsc default-dsc -o jsonpath='{.spec.components.aigateway}{"\n"}'

# the MaaS CRDs now exist
oc get crd | grep -E 'maasmodelref|externalmodel'

# ai-gateway-controller exists and the PostSync hook raised it off 256Mi
oc get deploy ai-gateway-controller -n redhat-ods-applications \
  -o jsonpath='{.spec.template.spec.containers[0].resources}{"\n"}'

# no OOMKills (exit 137) on it
oc get pods -n redhat-ods-applications -o json | python3 -c "
import sys,json
for p in json.load(sys.stdin)['items']:
    for s in p.get('status',{}).get('containerStatuses',[]):
        t=s.get('lastState',{}).get('terminated',{})
        if t.get('exitCode')==137: print('OOMKilled:',p['metadata']['name'])"

# mcp-lifecycle-operator is running, not stuck waiting for certs
oc get pods -A | grep -i mcp-lifecycle
```

### 6. Tenants

Tenant seats that failed while MaaS was down do **not** self-heal — their
hooks already ran and gave up. Re-run them per tenant:

```bash
for ns in $(oc get ns -o name | grep -oE 'user-[a-z0-9]+-claws'); do
  app="claws-${ns#user-}"; app="claws-${app%-claws}-openshell"
  oc patch application.argoproj.io "$app" -n openshift-gitops --type=merge \
    -p '{"operation":{"initiatedBy":{"username":"sa-runbook"},"sync":{"syncStrategy":{"hook":{}}}}}'
done
```

Then check a seat end to end — this is the only check that crosses every
layer, and the layers above it disagree with each other:

```bash
for h in $(oc get routes -A --no-headers | awk '$3 ~ /^claw-user/{print $3}' | sort -u); do
  printf '%s  %s\n' "$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 "https://$h/")" "$h"
done
```

`200` is good. `404` usually means the gateway has no exposed `ui` service
for that sandbox — see `restart-recover.sh`. `502/503` means the sandbox
itself is not ready.

## What good looks like

| check | expected |
|---|---|
| `oc get og -n cert-manager-operator \| wc -l` | `1` |
| `oc get csv -n cert-manager-operator` | `Succeeded` |
| `oc get applications.argoproj.io -A \| grep -v 'Synced.*Healthy'` | nothing |
| `oc get crd \| grep maasmodelref` | present |
| ai-gateway-controller `limits.memory` | `2Gi` |
| every `claw-user*` route | `200` |
