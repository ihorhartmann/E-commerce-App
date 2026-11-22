#!/usr/bin/env bash
#
# Prepares a fresh Ubuntu 24.04 server for the stack: k3s - a one-node Kubernetes - with cert-manager. The server is
# ordered by hand (Contabo), with the SSH key already in root's authorized_keys - the script turns password logins
# off. Run it as root, over SSH:
#
#   ssh root@<server> 'bash -s' < infrastructure/contabo/scripts/install.sh
#
# It stops at the first failing command and writes the marker file only as its very last step, so a missing marker
# means a failed installation. Every step can run again: after a fix, or a change, the script is simply re-run.

set -euo pipefail
trap 'echo "install.sh failed at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

# k3s (its own containerd, Traefik as the Ingress, local-path volumes) and cert-manager (Let's Encrypt's certificates),
# each at a pinned version: a new one is a change of this file.
readonly K3S_VERSION='v1.37.2+k3s1'
readonly CERT_MANAGER_VERSION='v1.21.3'

readonly SWAP_FILE=/swapfile
readonly SWAP_SIZE=4G
readonly MARKER_FILE=/var/lib/ecommerce/install.ok
# where the repository is cloned (infrastructure/contabo/README.md): the nightly backup runs its script
readonly REPOSITORY_DIR=/opt/ecommerce

export DEBIAN_FRONTEND=noninteractive

# apt may still be busy with the image's own first-boot updates: wait for its lock instead of failing on it
apt_get() {
  apt-get -o DPkg::Lock::Timeout=300 "$@"
}

echo '--- swap'
# five JVMs (the services, Keycloak, Kafka) start at once: swap turns a memory spike into a slow start instead of an
# OOM kill
if [[ ! -f "${SWAP_FILE}" ]]; then
  fallocate -l "${SWAP_SIZE}" "${SWAP_FILE}"
  chmod 600 "${SWAP_FILE}"
  mkswap "${SWAP_FILE}"
  echo "${SWAP_FILE} none swap sw 0 0" >> /etc/fstab
fi
swapon --show=NAME --noheadings | grep -qx "${SWAP_FILE}" || swapon "${SWAP_FILE}"
# use it only under real memory pressure
echo 'vm.swappiness = 10' > /etc/sysctl.d/90-swap.conf
sysctl --quiet --load /etc/sysctl.d/90-swap.conf

echo '--- ssh: keys only'
# sshd takes the first value it reads, so this file has to sort before the image's own (50-cloud-init.conf)
cat > /etc/ssh/sshd_config.d/00-keys-only.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
# Ubuntu starts sshd on the first connection (socket activation): until then its runtime directory, which the
# configuration check needs, doesn't exist, and there is no running service to reload
install -m 0755 -d /run/sshd
sshd -t
systemctl try-reload-or-restart ssh

echo '--- firewall'
# Everything but SSH and the web is closed - Kubernetes' API (6443) included: kubectl runs on the server itself, as
# root. Traefik takes 80 and 443 (k3s's service load balancer binds them on the host); every other Service is reached
# from inside the cluster only, or through `kubectl port-forward` over SSH. The pods' and the Services' networks are let
# through: a pod reaching the API server or another node's address comes in on the host's firewall too.
apt_get update
apt_get install --yes ufw
ufw default deny incoming
ufw default allow outgoing
ufw allow 22/tcp comment 'SSH'
ufw allow 80/tcp comment 'HTTP: the certificate challenge and the redirect to HTTPS'
ufw allow 443/tcp comment 'HTTPS'
ufw allow from 10.42.0.0/16 comment 'k3s: the pods'
ufw allow from 10.43.0.0/16 comment 'k3s: the Services'
ufw --force enable

echo '--- k3s'
# git: the server runs a clone of the repository, switched to the deployed tag (scripts/ecommerce-deploy); gettext-base:
# envsubst, for the site's values in the manifests (infrastructure/kubernetes/scripts/render-manifests.sh)
apt_get install --yes ca-certificates curl git gettext-base

# Before the first start: the kubeconfig root's alone; the Secrets encrypted in k3s's datastore on the disk (AES, with
# a key k3s generates itself - through the API they read as before, to whom may read them); no metrics server (nothing
# uses it); the containers' logs rotated by the kubelet - 10 MB, 3 files each - so they can't fill the disk.
install -m 0755 -d /etc/rancher/k3s
cat > /etc/rancher/k3s/config.yaml <<'YAML'
write-kubeconfig-mode: "0600"
secrets-encryption: true
disable:
  - metrics-server
kubelet-arg:
  - container-log-max-size=10Mi
  - container-log-max-files=3
YAML

# k3s's own installer, at the pinned version: a re-run with the same version changes nothing
if [[ "$(k3s --version 2> /dev/null | head -n 1)" != *"${K3S_VERSION}"* ]]; then
  curl --fail --silent --show-error --location https://get.k3s.io \
    | INSTALL_K3S_VERSION="${K3S_VERSION}" sh -s - server
fi
systemctl enable --now k3s
# root's kubectl (k3s's own) uses the cluster's kubeconfig by itself; the scripts call plain `kubectl`
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
until kubectl get nodes > /dev/null 2>&1; do sleep 2; done
kubectl wait --for=condition=Ready node --all --timeout=300s

echo '--- cert-manager'
kubectl apply --server-side --force-conflicts \
  -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
kubectl rollout status --namespace cert-manager --timeout 300s deployment/cert-manager
kubectl rollout status --namespace cert-manager --timeout 300s deployment/cert-manager-webhook
kubectl rollout status --namespace cert-manager --timeout 300s deployment/cert-manager-cainjector

echo '--- database backup'
# every night at 03:15 UTC, a dump of the database into /var/backups/ecommerce/postgres, two weeks of them kept
# (scripts/backup-postgres.sh); until the repository is cloned there is no script, which the journal says
cat > /etc/cron.d/ecommerce-backup <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
15 3 * * * root /bin/bash ${REPOSITORY_DIR}/infrastructure/contabo/scripts/backup-postgres.sh > /dev/null 2>&1 || logger -t ecommerce-backup "postgres backup failed, or its script is missing"
EOF
chmod 644 /etc/cron.d/ecommerce-backup

echo '--- verify'
kubectl version
kubectl get nodes
kubectl get pods --namespace cert-manager
swapon --show
install -m 0755 -d "$(dirname "${MARKER_FILE}")"
date --utc --iso-8601=seconds > "${MARKER_FILE}"
echo '--- install.sh finished'
