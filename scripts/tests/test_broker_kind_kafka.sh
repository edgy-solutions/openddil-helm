#!/usr/bin/env bash
# ===========================================================================
# test_broker_kind_kafka.sh -- offline proof of the broker choice.
#
# broker.kind redpanda (the default) renders the broker StatefulSets. With
# broker.kind kafka the chart renders Apache Kafka objects for the Strimzi
# operator in their place, under the same Service names and ports.
#
# Cases (every render stays in a variable or a pipe, never in a file):
#   A. default: no kafka.strimzi.io object; the StatefulSets, the topic-init
#      Jobs and the auto-create hook render.
#   B. kafka: no broker StatefulSet, topic-init Job, auto-create hook or rpk
#      test pod; one Kafka and one KafkaNodePool per broker id; every broker
#      Service of case A exists with the same port and a Strimzi selector;
#      every topic-init spec of a broker is one KafkaTopic of that broker,
#      with its partitions and configs; auto.create.topics.enable is false.
#   C. kafka with link control: each parent has one uplink listener per
#      child link, advertised as the uplink relay on the same port.
#   D. broker.kind=nats: the render fails with the message.
#   E. kafka: every Kafka carries the default topic operator resources, an
#      override reaches every one; helm lint passes.
#   F. kafka pass-through values: broker.kafka.config, broker.kafka.image and
#      the emptyDir switch reach the Kafka or KafkaNodePool; a topic name that
#      is not a valid object name gets a valid object name and keeps its name
#      in spec.topicName.
#   G. kafka refuses a topic spec with no partition count (no "|", no "-p",
#      "-p 0") and an entity operator or topic operator that is cleared or
#      is not a mapping (a string, a list, a number, a boolean), each with its
#      message; the redpanda render of the same topic spec still succeeds.
#   J. kafka with brokerSecurity.uplinkTls.enabled, link control off: each
#      parent broker has one uplinktls listener (TLS, its server Secret,
#      custom non-SASL authentication requiring a client certificate, a PEM
#      truststore), advertised as its own Service; its Service has the port;
#      its node pool mounts only the Secret's ca.crt and no key file. Its
#      advertised host is matched exactly, and is one of the server
#      Certificate's names. A broker with no child has none of these. Run for
#      tier-managed regions and for flat tiers (hq a parent).
#   K. the same with link control on: every per-link listener has the TLS and
#      the authentication, keeps its relay advertisement, and no uplinktls
#      listener renders; the TLS link listeners are all the link listeners.
#      Each advertised host is matched exactly against the server
#      Certificate's names, and the link set of every broker is compared with
#      the redpanda render's uplink advertisements.
#   L. with cert-manager on: PKCS #8 on every kafka server Certificate and on
#      no redpanda one; the client Certificates are the same on both kinds.
#   N. with the switch on, the in-tier plain listener of every Kafka stays
#      plain (no tls, no authentication, no certificate), in both link modes.
#   M. the Secret names under the release's two uplink TLS prefixes are the
#      same set on both kinds, in both link modes.
#   O. with the switch off, the kafka render is byte for byte the render with
#      no uplink TLS keys, and holds none of the uplink TLS strings.
#   I. where the chart has an edgeTopicBudget: on every broker, the
#      KafkaTopics carrying retention.bytes are the topic-init specs that carry
#      it, with the same retention.bytes and segment.bytes, and each edge has
#      at least one such topic. Without an edgeTopicBudget in the chart, I
#      prints SKIP.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART="${CHART:-$HERE/../../openddil-demo}"
command -v helm >/dev/null 2>&1 || { echo "SKIP: no helm"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "SKIP: no python yaml"; exit 2; }
export KUBECONFIG=/dev/null

# Tier-managed regions too, so every kind of broker id is present.
BASE=(--set tierNode.enabled=true --set releasability.enabled=true)

R_DEF="$(helm template t "$CHART" "${BASE[@]}" 2>/dev/null)" || { echo "FAIL: default render: $(helm template t "$CHART" "${BASE[@]}" 2>&1 >/dev/null | tail -1)"; exit 1; }
R_KAF="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka 2>/dev/null)" || { echo "FAIL: kafka render: $(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka 2>&1 >/dev/null | tail -1)"; exit 1; }
R_DEF_L="$(helm template t "$CHART" "${BASE[@]}" --set linkControl.enabled=true 2>/dev/null)" || { echo "FAIL: default link render: $(helm template t "$CHART" "${BASE[@]}" --set linkControl.enabled=true 2>&1 >/dev/null | tail -1)"; exit 1; }
R_KAF_L="$(helm template t "$CHART" "${BASE[@]}" --set linkControl.enabled=true --set broker.kind=kafka 2>/dev/null)" || { echo "FAIL: kafka link render: $(helm template t "$CHART" "${BASE[@]}" --set linkControl.enabled=true --set broker.kind=kafka 2>&1 >/dev/null | tail -1)"; exit 1; }

FAIL=0

HAS_BUDGET=0; grep -q '^edgeTopicBudget:' "$CHART/values.yaml" && HAS_BUDGET=1
HAS_BUDGET=$HAS_BUDGET python3 -I - <(printf '%s' "$R_DEF") <(printf '%s' "$R_KAF") <(printf '%s' "$R_DEF_L") <(printf '%s' "$R_KAF_L") <<'PYEOF' || FAIL=1
import re, sys, yaml

def load(path):
    return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]

dflt, kaf, dflt_l, kaf_l = (load(p) for p in sys.argv[1:5])
bad = []

