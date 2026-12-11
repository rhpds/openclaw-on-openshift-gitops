#!/usr/bin/env bash
# Prove the OpenShell beat: two OpenClaw agents per tenant, one policy difference.
#
# Adapted from the fedauracapital demo's verify-openshell.sh, with three
# structural changes this repo forces:
#
#   * THERE IS NO WORKBENCH HERE. Every gateway call runs through `oc exec`
#     into the openshell-tools pod, which carries the pinned CLI.
#   * ONE GATEWAY, A WORKSPACE PER TENANT. The reference demo had a single
#     default workspace. Here each check loops over the tenant namespaces and
#     scopes itself with OPENSHELL_WORKSPACE.
#   * THE AGENT IS OPENCLAW, so the binary, the config path and the policy's
#     allowlisted binaries all differ. See components/openshell/README.md.
#
# What it asserts:
#   1. Platform     operator CRD, gateway pod/Service, NO gateway Route,
#                   NetworkPolicy, JWT signing Secret, CLI reaches the gateway
#   2. Console      pod 2/2, Route answers, and it answers through oauth
#   3. Per tenant   one workspace, both sandboxes usable, openclaw runs inside
#                   each, config present, MaaS key in the environment
#   4. The contrast openclaw-open reaches GitHub and GitLab;
#                   openclaw-secured reaches GitLab and CANNOT reach GitHub
#   5. L7 depth     on openclaw-open, GET api.github.com is 200 while
#                   POST /gists is 403 policy_denied at layer l7
#   6. Deny-default a host in no rule is refused in BOTH sandboxes
#   7. No drift     the three published policies keep identical filesystem
#                   read_only lists, which a live policy swap requires
#
# Usage:
#   ./verify-openshell.sh
#   SKIP_EGRESS=1 ./verify-openshell.sh   # skip the live egress probes (slow)
#   TENANTS="user-abc12-claws" ./verify-openshell.sh
set -uo pipefail

NS="${NS:-openshell}"
TOOLS="${TOOLS:-deploy/openshell-tools}"
OPEN="${OPEN:-openclaw-open}"
SECURED="${SECURED:-openclaw-secured}"

