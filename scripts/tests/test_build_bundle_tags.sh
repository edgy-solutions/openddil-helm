#!/usr/bin/env bash
# ===========================================================================
# test_build_bundle_tags.sh -- offline tests for the tag rules in
# .github/workflows/build-bundle.yml.
#
# Two things went wrong and this holds them shut:
#   1. The dis-sim job rebuilt and re-pushed a fixed tag (:1.0) on every
#      master run, so one tag named a different digest each time.
#   2. A re-run of the bundle job at the same five commits built again and
#      overwrote the sha-<id> tag, and moved :latest with it.
# The checks: the workflow's structure (static), the shell of the tag steps
# run against fake git, docker and jq (behaviour), and a deliberately broken
# copy that the static checks must reject (red check).
# No network, no docker, no helm, no render.
# ===========================================================================
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WF="$ROOT/.github/workflows/build-bundle.yml"

PY=""
for c in python3 python "py -3"; do
  if $c -c 'import yaml' >/dev/null 2>&1; then PY="$c"; break; fi
done
if [ -z "$PY" ]; then
  echo "FAIL: PyYAML needed"
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAIL=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAIL=1; }

cat > "$TMP/chk.py" <<'PY'
import sys
import yaml


def load(path):
    with open(path, encoding="utf-8") as f:
        return yaml.safe_load(f)


def strings(o):
    if isinstance(o, str):
        yield o
    elif isinstance(o, dict):
        for k, v in o.items():
            yield from strings(k)
            yield from strings(v)
    elif isinstance(o, list):
        for v in o:
            yield from strings(v)


def sid(steps, i):
    for n, s in enumerate(steps):
        if s.get("id") == i:
            return n
    return None


def build_step(steps):
    for s in steps:
        if str(s.get("uses", "")).startswith("docker/build-push-action"):
            return s
    return None


def tag_lines(step):
    t = (step.get("with") or {}).get("tags", "")
    return [x.strip() for x in str(t).splitlines() if x.strip()]


def dis_job(wf):
    return wf["jobs"]["build-dis-sim"]


def bundle_job(wf):
    return wf["jobs"]["build-bundle"]


def case2(wf):
    bad = [s for s in strings(dis_job(wf)) if "dis-sim:1.0" in s]
    return (not bad, "dis-sim:1.0 appears in the job")


def case6(wf):
    b = build_step(dis_job(wf).get("steps", []))
    if b is None:
        return (False, "no build step")
    lines = tag_lines(b)
    ok = (len(lines) == 2
          and "steps.src.outputs.tag" in lines[0]
          and lines[1].endswith("dis-sim:latest"))
    return (ok, "tags are not exactly the source tag and :latest: %r" % lines)


def static(path):
    wf = load(path)
    job = dis_job(wf)
    steps = job.get("steps", [])
    res = []
    res.append((1, "dis-sim job runs on master only",
                job.get("if") == "github.ref == 'refs/heads/master'"))
    ok, _ = case2(wf)
    res.append((2, "no dis-sim:1.0 anywhere in the dis-sim job", ok))
    co = [s for s in steps if "actions/checkout" in str(s.get("uses", ""))]
    res.append((3, "dis-sim checkout has fetch-depth 0",
                bool(co) and (co[0].get("with") or {}).get("fetch-depth") == 0))
    n = sid(steps, "src")
    res.append((4, "dis-sim src step reads the last commit of tools/dis-sim",
                n is not None
                and "log -1 --format=%H -- tools/dis-sim" in steps[n].get("run", "")))
    res.append((5, "every dis-sim step after src is skipped when the tag exists",
                n is not None and all(
                    "steps.src.outputs.skip != 'true'" in str(s.get("if", ""))
                    for s in steps[n + 1:])))
    ok, _ = case6(wf)
    res.append((6, "dis-sim build tags are the source tag and :latest only", ok))
    bs = bundle_job(wf).get("steps", [])
    t, e, b = sid(bs, "tags"), sid(bs, "exists"), sid(bs, "build")
    res.append((7, "bundle exists step sits between tags and build",
                None not in (t, e, b) and t < e < b))
    res.append((8, "bundle build step is skipped when the tag exists",
                b is not None
                and "steps.exists.outputs.skip != 'true'" in str(bs[b].get("if", ""))))
    pc = [s for s in bs if s.get("name") == "Pin and compare"]
    d = str(((pc[0].get("env") or {}).get("DIGEST", "")) if pc else "")
    res.append((9, "Pin and compare takes the built or the existing digest",
                "steps.build.outputs.digest" in d and "steps.exists.outputs.digest" in d))
    return res


def run_text(wf, job, i):
    steps = wf["jobs"][job]["steps"]
    n = sid(steps, i)
    return steps[n]["run"].replace("${{ github.repository_owner }}", "owner")


mode = sys.argv[1]
if mode == "static":
    for num, name, ok in static(sys.argv[2]):
        print("%s %d %s" % ("PASS" if ok else "FAIL", num, name))
elif mode == "extract":
    wf = load(sys.argv[2])
    out = sys.argv[3]
    with open(out + "/dis.sh", "w", encoding="utf-8", newline="\n") as f:
        f.write(run_text(wf, "build-dis-sim", "src"))
    with open(out + "/exists.sh", "w", encoding="utf-8", newline="\n") as f:
        f.write(run_text(wf, "build-bundle", "exists"))