def ok(label, cond, detail=""):
    if cond:
        print("PASS %s" % label)
    else:
        print("FAIL %s %s" % (label, detail))
        bad.append(label)

def kinds(docs, kind):
    return [d for d in docs if d.get("kind") == kind]

def name(d):
    return d["metadata"]["name"]

# ---- A. default ----------------------------------------------------------
ok("A no kafka.strimzi.io object",
   not [d for d in dflt if str(d.get("apiVersion", "")).startswith("kafka.strimzi.io")])
sts = sorted(name(d) for d in kinds(dflt, "StatefulSet") if re.match(r"t-redpanda-", name(d)))
ok("A redpanda StatefulSets render", len(sts) >= 3 and "t-redpanda-hq" in sts, str(sts))
ids = [n[len("t-redpanda-"):] for n in sts]
jobs_def = {name(d): d for d in kinds(dflt, "Job")}
ok("A topic-init Jobs render", "t-topic-init" in jobs_def and all("t-topic-init-%s" % i in jobs_def for i in ids if i != "hq"))
ok("A auto-create hook renders", any("auto-create-off" in n for n in jobs_def))

# ---- B. kafka ------------------------------------------------------------
ok("B no redpanda StatefulSet", not [d for d in kinds(kaf, "StatefulSet") if "-redpanda-" in name(d)])
ok("B no topic-init Job", not [d for d in kinds(kaf, "Job") if "topic-init" in name(d)])
ok("B no auto-create hook", not [d for d in kaf if "auto-create-off" in d.get("metadata", {}).get("name", "")])
ok("B no rpk test pod", not [d for d in kinds(kaf, "Pod") if "test-redpanda" in name(d)])
kafkas = {name(d): d for d in kinds(kaf, "Kafka")}
pools = {name(d): d for d in kinds(kaf, "KafkaNodePool")}
ok("B one Kafka per broker id", sorted(kafkas) == sorted("t-kafka-%s" % i for i in ids), str(sorted(kafkas)))
ok("B one KafkaNodePool per broker id", sorted(pools) == sorted("t-kafka-%s-pool" % i for i in ids), str(sorted(pools)))
ok("B kraft annotations", all(k["metadata"]["annotations"].get("strimzi.io/kraft") == "enabled"
                              and k["metadata"]["annotations"].get("strimzi.io/node-pools") == "enabled" for k in kafkas.values()))
ok("B auto.create.topics.enable is false",
   bool(kafkas) and all(k["spec"]["kafka"]["config"].get("auto.create.topics.enable") is False for k in kafkas.values()))
ok("B topic operator on, user operator off",
   all("topicOperator" in k["spec"]["entityOperator"] and "userOperator" not in k["spec"]["entityOperator"] for k in kafkas.values()))
ok("B pools: one node, controller and broker",
   all(p["spec"]["replicas"] == 1 and sorted(p["spec"]["roles"]) == ["broker", "controller"] for p in pools.values()))

# Every Service a client dials in the default render is in the kafka render
# with the same kafka port, selecting the Strimzi broker pods.
def svc_port(d):
    for p in d["spec"]["ports"]:
        if p["name"] == "kafka":
            return p["port"]
dsvc = {name(d): svc_port(d) for d in kinds(dflt, "Service") if re.match(r"(t-)?redpanda-", name(d))}
ksvc = {name(d): d for d in kinds(kaf, "Service") if re.match(r"(t-)?redpanda-", name(d))}
ok("B broker Services present (floor)", len(dsvc) >= len(ids) + 1, str(sorted(dsvc)))
ok("B every broker Service has the same name and port",
   sorted(dsvc) == sorted(ksvc) and all(svc_port(ksvc[n]) == dsvc[n] for n in dsvc if n in ksvc), str(sorted(set(dsvc) ^ set(ksvc))))
def selects(d):
    s = d["spec"]["selector"]
    return s.get("strimzi.io/broker-role") == "true" and s.get("strimzi.io/cluster", "").startswith("t-kafka-")
ok("B every broker Service selects Strimzi broker pods", all(selects(d) for d in ksvc.values()) and bool(ksvc))
ok("B Service selector names its own Kafka",
   all(ksvc["t-redpanda-%s" % i]["spec"]["selector"]["strimzi.io/cluster"] == "t-kafka-%s" % i for i in ids)
   and ksvc["redpanda-hq"]["spec"]["selector"]["strimzi.io/cluster"] == "t-kafka-hq")
ok("B no admin port on a kafka Service", all(p["name"] != "admin" for d in ksvc.values() for p in d["spec"]["ports"]))

# Topics: the topic-init spec strings of each broker are the KafkaTopics.
SPEC = re.compile(r'"([^"|\s]+)\|(-p \d+ -r \d+[^"]*)"')
def init_specs(job):
    text = "\n".join(job["spec"]["template"]["spec"]["containers"][0]["command"][2:])
    return {m.group(1): m.group(2) for m in SPEC.finditer(text)}
topics = {}
for d in kinds(kaf, "KafkaTopic"):
    topics.setdefault(d["metadata"]["labels"]["strimzi.io/cluster"], {})[d["spec"]["topicName"]] = d
