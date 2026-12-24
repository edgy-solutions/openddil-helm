{{- /*
Helpers for broker.kind kafka: Apache Kafka run by the Strimzi operator.
The operator and its CRDs are a prerequisite of the cluster, not installed
by this chart.
*/ -}}

{{- /*
openddil.brokerKind -- the validated broker.kind ("redpanda" when unset).
Any value other than redpanda or kafka fails the render. The kafka kind
serves the uplink listeners with mutual TLS when brokerSecurity.uplinkTls
.enabled, as the redpanda kind does (see openddil.kafkaBroker).
*/ -}}
{{- define "openddil.brokerKind" -}}
{{- $kind := ((.Values.broker | default dict).kind | default "redpanda") -}}
{{- if not (has $kind (list "redpanda" "kafka")) -}}
{{- fail (printf "broker.kind must be \"redpanda\" or \"kafka\", got %q" (toString $kind)) -}}
{{- end -}}
{{- $kind -}}
{{- end }}

{{- /*
openddil.hqOnlyTopicSpecs -- "name|args" specs created on the hq broker only,
as a JSON list. The topic-init Job of hq and the kafka KafkaTopic loop both
read this list. The last entries are the releasability ones, present only
when releasability is on.
*/ -}}
{{- define "openddil.hqOnlyTopicSpecs" -}}
{{- $specs := list "egress-c2-status|-p 8 -r 1 -c cleanup.policy=compact -c min.cleanable.dirty.ratio=0.1 -c segment.ms=60000 -c retention.ms=-1" -}}
{{- if .Values.releasability.enabled -}}
{{- $specs = append $specs "parts-availability|-p 8 -r 1 -c cleanup.policy=compact -c min.cleanable.dirty.ratio=0.1 -c segment.ms=60000 -c retention.ms=-1" -}}
{{- range .Values.egress.hubTopics -}}
{{- $specs = append $specs . -}}
{{- end -}}
{{- end -}}
{{- toJson $specs -}}
{{- end }}

{{- /*
openddil.topicSpecs -- every "name|args" topic spec one broker gets, as a JSON
list: the fixed list (read back from openddil.topicSpecWords, the text the
topic-init Job loops over), the region fan-in topics of that broker, and for
hq the hq-only list. Takes (dict "brokerId" <id> "root" $ "edge" <bool>).

On an edge broker, when the chart has an edgeTopicBudget, the specs are read
back from openddil.edgeTopicInitCreateLoop instead: the text the edge's
topic-init Job would run, where each budgeted topic carries its
retention.bytes and segment.bytes. So the KafkaTopics of an edge take the same
budget as its Redpanda topics, and the budget's own refusals reach the kafka
path. The Kafka storage is persistence.redpandaSize, the size the budget is
cut from by default. A read-back that finds another number of specs than the
list holds fails the render rather than dropping a topic.
*/ -}}
{{- define "openddil.topicSpecs" -}}
{{- $ctx := . -}}
{{- $specs := list -}}
{{- range regexFindAll "\"[^\"|]+\\|[^\"]*\"" (include "openddil.topicSpecWords" $ctx.root) -1 -}}
{{- $specs = append $specs (trimAll "\"" .) -}}
{{- end -}}
{{- $fanIn := include "openddil.regionFanInSpecs" $ctx | fromJsonArray -}}
{{- range $fanIn -}}
{{- $specs = append $specs . -}}
{{- end -}}
{{- if and $ctx.edge (hasKey $ctx.root.Values "edgeTopicBudget") -}}
{{- $budgeted := list -}}
{{- range regexFindAll "\"[a-zA-Z0-9._-]+\\|-p [^\"]*\"" (include "openddil.edgeTopicInitCreateLoop" (dict "root" $ctx.root "broker" "kafka" "extra" $fanIn)) -1 -}}
{{- $budgeted = append $budgeted (trimAll "\"" .) -}}
{{- end -}}
{{- if ne (len $budgeted) (len $specs) -}}
{{- fail (printf "broker.kind kafka: the edge topic budget's topic list for broker %s holds %d specs, the chart's list %d" $ctx.brokerId (len $budgeted) (len $specs)) -}}
{{- end -}}
{{- $specs = $budgeted -}}
{{- end -}}
{{- if eq $ctx.brokerId "hq" -}}
{{- range (include "openddil.hqOnlyTopicSpecs" $ctx.root | fromJsonArray) -}}
{{- $specs = append $specs . -}}
{{- end -}}
{{- end -}}
{{- toJson $specs -}}
{{- end }}

