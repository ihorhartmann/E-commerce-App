#!/usr/bin/env bash
#
# The deployment of a platform release, once ecommerce-deploy has switched the repository to its tag - run by that
# script only, never on its own:
#
#   deploy.sh <tag> <the commit deployed before>
#
# Its lines starting with ::warning:: or ::error:: become annotations of the GitHub Actions run that started it.

set -euo pipefail
trap 'echo "::error::deploy.sh failed at line ${LINENO}: ${BASH_COMMAND}"' ERR

readonly tag="$1"
readonly previous="$2"

cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
readonly scripts=infrastructure/contabo/scripts
# k3s's kubeconfig, root's only (install.sh)
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

echo "--- deploying ${tag} (was $(git describe --tags --always --match 'v*' "${previous}"))"

# the entry point of this release, for the next deployment
install -m 0755 "${scripts}/ecommerce-deploy" /usr/local/sbin/ecommerce-deploy

echo '--- configuration'
# a variable or a secret this release adds is added too; nothing that is set is ever changed
configuration="$(bash "${scripts}/generate-env-and-secrets.sh")"
echo "${configuration}"
if grep -q '^still to fill in by hand' <<< "${configuration}"; then
  echo "::error::values only a person knows are missing on the server (listed above) - the Provision workflow sets them"
  exit 1
fi
# the version of each of our services, from versions.env of this tag (overlays/contabo takes the images' tags from
# it): a service whose version is new is rolled out again, the others keep running as they are
while IFS='=' read -r variable version; do
  [[ "${variable}" =~ ^[A-Z_]+_IMAGE_TAG$ ]] || continue
  if [[ ! "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "::error::versions.env: ${variable}=${version} is no version"
    exit 1
  fi
  echo "${variable}=${version}"
done < versions.env

# The manifests of overlays/contabo with the values of .env and versions.env, the secrets from secrets/. A pod whose
# configuration changed is rolled out again (the ConfigMaps' names carry their content's hash), the rest keeps
# running; then the one-shot jobs run again.
bash infrastructure/kubernetes/scripts/apply-manifests.sh contabo secrets .env versions.env

# Keycloak imports a realm only once, when it doesn't exist yet: a changed realm file is applied by hand
changed="$(git diff --name-only "${previous}" HEAD -- infrastructure/config/)"
if grep -q '^infrastructure/config/keycloak/realm-.*\.json$' <<< "${changed}"; then
  echo "::warning::a realm file changed in ${tag} - Keycloak won't import it again by itself: apply the change by hand (infrastructure/contabo/README.md)"
fi

echo '--- from the internet'
domain="$(sed -n 's/^DOMAIN=//p' .env | head -n 1)"
check() {
  local url="$1"
  for _ in {1..30}; do
    if curl --silent --fail --output /dev/null --max-time 10 "${url}"; then
      echo "ok: ${url}"
      return 0
    fi
    sleep 5
  done
  echo "::error::${url} doesn't answer"
  return 1
}
check "https://${domain}/"
check "https://auth.${domain}/realms/ecommerce/.well-known/openid-configuration"
check "https://grafana.${domain}/api/health"

echo "--- ${tag} deployed"