for i in ids:
    job = jobs_def["t-topic-init" if i == "hq" else "t-topic-init-%s" % i]
    want = init_specs(job)
    got = topics.get("t-kafka-%s" % i, {})
    ok("B %s: KafkaTopic count %d equals the topic-init spec count" % (i, len(want)), len(want) > 20 and len(got) == len(want),
       "specs=%d topics=%d missing=%s" % (len(want), len(got), sorted(set(want) - set(got))[:3]))
    wrong = []
    for t, args in want.items():
        d = got.get(t)
        if d is None:
            continue
        p = int(re.search(r"-p (\d+)", args).group(1))
        cfg = dict(c.split("=", 1) for c in re.findall(r"-c (\S+)", args))
        if d["spec"]["partitions"] != p or d["spec"]["replicas"] != 1 or {k: str(v) for k, v in d["spec"].get("config", {}).items()} != cfg:
            wrong.append(t)
    ok("B %s: every topic's partitions, replicas and configs match its spec" % i, not wrong, str(wrong[:3]))
hq_spec = init_specs(jobs_def["t-topic-init"])
ok("B hq-only topics present on hq", "egress-c2-status" in topics.get("t-kafka-hq", {}) and "parts-availability" in topics.get("t-kafka-hq", {}))
ok("B hq-only topic absent from an edge", all("egress-c2-status" not in topics.get("t-kafka-%s" % i, {}) for i in ids if i != "hq"))
# One sampled topic, spelled out.
s = topics["t-kafka-hq"]["telemetry-latest-state"]["spec"]
ok("B sampled topic telemetry-latest-state",
   s["partitions"] == 8 and s["replicas"] == 1 and s["config"] == {
       "cleanup.policy": "compact", "min.cleanable.dirty.ratio": "0.1", "segment.ms": "60000"}, str(s))
names = [name(d) for d in kinds(kaf, "KafkaTopic")]
ok("B KafkaTopic object names are unique", len(names) == len(set(names)))
ok("B KafkaTopic object names are valid", all(re.fullmatch(r"[a-z0-9]([a-z0-9.-]*[a-z0-9])?", n) for n in names))

# ---- I. the edge topic budget, where the chart has one --------------------
import os
if os.environ.get("HAS_BUDGET") == "1":
    LIMITS = ("retention.bytes", "segment.bytes")
    for i in ids:
        want = init_specs(jobs_def["t-topic-init" if i == "hq" else "t-topic-init-%s" % i])
        want_b = {t: {k: v for k, v in (c.split("=", 1) for c in re.findall(r"-c (\S+)", a)) if k in LIMITS}
                  for t, a in want.items() if "retention.bytes=" in a}
        got_b = {t: {k: str(v) for k, v in d["spec"].get("config", {}).items() if k in LIMITS}
                 for t, d in topics.get("t-kafka-%s" % i, {}).items() if "retention.bytes" in d["spec"].get("config", {})}
        edge = i.startswith("edge-")
        ok("I %s: the KafkaTopics with byte limits are the topic-init specs with them, at the same limits%s"
           % (i, " (at least one)" if edge else ""),
           (bool(want_b) or not edge) and got_b == want_b, "spec=%s kafka=%s" % (sorted(want_b), sorted(got_b)))
else:
    print("SKIP I: this chart has no edgeTopicBudget, so no edge topic carries a byte limit")

# ---- C. kafka with link control -----------------------------------------
# Expected: each uplink_N listener of the default render's broker args.
want_links = {}
for d in kinds(dflt_l, "StatefulSet"):
    n = name(d)
    if not n.startswith("t-redpanda-"):
        continue
    args = d["spec"]["template"]["spec"]["containers"][0]["args"]
    adv = args[args.index("--advertise-kafka-addr") + 1]
    for m in re.finditer(r"uplink_(\d+)://([^:,]+):(\d+)", adv):
        want_links.setdefault(n[len("t-redpanda-"):], set()).add(("uplink%s" % m.group(1), m.group(2), int(m.group(3))))
ok("C some parent has uplink listeners (floor)", bool(want_links), str(want_links))
got_links = {}
for k in kinds(kaf_l, "Kafka"):
    bid = name(k)[len("t-kafka-"):]
    for l in k["spec"]["kafka"]["listeners"]:
        if l["name"] == "plain":
            continue
        b = l["configuration"]["brokers"]
        ok("C %s %s: one advertised broker, id 0" % (bid, l["name"]), len(b) == 1 and b[0]["broker"] == 0 and l["type"] == "internal" and not l["tls"])
        got_links.setdefault(bid, set()).add((l["name"], b[0]["advertisedHost"], b[0]["advertisedPort"]))
        ok("C %s %s: listens on the advertised port" % (bid, l["name"]), l["port"] == b[0]["advertisedPort"])
ok("C uplink listeners match the redpanda render", got_links == want_links, "want=%s got=%s" % (want_links, got_links))
ok("C advertised as the uplink relay", all(h.startswith("t-toxiproxy") for v in got_links.values() for _, h, _ in v) and bool(got_links))
svc_l = {name(d): d for d in kinds(kaf_l, "Service")}
ok("C parent Service carries the uplink ports",
   all({p["port"] for p in svc_l["t-redpanda-%s" % b]["spec"]["ports"]} >= {x[2] for x in v} for b, v in got_links.items()))

sys.exit(1 if bad else 0)
PYEOF

# ---- D. an unknown kind fails the render ---------------------------------
OUT="$(helm template t "$CHART" --set broker.kind=nats 2>&1 >/dev/null)"; RC=$?
if [ "$RC" -ne 0 ] && printf '%s' "$OUT" | grep -q 'broker.kind must be "redpanda" or "kafka", got "nats"'; then
  echo "PASS D broker.kind=nats fails with the message"
else
  echo "FAIL D broker.kind=nats: rc=$RC $(printf '%s' "$OUT" | tail -1)"; FAIL=1
