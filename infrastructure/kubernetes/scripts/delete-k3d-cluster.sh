#!/usr/bin/env bash
#
# Deletes the local k3d cluster `ecommerce` with everything in it - the databases and Kafka's messages too:
#
#   infrastructure/kubernetes/scripts/delete-k3d-cluster.sh
#
# To keep the data but free the memory, stop it instead: k3d cluster stop ecommerce (and k3d cluster start ecommerce).

set -euo pipefail

k3d cluster delete ecommerce
