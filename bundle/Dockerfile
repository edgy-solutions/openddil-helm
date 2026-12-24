# =============================================================================
# openddil-runtime-bundle — config bundle image
# =============================================================================
# Bakes the docker-compose bind-mounted content from 4 sibling OSS repos
# into one image. Helm init containers cp /bundle/<subtree> into a shared
# emptyDir, then the consumer container reads from that emptyDir.
#
# This obviates the need to clone the sibling repos onto the k8s node —
# only THIS image needs to be in the registry. The same image is pulled
# by every consumer's init container; the registry's content-addressed
# pull dedups across pods.
#
# BUILD CONTEXT must be the PARENT directory containing all four OSS
# repos (openddil-contracts, openddil-stack, openddil-tactical-agents,
# openddil-demo). See ../README.md for the build command.
# =============================================================================

FROM alpine:3.20

WORKDIR /bundle

# ----- openddil-contracts -------------------------------------------------
# Heavy use across the stack: proto, ontology, generated python bindings,
# bootstrap helpers, baselines. Subtrees the bind mounts reference are
# listed in openddil-demo/docker-compose.yml — keep this in sync.
COPY openddil-contracts/proto       /bundle/contracts/proto/
COPY openddil-contracts/ontology    /bundle/contracts/ontology/
COPY openddil-contracts/gen/python  /bundle/contracts/gen/python/
COPY openddil-contracts/bootstrap   /bundle/contracts/bootstrap/
COPY openddil-contracts/baselines   /bundle/contracts/baselines/

# ----- openddil-stack -----------------------------------------------------
COPY openddil-stack/schema    /bundle/stack/schema/
COPY openddil-stack/electric  /bundle/stack/electric/

# ----- openddil-tactical-agents -------------------------------------------
# ONLY restate_hub.py is mounted at runtime in the docker-compose base
# (line 742). This is a smell — the production hub-restate-projector
# image bakes a DIFFERENT script (hub_restate_projector.py). Helm
# preserves the compose runtime behavior by mounting this file from the
# bundle over /app/restate_hub.py. Address with a Dockerfile fix in
# openddil-tactical-agents later.
COPY openddil-tactical-agents/hub/restate_hub.py /bundle/agents/hub/restate_hub.py

# The declared analytic units the faust-edge runner loads (ruling D1: units
# ship in the bundle, not in the image). The chart mounts this at
# /opt/openddil/algorithms and keeps a byte copy of each unit.yaml for its
# render check (scripts/check-algorithm-declarations.sh).
COPY openddil-tactical-agents/algorithms /bundle/agents/algorithms/

# ----- openddil-demo configs ----------------------------------------------
# ONLY what the chart actually loads. Verified against every `"src" "demo/..."`
# in openddil-demo/templates/ — the chart reads exactly three paths from here.
COPY openddil-demo/openddil-base-connect.yaml    /bundle/demo/openddil-base-connect.yaml
COPY openddil-demo/dynamic-mappings              /bundle/demo/dynamic-mappings/

# cm-intake — the one CM event log's connect pipeline. Sibling to
# openddil-base-connect.yaml above: same packaging convention (repo-root
# file, no per-edge variants — the broker is injected via REDPANDA_BROKER,
# same as the DIS mapper), gated at install by cmReports.enabled.
COPY openddil-demo/cm-intake.yaml                /bundle/demo/cm-intake.yaml

# declaration-intake — the arrival declaration record's connect pipeline
# (ADR-0050 §2). Same convention as cm-intake; every intake's bundle-loader
# `cp`s this one path, so a missing COPY fails every intake in Init.
COPY openddil-demo/declaration-intake.yaml       /bundle/demo/declaration-intake.yaml

# Deployment ontology OVERLAY (ADR-0029 §3). Copied on top of
# contracts/ontology by the chart's bundleInit, so a deployment can declare
# facts about ITS OWN fleet — releasability labels, first — without those
# facts entering the OSS contract layer.
#
# The distinction is load-bearing, not tidiness: openddil-contracts holds the
# shared vocabulary every deployment agrees on, and "which nation owns
# dis:1:1:1000" is not that. ADR-0029 §3 says the core defines the field and
# the discipline, not any particular naming convention or fleet.
COPY openddil-demo/ontology                      /bundle/demo/ontology/

# ADR-0029 Slice 1 — the asserted-entitlement corpus, the Rego policy, and the
# read-path PEP's source.
#
# THE PEP SHIPS AS SOURCE, NOT AS AN IMAGE, AND THAT IS DELIBERATE. It is
# stdlib-only Python run inside a stock python image, so there is no new image
# to build, no wheels to resolve at start-up and no network at boot. A
# component whose job is to REFUSE requests should not have a dependency that
# can fail to install — a PEP that will not start is a PEP that is not
# enforcing, and the difference between "not enforcing" and "not deployed" is
# invisible from outside.
#
# Policy CONTENT living here rather than in the chart is the same rule as the
# ontology overlay above: the chart defines the seat, the deployment fills it.
COPY openddil-demo/policy                        /bundle/demo/policy/
COPY openddil-demo/gateway                       /bundle/demo/gateway/
COPY openddil-demo/exercise                      /bundle/demo/exercise/

# REMOVED (GD-09): redpanda-connect-edge-01/02/03.yaml and restate-config.toml.
#
# The chart now GENERATES the per-edge bridge configs and the root Restate
# cluster list from .Values.edges (0.1.40), so these copies were shipped and
# read by nothing. Leaving them in the image is an EDIT TRAP: the obvious
# move when the bridge misbehaves is to edit the file you can see in the
# bundle, which would have no effect and no error to say so.
#
# The SOURCE files stay in openddil-demo/ — docker-compose still mounts all
# three (docker-compose.yml ~456-490) and they remain the compose stack's
# real configuration. This removes the redundant BUNDLE copies, not the
# compose inputs. That distinction is the whole verification: "unread" was
# true of the bundle path and false of the repo path.
#
# STILL SHIPPED BUT ALSO UNREAD by the chart, found while verifying and left
# alone pending a decision: redpanda-connect.yaml and toxiproxy.json. The
# chart renders its own toxiproxy ConfigMap (infrastructure.yaml), so
# toxiproxy.json looks like the same class of leftover — but both are
# compose-era inputs and removing them was not in tonight's box.

# The commits this bundle was built from, one "<repo> <commit>" line per repo.
# The bundle loader can print this file (chart value bundle.logSources), so a
# running pod can say which sources it loaded. A build context without
# bundle-sources.txt fails here on purpose: a bundle that cannot name its
# sources is not built.
COPY bundle-sources.txt /bundle/SOURCES

# Permissions — readable by any non-root UID.
RUN find /bundle -type d -exec chmod 755 {} \; \
 && find /bundle -type f -exec chmod 644 {} \;

# No CMD. This image only serves as a source for init container cp.
# Run with `sleep infinity` in debug mode to inspect:
#   kubectl run bundle-debug --image=ghcr.io/edgy-solutions/openddil/runtime-bundle:latest \
#     --command -- sleep infinity