fi

# ---- E. entity operator resources, lint ----------------------------------
R_EO="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set broker.kafka.entityOperator.topicOperator.resources.limits.memory=512Mi 2>/dev/null)" || { echo "FAIL: eo render"; exit 1; }
R_CFG="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set 'broker.kafka.config.log\.retention\.ms=1234' 2>/dev/null)" || { echo "FAIL: config render"; exit 1; }
R_IMG="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set broker.kafka.image=example.invalid/fake-kafka:0 2>/dev/null)" || { echo "FAIL: image render"; exit 1; }
R_EMP="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set persistence.redpandaUseEmptyDir=true 2>/dev/null)" || { echo "FAIL: emptyDir render"; exit 1; }
R_TOP="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set 'egress.hubTopics[0]=Hub_Topic.v1|-p 2 -r 1 -c retention.ms=1000' 2>/dev/null)" || { echo "FAIL: topic render"; exit 1; }

python3 -I - <(printf '%s' "$R_KAF") <(printf '%s' "$R_EO") <(printf '%s' "$R_CFG") <(printf '%s' "$R_IMG") <(printf '%s' "$R_EMP") <(printf '%s' "$R_TOP") <<'PYEOF' || FAIL=1
import re, sys, yaml

def load(path):
    return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]

kaf, eo, cfg, img, emp, top = (load(p) for p in sys.argv[1:7])
bad = []

def ok(label, cond, detail=""):
    if cond:
        print("PASS %s" % label)
    else:
        print("FAIL %s %s" % (label, detail))
        bad.append(label)

def kinds(docs, kind):
    return [d for d in docs if d.get("kind") == kind]

def tres(docs):
    return [(k["spec"]["entityOperator"].get("topicOperator") or {}).get("resources") for k in kinds(docs, "Kafka")]

DEFAULT = {"requests": {"cpu": "50m", "memory": "256Mi"}, "limits": {"memory": "384Mi"}}
ok("E every Kafka has the default topic operator resources", len(tres(kaf)) >= 4 and all(r == DEFAULT for r in tres(kaf)), str(tres(kaf)[:2]))
ok("E an override reaches every Kafka", len(tres(eo)) >= 4 and all(r and r["limits"]["memory"] == "512Mi" and r["requests"] == DEFAULT["requests"] for r in tres(eo)), str(tres(eo)[:2]))

ok("F config override reaches every Kafka and keeps the chart's own",
   len(kinds(cfg, "Kafka")) >= 4 and all(k["spec"]["kafka"]["config"].get("log.retention.ms") in (1234, "1234")
                                       and k["spec"]["kafka"]["config"].get("auto.create.topics.enable") is False
                                       for k in kinds(cfg, "Kafka")))
ok("F default has no image", all("image" not in k["spec"]["kafka"] for k in kinds(kaf, "Kafka")))
ok("F image reaches every Kafka", len(kinds(img, "Kafka")) >= 4 and all(k["spec"]["kafka"].get("image") == "example.invalid/fake-kafka:0" for k in kinds(img, "Kafka")))
ok("F default storage is a persistent claim", all(p["spec"]["storage"]["type"] == "persistent-claim" for p in kinds(kaf, "KafkaNodePool")))
ok("F emptyDir switch makes every pool ephemeral",
   len(kinds(emp, "KafkaNodePool")) >= 4 and all(p["spec"]["storage"]["type"] == "ephemeral" and "size" not in p["spec"]["storage"] for p in kinds(emp, "KafkaNodePool")))

hub = [d for d in kinds(top, "KafkaTopic") if d["spec"]["topicName"] == "Hub_Topic.v1"]
ok("F odd topic name: one KafkaTopic, on hq", len(hub) == 1 and hub[0]["metadata"]["labels"]["strimzi.io/cluster"] == "t-kafka-hq", str(len(hub)))
if hub:
    n = hub[0]["metadata"]["name"]
    ok("F odd topic name: valid object name, not the topic name", re.fullmatch(r"[a-z0-9]([a-z0-9.-]*[a-z0-9])?", n) is not None and n != "Hub_Topic.v1", n)
    ok("F odd topic name: spec keeps the name, partitions and config",
       hub[0]["spec"]["partitions"] == 2 and {k: str(v) for k, v in hub[0]["spec"]["config"].items()} == {"retention.ms": "1000"})
sys.exit(1 if bad else 0)
PYEOF

if lint="$(helm lint "$CHART" --set broker.kind=kafka 2>&1)" && printf '%s' "$lint" | tail -1 | grep -q '0 chart(s) failed'; then
  echo "PASS E helm lint with broker.kind=kafka: 0 chart(s) failed"
else
  echo "FAIL E helm lint with broker.kind=kafka: $(printf '%s' "$lint" | tail -1)"; FAIL=1
fi

# Cleared resources must leave the topic operator on (an empty mapping), never a null key.
R_EON="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set broker.kafka.entityOperator.topicOperator.resources=null 2>/dev/null)" || { echo "FAIL: cleared-resources render"; exit 1; }
python3 -I - <(printf '%s' "$R_EON") <<'PYEOF' || FAIL=1
import sys, yaml
tops = [k["spec"]["entityOperator"].get("topicOperator", "absent")
        for k in yaml.safe_load_all(open(sys.argv[1])) if k and k.get("kind") == "Kafka"]
good = len(tops) >= 4 and all(t == {} for t in tops)
print(("PASS" if good else "FAIL") + " E cleared resources keep the topic operator on, as an empty mapping" + ("" if good else ": " + str(tops[:2])))
sys.exit(0 if good else 1)
PYEOF