PASS=0; FAIL=0; SKIP=0
ok()   { printf '  PASS  %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf '  FAIL  %s%s\n' "$1" "${2:+ ($2)}"; FAIL=$((FAIL+1)); }
skip() { printf '  SKIP  %s%s\n' "$1" "${2:+ ($2)}"; SKIP=$((SKIP+1)); }
sect() { printf '\n%s\n' "$1"; }

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

# Every gateway call goes through the tools pod.
osh() { oc exec -n "$NS" "$TOOLS" -- sh -lc "$1" 2>/dev/null; }
# Scoped to one tenant's workspace.
oshw() { local ws="$1"; shift; oc exec -n "$NS" "$TOOLS" -- sh -lc "OPENSHELL_WORKSPACE=$ws $1" 2>/dev/null; }

# ---------------------------------------------------------------- 1. platform
sect "1. Platform"

if oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then
  ok "Sandbox CRD registered"
else
  # POSITIVE CONTROL FIRST. `oc get crd` returning nothing has meant a lost
  # token and a wrong flag in this repo before it meant a missing CRD.
  if oc get crd >/dev/null 2>&1; then
    bad "Sandbox CRD registered" "agent-sandbox-operator has not installed it"
  else
    bad "Sandbox CRD registered" "cannot list CRDs at all -- this is permissions, not a missing operator"
  fi
fi

oc get svc -n "$NS" openshell >/dev/null 2>&1 \
  && ok "gateway Service exists" || bad "gateway Service exists"

GWPOD=$(oc get pods -n "$NS" -l app.kubernetes.io/name=openshell --no-headers 2>/dev/null \
        | awk '$3=="Running"{print $1}' | head -1)
[ -n "$GWPOD" ] && ok "gateway pod Running ($GWPOD)" || bad "gateway pod Running"

# THE ABSENCE OF A ROUTE IS A CHECK, not an oversight. The gateway is
# unauthenticated, so a Route would publish an unauthenticated control plane
# for every sandbox on the cluster to the internet.
if [ -z "$(oc get route -n "$NS" -o name 2>/dev/null | grep -v console || true)" ]; then
  ok "gateway has NO Route (it is unauthenticated -- this is required)"
else
  bad "gateway has NO Route" "an unauthenticated gateway is exposed: $(oc get route -n "$NS" -o name | grep -v console | paste -sd, -)"
fi

oc get networkpolicy -n "$NS" >/dev/null 2>&1 \
  && [ "$(oc get networkpolicy -n "$NS" --no-headers 2>/dev/null | wc -l)" -gt 0 ] \
  && ok "NetworkPolicy present (what stands in for gateway auth)" \
  || bad "NetworkPolicy present" "nothing fences the unauthenticated gateway"

if [ "$(oc get secret -n "$NS" openshell-jwt-keys -o go-template='{{len .data}}' 2>/dev/null)" -ge 2 ] 2>/dev/null; then
  ok "JWT signing Secret has keys"
else
  bad "JWT signing Secret has keys" "the gateway cannot mint sandbox tokens; upstream certgen is gated off"
fi

# THE CREDENTIAL KEK IS OURS, NOT THE CHART'S. If the gateway is reading the
# chart-generated Secret, the key is being regenerated on every Argo sync and
# every sandbox becomes unstartable the next time the pod rolls -- with nothing
# red anywhere, which is why this is a check and not a comment. See ADR A16.
KEK_SECRET="${KEK_SECRET:-openshell-credential-kek}"
WIRED=$(oc get statefulset -n "$NS" openshell -o go-template='{{range .spec.template.spec.containers}}{{range .env}}{{if eq .name "OPENSHELL_GATEWAY_CREDENTIAL_KEY_ENCRYPTION_KEY"}}{{.valueFrom.secretKeyRef.name}}{{end}}{{end}}{{end}}' 2>/dev/null)
case "$WIRED" in
  "$KEK_SECRET")
    ok "credential KEK comes from the create-if-absent Secret ${KEK_SECRET}" ;;
  "")
    bad "credential KEK is wired" "no OPENSHELL_GATEWAY_CREDENTIAL_KEY_ENCRYPTION_KEY env on the StatefulSet" ;;
  *)
    bad "credential KEK comes from ${KEK_SECRET}" "reading ${WIRED}, which the chart regenerates on every sync (ADR A16)" ;;
esac

# And it must actually exist, with the key name the gateway reads.
if oc get secret -n "$NS" "$KEK_SECRET" -o go-template='{{index .data "key-encryption-key"}}' >/dev/null 2>&1; then
  ok "${KEK_SECRET} holds key-encryption-key"
else
  bad "${KEK_SECRET} holds key-encryption-key" "the gateway pod will not start"
fi

# Functional, not cosmetic: this is the check that catches a CLI/gateway
# version gap, which reports itself as "missing authorization header".
if osh 'openshell workspace list' >/dev/null 2>&1; then
  ok "CLI reaches the gateway from openshell-tools"
else
  bad "CLI reaches the gateway" "version mismatch, or the tools pod never registered it"
fi

# ----------------------------------------------------------------- 2. console
sect "2. Console"

CPOD=$(oc get pods -n "$NS" -l app.kubernetes.io/name=openshell-console --no-headers 2>/dev/null | head -1)
if [ -n "$CPOD" ]; then
  READY=$(printf '%s' "$CPOD" | awk '{print $2}')
  [ "$READY" = "2/2" ] \
    && ok "console pod 2/2 (BFF + oauth-proxy)" \
    || bad "console pod 2/2" "got $READY -- oauth-proxy fails without a mounted SA token"
else
  bad "console pod exists"
fi

