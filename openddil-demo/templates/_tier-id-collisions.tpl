{{- /*
openddil.validateTierIdCollisions -- fails the render when two tiers would
render an object of the same kind and name.

Every per-tier object is named from the tier's id, so two tiers collide
exactly when one id is given twice where both entries render. Without this
check the render succeeds with the object twice, and the apply keeps only
the last copy: one tier silently has no pods of its own.

Three places can hold an id twice:
  * edges: every edge renders its own pods, so a repeated edge id always
    collides (Deployment <release>-faust-edge-<id>).
  * regions: every region renders its aggregator, so a repeated region id
    always collides (Deployment <release>-faust-regional-<id>).
  * the tier list (openddil.tierList: an explicit `tiers`, or edges then
    regions): an entry renders a broker when it is an edge or a managed
    tier node, so two entries with one id collide when both do
    (StatefulSet <release>-redpanda-<id>). This is where an edge id equal
    to a region id is caught, once tier nodes manage that id.

The same pass refuses a broker-rendering entry whose id is "hq": its broker
would be <release>-redpanda-hq, which the hub always renders as its own. A
region with id "hq" that no tier node manages renders no broker and passes.

It also refuses a managed tier node whose id is "hub" while the
failure-episodes backfill is on: the backfill hook renders its run and check
Jobs for the hub under the key "hub" and for each managed tier under the
tier's id, so that tier's Jobs would be <release>-failure-episodes-backfill-hub
and -check-hub, the hub's own. With the backfill off, or a tier no tier node
manages, nothing is rendered under that key and the id passes.

Two tier patterns meet when one id is another with a word in front, so a
second pass, over the tiers a tier node manages, refuses a pair only when
both would render the same name:
  * with the backfill on, ids k and check-k: k's check Job and check-k's run
    Job are both <release>-failure-episodes-backfill-check-k. An id
    check-hub meets the hub's own check Job the same way.
  * with cmReports on, ids k and intake-k: k's cm intake and intake-k's cm
    are both Deployment and Service <release>-tier-cm-intake-k.
No prefix is refused on its own: check-x or intake-x with no managed x, or
with the switch that renders the pair off, renders.

Ids compare as exact strings: ids that differ only in case or in a suffix
name different objects and pass. The message names both entries by their
values path, the id, and one object both would render, as the chart's
other duplicate-name refusals do.

Called unconditionally from hub.yaml. Takes the chart root.
*/ -}}
{{- define "openddil.validateTierIdCollisions" -}}
{{- $root := . -}}
{{- $rel := $root.Release.Name -}}
{{- $seen := dict -}}
{{- range $i, $e := ($root.Values.edges | default list) -}}
{{- if and (kindIs "map" $e) (not (empty $e.id)) -}}
{{- $id := toString $e.id -}}
{{- $here := printf "edges[%d]" $i -}}
{{- if hasKey $seen $id -}}
{{- fail (printf "%s and %s both have id %q: two tiers would render Deployment %s-faust-edge-%s" (get $seen $id) $here $id $rel $id) -}}
{{- end -}}
{{- $_ := set $seen $id $here -}}
{{- end -}}
{{- end -}}
{{- $seen = dict -}}
{{- range $i, $r := ($root.Values.regions | default list) -}}
{{- if and (kindIs "map" $r) (not (empty $r.id)) -}}
{{- $id := toString $r.id -}}
{{- $here := printf "regions[%d]" $i -}}
{{- if hasKey $seen $id -}}
{{- fail (printf "%s and %s both have id %q: two tiers would render Deployment %s-faust-regional-%s" (get $seen $id) $here $id $rel $id) -}}
{{- end -}}
{{- $_ := set $seen $id $here -}}
{{- end -}}
{{- end -}}
{{- /* The tier list, with each entry's values path. */ -}}
{{- $paths := list -}}
{{- if $root.Values.tiers -}}
{{- range $i, $t := $root.Values.tiers -}}
{{- $paths = append $paths (printf "tiers[%d]" $i) -}}
{{- end -}}
{{- else -}}
{{- range $i, $e := ($root.Values.edges | default list) -}}
{{- $paths = append $paths (printf "edges[%d]" $i) -}}
{{- end -}}
{{- range $i, $r := ($root.Values.regions | default list) -}}
{{- $paths = append $paths (printf "regions[%d]" $i) -}}
{{- end -}}
{{- end -}}
{{- $tiers := include "openddil.tierList" $root | fromYamlArray -}}
{{- $seen = dict -}}
{{- range $i, $t := $tiers -}}
{{- if and (kindIs "map" $t) (not (empty $t.id)) -}}
{{- $id := toString $t.id -}}
{{- if or (eq (toString $t.kind) "edge") (include "openddil.isTierManaged" (dict "id" $t.id "root" $root)) -}}
{{- $here := index $paths $i -}}
{{- if eq $id "hq" -}}
{{- fail (printf "%s has id \"hq\": its broker would render StatefulSet %s-redpanda-hq, the hub's own" $here $rel) -}}
{{- end -}}
{{- if and (eq $id "hub") $root.Values.cmService.failureEpisodesBackfill.enabled (include "openddil.isTierManaged" (dict "id" $t.id "root" $root)) -}}
{{- fail (printf "%s has id \"hub\": with the failure-episodes backfill on, it would render Job %s-failure-episodes-backfill-hub, the hub's own" $here $rel) -}}
{{- end -}}
{{- if hasKey $seen $id -}}
{{- fail (printf "%s and %s both have id %q: two tiers would render StatefulSet %s-redpanda-%s" (get $seen $id) $here $id $rel $id) -}}
{{- end -}}
{{- $_ := set $seen $id $here -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- /* The prefixed pairs, among the tiers a tier node manages. */ -}}
{{- $managed := dict -}}
{{- range $i, $t := $tiers -}}
{{- if and (kindIs "map" $t) (not (empty $t.id)) (include "openddil.isTierManaged" (dict "id" $t.id "root" $root)) -}}
{{- $_ := set $managed (toString $t.id) (index $paths $i) -}}
{{- end -}}
{{- end -}}
{{- range $i, $t := $tiers -}}
{{- if and (kindIs "map" $t) (not (empty $t.id)) (include "openddil.isTierManaged" (dict "id" $t.id "root" $root)) -}}
{{- $id := toString $t.id -}}
{{- $here := index $paths $i -}}
{{- if and $root.Values.cmService.failureEpisodesBackfill.enabled (hasPrefix "check-" $id) -}}
{{- $base := trimPrefix "check-" $id -}}
{{- if eq $base "hub" -}}
{{- fail (printf "%s has id \"check-hub\": with the failure-episodes backfill on, its run Job would be Job %s-failure-episodes-backfill-check-hub, the hub's own check Job" $here $rel) -}}
{{- end -}}
{{- if hasKey $managed $base -}}
{{- fail (printf "%s has id %q and %s has id %q: with the failure-episodes backfill on, two tiers would render Job %s-failure-episodes-backfill-check-%s" (get $managed $base) $base $here $id $rel $base) -}}
{{- end -}}
{{- end -}}
{{- if and $root.Values.cmReports.enabled (hasPrefix "intake-" $id) -}}
{{- $base := trimPrefix "intake-" $id -}}
{{- if hasKey $managed $base -}}
{{- fail (printf "%s has id %q and %s has id %q: with cmReports on, two tiers would render Deployment %s-tier-cm-intake-%s" (get $managed $base) $base $here $id $rel $base) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}