# An empty mapping and empty children merge over the chart's defaults, so the
# rendered value is the default resources: a mapping, never null, no null under it.
R_EMM="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set-json 'broker.kafka.entityOperator.topicOperator.resources={}' 2>/dev/null)" || { echo "FAIL: empty-mapping render"; exit 1; }
R_EMC="$(helm template t "$CHART" "${BASE[@]}" --set broker.kind=kafka --set-json 'broker.kafka.entityOperator.topicOperator.resources={"requests":{},"limits":{}}' 2>/dev/null)" || { echo "FAIL: empty-children render"; exit 1; }
python3 -I - "empty mapping" <(printf '%s' "$R_EMM") "empty children" <(printf '%s' "$R_EMC") <<'PYEOF' || FAIL=1
import sys, yaml

DEFAULT = {"requests": {"cpu": "50m", "memory": "256Mi"}, "limits": {"memory": "384Mi"}}

def has_null(v):
    if v is None:
        return True
    if isinstance(v, dict):
        return any(has_null(x) for x in v.values())
    if isinstance(v, list):
        return any(has_null(x) for x in v)
    return False

bad = False
for label, path in ((sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4])):
    tops = [k["spec"]["entityOperator"].get("topicOperator", "absent")
            for k in yaml.safe_load_all(open(path)) if k and k.get("kind") == "Kafka"]
    good = (len(tops) >= 4 and all(isinstance(t, dict) for t in tops)
            and not any(has_null(t) for t in tops)
            and all(t == {"resources": DEFAULT} for t in tops))
    print(("PASS" if good else "FAIL") + " E %s: topic operator is a mapping with the default resources, no null" % label + ("" if good else ": " + str(tops[:2])))
    bad = bad or not good
sys.exit(1 if bad else 0)
PYEOF

# ---- G. refusals ---------------------------------------------------------
refuses() {  # label, message fragment, helm args...
  local label="$1" want="$2"; shift 2
  local out rc
  out="$(helm template t "$CHART" "$@" 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF -- "$want"; then
    echo "PASS G $label fails with the message"
  else
    echo "FAIL G $label: rc=$rc $(printf '%s' "$out" | grep -v WARN | tail -2 | tr '\n' ' ')"; FAIL=1
  fi
}
KT=(--set broker.kind=kafka --set releasability.enabled=true)
refuses "topic spec with no |" 'topic spec "plain-topic" of broker hq has no partition count; write it as' "${KT[@]}" --set-json 'egress.hubTopics=["plain-topic"]'
refuses "topic spec with no -p" 'topic spec "plain-topic|-r 1" of broker hq has no partition count; write it as' "${KT[@]}" --set-json 'egress.hubTopics=["plain-topic|-r 1"]'
refuses "topic spec with -p 0" 'topic spec "plain-topic|-p 0 -r 1" of broker hq has no partition count; write it as' "${KT[@]}" --set-json 'egress.hubTopics=["plain-topic|-p 0 -r 1"]'
EOMSG='broker.kafka.entityOperator.topicOperator must be a mapping: the chart'"'"'s topics are KafkaTopic objects, which need the topic operator. To clear its resources, set broker.kafka.entityOperator.topicOperator.resources to null.'
refuses "entityOperator=null" "$EOMSG" --set broker.kind=kafka --set broker.kafka.entityOperator=null
refuses "topicOperator=null" "$EOMSG" --set broker.kind=kafka --set broker.kafka.entityOperator.topicOperator=null
refuses "entityOperator a string" "$EOMSG" --set broker.kind=kafka --set broker.kafka.entityOperator=none
refuses "entityOperator a list" "$EOMSG" --set broker.kind=kafka --set-json 'broker.kafka.entityOperator=["topicOperator"]'
refuses "topicOperator a string" "$EOMSG" --set broker.kind=kafka --set broker.kafka.entityOperator.topicOperator=none
refuses "topicOperator a list" "$EOMSG" --set broker.kind=kafka --set-json 'broker.kafka.entityOperator.topicOperator=["resources"]'
# --set reads 1, 0, true and false as numbers and booleans, as an unquoted values line would be. 0 and false
# are the two a template takes for "empty", so each is tried beside its non-empty twin.
for v in 1 0 true false; do
  refuses "entityOperator=$v" "$EOMSG" --set broker.kind=kafka --set "broker.kafka.entityOperator=$v"
  refuses "topicOperator=$v" "$EOMSG" --set broker.kind=kafka --set "broker.kafka.entityOperator.topicOperator=$v"
done
if helm template t "$CHART" --set releasability.enabled=true --set-json 'egress.hubTopics=["plain-topic"]' >/dev/null 2>&1; then
  echo "PASS G redpanda render of a topic spec with no partition count still succeeds"
else
  echo "FAIL G redpanda render of a topic spec with no partition count fails"; FAIL=1
fi

