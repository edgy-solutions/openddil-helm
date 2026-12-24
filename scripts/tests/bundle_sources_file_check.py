"""Static checks for the bundle's /bundle/SOURCES file.

Usage: bundle_sources_file_check.py DOCKERFILE WORKFLOW BUILD_SCRIPT

Prints one PASS or FAIL line per check and exits 1 when any check fails.
It is run by test_bundle_sources_file.sh, which can point it at broken copies
of the three files to show that each check can fail.
"""
import sys

import yaml

COPY_LINE = "COPY bundle-sources.txt /bundle/SOURCES"
OLD_PATH = "$RUNNER_TEMP/bundle-sources.txt"


def strings(o):
    """Yield every string inside a parsed YAML value."""
    if isinstance(o, str):
        yield o
    elif isinstance(o, dict):
        for k, v in o.items():
            yield from strings(k)
            yield from strings(v)
    elif isinstance(o, list):
        for v in o:
            yield from strings(v)


def check_dockerfile(path):
    with open(path, encoding="utf-8") as f:
        lines = [ln.rstrip("\n") for ln in f]
    copies = [i for i, ln in enumerate(lines) if ln.strip() == COPY_LINE]
    perms = [i for i, ln in enumerate(lines)
             if ln.startswith("RUN") and "chmod" in " ".join(lines[i:i + 2])]
    return [
        ("Dockerfile has the SOURCES COPY exactly once", len(copies) == 1),
        ("the SOURCES COPY comes before the permissions RUN",
         len(copies) == 1 and len(perms) >= 1 and copies[0] < perms[0]),
    ]


def check_workflow(path):
    with open(path, encoding="utf-8") as f:
        wf = yaml.safe_load(f)
    steps = []
    for job in (wf.get("jobs") or {}).values():
        steps.extend(job.get("steps") or [])
    record = [s for s in steps if s.get("name") == "Record source commits"]
    run = record[0].get("run", "") if len(record) == 1 else ""
    writes = False
    for ln in run.splitlines():
        if "write-bundle-sources.sh" in ln:
            writes = True
    under_workspace = False
    for ln in run.splitlines():
        if ln.startswith("S=") and "$GITHUB_WORKSPACE/" in ln:
            under_workspace = True
    old = [s for s in strings(wf) if OLD_PATH in s]
    return [
        ("Record step runs write-bundle-sources.sh", writes),
        ("Record step output is under $GITHUB_WORKSPACE", under_workspace),
        ("no step names $RUNNER_TEMP/bundle-sources.txt", not old),
    ]


def check_build_script(path):
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    mark = [ln for ln in lines
            if "write-bundle-sources.sh" in ln and "--mark-dirty" in ln
            and not ln.lstrip().startswith("#")]
    trap = [ln for ln in lines
            if ln.startswith("trap ") and "rm " in ln and "bundle-sources.txt" in ln]
    return [
        ("build-bundle.sh calls the writer with --mark-dirty", len(mark) >= 1),
        ("build-bundle.sh traps removal of bundle-sources.txt", len(trap) >= 1),
    ]


def main():
    if len(sys.argv) != 4:
        print("usage: bundle_sources_file_check.py DOCKERFILE WORKFLOW BUILD_SCRIPT")
        return 2
    results = []
    results += check_dockerfile(sys.argv[1])
    results += check_workflow(sys.argv[2])
    results += check_build_script(sys.argv[3])
    failed = 0
    for name, ok in results:
        print("%s: %s" % ("PASS" if ok else "FAIL", name))
        if not ok:
            failed += 1
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
