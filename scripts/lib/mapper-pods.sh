# scripts/lib/mapper-pods.sh -- list the per-edge DIS mapper pods.
#
# Sourced, not run. The mapper Deployment and its pods carry the label
# openddil.io/relay-role=mapper (openddil-demo/templates/edge.yaml); nothing
# here matches on a substring of a name, so a release or edge id that contains
# "relay-" cannot be misread.
#
# list_mapper_pods NAMESPACE prints one line per mapper pod: the pod name, a
# tab, then the short name. The short name is the pod's
# app.kubernetes.io/component label (written by openddil.selectorLabels as
# relay-<edge id>) with a leading "relay-" removed, anchored at the start.
list_mapper_pods() {
  kubectl get pods -n "$1" -l openddil.io/relay-role=mapper \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.labels.app\.kubernetes\.io/component}{"\n"}{end}' \
    2>/dev/null | awk -F'\t' 'NF >= 2 && $1 != "" { sub(/^relay-/, "", $2); print $1 "\t" $2 }'
}
