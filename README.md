# openddil-helm

Helm chart + runtime bundle image for deploying the OpenDDIL Tactical
Telemetry Edge demo to a Kubernetes cluster. Ports the docker-compose
stack at `../openddil-demo/` to k8s.

## Layout

```
openddil-helm/
├── README.md                          (this file)
├── bundle/                            Runtime bundle image (alpine + COPYs)
│   ├── Dockerfile
│   └── .dockerignore
├── openddil-demo/                     The Helm chart itself
│   ├── Chart.yaml
│   ├── values.yaml
│   └── templates/
│       ├── _helpers.tpl
│       ├── NOTES.txt
│       └── <one yaml per concern>
└── scripts/
    ├── build-bundle.sh                Build + push the runtime bundle image
    └── publish-chart.sh               Package + push the chart as OCI artifact
```

## Prerequisites

- k8s 1.27+ with a default StorageClass that supports `ReadWriteOnce`
- An ingress controller (NGINX, Traefik, etc.) if `ingress.enabled=true`
- Pull access to `ghcr.io/edgy-solutions/openddil/*` (public, or via
  imagePullSecret if pulling from a mirror)
- **Image digests, for a reproducible install.** The chart's defaults are
  `:latest` tags, so installing the same chart version twice can run
  different code. Pin every image by digest in a values file, then check
  it with `scripts/check-image-pins.sh ./openddil-demo -n openddil -f
  <your values files>`. That check names every image the render leaves unpinned.
- **The TLS Secret, before `helm install`, when `ingress.tls` is set.** The
  chart never creates it. Create the namespace, then the Secret
  (`kubectl -n openddil create secret tls <ingress.tls[].secretName>
  --cert=... --key=...`), then install. The certificate must cover
  `ingress.host` and every `publicOrigin` host (`releasability.publicOrigin`,
  and each `edges[]`/`regions[]` entry that sets one). A wildcard covers all
  of them.
- **DNS for `ingress.host` and every `publicOrigin` host, both from browsers
  AND from inside the cluster.** Each `publicOrigin` is also the OIDC issuer
  and redirect origin, and in-cluster components call it by name. A record
  that resolves only on operators' machines (an `/etc/hosts` line) is
  enough for the browser but not for the pods. Point every one of these hosts
  at the ingress controller.

## Image-build flow (where do the images come from?)

Every per-service image (`frontend`, `cm-service`, `logistics-fusion-
service`, `asset-registry-service`, `projector`, `sensor-ingest`,
`faust-edge`, `faust-regional`, `hub-restate-projector`) is built and
published to ghcr.io by a GitHub
Actions workflow living in **its own service repo** — typically
`.github/workflows/docker-build.yml`, triggered on push to `master`.
The helm chart pulls those images by tag (`global.imageTag`, default
`latest`). You don't build them locally — push the service repo to
GitHub and GHA does it.

The ONE exception is `runtime-bundle` — see below. It's a multi-repo
image with no GHA workflow yet.

## One-time: build and publish the runtime bundle image

