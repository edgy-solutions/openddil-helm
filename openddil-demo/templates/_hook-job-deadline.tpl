{{/*
openddil.hookJobDeadline -- the active deadline of a hook Job that has none of its own.

Called with the root context at the end of a hook Job's `backoffLimit:` line:

  backoffLimit: 6{{ include "openddil.hookJobDeadline" $ }}

hookJobs.deadlineSeconds unset (no key, or null), the default: renders nothing, so the Job's
bytes are unchanged. Set: renders a newline and `  activeDeadlineSeconds: N` under the Job's
spec. Kubernetes then ends the Job as Failed N seconds after it starts, retries included, so
a pod that cannot pull, cannot be scheduled or hangs ends as Failed instead of running on
past helm's wait for the hook.

The value must be a whole number of seconds above 0. A whole number read from a values file
arrives as a float and is printed as an integer. Anything else fails the render, naming the
value: 0, a negative, a fraction, a string (even "900"), a boolean, a list or a map.

The image check keeps its own deadline, imagesPullable.deadlineSeconds, and does not call
this.
*/}}
{{- define "openddil.hookJobDeadline" -}}
{{- $hj := .Values.hookJobs -}}
{{- if not (kindIs "invalid" $hj) -}}
{{- if not (kindIs "map" $hj) -}}
{{- fail (printf "hookJobs must be a map with deadlineSeconds in it; got %v (%s)" $hj (kindOf $hj)) -}}
{{- end -}}
{{- $v := index $hj "deadlineSeconds" -}}
{{- if not (kindIs "invalid" $v) -}}
{{- $n := 0 -}}
{{- if or (kindIs "int" $v) (kindIs "int64" $v) -}}
{{- $n = int64 $v -}}
{{- else if kindIs "float64" $v -}}
{{- if ne (float64 (int64 $v)) $v -}}
{{- fail (printf "hookJobs.deadlineSeconds must be a whole number of seconds above 0, or unset; got %v" $v) -}}
{{- end -}}
{{- $n = int64 $v -}}
{{- else -}}
{{- fail (printf "hookJobs.deadlineSeconds must be a whole number of seconds above 0, or unset; got %q (%s)" (toString $v) (kindOf $v)) -}}
{{- end -}}
{{- if le $n 0 -}}
{{- fail (printf "hookJobs.deadlineSeconds must be a whole number of seconds above 0, or unset; got %d" $n) -}}
{{- end -}}
{{- printf "\n  activeDeadlineSeconds: %d" $n -}}
{{- end -}}
{{- end -}}
{{- end -}}
