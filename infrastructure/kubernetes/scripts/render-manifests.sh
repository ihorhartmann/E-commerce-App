#!/usr/bin/env bash
#
# Prints the manifests of an overlay, the site's values in their placeholders - what apply-manifests.sh hands to
# kubectl:
#
#   render-manifests.sh <overlay> [file with variables ...]
#
# The overlay's site.env names the values of the ${SITE_...} placeholders, in terms of the variables of the files given
# (sourced in their order first: example.env and .env locally; the server's .env and versions.env in production). The
# images' ${IMAGE_PREFIX} and ${..._IMAGE_TAG} (overlays/contabo) come from those files directly. Nothing else is
# replaced: the ${...} of Keycloak's realm files and Alertmanager's templates are filled by those programs themselves.
#
# A placeholder left without a value fails it, rather than giving a pod an empty URL.
#
# The ConfigMaps' kustomization (base/configmaps) takes its files from outside its folder - infrastructure/config, and
# the web UI's glass.css: hence the load restrictor.

set -euo pipefail

readonly image_names=(IMAGE_PREFIX INVENTORY_SERVICE_IMAGE_TAG ORDER_SERVICE_IMAGE_TAG PAYMENT_SERVICE_IMAGE_TAG
  SHIPPING_SERVICE_IMAGE_TAG WEB_UI_IMAGE_TAG)

# site_names: the SITE_... variables the overlay's site.env sets, one per line
site_names() {
  grep -oE '^SITE_[A-Z0-9_]+' "${overlay_dir}/site.env"
}

# load_values <file> ...: the files' variables, then the overlay's site.env - the site's own values are always the
# overlay's, never one of the environment's
load_values() {
  local name
  export_env_files "$@"
  while IFS= read -r name; do
    unset "${name}"
  done < <(site_names)
  export_env_files "${overlay_dir}/site.env"
}

# check_placeholders <manifests> <name> ...: every placeholder of these names that the manifests use has a value, and
# the manifests use no ${SITE_...} that site.env doesn't name
check_placeholders() {
  local manifests="$1" name leftover
  shift
  for name in "$@"; do
    if [[ "${manifests}" == *"\${${name}}"* && -z "${!name:-}" ]]; then
      echo "render-manifests.sh: \${${name}} has no value -" \
        "set it in ${overlay_dir}/site.env or the files it refers to" >&2
      exit 1
    fi
  done
  if leftover="$(grep -oE '\$\{SITE_[A-Z0-9_]+\}' <<< "${manifests}" | sort -u \
      | grep -vxF -f <(printf '${%s}\n' "$@"))"; then
    echo "render-manifests.sh: placeholders no site.env names: ${leftover}" >&2
    exit 1
  fi
}

if (( $# < 1 )); then
  echo "usage: render-manifests.sh <overlay> [file with variables ...]" >&2
  exit 2
fi
readonly overlay="$1"
shift

kubernetes_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly overlay_dir="${kubernetes_dir}/overlays/${overlay}"
if [[ ! -f "${overlay_dir}/kustomization.yaml" ]]; then
  echo "render-manifests.sh: no overlay ${overlay} in ${kubernetes_dir}/overlays" >&2
  exit 2
fi

# shellcheck source=export-env-files.sh
source "${kubernetes_dir}/scripts/export-env-files.sh"
load_values "$@"

mapfile -t names < <(site_names)
names+=("${image_names[@]}")

manifests="$(kubectl kustomize --load-restrictor LoadRestrictionsNone "${overlay_dir}")"
check_placeholders "${manifests}" "${names[@]}"
# only these placeholders: every other ${...} stays as it is
envsubst "$(printf '${%s} ' "${names[@]}")" <<< "${manifests}"
