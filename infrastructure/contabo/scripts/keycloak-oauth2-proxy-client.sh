#!/usr/bin/env bash
#
# Once, at the move to Kubernetes (infrastructure/contabo/README.md, "Moving from Docker Compose"): gives the realm
# ecommerce of a database that existed before - Keycloak imports a realm file only into an empty one - the client
# oauth2-proxy of infrastructure/config/keycloak/realm-ecommerce.json, and deletes the gateway's client, which nothing
# uses any more. Run it on the server, in the repository's folder, once Keycloak runs in the cluster:
#
#   infrastructure/contabo/scripts/keycloak-oauth2-proxy-client.sh
#
# It changes nothing when the client is there already. The client's secret is the one oauth2-proxy has
# (secrets/oauth2_proxy_client_secret), read inside Keycloak's pod - it never appears on a command line.

set -euo pipefail

repository="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly repository
# k3s's kubeconfig on the server; another cluster's when KUBECONFIG names one
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

# the shop's address: https://<.env's DOMAIN>, unless SHOP_PUBLIC_URL names another one (e.g. the local cluster's)
domain="$(sed -n 's/^DOMAIN=//p' "${repository}/.env" 2> /dev/null | head -n 1)"
shop_url="${SHOP_PUBLIC_URL:-https://${domain}}"
if [[ "${shop_url}" == "https://" ]]; then
  echo "keycloak-oauth2-proxy-client.sh: no DOMAIN in ${repository}/.env" >&2
  exit 1
fi

# the client as the realm file has it, its placeholders filled
realm_file="${repository}/infrastructure/config/keycloak/realm-ecommerce.json"
client="$(sed -n '/"clientId": "oauth2-proxy"/,/^    },$/p' "${realm_file}" \
  | sed -e '1s/^/{\n/' -e '$s/},$/}/' -e "s|\${SHOP_PUBLIC_URL}|${shop_url}|g")"

kubectl exec --stdin --namespace infra deployment/keycloak -- bash -c '
  set -euo pipefail
  kcadm=/opt/keycloak/bin/kcadm.sh
  "${kcadm}" config credentials --config /tmp/kcadm.config --server http://localhost:8080 --realm master \
    --user admin --password "$(cat /run/secrets/keycloak_admin_password)" > /dev/null
  run() { "${kcadm}" "$@" --config /tmp/kcadm.config; }

  if [[ -n "$(run get clients -r ecommerce -q clientId=oauth2-proxy --fields id --format csv --noquotes)" ]]; then
    echo "the client oauth2-proxy exists already"
  else
    secret="$(cat /run/secrets/oauth2_proxy_client_secret)"
    sed "s|\${OAUTH2_PROXY_CLIENT_SECRET}|${secret}|" | run create clients -r ecommerce -f -
    echo "created the client oauth2-proxy"
  fi

  gateway="$(run get clients -r ecommerce -q clientId=gateway --fields id --format csv --noquotes)"
  if [[ -n "${gateway}" ]]; then
    run delete "clients/${gateway}" -r ecommerce
    echo "deleted the client gateway"
  fi
  rm -f /tmp/kcadm.config
' <<< "${client}"