{{- /*
openddil.kafkaBroker -- the objects of one broker with broker.kind kafka:
a Kafka (KRaft, one combined controller and broker node), its KafkaNodePool,
the Service the clients dial, and one KafkaTopic per topic spec. Each object
is followed by a document separator.

Takes (dict "root" $ "id" <broker id> "serviceName" <Service name> "port"
<plain listener port> "links" <uplink list: the child links whose parent is
this broker> "upTls" <the parsed result of openddil.brokerUplinkTls for this
broker; absent means off>).

The plain listener is the one clients use. Each child link gets its own
listener, advertised as the uplink relay's address, as the Redpanda broker's
extra listeners are. Strimzi listener names are lowercase alphanumerics, so
"uplink_0" becomes "uplink0".

Uplink TLS (upTls.enabled): the uplink listeners require a client certificate
signed by the CA in the server Secret's ca.crt. With link control on, each
per-link listener gains TLS. With it off, one "uplinktls" listener is added on
upTls.port, advertised as the broker's own Service, and the Service gains the
port. The Secret is mounted on the node pool (not the Kafka: a node pool's
template replaces the Kafka's and is not merged). The plain listener stays
plain. Off, nothing below renders.
*/ -}}
{{- define "openddil.kafkaBroker" -}}
{{- $root := .root -}}
{{- $k := $root.Values.broker.kafka -}}
{{- $id := .id -}}
{{- $edgeBroker := .edge | default false -}}
{{- $isHq := eq $id "hq" -}}
{{- $sizing := ternary $k.hq $k.edge $isHq -}}
{{- $cluster := printf "%s-kafka-%s" $root.Release.Name $id -}}
{{- $links := .links -}}
{{- $port := .port | int -}}
{{- $up := .upTls | default dict -}}
{{- $tls := $up.enabled | default false -}}
{{- $upSecret := printf "%s-broker-uplink-tls-%s" $root.Release.Name $id -}}
{{- $upPort := $up.port | default 0 | int -}}
{{- $cfg := dict "auto.create.topics.enable" false "default.replication.factor" 1 "min.insync.replicas" 1 "offsets.topic.replication.factor" 1 "transaction.state.log.replication.factor" 1 "transaction.state.log.min.isr" 1 -}}
{{- $cfg = mergeOverwrite $cfg ($k.config | default dict) -}}
apiVersion: {{ $k.strimziApiVersion }}
kind: Kafka
metadata:
  name: {{ $cluster }}
  labels:
    {{- include "openddil.labels" $root | nindent 4 }}
  annotations:
    strimzi.io/kraft: enabled
    strimzi.io/node-pools: enabled
spec:
  kafka:
    version: {{ $k.version | quote }}
    {{- with $k.image }}
    image: {{ . | quote }}
    {{- end }}
    listeners:
      - name: plain
        port: {{ $port }}
        type: internal
        tls: false
      {{- range $links }}
      - name: {{ .listenerName | replace "_" "" }}
        port: {{ .port | int }}
        type: internal
        tls: {{ if $tls }}true{{ else }}false{{ end }}
        {{- if $tls }}
        authentication:
          type: custom
          sasl: false
          listenerConfig:
            ssl.client.auth: required
            ssl.truststore.location: /mnt/uplink-tls/ca.crt
            ssl.truststore.type: PEM
        {{- end }}
        configuration:
          {{- if $tls }}
          brokerCertChainAndKey:
            secretName: {{ $upSecret }}
            certificate: tls.crt
            key: tls.key
          {{- end }}
          brokers:
            - broker: 0
              advertisedHost: {{ $root.Release.Name }}-toxiproxy{{ include "openddil.svcDomain" $root }}
              advertisedPort: {{ .port | int }}
      {{- end }}
      {{- if and $tls (not (include "openddil.linkControlEnabled" $root)) }}
      - name: uplinktls
        port: {{ $upPort }}
        type: internal
        tls: true
        authentication:
          type: custom
          sasl: false
          listenerConfig:
            ssl.client.auth: required
            ssl.truststore.location: /mnt/uplink-tls/ca.crt
            ssl.truststore.type: PEM
        configuration:
          brokerCertChainAndKey:
            secretName: {{ $upSecret }}
            certificate: tls.crt
            key: tls.key
          brokers:
            - broker: 0
              advertisedHost: {{ .serviceName }}{{ include "openddil.svcDomain" $root }}
              advertisedPort: {{ $upPort }}
      {{- end }}
    config:
      {{- toYaml $cfg | nindent 6 }}
  entityOperator:
    {{- /* Cleared resources still leave the topic operator on: an empty
           `topicOperator:` key would read as "no topic operator". */}}
    {{- $eo := $k.entityOperator | default dict }}
    {{- /* A string or a list has no topicOperator key to read: treat it as empty, so the refusal below names the key. */}}
    {{- if not (kindIs "map" $eo) }}{{ $eo = dict }}{{ end }}
    {{- if ne (kindOf $eo.topicOperator) "map" }}
    {{- fail "broker.kafka.entityOperator.topicOperator must be a mapping: the chart's topics are KafkaTopic objects, which need the topic operator. To clear its resources, set broker.kafka.entityOperator.topicOperator.resources to null." }}
    {{- end }}
    {{- with $eo.topicOperator.resources }}
    topicOperator:
      resources:
        {{- toYaml . | nindent 8 }}
    {{- else }}
    topicOperator: {}
    {{- end }}