The bundle image bakes content from four sibling OSS repos that
docker-compose bind-mounts. It needs to be built once per content change
and published to a registry the cluster can pull from. There's no GHA
workflow for it yet (it'd need a multi-repo checkout), so for now it's
a local build.

Layout the build context expects (siblings under one parent):
```
~/git/openddil/
├── openddil-contracts/      ← bundled (proto, ontology, gen, bootstrap, baselines)
├── openddil-stack/          ← bundled (schema, electric)
├── openddil-tactical-agents/← bundled (hub/restate_hub.py only)
├── openddil-demo/           ← bundled (configs, dynamic-mappings)
└── openddil-helm/           ← this repo
```

Build + push:
```bash
cd ~/git/openddil
./openddil-helm/scripts/build-bundle.sh v0.1.0
```

This tags `ghcr.io/edgy-solutions/openddil/runtime-bundle:v0.1.0` (plus
`:latest`) and pushes both. Pass a different version on subsequent runs.

## Install the chart

From local checkout:
```bash
helm install openddil ./openddil-helm/openddil-demo \
  --namespace openddil --create-namespace \
  --set ingress.host=openddil.mycluster.local
```

From OCI registry (after `publish-chart.sh` has been run):
```bash
helm install openddil oci://ghcr.io/edgy-solutions/openddil/charts/openddil-demo \
  --version 0.1.0 \
  --namespace openddil --create-namespace
```

## ⚠ Upgrading an EXISTING cluster: one-time Atlas re-baseline (2026-08-08)

**Applies only to clusters installed before 2026-08-08. Fresh installs
can ignore this entirely.**

Migration `20260520010000_phase7_asset_capability_state.sql` had a
**comment line** reworded to match the standardized weapons-capability
naming. Atlas checksums migration file *content*, so the file's hash
changed and `atlas.sum` was regenerated.

**The DDL is byte-identical** — same table, columns, indexes,
constraints. Nothing needs re-applying, and the schema in an existing
database is already correct.

**What will happen if you do nothing:** the schema-init job's
`atlas migrate apply` will report a **checksum mismatch** against the
revision it recorded when that migration was first applied, and the
upgrade stops.

**Fix — re-baseline that one revision** (safe by construction here,
because the DDL did not change):

```bash
# inspect the recorded revision first
kubectl -n <ns> exec <release>-postgres-hq-0 -- \
  psql -U <user> -d openddil -c \
  "SELECT version, description, hash FROM atlas_schema_revisions.atlas_schema_revisions
     WHERE version = '20260520010000';"

# then re-baseline to the current file hash
atlas migrate set 20260520010000 \
  --dir file://openddil-stack/schema/migrations \
  --url "postgres://<user>:<pass>@<host>:5432/openddil?sslmode=disable"
```

This notice lives here rather than only in the commit body deliberately:
a next-deploy-breaks condition recorded where nobody looks until after
the error fires is the failure pattern this project has already been
bitten by. Provenance for the change is in `openddil-stack` commit
`9027dbe`.

## Common adjustments via values.yaml

| Want to | Change |
|---|---|
| Different image registry (mirror) | `global.imageRegistry: registry.mycorp.local` |
| Smaller footprint | Drop entries from `edges:` / `regions:` lists |
| BYO Postgres | `postgresHq.enabled: false` + `externalPostgresql.host: ...` (TODO) |
| Different storage class | `persistence.storageClass: fast-ssd` |
| Disable ingress | `ingress.enabled: false` (use port-forward) |
| Apache Kafka (Strimzi) instead of Redpanda | `broker.kind: kafka`. Draft: needs the Strimzi operator and its CRDs in the cluster (not installed by the chart). Renders a Kafka, a KafkaNodePool and the KafkaTopics per broker under the same Service names; no topic-init Jobs. `scripts/` tools that run `rpk` in a broker pod do not apply to it. Switching a release that is already installed is not a migration: changing `broker.kind` on a live release removes the other kind's broker workloads, leaves their volume claims behind, and carries over no topic data and no consumer offsets, so treat it as a fresh install. The `OUTSIDE` listener is not rendered with `kafka`. The operator-managed pods use the operator's own images, so `global.imageRegistry`, the mirror list and the images-pullable hook do not cover them. The operator must be installed first and must watch the release's namespace; without its resource kinds, Helm refuses the install with a "no matches for kind" error before anything is applied. One broker per pool, node id 0: the uplink advertisement is written for broker 0, and if the operator gave the pod another id it would not apply. `scripts/check-kafka-node-ids.sh` reads each pool's ids after an install and fails when one is not 0; run it before any sever. The Strimzi topic operator holds each topic to the rendered spec, so a change made by hand to a topic's partitions or configuration is reverted; make the change in the chart's values. It works the other way too: a later change to a topic's spec, in the chart or in the values, alters the live topic at the next upgrade, and a spec that is dropped removes its KafkaTopic, on which the operator can delete the topic and its data. This has not been run against an operator. |

## Publishing the chart as an OCI artifact

**Automated (GHA-driven, the normal path)**: every push to `master` that
touches `openddil-demo/**` (or the workflow file itself) triggers
`.github/workflows/publish-chart.yml`. It lints, packages, and pushes
the chart at the version in `Chart.yaml` to
`oci://ghcr.io/edgy-solutions/openddil/charts/openddil-demo`. Verifies
by re-pulling. No manual step — just bump `version:` in `Chart.yaml`
and push.

**Manual (local dev iteration)**:
```bash
./openddil-helm/scripts/publish-chart.sh
```
Same destination + behavior, but local-build-and-push. Requires
`gh auth login` or `docker login ghcr.io` for write access.

## Known smells / follow-ups

- **`hub-restate-projector` image divergence**: the published image bakes
  `hub_restate_projector.py`, but docker-compose runs `restate_hub.py`
  via bind mount. Helm preserves the docker-compose runtime behavior by
  mounting `restate_hub.py` from the bundle. Long-term fix: decide which
  script is canonical and bake the right one into the image in
  `openddil-tactical-agents`.

- **External DIS UDP ingress is opt-in**. `sensorIngest.externalAccess.
  enabled=false` by default — services are ClusterIP, no NodePort. If an
  external simulator needs to push UDP into the cluster, flip it on (and
  widen `--service-node-port-range` if your defaults are 30000-32767 only).

- **Customer overlay (sim-a feed) not yet ported** — first-cut OSS only.
  Pattern is identical (a second connect deployment + amqp producer);
  follow-up to layer in.

- **No GHA workflow for the runtime-bundle image yet**. Building it
  requires checking out four sibling repos (openddil-contracts,
  openddil-stack, openddil-tactical-agents, openddil-demo) side-by-side
  in the build context, which is more than a single `actions/checkout`
  step. Doable (multiple `actions/checkout@v4` with `repository:` and
  `path:`), just not yet written. Until then, the bundle image is a
  local build via `scripts/build-bundle.sh`.

- **helm-test postgres pod checks the wrong publication name**.
  `templates/tests/connectivity.yaml`'s `test-postgres-hq` pod asserts
  the Electric publication exists by querying
  `pg_publication WHERE pubname='electric_publication_default'`. The
  actual publication created by `openddil-stack/electric/electrify.sql`
  is named `electric_publication` (no `_default` suffix — confirmed
  against the running stack 2026-05-20). The check therefore
  false-fails: `helm test` reports the postgres pod failed even when
  the publication is correctly in place. ONE-LINE FIX — change the
  pubname literal in connectivity.yaml. Deliberately tracked rather
  than fixed inline to avoid bumping the chart version mid-deploy-
  cycle; fold into the next natural chart change. Affects `helm test`
  only — install and the data path are unaffected.