CROUTE=$(oc get route -n "$NS" -o jsonpath='{.items[?(@.metadata.name=="openshell-console")].spec.host}' 2>/dev/null)
if [ -n "$CROUTE" ]; then
  ok "console Route exists ($CROUTE)"
  CODE=$(curl -s -k -o /dev/null -w '%{http_code}' --max-time 20 "https://${CROUTE}/" 2>/dev/null)
  # 200 or a redirect to the OpenShift login are both correct; what must NOT
  # happen is the BFF answering directly, which would mean oauth was bypassed.
  case "$CODE" in
    200|302|303|403) ok "console Route answers (HTTP $CODE, behind oauth)" ;;
    000) bad "console Route answers" "no response -- DNS or router" ;;
    *)   bad "console Route answers" "HTTP $CODE" ;;
  esac
else
  bad "console Route exists"
fi

# ----------------------------------------------------------------- 3. tenants
sect "3. Tenants"

TENANTS="${TENANTS:-$(oc get ns -l demo.redhat.com/application=openclaw-on-openshift -o name 2>/dev/null \
          | sed 's|namespace/||' | grep -E '^user-.*-claws$' | sort)}"
if [ -z "${TENANTS// /}" ]; then
  skip "tenant checks" "no tenant namespaces found"
  TENANTS=""
fi

# Workspace name, derived exactly as components/openshell-tenant/_helpers.tpl
# does: the namespace, or a 10-char prefix plus 8 hex of its sha256 when the
# namespace exceeds the gateway's 19-character workspace limit.
wsname() {
  local ns="$1"
  if [ "${#ns}" -le 19 ]; then printf '%s' "$ns"; else
    printf '%s-%s' "$(printf '%s' "$ns" | cut -c1-10)" \
                   "$(printf '%s' "$ns" | shasum -a 256 | cut -c1-8)"
  fi
}

for T in $TENANTS; do
  WS=$(wsname "$T")
  printf '\n  tenant %s  (workspace %s)\n' "$T" "$WS"

  osh "openshell workspace get $WS" >/dev/null 2>&1 \
    && ok "workspace exists" || bad "workspace exists" "the PostSync hook did not run or failed"

  for S in "$OPEN" "$SECURED"; do
    if oshw "$WS" "openshell sandbox exec --name $S --no-login-shell -- true" >/dev/null 2>&1; then
      ok "$S usable"
      V=$(oshw "$WS" "openshell sandbox exec --name $S -- openclaw --version" | tr -d '\r' | tail -1)
      case "$V" in
        ""|*nsupported*|*"not found"*) bad "$S openclaw runs" "${V:-no output}" ;;
        *) ok "$S openclaw runs ($V)" ;;
      esac
      oshw "$WS" "openshell sandbox exec --name $S -- test -s /sandbox/.openclaw/openclaw.json" >/dev/null 2>&1 \
        && ok "$S config present" || bad "$S config present"
      # PRESENT IS NOT VALID. `openclaw --version` does not read the config and
      # `openclaw doctor` does not report schema errors, so a config the agent
      # flatly refuses passes every check above. Ask the agent itself.
      # HOME is explicit: openclaw resolves $HOME/.openclaw/openclaw.json, and
      # an exec that lands with HOME=/ reports the file missing instead of
      # checking the one that is there.
      CV=$(oshw "$WS" "openshell sandbox exec --name $S -- env HOME=/sandbox openclaw config validate" | tr -d '\r')
      case "$CV" in
        *"Config valid"*) ok "$S openclaw accepts its config" ;;
        *) bad "$S openclaw accepts its config" "$(printf '%s' "$CV" | grep -iE 'unrecognized|require|not found|needs correction' | head -2 | tr '\n' ' ')" ;;
      esac
      # /sandbox is mode 2775 from fsGroup, and setgid on a directory is
      # inherited, so openclaw's own secret dir lands at 2700 and it refuses to
      # keep session history. The TUI reports that as "session history not
      # ready", which looks like a gateway fault and is not one.
      SG=$(oshw "$WS" "openshell sandbox exec --name $S --no-login-shell -- sh -c 'find /sandbox/.openclaw -type d -perm -2000 | wc -l'" | tr -d ' \r')
      case "${SG:-x}" in
        0) ok "$S no setgid under /sandbox/.openclaw" ;;
        x) bad "$S no setgid under /sandbox/.openclaw" "could not read directory modes" ;;
        *) bad "$S no setgid under /sandbox/.openclaw" "$SG dir(s) still setgid" ;;
      esac
      # Length only. Never print a live credential.
      KL=$(oshw "$WS" "openshell sandbox exec --name $S -- sh -c 'printf %s \"\${MAAS_API_KEY:-}\" | wc -c'" | tr -d ' \r')
      [ "${KL:-0}" -gt 0 ] 2>/dev/null \
        && ok "$S MaaS key in environment ($KL bytes)" \
        || bad "$S MaaS key in environment" "the agent cannot reach the model"
    else
      bad "$S usable" "never reached a usable state"
    fi
  done
