#!/usr/bin/env bash
#
# Brings the cluster kubectl points at to what an overlay describes, and waits until it runs:
#
#   apply-manifests.sh <overlay> <secrets directory or ""> [file with variables ...]
#
# 1. the namespaces, then each one's Secret (apply-secrets.sh), with the keys the manifests mount there; the workloads
#    that mount a secret whose value changed are restarted after step 2;
# 2. the manifests (render-manifests.sh), applied server-side: what changed is changed, a pod whose configuration
#    changed is rolled out again (the ConfigMaps' names carry their content's hash) - the rest keeps running;
# 3. every Deployment, StatefulSet and DaemonSet rolled out and ready;
# 4. the one-shot Jobs (../jobs) run again, to completion.
#
# Run by start-k3d-stack.sh locally and in CI, by infrastructure/contabo/scripts/deploy.sh on the server. Nothing
# removed from the manifests is deleted from the cluster: a workload taken out of them is deleted by hand (kubectl
# delete).

set -euo pipefail

readonly namespaces=(infra ecommerce observability)
readonly job_names=(kafka-init grafana-views keycloak-init)
# a pod's state that waiting can't change: its image can't be pulled, its container can't even be created
readonly hopeless='ImagePullBackOff|ErrImagePull|InvalidImageName|CreateContainerConfigError|CreateContainerError'\
'|RunContainerError|StartError'

# apply_secrets: each namespace's Secret, with the keys the manifests and the Jobs mount there (apply-secrets.sh) -
# prints what it wrote, and a line `changed <namespace> <key>` per secret whose value changed
apply_secrets() {
  # shellcheck source=export-env-files.sh
  source "${scripts}/export-env-files.sh"
  export_env_files "${env_files[@]}"
  printf '%s\n---\n%s\n' "${manifests}" "${job_manifests}" | bash "${scripts}/apply-secrets.sh" "${secrets_dir}"
}

# secret_keys_by_workload <namespace>: one line per workload of the namespace - kind/name, then the keys of the
# secrets its pods mount
secret_keys_by_workload() {
  local template='{range .items[*]}{.kind}/{.metadata.name}{" "}'
  template+='{range .spec.template.spec.volumes[*]}{.secret.items[*].key}{" "}{end}{"\n"}{end}'
  kubectl get deployments,statefulsets,daemonsets --namespace "$1" -o jsonpath="${template}"
}

# restart_changed < "changed <namespace> <key>" lines: a pod reads its secrets when it starts, so the workloads that
# mount a secret whose value changed are rolled out again - only those
restart_changed() {
  local _ namespace key workload keys
  while read -r _ namespace key; do
    [[ -n "${key}" ]] || continue
    while read -r workload keys; do
      if [[ " ${keys} " == *" ${key} "* ]]; then
        echo "--- ${key} changed: restarting ${namespace}/${workload}"
        kubectl rollout restart --namespace "${namespace}" "${workload}"
      fi
    done < <(secret_keys_by_workload "${namespace}")
  done
}

# pending_workloads: namespace/kind/name of every Deployment, StatefulSet and DaemonSet not yet rolled out and ready
pending_workloads() {
  local namespace workload
  for namespace in "${namespaces[@]}"; do
    while read -r workload; do
      [[ -n "${workload}" ]] || continue
      if ! kubectl rollout status --namespace "${namespace}" --watch=false "${workload}" 2> /dev/null \
          | grep -qE 'successfully rolled out|roll(ing update|ed out| out) complete'; then
        echo "${namespace}/${workload}"
      fi
    done < <(kubectl get deployments,statefulsets,daemonsets --namespace "${namespace}" -o name)
  done
}

# replaced_replica_sets: namespace/name of every ReplicaSet a Deployment is replacing - a revision older than its
# newest. Their pods go away once the new ones are ready, so one of them still crashing, from an earlier, broken
# revision, is no reason to stop.
replaced_replica_sets() {
  # one line per ReplicaSet: namespace, name, its Deployment, its revision
  local template='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}'
  template+='{.metadata.ownerReferences[0].name}{" "}{.metadata.annotations.deployment\.kubernetes\.io/revision}'
  template+='{"\n"}{end}'
  kubectl get replicasets --all-namespaces -o jsonpath="${template}" | awk '
    { line[NR] = $0; deployment = $1 "/" $3; if ($4 + 0 > newest[deployment]) newest[deployment] = $4 + 0 }
    END {
      for (i in line) {
        split(line[i], field, " ")
        if (field[4] + 0 < newest[field[1] "/" field[3]]) print field[1] "/" field[2]
      }
    }'
}