elif mode == "red":
    src = open(sys.argv[2], encoding="utf-8").read()
    marker = "          tags: |\n"
    head = "build-dis-sim:"
    i = src.index(head)
    j = src.index(marker, i)
    bad = (src[:j + len(marker)]
           + "            ghcr.io/${{ github.repository_owner }}/openddil/dis-sim:1.0\n"
           + src[j + len(marker):])
    path = sys.argv[3]
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(bad)
    wf = load(path)
    r2, r6 = case2(wf)[0], case6(wf)[0]
    print("%s 16 the static checks reject a dis-sim:1.0 tag (case 2 %s, case 6 %s)"
          % ("PASS" if (not r2 and not r6) else "FAIL",
             "failed" if not r2 else "passed", "failed" if not r6 else "passed"))
PY

# ---- static -----------------------------------------------------------------
if ! $PY "$TMP/chk.py" static "$WF" > "$TMP/static.out" 2> "$TMP/static.err"; then
  fail "static checks did not run: $(tail -n 2 "$TMP/static.err")"
else
  while read -r verdict num rest; do
    if [ "$verdict" = PASS ]; then pass "$num $rest"; else fail "$num $rest"; fi
  done < "$TMP/static.out"
fi

# ---- fakes ------------------------------------------------------------------
mkdir -p "$TMP/bin"
cat > "$TMP/bin/git" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_COMMIT:-}" ] && echo "$FAKE_COMMIT"
exit 0
SH
cat > "$TMP/bin/docker" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_DOCKER_OUT:-}" ] && echo "$FAKE_DOCKER_OUT"
exit "${FAKE_DOCKER_RC:-1}"
SH
cat > "$TMP/bin/jq" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
[ -n "${FAKE_JQ:-}" ] && echo "$FAKE_JQ"
exit 0
SH
chmod +x "$TMP/bin/git" "$TMP/bin/docker" "$TMP/bin/jq"

if ! $PY "$TMP/chk.py" extract "$WF" "$TMP" 2> "$TMP/extract.err"; then
  fail "could not extract the step scripts: $(tail -n 2 "$TMP/extract.err")"
  exit 1
fi

SHA=c79b5b08feb8ff38349f32945b9d9545a5fa36fa
N=0
# run SCRIPT -- runs a step script with the fakes; sets RC and OUT (the file)
run() {
  N=$((N + 1))
  OUT="$TMP/out.$N"
  : > "$OUT"
  PATH="$TMP/bin:$PATH" GITHUB_OUTPUT="$OUT" bash "$1" > "$TMP/log.$N" 2>&1
  RC=$?
}

# ---- dis-sim src step -------------------------------------------------------
export FAKE_COMMIT="$SHA" FAKE_DOCKER_RC=0 FAKE_DOCKER_OUT="" FAKE_JQ="" EXTRA=""
run "$TMP/dis.sh"
if [ "$RC" = 0 ] && grep -qx 'skip=true' "$OUT" \
   && grep -qx 'tag=ghcr.io/owner/openddil/dis-sim:sha-c79b5b0' "$OUT" \
   && grep -qx "commit=$SHA" "$OUT"; then
  pass "10 dis-sim src, tag exists: skip=true, tag and commit written"
else
  fail "10 dis-sim src, tag exists (rc=$RC)"
fi

FAKE_DOCKER_RC=1 run "$TMP/dis.sh"
if [ "$RC" = 0 ] && grep -qx 'skip=false' "$OUT" \
   && grep -qx 'tag=ghcr.io/owner/openddil/dis-sim:sha-c79b5b0' "$OUT"; then
  pass "11 dis-sim src, tag absent: skip=false, same tag"
else
  fail "11 dis-sim src, tag absent (rc=$RC)"
fi

FAKE_COMMIT="" run "$TMP/dis.sh"
if [ "$RC" != 0 ]; then
  pass "12 dis-sim src, no commit touches tools/dis-sim: fails"
else
  fail "12 dis-sim src, no commit: exited 0"
fi

# ---- bundle exists step -----------------------------------------------------
FAKE_DOCKER_RC=0 FAKE_DOCKER_OUT='{"digest":"sha256:aaaa"}' FAKE_JQ="sha256:aaaa" \
  ID=0123456 run "$TMP/exists.sh"
if [ "$RC" = 0 ] && grep -qx 'skip=true' "$OUT" && grep -qx 'digest=sha256:aaaa' "$OUT"; then
  pass "13 bundle exists, present: skip=true, digest written"
else
  fail "13 bundle exists, present (rc=$RC)"
fi

FAKE_DOCKER_RC=0 FAKE_DOCKER_OUT='{"digest":"sha256:aaaa"}' FAKE_JQ="sha256:aaaa" \
  ID=0123456 EXTRA=v9.9.9 run "$TMP/exists.sh"
if [ "$RC" != 0 ] && ! grep -q '^skip=' "$OUT"; then
  pass "14 bundle exists, present with a tag input: refuses, no skip line"
else
  fail "14 bundle exists, present with a tag input (rc=$RC)"
fi

FAKE_DOCKER_RC=1 FAKE_DOCKER_OUT="" FAKE_JQ="" ID=0123456 run "$TMP/exists.sh"
if [ "$RC" = 0 ] && grep -qx 'skip=false' "$OUT" && ! grep -q '^digest=' "$OUT"; then
  pass "15 bundle exists, absent: skip=false, no digest"
else
  fail "15 bundle exists, absent (rc=$RC)"
fi

# ---- red check --------------------------------------------------------------
if $PY "$TMP/chk.py" red "$WF" "$TMP/bad.yml" > "$TMP/red.out" 2> "$TMP/red.err"; then
  read -r verdict num rest < "$TMP/red.out"
  if [ "$verdict" = PASS ]; then pass "$num $rest"; else fail "$num $rest"; fi
else
  fail "16 red check did not run: $(tail -n 2 "$TMP/red.err")"
fi

if [ "$FAIL" = 0 ]; then
  echo "all build workflow tag checks passed"
else
  echo "build workflow tag checks FAILED"
fi
exit "$FAIL"
