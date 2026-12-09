# Production on a Contabo VPS

The whole stack on one server (Ubuntu 24.04), in k3s - a one-node Kubernetes - from the manifests of
`infrastructure/kubernetes/overlays/contabo`. The shop is on `https://<DOMAIN>`, Keycloak's sign-in pages on
`https://auth.<DOMAIN>`, Grafana on `https://grafana.<DOMAIN>` - signed in through Keycloak's `internal` realm: you as
`admin`, visitors as the published `observer` (a viewer). Everything else - Kafka UI, Alloy, Keycloak's admin console and
master realm, Postgres - only through `kubectl port-forward` over SSH (section 5).

```text
internet ──80/443──> Traefik ──> oauth2-proxy (/oauth2/*; forward auth of the API's cookie requests)
                          ├──> services (/api/v1/orders, /products, /shipments, the Stripe webhook)
                          ├──> web-ui (nginx, static files: everything else on the shop's host)
                          ├──> keycloak (/realms/ecommerce, /realms/internal, /resources only)
                          └──> grafana
```

The server is ordered by hand in Contabo's panel (no Terraform: its provider is unreliable, and creating a server
through it buys a contract). DNS: A records for `@`, `www`, `auth` and `grafana` pointing at the server's IP.

## 1. Preparing the server (once)

```bash
ssh root@<server> 'bash -s' < infrastructure/contabo/scripts/install.sh
```