# ---- J to M. kafka serves uplink TLS ------------------------------------
# Renders stay in variables. A render that fails (as cc5c1cb's, which refuses
# kafka with uplink TLS) is a FAIL line for each case that needs it.
CM=(--set brokerSecurity.uplinkTls.enabled=true --set brokerSecurity.uplinkTls.certManager.enabled=true --set brokerSecurity.uplinkTls.certManager.issuerRef.name=ca-issuer)
TLSOK=1
trender() {  # variable, label, helm args...
  local var="$1" label="$2"; shift 2
  local out
  if out="$(helm template t "$CHART" "$@" 2>/dev/null)"; then
    printf -v "$var" '%s' "$out"
  else
    echo "FAIL J-M render ($label) refused: $(helm template t "$CHART" "$@" 2>&1 >/dev/null | grep -v WARN | tail -1)"
    FAIL=1; TLSOK=0
  fi
}
FLAT=(--set releasability.enabled=true)
trender R_KT "kafka, link control off" "${BASE[@]}" "${CM[@]}" --set broker.kind=kafka
trender R_KT_L "kafka, link control on" "${BASE[@]}" "${CM[@]}" --set broker.kind=kafka --set linkControl.enabled=true
trender R_KT_F "kafka, flat tiers, link control off" "${FLAT[@]}" "${CM[@]}" --set broker.kind=kafka
trender R_KT_FL "kafka, flat tiers, link control on" "${FLAT[@]}" "${CM[@]}" --set broker.kind=kafka --set linkControl.enabled=true
trender R_RT "redpanda, link control off" "${BASE[@]}" "${CM[@]}"
trender R_RT_L "redpanda, link control on" "${BASE[@]}" "${CM[@]}" --set linkControl.enabled=true
trender R_RT_FL "redpanda, flat tiers, link control on" "${FLAT[@]}" "${CM[@]}" --set linkControl.enabled=true
if [ "$TLSOK" = 1 ]; then
python3 -I - <(printf '%s' "$R_KT") <(printf '%s' "$R_KT_L") <(printf '%s' "$R_KT_F") <(printf '%s' "$R_KT_FL") <(printf '%s' "$R_RT") <(printf '%s' "$R_RT_L") <(printf '%s' "$R_RT_FL") <<'PYEOF' || FAIL=1
import re, sys, yaml

def load(path):
    return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d]

kt, kt_l, kt_f, kt_fl, rt, rt_l, rt_fl = (load(p) for p in sys.argv[1:8])
bad = []

def ok(label, cond, detail=""):
    if cond:
        print("PASS %s" % label)
    else:
        print("FAIL %s %s" % (label, detail))
        bad.append(label)

def kinds(docs, kind):
    return [d for d in docs if d.get("kind") == kind]

def name(d):
    return d["metadata"]["name"]

AUTH = {"type": "custom", "sasl": False, "listenerConfig": {
    "ssl.client.auth": "required", "ssl.truststore.location": "/mnt/uplink-tls/ca.crt", "ssl.truststore.type": "PEM"}}
SRV = re.compile(r"^t-broker-uplink-tls-(.+)$")

def server_certs(docs):
    return {SRV.match(name(d)).group(1): d for d in kinds(docs, "Certificate") if SRV.match(name(d))}

def tls_listener_ok(l, secret):
    return (l.get("tls") is True and l.get("type") == "internal" and l.get("authentication") == AUTH
            and l["configuration"].get("brokerCertChainAndKey") == {"secretName": secret, "certificate": "tls.crt", "key": "tls.key"})

def pool_mounts(p, secret):
    t = p["spec"].get("template", {})
    return (t.get("pod", {}).get("volumes") == [{"name": "uplink-tls", "secret": {"secretName": secret,
                "items": [{"key": "ca.crt", "path": "ca.crt"}], "defaultMode": 288}}]
            and t.get("kafkaContainer", {}).get("volumeMounts") == [{"name": "uplink-tls", "mountPath": "/mnt/uplink-tls", "readOnly": True}])

def no_key_file(p):
    """Every secret-sourced volume of the pool template lists items, the item keys are exactly
    ca.crt, and no item key or path is tls.key. A volume with no items mounts the whole Secret."""
    vols = [v for v in p["spec"].get("template", {}).get("pod", {}).get("volumes", []) if "secret" in v]
    return bool(vols) and all(
        isinstance(v["secret"].get("items"), list)
        and {i.get("key") for i in v["secret"]["items"]} == {"ca.crt"}
        and not any("tls.key" in (i.get("key"), i.get("path")) for i in v["secret"]["items"])
        for v in vols)

def rp_links(docs):
    """From each redpanda StatefulSet's --advertise-kafka-addr: {broker: {(uplinkN, host, port)}}."""
    out = {}
    for d in kinds(docs, "StatefulSet"):
        if not name(d).startswith("t-redpanda-"):
            continue
        args = d["spec"]["template"]["spec"]["containers"][0]["args"]
        if "--advertise-kafka-addr" not in args:
            continue
        for ent in args[args.index("--advertise-kafka-addr") + 1].split(","):
            m = re.match(r"^uplink_(\d+)://([^:]+):(\d+)$", ent.strip())
            if m:
                out.setdefault(name(d)[len("t-redpanda-"):], set()).add(("uplink%s" % m.group(1), m.group(2), int(m.group(3))))
    return out

def split(docs, label):
    """The parent brokers (a server Certificate names each; hq among them when a child's parent
    is hq) that have a Kafka, and the declared exceptions: parents with no broker rendered."""
    kafkas = {name(k)[len("t-kafka-"):]: k for k in kinds(docs, "Kafka")}
    parents = set(server_certs(docs))
    have = sorted(parents & set(kafkas))
    print("INFO %s: parent brokers with a Kafka: %s; parents with no broker (declared exception, %d): %s; brokers with no child: %s"
          % (label, have, len(parents - set(kafkas)), sorted(parents - set(kafkas)), sorted(set(kafkas) - parents)))
    return kafkas, have, sorted(set(kafkas) - parents)

