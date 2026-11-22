#!/usr/bin/env bash
#
# The whole stack on this machine, in the k3d cluster `ecommerce` (../clusters/local/k3d.yaml) - locally and in CI:
#
#   infrastructure/kubernetes/scripts/start-k3d-stack.sh [--no-build] [service ...]
#
# 1. creates the cluster, unless it is there already, or starts it when it is stopped;
# 2. builds the images of our services, tagged `dev`, and imports them into the cluster - all of them, the services
#    named, or none (--no-build: those of an earlier run are still in the cluster);
# 3. applies overlays/local (apply-manifests.sh) with the values of example.env and .env - .env's win - and waits until
#    all of it runs; a service whose image was rebuilt is rolled out again.
#
# Run it again after a change: it is what the e2e tests' Gradle task e2eUp runs. Needs Docker, k3d and kubectl; on
# Windows it runs in Git Bash. delete-k3d-cluster.sh deletes the cluster.

set -euo pipefail

readonly cluster=ecommerce
readonly all_services=(inventory-service order-service payment-service shipping-service web-ui)

# require_tools: every program this needs is installed
require_tools() {
  local tool
  for tool in docker k3d kubectl envsubst; do
    if ! command -v "${tool}" > /dev/null; then
      echo "start-k3d-stack.sh: ${tool} is not installed" >&2
      exit 1
    fi
  done
}

# start_cluster: the cluster created, unless it is there already, or started when it is stopped - and kubectl's
# context
start_cluster() {
  if ! k3d cluster get "${cluster}" > /dev/null 2>&1; then
    echo "--- cluster ${cluster}"
    k3d cluster create --config "${kubernetes_dir}/clusters/local/k3d.yaml"
  # stopped - k3d cluster stop, or Docker shut down under it: SERVERS reads 0/1
  elif [[ "$(k3d cluster list "${cluster}" --no-headers | awk '{print $2}')" == 0/* ]]; then
    echo "--- cluster ${cluster}: starting it"
    k3d cluster start "${cluster}" --wait
  fi
  kubectl config use-context "k3d-${cluster}" > /dev/null
}

# build_images <service> ...: each service's image, tagged `dev`, built and imported into the cluster
build_images() {
  local service
  echo "--- images: $*"
  for service in "$@"; do
    docker build --tag "${service}:dev" "${repository}/app/${service}"
  done
  k3d image import --cluster "${cluster}" "${@/%/:dev}"
}

# running_services <service> ...: those of the services the cluster runs already
running_services() {
  local service
  for service in "$@"; do
    if kubectl get --namespace ecommerce "deployment/${service}" > /dev/null 2>&1; then
      echo "${service}"
    fi
  done
}

# export_stripe_webhook_secret: the secret `stripe listen` signs the webhooks it forwards with - the one the
# payment-service must check them against - as STRIPE_WEBHOOK_SECRET. Stripe changes it now and then, so it is asked
# for at every run, from the secret key of .env, rather than kept in .env; .env's STRIPE_WEBHOOK_SECRET is used only
# without the Stripe CLI or a test key. A variable of the environment wins over the files: it reaches
# apply-manifests.sh this way.
export_stripe_webhook_secret() {
  local stripe_key webhook_secret
  stripe_key="$(
    source "${kubernetes_dir}/scripts/export-env-files.sh"
    export_env_files "${env_files[@]}"
    printf '%s' "${STRIPE_SECRET_KEY:-}"
  )"
  if ! command -v stripe > /dev/null || [[ "${stripe_key}" != sk_test_* ]]; then
    return
  fi
  if webhook_secret="$(stripe listen --print-secret --api-key "${stripe_key}" 2> /dev/null)" \
      && [[ "${webhook_secret}" == whsec_* ]]; then
    export STRIPE_WEBHOOK_SECRET="${webhook_secret}"
    echo "--- stripe: the webhook secret of stripe listen"
  else
    echo "start-k3d-stack.sh: stripe listen --print-secret gave no webhook secret -" \
      ".env's STRIPE_WEBHOOK_SECRET is used" >&2
  fi
}

# restart_services <service> ...: each service rolled out again, and waited for - its image has the same tag `dev` as
# before, so Kubernetes sees no change by itself
restart_services() {
  local service
  for service in "$@"; do
    kubectl rollout restart --namespace ecommerce "deployment/${service}"
  done
  for service in "$@"; do
    kubectl rollout status --namespace ecommerce --timeout 10m "deployment/${service}"
  done
}

print_addresses() {
  cat <<'EOF'
--- the stack is up
  shop             http://localhost
  Keycloak         http://auth.localhost (admin console: http://localhost:8090)
  Grafana          http://grafana.localhost
  Kafka UI         kubectl port-forward -n infra svc/kafka-ui 9098:8080, then http://localhost:9098
  e2e tests        cd e2e_tests && ./gradlew test
EOF
}

build=true
services=()
for argument in "$@"; do
  case "${argument}" in
    --no-build) build=false ;;
    -*) echo "usage: start-k3d-stack.sh [--no-build] [service ...]" >&2; exit 2 ;;
    *) services+=("${argument}") ;;
  esac
done
if (( ${#services[@]} == 0 )); then
  services=("${all_services[@]}")
fi

repository="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly repository
readonly kubernetes_dir="${repository}/infrastructure/kubernetes"
env_files=("${repository}/example.env")
if [[ -f "${repository}/.env" ]]; then
  env_files+=("${repository}/.env")
fi
readonly env_files

require_tools
start_cluster

# the rebuilt services that run already: rolled out again by hand at the end; one that doesn't run yet starts with
# the new image anyway
rebuilt_running=()
if [[ "${build}" == true ]]; then
  build_images "${services[@]}"
  mapfile -t rebuilt_running < <(running_services "${services[@]}")
fi

export_stripe_webhook_secret
# the local Alertmanager mails nowhere (overlays/local/site.env), so a real SMTP password of .env stays out of it too:
# a variable of the environment wins over the files
ALERT_SMTP_PASSWORD=not-used-locally bash "${kubernetes_dir}/scripts/apply-manifests.sh" local "" "${env_files[@]}"
restart_services "${rebuilt_running[@]}"

print_addresses
