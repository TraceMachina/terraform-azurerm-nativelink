#!/usr/bin/env bash
#
# Post-install verification for AKS deployments. Checks the things that fail
# SILENTLY — a NativeLink install can report "deployed" and still be broken, so
# each check targets a concrete failure mode rather than just counting pods.
#
#   ./scripts/verify-deployment.sh [namespace]
#
# Requires KUBECONFIG to point at the cluster, or --context passed through
# KUBECTL_ARGS. Optional env vars for Azure Blob write verification:
#   AZURE_STORAGE_ACCOUNT=<name> AZURE_CAS_CONTAINER=cas ./scripts/verify-deployment.sh

set -uo pipefail

NS="${1:-nativelink}"
extra_args=()
read -r -a extra_args <<<"${KUBECTL_ARGS:-}"
KUBECTL=(kubectl ${extra_args[@]+"${extra_args[@]}"} --namespace "$NS")

pass=0 fail=0 warn=0
ok()   { printf '  \033[32mPASS\033[0m  %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=$((fail+1)); }
note() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; warn=$((warn+1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

hdr "Pods"
notready="$("${KUBECTL[@]}" get pods --no-headers 2>/dev/null \
  | awk '$3!="Running" && $3!="Completed" && $3!="Succeeded" {print $1" ("$3")"}')"
if [[ -z "$notready" ]]; then
  ok "every pod is Running or Completed"
else
  bad "pods not running:"; printf '        %s\n' $notready
fi

# CAS and the provisioner restarting a few times on a cold cluster is a known
# Redis DNS race and is benign (slow volume attach can stretch it to ~5);
# anything still climbing minutes later is not.
restarted=0
while read -r name restarts; do
  [[ -z "$name" ]] && continue
  (( restarts > 0 )) && restarted=1
  if   (( restarts == 0 )); then :
  elif (( restarts <= 5 )); then note "$name restarted ${restarts}x (cold-start Redis DNS race is expected here)"
  else bad "$name restarted ${restarts}x — not a cold-start race"
  fi
done < <("${KUBECTL[@]}" get pods --no-headers 2>/dev/null | awk '{print $1, $4}')
(( restarted == 0 )) && ok "no pod restarts"

hdr "CAS reachable over gRPC"
CAS_IP="$("${KUBECTL[@]}" get svc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' 2>/dev/null | awk '/-cas-lb /{print $2}')"
if [[ -n "$CAS_IP" ]]; then
  ok "CAS load balancer has an address: $CAS_IP"
  if command -v grpcurl >/dev/null 2>&1; then
    if grpcurl -plaintext -max-time 10 "$CAS_IP:50051" list >/dev/null 2>&1; then
      ok "CAS answers gRPC reflection on :50051"
    else
      note "CAS did not answer gRPC reflection (reflection may be off or LB is internal; not conclusive)"
    fi
  fi
else
  note "CAS Service has no LoadBalancer IP (expected when cas_load_balancer = \"none\" / ingress-only)"
fi

hdr "Azure Blob Storage is actually being written"
# A CAS with a bad CA bundle or broken Workload Identity looks completely
# healthy until the first blob reaches Blob Storage.
if command -v az >/dev/null 2>&1 && [[ -n "${AZURE_STORAGE_ACCOUNT:-}" ]]; then
  container="${AZURE_CAS_CONTAINER:-cas}"
  list_blobs() {
    az storage blob list \
      --account-name "$AZURE_STORAGE_ACCOUNT" \
      --container-name "$container" \
      --auth-mode "$1" \
      --num-results 10 \
      --query 'length(@)' -o tsv 2>/dev/null
  }
  # Subscription Owner has no data-plane role, so listing as the signed-in user
  # fails without Storage Blob Data Reader; the account key still works.
  n="$(list_blobs login || list_blobs key || true)"
  if [[ "${n:-0}" -gt 0 ]]; then
    ok "container $AZURE_STORAGE_ACCOUNT/$container holds blobs (sampled $n)"
  elif [[ -n "$n" ]]; then
    note "container $AZURE_STORAGE_ACCOUNT/$container is empty — expected until a build runs"
  else
    note "could not list $AZURE_STORAGE_ACCOUNT/$container (needs Storage Blob Data Reader, or access to the account key)"
  fi
else
  note "set AZURE_STORAGE_ACCOUNT (and have az CLI authenticated) to check Blob Storage writes"
fi

hdr "CAS store provider and Azure Workload Identity"
cascm="$("${KUBECTL[@]}" get cm -o name 2>/dev/null | grep -- '-cas-config$' | head -1)"
if [[ -n "$cascm" ]]; then
  cfg="$("${KUBECTL[@]}" get "$cascm" -o jsonpath='{.data.cas\.json}' 2>/dev/null)"
  az_n="$(grep -c '"provider": "azure"' <<<"$cfg" || true)"
  if (( az_n > 0 )); then
    ok "CAS config uses the azure provider ($az_n store blocks)"
  else
    note "CAS config has no azure object store (filesystem tier, expected for tier mvp)"
  fi
else
  bad "no -cas-config ConfigMap found"
fi

sa_client_id="$("${KUBECTL[@]}" get sa nativelink -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}' 2>/dev/null || true)"
if [[ -n "$sa_client_id" ]]; then
  ok "ServiceAccount nativelink carries Workload Identity client-id ($sa_client_id)"
  cas_wi_label="$("${KUBECTL[@]}" get pods -l app.kubernetes.io/component=cas -o jsonpath='{.items[0].metadata.labels.azure\.workload\.identity/use}' 2>/dev/null || true)"
  if [[ "$cas_wi_label" == "true" ]]; then
    ok "CAS pod carries label azure.workload.identity/use=true"
  else
    bad "ServiceAccount has Workload Identity annotation, but CAS pod is missing label azure.workload.identity/use=true"
  fi
else
  note "ServiceAccount nativelink has no Workload Identity annotation (expected for tier mvp or blob_auth_mode = \"storage_key\")"
fi

hdr "CAS log — the failures that do not crash the pod"
logs="$("${KUBECTL[@]}" logs -l app.kubernetes.io/component=cas --tail=400 --all-containers 2>/dev/null)"
for pat in "UnknownIssuer:certificate" "ContainerNotFound" "AuthenticationFailed" "AuthorizationPermissionMismatch" "AuthorizationFailure"; do
  if grep -qi "$pat" <<<"$logs"; then
    bad "CAS log contains '$pat' — Blob Storage TLS or auth is misconfigured"
  fi
done
grep -qi "UnknownIssuer\|ContainerNotFound\|AuthenticationFailed\|AuthorizationPermissionMismatch\|AuthorizationFailure" <<<"$logs" \
  || ok "no TLS or Azure Blob auth errors in the CAS log"

hdr "Scheduler and workers"
wp="$("${KUBECTL[@]}" get deploy -o name 2>/dev/null | grep -c worker-provisioner)"
if (( wp > 0 )); then
  ok "worker-provisioner is deployed"
  plog="$("${KUBECTL[@]}" logs -l app.kubernetes.io/component=worker-provisioner --tail=200 2>/dev/null)"
  if grep -qi "password missing\|invalid configuration\|connection refused" <<<"$plog"; then
    bad "provisioner cannot reach Postgres or Redis"
  else
    ok "provisioner has no connection errors"
  fi
  n="$("${KUBECTL[@]}" get pods -l app=nativelink-worker --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  note "provisioned workers right now: $n (0 is correct while nothing is queued)"
else
  n="$("${KUBECTL[@]}" get pods -l app.kubernetes.io/component=worker --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  (( n > 0 )) && ok "$n static worker pod(s)" || bad "no worker pods"
fi

hdr "Web stack"
webn="$("${KUBECTL[@]}" get deploy --no-headers 2>/dev/null | grep -c -- '-onprem' || true)"
if (( webn == 0 )); then
  note "no web stack deployed (tier mvp, or webOnPrem.enabled false)"
else
  for c in ui-onprem api-onprem etl-onprem; do
    d="$("${KUBECTL[@]}" get deploy --no-headers 2>/dev/null | awk -v c="$c" '$1 ~ c {print $1" "$2}')"
    [[ -n "$d" ]] && ok "$d" || bad "$c not found"
  done
fi

hdr "Monitoring"
apires="$(kubectl ${extra_args[@]+"${extra_args[@]}"} api-resources 2>/dev/null || true)"
if grep -q '^servicemonitors' <<<"$apires"; then
  sm="$(kubectl ${extra_args[@]+"${extra_args[@]}"} get servicemonitors.monitoring.coreos.com -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  (( sm > 0 )) && ok "$sm ServiceMonitors registered" || bad "operator CRDs present but no ServiceMonitors rendered — features.monitoring off?"
else
  note "no ServiceMonitor CRD on this cluster (cluster_addons.monitoring off, or tier mvp)"
fi

hpa="$("${KUBECTL[@]}" get hpa --no-headers 2>/dev/null)"
if [[ -n "$hpa" ]]; then
  if grep -q "<unknown>" <<<"$hpa"; then
    bad "HPA targets read <unknown> — AKS metrics-server is not serving metrics.k8s.io"
  else
    ok "HPA has live metrics: $(awk '{print $1}' <<<"$hpa" | tr '\n' ' ')"
  fi
else
  note "no HPA objects"
fi

printf '\n\033[1mSummary\033[0m  %d passed, %d failed, %d warnings\n' "$pass" "$fail" "$warn"
exit $(( fail > 0 ? 1 : 0 ))
