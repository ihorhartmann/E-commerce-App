#!/usr/bin/env bash
#
# Writes the Secret `secrets` of each namespace - the passwords, client secrets and keys its pods mount as files in
# /run/secrets - from the values at hand, and changes nothing else:
#
#   <the manifests> | apply-secrets.sh [directory]
#
# Which keys a namespace's Secret holds, the manifests on stdin say (rendered, the Jobs' too - apply-manifests.sh hands
# them over): every key of the Secret `secrets` a pod template there mounts (its volume's `items`), and only those - a
# new secret is declared where a pod mounts it, and a namespace gets only what its own pods use.
#
# Each value is the file <directory>/<key> - the server's secrets/, which
# infrastructure/contabo/scripts/generate-env-and-secrets.sh writes - or else the variable of the key's name in upper
# case (locally and in CI: example.env and .env, sourced by start-k3d-stack.sh). A missing or empty one fails it. The
# values never appear on the command line or in the output: they go to kubectl as files, from a folder only this user
# can read, removed at the end.
#
# The namespaces must exist (apply-manifests.sh creates them first). A pod reads its secrets when it starts, so a secret
# whose value changed is reported on a line of its own, `changed <namespace> <key>` - apply-manifests.sh restarts the
# pods that mount it. A Secret written for the first time reports nothing: no pod has read it yet.

set -euo pipefail

readonly secrets_dir="${1:-}"

# mounted_keys < manifests: one line "<namespace> <key>" per key of the Secret `secrets` a pod template mounts. Reads
# the YAML as `kubectl kustomize` writes it - two spaces per level, each object's metadata before its spec - where a
# mounted Secret looks like this:
#
#   metadata:
#     namespace: ecommerce
#   ...
#         - name: secret-files
#           secret:
#             items:
#             - key: postgres_password
#               path: DB_PASSWORD
#             secretName: secrets
mounted_keys() {
  awk '
    # the end of a `secret:` block: its keys, if it is the Secret `secrets`
    function end_secret() {
      if (in_secret && secret_name == "secrets") {
        n = split(keys, list, " ")
        for (i = 1; i <= n; i++) print namespace, list[i]
      }
      in_secret = 0
    }

    # the next object
    /^---/ { end_secret(); namespace = ""; in_metadata = 0; next }
    # a top-level field: metadata, or anything else
    /^[^ ]/ { end_secret(); in_metadata = ($0 == "metadata:") }
    in_metadata && /^  namespace: / { namespace = $2 }

    # inside a `secret:` block: a line indented no deeper than `secret:` ends it
    in_secret && /[^ ]/ { match($0, /^ */); if (RLENGTH <= secret_indent) end_secret() }
    in_secret && /^ *- key: / { keys = keys " " $3 }
    in_secret && /^ *secretName: / { secret_name = $2 }

    # a volume of a Secret begins
    /^ *secret:$/ {
      end_secret()
      match($0, /^ */)
      secret_indent = RLENGTH
      in_secret = 1
      keys = ""
      secret_name = ""
    }

    END { end_secret() }
  ' | sort -u
}

# value_file <key>: the file that holds the key's value - <directory>/<key>, or a copy of the variable KEY in the
# scratch folder
value_file() {
  local key="$1" name="${1^^}"
  if [[ -n "${secrets_dir}" && -s "${secrets_dir}/${key}" ]]; then
    echo "${secrets_dir}/${key}"
    return
  fi
  if [[ -z "${!name:-}" ]]; then
    echo "apply-secrets.sh: no value for ${name} -" \
      "neither ${secrets_dir:-<no directory>}/${key} nor the variable ${name}" >&2
    exit 1
  fi
  (umask 077 && printf '%s' "${!name}" > "${scratch}/${key}")
  echo "${scratch}/${key}"
}

# changed_keys <namespace> <key>=<file> ...: the keys the namespace's Secret already holds with another value - compared
# as the API gives them (base64), never printed
changed_keys() {
  local namespace="$1" key value pair
  shift
  local -A current=()
  while read -r key value; do
    [[ -n "${key}" ]] && current[${key}]="${value}"
  done < <(kubectl get secret secrets --namespace "${namespace}" --ignore-not-found \
    -o go-template='{{range $key, $value := .data}}{{$key}} {{$value}}{{"\n"}}{{end}}')

  for pair in "$@"; do
    key="${pair%%=*}"
    if [[ -n "${current[${key}]:-}" && "${current[${key}]}" != "$(base64 -w 0 < "${pair#*=}")" ]]; then
      echo "${key}"
    fi
  done
}

# write_secret <namespace> <key>=<file> ...: the namespace's Secret `secrets` with these keys - created, or replaced
write_secret() {
  local namespace="$1" pair
  shift
  local arguments=()
  for pair in "$@"; do
    arguments+=("--from-file=${pair}")
  done
  kubectl create secret generic secrets --namespace "${namespace}" "${arguments[@]}" --dry-run=client -o yaml \
    | kubectl apply --server-side --force-conflicts -f - > /dev/null
}

declare -A keys_of=()
while read -r namespace key; do
  keys_of[${namespace}]+=" ${key}"
done < <(mounted_keys)
if (( ${#keys_of[@]} == 0 )); then
  echo "apply-secrets.sh: the manifests on stdin mount no key of the Secret secrets" >&2
  exit 1
fi

scratch="$(umask 077 && mktemp -d)"
readonly scratch
trap 'rm -rf "${scratch}"' EXIT

for namespace in "${!keys_of[@]}"; do
  files=()
  for key in ${keys_of[${namespace}]}; do
    # an assignment of its own, so that a missing value stops the script (set -e)
    file="$(value_file "${key}")"
    files+=("${key}=${file}")
  done

  changed="$(changed_keys "${namespace}" "${files[@]}")"
  write_secret "${namespace}" "${files[@]}"

  echo "secrets of ${namespace}:" ${keys_of[${namespace}]}
  for key in ${changed}; do
    echo "changed ${namespace} ${key}"
  done
done