done

# ---------------------------------------------------------------- 4/5/6 egress
sect "4-6. Egress policy: the contrast, the L7 depth, and deny-by-default"

# Classify what happened to a request. The DISTINCTION IS THE WHOLE ARGUMENT:
#   HTTP:<code>  a real response came back -- the request LEFT the sandbox
#   DENIED_L7    the supervisor answered policy_denied -- the connection was
#                allowed, the REQUEST was refused by rule
#   DENIED_NET   connect() refused -- no socket, nothing on the wire at all
probe() {
  local ws="$1" sandbox="$2" method="$3" url="$4" out code
  out=$(oshw "$ws" "openshell sandbox exec --name ${sandbox} --no-login-shell -- curl -s -X ${method} -w '\nCURL_CODE:%{http_code}' --max-time 20 '${url}'")
  code=$(printf '%s' "$out" | sed -n 's/.*CURL_CODE:\([0-9]*\).*/\1/p' | tail -1)
  if printf '%s' "$out" | grep -q 'policy_denied'; then echo "DENIED_L7"
  elif [ "${code:-000}" = "000" ]; then echo "DENIED_NET"
  else echo "HTTP:${code}"; fi
}

# A REFUSAL ONLY MEANS SOMETHING IF SOMETHING ELSE GOT THROUGH.
#
# probe() reports DENIED_NET whenever curl exits 000, and a dead sandbox, a
# failed exec and an unreachable gateway all produce exactly that. So every
# deny-by-default assertion passes VACUOUSLY when the sandbox is simply gone.
# Measured on cluster-dm7hf: with a control-plane node NotReady and every
# sandbox pod at ContainerStatusUnknown, this script reported PASS for all
# three DENIED_NET assertions -- the same forbidden-versus-absent confusion
# AGENTS.md warns about, in the checker itself.
#
# So each sandbox must first prove it can reach a host its policy ALLOWS.
# GitLab is allowed in both postures, which is why it is the control.
live() {
  case "$(probe "$1" "$2" GET https://gitlab.com/api/v4/projects)" in
    HTTP:*) return 0 ;;
    *) return 1 ;;
  esac
}

if [ "${SKIP_EGRESS:-0}" = "1" ]; then
  skip "egress probes" "SKIP_EGRESS=1"
elif [ -z "${TENANTS// /}" ]; then
  skip "egress probes" "no tenants"