# ---- J. link control off: one uplinktls listener per parent broker ------
for label, docs in (("tiers", kt), ("flat", kt_f)):
    kafkas, parents, leaves = split(docs, "J " + label)
    pools = {name(p): p for p in kinds(docs, "KafkaNodePool")}
    svcs = {name(s): s for s in kinds(docs, "Service")}
    ok("J %s: at least one parent broker found" % label, len(parents) > 0, str(parents))
    ok("J %s: at least one broker with no child" % label, len(leaves) > 0, str(leaves))
    for b in parents:
        k = kafkas[b]
        ups = [l for l in k["spec"]["kafka"]["listeners"] if l["name"] == "uplinktls"]
        port = 19094 if b == "hq" else 9094
        secret = "t-broker-uplink-tls-%s" % b
        sname = "t-redpanda-%s" % b
        good = len(ups) == 1 and ups[0]["port"] == port and tls_listener_ok(ups[0], secret)
        ok("J %s %s: one uplinktls listener on %d, tls, secret, custom non-SASL auth, client auth required, PEM truststore" % (label, b, port), good, str(ups))
        if good:
            br = ups[0]["configuration"].get("brokers")
            ok("J %s %s: advertised as its own Service on the port" % (label, b),
               br == [{"broker": 0, "advertisedHost": sname, "advertisedPort": port}], str(br))
            dns = server_certs(docs).get(b, {}).get("spec", {}).get("dnsNames", [])
            ok("J %s %s: the advertised host is one of the server Certificate's names" % (label, b),
               bool(br) and br[0]["advertisedHost"] in dns, "%s not in %s" % (br, dns))
        plain = [l for l in k["spec"]["kafka"]["listeners"] if l["name"] == "plain"]
        ok("J %s %s: the plain listener stays plain" % (label, b), len(plain) == 1 and plain[0]["tls"] is False and "authentication" not in plain[0])
        svc = [s for s in svcs.values() if s["spec"]["selector"].get("strimzi.io/cluster") == "t-kafka-%s" % b]
        ok("J %s %s: the Service has port uplink-tls" % (label, b),
           len([s for s in svc if {"name": "uplink-tls", "port": port, "targetPort": port} in s["spec"]["ports"]]) == 1, str([s["spec"]["ports"] for s in svc]))
        ok("J %s %s: the pool mounts only ca.crt at /mnt/uplink-tls, read-only, mode 0440" % (label, b), pool_mounts(pools["t-kafka-%s-pool" % b], secret))
        ok("J %s %s: no key file is mounted (items are exactly ca.crt)" % (label, b), no_key_file(pools["t-kafka-%s-pool" % b]))
    for b in leaves:
        k = kafkas[b]
        ok("J %s %s: no child, so no uplinktls listener, no uplink-tls Service port, no pool template" % (label, b),
           [l["name"] for l in k["spec"]["kafka"]["listeners"]] == ["plain"]
           and not any(p["name"] == "uplink-tls" for s in svcs.values()
                       if s["spec"]["selector"].get("strimzi.io/cluster") == "t-kafka-%s" % b for p in s["spec"]["ports"])
           and "template" not in pools["t-kafka-%s-pool" % b]["spec"])
ok("J hq is a parent in the flat render", "hq" in split(kt_f, "J flat hq")[1])

# ---- K. link control on: every per-link listener gains TLS ---------------
for label, docs, rdocs in (("tiers", kt_l, rt_l), ("flat", kt_fl, rt_fl)):
    kafkas, parents, leaves = split(docs, "K " + label)
    pools = {name(p): p for p in kinds(docs, "KafkaNodePool")}
    links, tlsd = 0, 0
    want = rp_links(rdocs)
    certs = server_certs(docs)
    for b, k in sorted(kafkas.items()):
        ls = [l for l in k["spec"]["kafka"]["listeners"] if l["name"] != "plain"]
        links += len(ls)
        secret = "t-broker-uplink-tls-%s" % b
        good = [l for l in ls if tls_listener_ok(l, secret)]
        tlsd += len(good)
        ok("K %s %s: every link listener has tls, the secret, custom non-SASL auth, client auth required, PEM truststore (%d)" % (label, b, len(ls)),
           len(good) == len(ls), str([l["name"] for l in ls if l not in good]))
        ok("K %s %s: no uplinktls listener" % (label, b), not [l for l in ls if l["name"] == "uplinktls"])
        got = {(l["name"], l["configuration"]["brokers"][0]["advertisedHost"], l["configuration"]["brokers"][0]["advertisedPort"]) for l in ls}
        ok("K %s %s: the link set (%d) equals the redpanda render's uplink advertisements" % (label, b, len(ls)),
           got == want.get(b, set()), "kafka=%s redpanda=%s" % (sorted(got), sorted(want.get(b, set()))))
        for l in ls:
            br = l["configuration"]["brokers"]
            ok("K %s %s %s: keeps its relay advertisement on its own port" % (label, b, l["name"]),
               len(br) == 1 and br[0]["advertisedHost"] in certs.get(b, {}).get("spec", {}).get("dnsNames", [])
               and br[0]["advertisedPort"] == l["port"], str(br))
        pl = [l for l in k["spec"]["kafka"]["listeners"] if l["name"] == "plain"]
        ok("K %s %s: the plain listener stays plain" % (label, b), len(pl) == 1 and pl[0]["tls"] is False and "authentication" not in pl[0])
        if ls:
            ok("K %s %s: the pool mounts only ca.crt at /mnt/uplink-tls, read-only, mode 0440" % (label, b), pool_mounts(pools["t-kafka-%s-pool" % b], secret))
            ok("K %s %s: no key file is mounted (items are exactly ca.crt)" % (label, b), no_key_file(pools["t-kafka-%s-pool" % b]))
        else:
            ok("K %s %s: no link listener, no pool template" % (label, b), "template" not in pools["t-kafka-%s-pool" % b]["spec"])
    rpn = sum(len(v) for v in want.values())
    ok("K %s: link listeners (%d) equal the redpanda render's uplink advertisements (%d), and every one is TLS (%d)" % (label, links, rpn, tlsd),
       links > 0 and rpn > 0 and links == rpn and tlsd == links)