Swap, SSH with keys only, ufw (22, 80, 443 - not Kubernetes' API: `kubectl` runs on the server, as root), k3s and
cert-manager at the versions pinned in the script, with the kubelet rotating the containers' logs, the nightly
database backup (section 6). It can be run again after a change. On the server `kubectl` is k3s's own, with the
cluster's kubeconfig (`/etc/rancher/k3s/k3s.yaml`).

## 2. The repository, `.env` and `secrets/`

The manifests and the configuration files the cluster mounts (`infrastructure/kubernetes`, `infrastructure/config/`)
come from a clone of the repository, e.g. in `/opt/ecommerce`. Then, in that folder:

```bash
infrastructure/contabo/scripts/generate-env-and-secrets.sh
```

It writes `.env` from `example.env` and `prod.example.env` - the configuration, with no secret in it - and
`secrets/`, one file per password, client secret and key, which every deployment turns into the namespaces'
Kubernetes Secrets, mounted as files in `/run/secrets` (`infrastructure/kubernetes/scripts/apply-secrets.sh`); no
environment variable holds one. `.env` and `secrets/` are readable by root only. It generates the passwords and client secrets and lists what is left to fill in by hand (`nano <file>`):
in `.env` `DOMAIN`, Stripe's publishable key and the alert emails' Gmail account (the services' versions are set
by every deployment, from `versions.env`: section 3); in `secrets/` Stripe's **test-mode** secret key
(`stripe_secret_key`), the webhook's signing secret (`stripe_webhook_secret`) and the Gmail App Password
(`alert_smtp_password`). It never changes a secret that is already set - Postgres keeps the password it was
initialized with - and moves the secrets of a `.env` from before `secrets/` existed into their files. Keep a copy
of `secrets/` in a password manager: without it a new server needs every secret issued again.

The shop's admin (`admin` in the `ecommerce` realm) signs in with `secrets/app_admin_password`; the demo clients and
couriers with the password `demo` (the repository's README). The realm's clients for the e2e tests and Postman are
off.
Grafana's admin (`admin` in the `internal` realm) signs in with `secrets/internal_admin_password`.

`secrets/stripe_webhook_secret` holds the signing secret of the webhook endpoint in the Stripe dashboard (test mode):
Developers → Webhooks → Add destination, events from your account, API version `2026-05-27.dahlia` (the one
`stripe-java` in payment-service is built for), the events `payment_intent.succeeded`,
`payment_intent.payment_failed` and `refund.updated`, a Snapshot payload, the URL
`https://<DOMAIN>/api/v1/webhooks/stripe`; then Signing secret → Reveal. Stripe can reach it only once the real
certificates are issued (section 4). "Send test event" answers 200 when the secret is right - the test event's
PaymentIntent is unknown, which the service acknowledges - and 400 when it isn't.

## 3. Releases, deployment, rollback

Two kinds of version, both git tags of commits on `main`:

* **a service's version**, `order-service/v1.3.0`: that service's code, built into `order-service:v1.3.0` in GHCR;
* **a platform version**, `v1.4.0`: what runs on the server - the manifests and configuration of that commit, and
  the version of each service its `versions.env` names.

| Workflow | Started by | Does |
|---|---|---|
| Create Service Release (No Deployment) (`service-release.yml`) | pushing a tag `<service>/vX.Y.Z` | Build Images for that service only, a GitHub release of the service listing the commits that changed `app/<service>/` since its previous tag, and its new version in `versions.env` on the pull request `release/versions` - nothing deployed |
| Create Platform Release and Deploy (`platform-release.yml`) | pushing a tag `vX.Y.Z` | checks that every image of `versions.env` is in GHCR, a GitHub release listing the versions and the changes since the previous platform release, then Deploy |
| Deploy (`deploy.yml`) | Create Platform Release and Deploy, and Provision; by hand with an earlier platform tag to **roll back** | `ecommerce-deploy <tag>` on the server, over SSH |
| Provision (`provision.yml`) | by hand only | a server from scratch: `install.sh`, the clone, `.env` and `secrets/` with the values only a person knows, the deploy key; then Deploy |

A release, in this order:

```bash
git checkout main && git pull
git tag order-service/v1.3.0 && git push origin order-service/v1.3.0      # one or more services
# wait for the pull request "Service versions for the next release" (release/versions): full suite, merge
git checkout main && git pull
git tag -a v1.4.0 -m "v1.4.0" && git push origin v1.4.0                    # deploys the merged versions
```

(a platform release can also be published on GitHub's page, Releases → Draft a new release, with a new tag on `main`).
Push each service's tag on its own (`git push origin <tag>`, one after the other): GitHub starts no workflow at all for
a push of more than three tags. Several services' tags pushed one after the other add their lines to the same pull
request, however many there are; merge it once all of them have. Once it is merged or closed, the next service's tag starts a new one from `main` - closing it
unmerged drops its versions. A platform tag put on a commit
before that pull request is merged deploys the versions of that commit - the old ones - so tag `main` after the merge.
A change of the configuration only (Grafana, the routes, a third-party image's version) needs no service tag: merge it and
push a platform tag. Versions follow semantic versioning: `MAJOR` for a change that breaks what was there, `MINOR` for
a feature, `PATCH` for a fix. A version is built once - its images are never replaced - so a rollback gets exactly what
ran before: Actions → Deploy → Run workflow, the earlier platform tag, which brings back its configuration and its
service versions together.

A tag pushed with others and never released (no run in Actions) is pushed again after deleting it on GitHub:
`git push origin --delete <tag>`, then `git push origin <tag>`.

`ecommerce-deploy <tag>` (`scripts/ecommerce-deploy`, installed in `/usr/local/sbin`) switches the clone to the tag and
runs that version's `scripts/deploy.sh`: the variables and secrets the release adds (`generate-env-and-secrets.sh`),
then `infrastructure/kubernetes/scripts/apply-manifests.sh contabo`: the namespaces' Secrets from `secrets/`, the
manifests of `overlays/contabo` with the values of `.env` and the images' versions of `versions.env`, applied - only a
workload whose image or configuration changed is rolled out again (a ConfigMap's name carries its content's hash) - a
wait until everything is rolled out and ready (a pod that crashes again and again, or whose image can't be pulled, fails
it at once, with its logs), the one-shot jobs run again (`kafka-init`, `grafana-views`, `keycloak-init`), and the
shop, Keycloak and Grafana checked from the internet. It can be run by hand on the server too. A changed realm file is
the one thing it doesn't apply - Keycloak imports a realm once - so the run warns about it; apply the change in the admin console or by importing the realm again.

### What GitHub needs (once)

Two SSH keys, made for this and nothing else - not your own:

```bash
ssh-keygen -t ed25519 -N '' -C 'ecommerce deploy' -f deploy_key
ssh-keygen -t ed25519 -N '' -C 'ecommerce provision' -f provision_key
ssh-keyscan -t ed25519 <server-ip>          # the server's host key, for SSH_KNOWN_HOSTS
```

Settings → Environments: `production` and `provision` (for `provision`, "Required reviewers" makes every run wait for
your approval). Then:

| Where | Name | Kind | Value |
|---|---|---|---|
| repository | `SERVER_HOST` | variable | the server's IP address |
| repository | `DOMAIN` | variable | the shop's domain, e.g. `ihorhartmann.com` |
| repository | `SSH_KNOWN_HOSTS` | secret | the `ssh-keyscan` line |
| `production` | `DEPLOY_SSH_KEY` | secret | `deploy_key` (the private key) |
| repository | `VERSIONS_PR_TOKEN` | secret | a fine-grained personal access token for this repository only - Contents and Pull requests: Read and write - for the pull request `release/versions` (one made with the workflow's own token would start no full suite) |
| `provision` | `PROVISION_SSH_KEY` | secret | `provision_key` (the private key) |
| `provision` | `DEPLOY_SSH_PUBLIC_KEY` | variable | `deploy_key.pub` |
| repository | `STRIPE_SECRET_KEY`, `STRIPE_PUBLISHABLE_KEY` | secrets | Stripe's test-mode keys - there already, for the e2e tests |
| `provision` | `STRIPE_WEBHOOK_SECRET` | secret | the signing secret of production's webhook endpoint (section 2) - not the repository's one, which the e2e tests' Stripe CLI uses: the environment's secret takes its place here |
| `provision` | `ALERT_SMTP_PASSWORD` | secret | the Gmail App Password |
| `provision` | `ALERT_SMTP_USERNAME`, `ALERT_EMAIL_FROM`, `ALERT_EMAIL_TO` | variables | as in `.env` |
| `provision` | `ACME_CA` | variable | optional: `https://acme-v02.api.letsencrypt.org/directory` for real certificates at once |

`provision_key.pub` goes into root's `authorized_keys` - on a new server through Contabo's panel when ordering it, on
this one by hand. The deploy key gets there through Provision (`provision.sh`), restricted to `ecommerce-deploy`: it
can't open a shell. The passwords and client secrets are generated on the server and never leave it; GitHub keeps only
what a person has to type. A reinstalled server has a new host key: update `SSH_KNOWN_HOSTS` first.

## 4. Certificates

cert-manager orders them from Let's Encrypt (`infrastructure/kubernetes/overlays/contabo/tls.yaml`): one per host,
renewed by itself. From the **staging** CA while `ACME_CA` is empty: browsers warn about them (accept the warning for
`<DOMAIN>`, `auth.<DOMAIN>` and `grafana.<DOMAIN>`), but a misconfiguration retried many times can't hit the real CA's
rate limits. Once the staging certificates are issued (`kubectl get certificates -A` shows them `READY`), switch to
the real CA - the next deployment orders the real ones:

```bash
sed -i 's#^ACME_CA=.*#ACME_CA=https://acme-v02.api.letsencrypt.org/directory#' .env
kubectl delete secret --namespace ecommerce shop-tls; kubectl delete secret --namespace infra auth-tls
kubectl delete secret --namespace observability grafana-tls
ecommerce-deploy <the deployed tag>
```

## 5. The tools, through `kubectl port-forward`

Nothing but Traefik is reachable from outside; on the server `kubectl port-forward` opens a Service on the server's
`127.0.0.1`, which an SSH tunnel brings to your machine:

```bash
ssh -L 9098:127.0.0.1:9098 -L 12345:127.0.0.1:12345 -L 8090:127.0.0.1:8090 -L 5432:127.0.0.1:5432 <server>
# on the server, in that session:
kubectl port-forward -n infra svc/kafka-ui 9098:8080 & kubectl port-forward -n observability svc/alloy 12345:12345 &
kubectl port-forward -n infra svc/keycloak 8090:8080 & kubectl port-forward -n infra svc/postgres 5432:5432
```

| What | URL |
|---|---|
| Kafka UI | http://localhost:9098 |
| Alloy | http://localhost:12345 |
| Keycloak admin console (`admin` / `secrets/keycloak_admin_password`) | http://localhost:8090/admin |
| Postgres (`ecommerce` / `secrets/postgres_password`) | localhost:5432 |

The pods themselves: `kubectl get pods -A`, `kubectl logs -n <namespace> <pod>` - or Grafana's logs, which keep them.

## 6. Database backups

Every night at 03:15 UTC cron (`/etc/cron.d/ecommerce-backup`, put in place by `install.sh`) runs
`scripts/backup-postgres.sh`: a dump of the whole database - every service's schema and Keycloak's - into
`/var/backups/ecommerce/postgres/ecommerce-<date>_<time>.dump` (readable by root only), in `pg_dump`'s custom format,
made inside the postgres pod. A dump is kept only once `pg_restore` can read it, and the dumps older than 14 days are
deleted only after a new one has succeeded. The backups are on the server itself: they cover a mistake or a bad
migration, not the loss of the server.

```bash
journalctl -t ecommerce-backup                                  # what each run did, or why it failed
infrastructure/contabo/scripts/backup-postgres.sh               # a backup right now, e.g. before a risky change
```

A restore replaces what is in the database with the dump's content. Stop the workloads that write to it first, then:

```bash
kubectl scale --namespace ecommerce deployment --all --replicas 0
kubectl scale --namespace infra deployment/keycloak --replicas 0
kubectl exec --stdin --namespace infra statefulset/postgres -- \
  sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists' < /var/backups/ecommerce/postgres/<file>.dump
ecommerce-deploy <the deployed tag>                             # everything back as the release has it
```

One schema only - a service's own data - with `--schema <name>` (e.g. `--schema orders`) added to `pg_restore`, and
only that service stopped. To look into a dump without touching anything, restore it into a scratch database
(`createdb restore_check`, `pg_restore -d restore_check`, `dropdb restore_check`).

## 7. Moving from Docker Compose (once)

The server ran the Docker Compose stack before (the platform releases up to v0.2.1). The move is done by hand, once,
from a commit of `main` - no platform release yet: the Create Platform Release workflow deploys to a server that runs
Kubernetes already, so the release comes last, once the move works, and changes nothing on the server (the same
images, the same manifests). It takes a short downtime - the shop is down from step 3 to step 7 - and keeps the data:
the database moves, Kafka starts empty (nothing in it is needed once every message is consumed and the DLTs are empty:
a message not yet sent waits in an outbox table, which moves with the database), the telemetry starts anew.

Do it in one go: the nightly backup runs the clone's `backup-postgres.sh`, which, once the clone is on the new commit,
expects Kubernetes.

1. **Before, in GitHub.** The web UI's release (`web-ui/vX.Y.Z`: it signs in through oauth2-proxy, which the old one
   can't), and its pull request into `main` merged - `versions.env` names the images the move deploys. In Contabo's
   panel, a snapshot of the server.
2. **Nothing in flight.** In Grafana: no outbox message waiting, no message in a DLT (the Overview dashboard). Stop
   taking orders a few minutes before, if need be.
3. **The last dump and Docker down**, on the server in `/opt/ecommerce`, still on the old release. First every message
   consumed: `LAG` 0 in every row (`dlt-redrive`'s too - its lag is what waits in the DLTs), or else wait a moment and
   look again - a message sent but not yet consumed is in Kafka only, and wouldn't move:
   ```bash
   docker compose exec kafka /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 \
     --describe --all-groups
   infrastructure/contabo/scripts/backup-postgres.sh
   docker compose down          # the containers only: the volumes stay, for a way back
   systemctl disable --now docker docker.socket
   ```
4. **The new code, k3s and cert-manager** - `main`'s commit checked out, its `install.sh`:
   ```bash
   previous="$(git rev-parse HEAD)"
   git fetch && git checkout --detach origin/main
   bash infrastructure/contabo/scripts/install.sh
   ```
5. **The first deployment** - an empty database, Keycloak's realms imported anew. What `ecommerce-deploy` runs, which
   takes version tags only:
   ```bash
   bash infrastructure/contabo/scripts/deploy.sh "$(git rev-parse --short HEAD)" "${previous}"
   ```
6. **The data**: the dump of step 3 restored over it (section 6, "A restore"; `deploy.sh` as in step 5 in place of
   `ecommerce-deploy`). Keycloak keeps the realms of the dump - its users, their passwords and sessions - which have
   the gateway's client instead of oauth2-proxy's:
   ```bash
   infrastructure/contabo/scripts/keycloak-oauth2-proxy-client.sh
   ```
7. **Check**: `kubectl get pods -A` all running, the shop signs in and out, an order is placed and paid, Grafana shows
   the new logs and metrics. The certificates come from Let's Encrypt's staging CA first (section 4): once they are
   `READY`, switch to the real one.
8. **The release**: Create Platform Release, from that commit of `main`. Its deployment finds everything as it is.

A fix the move needs: pushed to `main`, then on the server `git fetch && git checkout --detach origin/main` and
step 5's `deploy.sh` again.

**The way back** while the Compose volumes are still there: `systemctl disable --now k3s`,
`systemctl enable --now docker`, `git checkout --detach "${previous}"` (the old release), `docker compose up -d` -
with the database as it was at step 3; an order placed since then exists only in the cluster's database (restore a
dump of it, section 6, if it matters). Or the snapshot of step 1. After a week without needing it:
`docker volume prune --all`, `apt-get purge docker-ce`.