---
apiVersion: {{ $k.strimziApiVersion }}
kind: KafkaNodePool
metadata:
  name: {{ $cluster }}-pool
  labels:
    {{- include "openddil.labels" $root | nindent 4 }}
    strimzi.io/cluster: {{ $cluster }}
  annotations:
    # One node, with the id 0 the listener advertisements name.
    strimzi.io/next-node-ids: "[0]"
spec:
  replicas: 1
  roles:
    - controller
    - broker
  storage:
    {{- if $root.Values.persistence.redpandaUseEmptyDir }}
    type: ephemeral
    sizeLimit: {{ $root.Values.persistence.redpandaSize }}
    {{- else }}
    type: persistent-claim
    size: {{ $root.Values.persistence.redpandaSize }}
    {{- with ($root.Values.persistence.redpandaStorageClass | default $root.Values.persistence.storageClass) }}
    class: {{ . }}
    {{- end }}
    deleteClaim: false
    {{- end }}
  resources:
    {{- toYaml $sizing.resources | nindent 4 }}
  jvmOptions:
    {{- toYaml $sizing.jvmOptions | nindent 4 }}
  {{- if $tls }}
  template:
    pod:
      volumes:
        - name: uplink-tls
          secret:
            secretName: {{ $upSecret }}
            items:
              - key: ca.crt
                path: ca.crt
            {{- /* 288 is 0440: owner and group read only */}}
            defaultMode: 288
    kafkaContainer:
      volumeMounts:
        - name: uplink-tls
          mountPath: /mnt/uplink-tls
          readOnly: true
  {{- end }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ .serviceName }}
  labels:
    {{- include "openddil.labels" $root | nindent 4 }}
spec:
  selector:
    strimzi.io/cluster: {{ $cluster }}
    strimzi.io/broker-role: "true"
  ports:
    - name: kafka
      port: {{ $port }}
      targetPort: {{ $port }}
    {{- range $links }}
    - name: {{ .listenerName | replace "_" "-" }}
      port: {{ .port | int }}
      targetPort: {{ .port | int }}
    {{- end }}
    {{- if and $tls (not (include "openddil.linkControlEnabled" $root)) }}
    - name: uplink-tls
      port: {{ $upPort }}
      targetPort: {{ $upPort }}
    {{- end }}
---
{{- range $spec := (include "openddil.topicSpecs" (dict "brokerId" $id "root" $root "edge" $edgeBroker) | fromJsonArray) }}
{{- $parts := splitn "|" 2 $spec }}
{{- $topic := $parts._0 }}
{{- $args := $parts._1 | default "" }}
{{- $partitions := regexFind "-p [0-9]+" $args | trimPrefix "-p " | int }}
{{- if or (not (contains "|" $spec)) (lt $partitions 1) }}
{{- fail (printf "broker.kind kafka: topic spec %q of broker %s has no partition count; write it as \"<name>|-p <partitions> ...\"" $spec $id) }}
{{- end }}
{{- /* A topic name that is not a valid object name gets a sanitized one, with
       a short hash so two names cannot collapse into one object. */}}
{{- $safe := regexReplaceAll "[^a-z0-9-]" (lower $topic) "-" }}
{{- if ne $safe $topic }}{{- $safe = printf "%s-%s" $safe (trunc 6 (sha256sum $topic)) }}{{- end }}
apiVersion: {{ $k.strimziApiVersion }}
kind: KafkaTopic
metadata:
  name: {{ $cluster }}-{{ $safe }}
  labels:
    {{- include "openddil.labels" $root | nindent 4 }}
    strimzi.io/cluster: {{ $cluster }}
spec:
  topicName: {{ $topic }}
  partitions: {{ $partitions }}
  replicas: 1
  {{- $confs := regexFindAll "-c [^ ]+" $args -1 }}
  {{- if $confs }}
  config:
    {{- range $confs }}
    {{- $kv := splitn "=" 2 (trimPrefix "-c " .) }}
    {{ $kv._0 | quote }}: {{ $kv._1 | quote }}
    {{- end }}
  {{- end }}
---
{{- end }}
{{- end }}
