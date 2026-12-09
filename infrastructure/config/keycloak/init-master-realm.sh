#!/bin/sh
# The master realm - Keycloak's own admins and its admin console - lives on Keycloak's admin address only
# (KC_HOSTNAME_ADMIN: a port-forward, or the local cluster's node port; the Ingress routes only the shop's and the
# staff's realms). Its frontend URL says so: without it, the admin console looks for the master realm's pages on the
# public address, which answers 404, and hangs at sign-in ("Timeout when waiting for 3rd party check iframe message").
#
# Keycloak creates the master realm itself, from no file - and a restored database brings its own - so this sets it
# at every deployment; setting it again changes nothing. Keycloak's REST API: the admin's token, the realm as it is,
# and the realm written back whole with the attribute set - an update replaces the realm's attributes with those it
# carries, so it carries all of them. It waits for Keycloak by retrying the first call. The password and the token
# reach curl in files, never on its command line.
set -eu

server="${KEYCLOAK_URL:?KEYCLOAK_URL is not set}"
frontend_url="${MASTER_FRONTEND_URL:?MASTER_FRONTEND_URL is not set}"

scratch="$(mktemp -d)"
trap 'rm -rf "${scratch}"' EXIT

attempt=0
until curl -fsS --max-time 10 -o "${scratch}/token.json" "${server}/realms/master/protocol/openid-connect/token" \
    --data-urlencode client_id=admin-cli --data-urlencode grant_type=password --data-urlencode username=admin \
    --data-urlencode password@/run/secrets/keycloak_admin_password; do
  attempt=$((attempt + 1))
  if [ "${attempt}" -ge 120 ]; then
    echo "init-master-realm.sh: no token from ${server} after 10 minutes" >&2
    exit 1
  fi
  echo "waiting for keycloak"
  sleep 5
done

token="$(sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' "${scratch}/token.json")"
if [ -z "${token}" ]; then
  echo "init-master-realm.sh: Keycloak's answer holds no access token" >&2
  exit 1
fi
printf 'Authorization: Bearer %s\n' "${token}" > "${scratch}/authorization"

curl -fsS --max-time 10 -o "${scratch}/realm.json" "${server}/admin/realms/master" -H @"${scratch}/authorization"
# the realm as one line of JSON (Keycloak writes it so): its attribute frontendUrl replaced, or added first
if grep -q '"frontendUrl":"' "${scratch}/realm.json"; then
  sed -i "s#\"frontendUrl\":\"[^\"]*\"#\"frontendUrl\":\"${frontend_url}\"#" "${scratch}/realm.json"
else
  sed -i "s#\"attributes\":{#\"attributes\":{\"frontendUrl\":\"${frontend_url}\",#" "${scratch}/realm.json"
fi
grep -q "\"frontendUrl\":\"${frontend_url}\"" "${scratch}/realm.json" || {
  echo "init-master-realm.sh: the realm's JSON has no attributes to set frontendUrl in" >&2
  exit 1
}

curl -fsS --max-time 10 -X PUT "${server}/admin/realms/master" -H @"${scratch}/authorization" \
  -H 'Content-Type: application/json' --data @"${scratch}/realm.json"
echo "the master realm's frontend URL: ${frontend_url}"