# stuck_pods: "<namespace> <pod> <waiting reason> <last termination reason>" of every pod of the current revisions
# that won't come up - in a hopeless state, or crashed again and again
stuck_pods() {
  # one line per pod: namespace, name, owner, and per container "<waiting reason>/<last termination reason>/<restarts>;"
  local container='{.state.waiting.reason}/{.lastState.terminated.reason}/{.restartCount};'
  local template='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.metadata.ownerReferences[0].name}'
  template+='{" "}{range .status.initContainerStatuses[*]}'"${container}"'{end}'
  template+='{range .status.containerStatuses[*]}'"${container}"'{end}{"\n"}{end}'
  kubectl get pods --all-namespaces -o jsonpath="${template}" \
    | REPLACED="$(replaced_replica_sets)" awk -v hopeless="${hopeless}" '
      BEGIN { n = split(ENVIRON["REPLACED"], list, "\n"); for (i = 1; i <= n; i++) replaced[list[i]] = 1 }
      !(($1 "/" $3) in replaced) {
        n = split($4, containers, ";")
        for (i = 1; i <= n; i++) {
          split(containers[i], state, "/")
          if (state[1] ~ hopeless || state[2] ~ hopeless || (state[1] == "CrashLoopBackOff" && state[3] >= 4)) {
            print $1 " " $2 " " state[1] " " state[2]
            break
          }
        }
      }'
}

# wait_for_rollout: every workload rolled out and ready - or a pod stuck where waiting can't help fails it at once, with
# that pod's state and last lines, instead of waiting out the 15 minutes
wait_for_rollout() {
  local deadline=$(( SECONDS + 900 )) pending stuck namespace pod _
  while true; do
    pending="$(pending_workloads)"
    if [[ -z "${pending}" ]]; then
      return
    fi

    stuck="$(stuck_pods)"
    if [[ -n "${stuck}" ]]; then
      echo "apply-manifests.sh: pods that won't come up:" >&2
      echo "${stuck}" >&2
      while read -r namespace pod _; do
        kubectl logs --namespace "${namespace}" "${pod}" --all-containers --tail 20 >&2 || true
      done <<< "${stuck}"
      exit 1
    fi

    if (( SECONDS > deadline )); then
      echo "apply-manifests.sh: not rolled out after 15 minutes:" ${pending} >&2
      kubectl get pods --all-namespaces >&2
      exit 1
    fi
    echo "waiting for:" ${pending}
    sleep 10
  done
}

# rerun_jobs: the previous run of the one-shot Jobs deleted, and the Jobs applied again - each one waited for until it
# completes
rerun_jobs() {
  local job
  kubectl delete --ignore-not-found --wait -k "${kubernetes_dir}/jobs"
  kubectl apply --server-side -k "${kubernetes_dir}/jobs"
  for job in "${job_names[@]}"; do
    if ! kubectl wait --namespace infra --for=condition=complete --timeout 10m "job/${job}"; then
      kubectl logs --namespace infra "job/${job}" --all-containers --tail 50 >&2 || true
      echo "apply-manifests.sh: the job ${job} didn't complete" >&2
      exit 1
    fi
  done
}

if (( $# < 2 )); then
  echo "usage: apply-manifests.sh <overlay> <secrets directory or \"\"> [file with variables ...]" >&2
  exit 2
fi
readonly overlay="$1"
readonly secrets_dir="$2"
shift 2
readonly env_files=("$@")

kubernetes_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly kubernetes_dir
readonly scripts="${kubernetes_dir}/scripts"

manifests="$(bash "${scripts}/render-manifests.sh" "${overlay}" "${env_files[@]}")"
readonly manifests
job_manifests="$(kubectl kustomize "${kubernetes_dir}/jobs")"
readonly job_manifests

echo '--- namespaces and secrets'
kubectl apply --server-side -f "${kubernetes_dir}/base/namespaces.yaml"
secrets_output="$(apply_secrets)"
grep -v '^changed ' <<< "${secrets_output}" || true

echo "--- manifests (${overlay})"
kubectl apply --server-side --force-conflicts -f - <<< "${manifests}"
restart_changed < <(grep '^changed ' <<< "${secrets_output}" || true)

echo '--- rollout'
wait_for_rollout

echo '--- jobs'
rerun_jobs

echo "--- ${overlay} applied"