else
  T=$(printf '%s\n' $TENANTS | head -1); WS=$(wsname "$T")
  printf '  probing tenant %s\n' "$T"

  R=$(probe "$WS" "$OPEN" GET https://api.github.com/zen)
  [ "$R" = "HTTP:200" ] && ok "open: GET api.github.com -> 200" \
                        || bad "open: GET api.github.com -> 200" "got $R"

  # THE TWO REFUSALS HAPPEN AT DIFFERENT LAYERS, and that is the point of L7.
  R=$(probe "$WS" "$OPEN" POST https://api.github.com/gists)
  [ "$R" = "DENIED_L7" ] && ok "open: POST /gists -> policy_denied at l7 (host allowed, write refused)" \
                         || bad "open: POST /gists -> policy_denied at l7" "got $R"

  if live "$WS" "$SECURED"; then
    R=$(probe "$WS" "$SECURED" GET https://api.github.com/zen)
    [ "$R" = "DENIED_NET" ] && ok "secured: GET api.github.com -> connect() refused (host in NO rule)" \
                            || bad "secured: GET api.github.com -> connect() refused" "got $R"
  else
    skip "secured: GET api.github.com -> connect() refused" \
         "no ALLOWED host is reachable from $SECURED, so a refusal here proves nothing"
  fi

  for S in "$OPEN" "$SECURED"; do
    R=$(probe "$WS" "$S" GET https://gitlab.com/api/v4/projects)
    case "$R" in HTTP:*) ok "$S: GitLab reachable ($R)" ;; *) bad "$S: GitLab reachable" "got $R" ;; esac
    # Deny-by-default: a host named in no rule. Only credited when the line
    # above proved this sandbox can reach an allowed host at all.
    RP=$(probe "$WS" "$S" GET https://pastebin.com)
    case "$R" in
      HTTP:*) [ "$RP" = "DENIED_NET" ] && ok "$S: pastebin.com refused (in no rule)" \
                                       || bad "$S: pastebin.com refused" "got $RP" ;;
      *)      skip "$S: pastebin.com refused" \
                   "GitLab control failed ($R), so DENIED_NET here is not evidence of a policy" ;;
    esac
  done
fi

# -------------------------------------------------------------- 7. no drift
sect "7. Policy read_only drift"

# A LIVE POLICY UPDATE CANNOT REMOVE A read_only PATH, so if the three
# published policies disagree the hot-swap in the demo fails halfway.
if [ -z "${TENANTS// /}" ]; then
  skip "drift check" "no tenants"
else
  T=$(printf '%s\n' $TENANTS | head -1)
  SUMS=$(for k in policy-open.yaml policy-secured.yaml policy-exfil-open.yaml; do
    oc get configmap openshell-policies -n "$T" -o "jsonpath={.data.${k//./\\.}}" 2>/dev/null \
      | awk '/read_only:/{f=1;next} f&&/^      - /{print} f&&!/^      - /{exit}' | shasum -a 256 | cut -d' ' -f1
  done | sort -u | wc -l | tr -d ' ')
  [ "$SUMS" = "1" ] \
    && ok "all three policies share one read_only list" \
    || bad "all three policies share one read_only list" "$SUMS distinct lists -- a live swap will fail"
fi

# ------------------------------------------------------- 8. sandboxed seats
#
# SKIPS CLEANLY WHEN THERE ARE NONE, because seat.sandboxed is off by default
# and this script has to keep passing on a cluster that has no sandboxed seat.
# A section that failed on absence would make the normal case look broken.
sect "8. Sandboxed seats (seat.sandboxed)"

SB_TENANTS=""
for T in $TENANTS; do
  oc get route openshell-console -n "$T" >/dev/null 2>&1 && SB_TENANTS="$SB_TENANTS $T"
done

if [ -z "$(printf '%s' "$SB_TENANTS" | tr -d ' ')" ]; then
  skip "no sandboxed seat on this cluster" "no openshell-console Route in any tenant"
else
for T in $SB_TENANTS; do
  WS=$(wsname "$T")
  SB="${SANDBOXED_NAME:-claw}"

  # The operator path must be GONE for this seat, and its absence is as much a
  # requirement as the sandbox's presence: two consoles for one claw, one of
  # them unsandboxed, is the thing this change exists to remove.
  if ! oc get ns "$T" >/dev/null 2>&1; then
    bad "$T: operator claw removed" "namespace absent -- cannot tell removed from never-there"
  elif oc get deploy instance -n "$T" >/dev/null 2>&1; then
    bad "$T: operator claw removed" "Deployment/instance still present -- the seat has two claws"
  else
    ok "$T: operator claw removed"
  fi

  # The sandbox itself.
  if oshw "$WS" "openshell sandbox get $SB" | grep -qi ready; then
    ok "$T: sandbox $SB is Ready"
  else
    bad "$T: sandbox $SB is Ready" "$(oshw "$WS" "openshell sandbox list" | head -3 | tr '\n' ' ')"
  fi

  # The exposed service has to carry the NAME nginx rewrites the Host to, or
  # the Route 404s against a gateway that is working perfectly.
  SVCN="${CONSOLE_SERVICE:-ui}"
  if oshw "$WS" "openshell service list $SB" | grep -qw "$SVCN"; then
    ok "$T: service $SVCN exposed"
  else
    bad "$T: service $SVCN exposed" "nginx rewrites Host to --$SVCN and nothing answers there"
  fi

  # The gateway inside the sandbox. Loopback, because that is the only place it
  # can bind -- see ADR A17.
  LB=$(oshw "$WS" "openshell sandbox exec --name $SB --no-login-shell -- curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1:18789/" | tr -d ' \r')
  case "$LB" in
    200|401|403) ok "$T: openclaw gateway serving on loopback:18789 ($LB)" ;;
    *) bad "$T: openclaw gateway serving on loopback:18789" "got '${LB:-nothing}'" ;;
  esac

  # Skills, counted in main/ -- the only tree the agent resolves. Presence in
  # workspace/ proves nothing; a skill the agent cannot resolve surfaces as a
  # hallucinated answer, not an error.
  NSK=$(oshw "$WS" "openshell sandbox exec --name $SB --no-login-shell -- sh -c 'ls -1 /sandbox/.openclaw/workspace/main/skills/*/SKILL.md 2>/dev/null | wc -l'" | tr -d ' \r')
  if [ "${NSK:-0}" -ge 1 ] 2>/dev/null; then
    ok "$T: $NSK skill(s) seeded in main/"
  else
    bad "$T: skills seeded in main/" "found ${NSK:-0} -- the agent will hallucinate them"
  fi

  # The public Console.
  CH=$(oc get route openshell-console -n "$T" -o jsonpath='{.spec.host}' 2>/dev/null)
  if [ -z "$CH" ]; then
    bad "$T: Console Route has a host" "spec.host empty"
  else
    RC=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 25 "https://${CH}/" 2>/dev/null)
    case "$RC" in
      200|401|403) ok "$T: Console answers at https://$CH ($RC)" ;;
      *) bad "$T: Console answers at https://$CH" "got ${RC:-no response}" ;;
    esac

    # THE CHECK THAT MUST NEVER REGRESS. A Route that reaches the gateway's
    # gRPC admin API is cluster-wide sandbox admin on the internet -- see the
    # amendment on ADR A11. The 5-byte empty frame comes from a FILE because
    # zsh truncates a $'\x00' literal at the NUL, which sends an empty body
    # and makes this pass for the wrong reason.
    FR=$(mktemp); LEAK=$(mktemp)
    printf '\0\0\0\0\0' > "$FR"
    curl -sk -o "$LEAK" --max-time 20 \
      -X POST "https://${CH}/openshell.v1.OpenShell/ListWorkspaces" \
      -H 'content-type: application/grpc' --data-binary @"$FR" >/dev/null 2>&1
    NAMES=$(LC_ALL=C tr -c '[:print:]' '\n' < "$LEAK" 2>/dev/null | grep -cE 'user-|default' || true)
    if [ "${NAMES:-0}" -eq 0 ] 2>/dev/null; then
      ok "$T: gateway admin API not reachable through the Console Route"
    else
      bad "$T: gateway admin API not reachable through the Console Route" \
          "$NAMES workspace name(s) leaked -- STOP, this is a cluster-wide exposure"
    fi
    rm -f "$FR" "$LEAK"
  fi

  # The token the Console is guarded by. Length only; never the value.
  TS="${TOKEN_SECRET:-openshell-claw-gateway-token}"
  TLEN=$(oc get secret "$TS" -n "$T" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d 2>/dev/null | wc -c | tr -d ' ')
  if [ "${TLEN:-0}" -ge 32 ] 2>/dev/null; then
    ok "$T: gateway token secret present (${TLEN} bytes)"
  else
    bad "$T: gateway token secret present" "secret $TS missing or short (${TLEN:-0} bytes)"
  fi
done
fi

printf '\n%s\n' "----------------------------------------"
printf 'PASS %s   FAIL %s   SKIP %s\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ]