# ---- L. PKCS #8 on the server Certificates, kafka only -------------------
for label, kd, rd in (("link off", kt, rt), ("link on", kt_l, rt_l)):
    ks, rs = server_certs(kd), server_certs(rd)
    ok("L %s: server Certificates found (%d)" % (label, len(ks)), len(ks) > 0 and sorted(ks) == sorted(rs))
    ok("L %s: every kafka server Certificate has privateKey.encoding PKCS8" % label,
       all(d["spec"].get("privateKey") == {"encoding": "PKCS8"} for d in ks.values()))
    ok("L %s: no redpanda server Certificate has a privateKey" % label, all("privateKey" not in d["spec"] for d in rs.values()))
    ok("L %s: the redpanda server Certificates are the kafka ones less privateKey" % label,
       all({k: v for k, v in ks[h]["spec"].items() if k != "privateKey"} == rs[h]["spec"] for h in ks))
    cli = lambda docs: sorted((d for d in kinds(docs, "Certificate") if name(d).startswith("t-uplink-client-tls-")), key=name)
    ok("L %s: client Certificates (%d) are the same documents on both kinds" % (label, len(cli(kd))), len(cli(kd)) > 0 and cli(kd) == cli(rd))

# ---- M. the same Secret names, kafka and redpanda ------------------------
def secrets(docs):
    found = set()
    def walk(v):
        if isinstance(v, dict):
            for k, x in v.items():
                if k == "secretName" and isinstance(x, str) and x.startswith(("t-broker-uplink-tls-", "t-uplink-client-tls-")):
                    found.add(x)
                walk(x)
        elif isinstance(v, list):
            for x in v:
                walk(x)
    walk(docs)
    return found
for label, kd, rd in (("link off", kt, rt), ("link on", kt_l, rt_l)):
    a, b = secrets(kd), secrets(rd)
    ok("M %s: %d Secret names, the same set on both kinds" % (label, len(a)), len(a) > 0 and a == b, "kafka-only=%s redpanda-only=%s" % (sorted(a - b), sorted(b - a)))

# ---- N. the in-tier listener stays plain ---------------------------------
for label, docs in (("link off", kt), ("link on", kt_l), ("flat, link off", kt_f), ("flat, link on", kt_fl)):
    ks = kinds(docs, "Kafka")
    pl = [(name(k), l) for k in ks for l in k["spec"]["kafka"]["listeners"] if l["name"] == "plain"]
    ok("N %s: the in-tier listener stays plain by design, pending a ruling (%d Kafkas)" % (label, len(ks)),
       len(ks) > 0 and len(pl) == len(ks)
       and all(l.get("tls") is False and "authentication" not in l and "brokerCertChainAndKey" not in l.get("configuration", {}) for _, l in pl),
       str([n for n, l in pl if l.get("tls") is not False or "authentication" in l or "brokerCertChainAndKey" in l.get("configuration", {})]))

sys.exit(1 if bad else 0)
PYEOF
fi

# ---- O. the switch off renders as no uplink TLS keys at all -------------
OFF=(--set broker.kind=kafka --set brokerSecurity.uplinkTls.enabled=false --set brokerSecurity.uplinkTls.certManager.enabled=true --set brokerSecurity.uplinkTls.certManager.issuerRef.name=ca-issuer)
if R_KOFF="$(helm template t "$CHART" "${BASE[@]}" "${OFF[@]}" 2>/dev/null)" \
   && R_KOFF_L="$(helm template t "$CHART" "${BASE[@]}" "${OFF[@]}" --set linkControl.enabled=true 2>/dev/null)"; then
  if [ "$R_KOFF" = "$R_KAF" ]; then echo "PASS O kafka with the switch off renders byte for byte as with no uplinkTls keys (link control off)"
  else echo "FAIL O kafka with the switch off differs from the render with no uplinkTls keys (link control off)"; FAIL=1; fi
  if [ "$R_KOFF_L" = "$R_KAF_L" ]; then echo "PASS O kafka with the switch off renders byte for byte as with no uplinkTls keys (link control on)"
  else echo "FAIL O kafka with the switch off differs from the render with no uplinkTls keys (link control on)"; FAIL=1; fi
else
  echo "FAIL O switch-off render refused"; FAIL=1
fi
for s in uplinktls uplink-tls brokerCertChainAndKey PKCS8 ssl.client.auth; do
  n=$(printf '%s\n%s' "$R_KAF" "$R_KAF_L" | grep -c -F -- "$s")
  if [ "$n" -eq 0 ]; then echo "PASS O no uplink TLS render holds \"$s\" with the switch absent"
  else echo "FAIL O the render with no uplinkTls keys holds \"$s\" ($n lines)"; FAIL=1; fi
done

[ "$FAIL" -eq 0 ] && echo "ALL PASS" || echo "FAILED"
exit "$FAIL"
