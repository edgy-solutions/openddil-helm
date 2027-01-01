#!/usr/bin/env python3
"""Print a suite-manifest `ranOn` entry from a lab-ran check result.

Usage: record_lab_ran.py --result RESULT.json --pods PODS.json --lab NAME --revision N

RESULT.json is the --json output of check_lab_ran.py; PODS.json is the saved
`kubectl get pods -o json` file it read. Prints one YAML flow mapping to stdout
for a reader to paste under `ranOn:` in the manifest; never edits the manifest.
The manifest sha256 the result names goes to stderr, to compare with the
manifest being edited. Exit 2 if the pods file's sha256 is not the one the
result names, or the inputs are unusable.
"""
import argparse
import datetime
import hashlib
import json
import sys

# Key names in the lab-ran check's --json output. They must match the keys
# check_lab_ran.py writes.
KEYS = {
    "verdict": "verdict",
    "podsSha256": "pods_sha256",
    "manifestSha256": "manifest_sha256",
}


def sha256_file(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def q(s):
    return json.dumps(s)  # a JSON string is a valid quoted YAML scalar


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--result", required=True)
    ap.add_argument("--pods", required=True)
    ap.add_argument("--lab", required=True)
    ap.add_argument("--revision", required=True, type=int)
    a = ap.parse_args(argv)
    try:
        result_hash = sha256_file(a.result)
        with open(a.result, encoding="utf-8") as f:
            res = json.load(f)
        verdict = res[KEYS["verdict"]]
        named_pods = res[KEYS["podsSha256"]]
        named_manifest = res[KEYS["manifestSha256"]]
        pods_hash = sha256_file(a.pods)
    except (OSError, ValueError, KeyError, TypeError) as e:
        print("record_lab_ran: cannot use inputs: %r" % e, file=sys.stderr)
        return 2
    if pods_hash != named_pods:
        print("record_lab_ran: pods file sha256 %s is not the one the result names (%s)"
              % (pods_hash, named_pods), file=sys.stderr)
        return 2
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print("{lab: %s, chartRevision: %d, readAt: %s, podsSha256: %s, resultSha256: %s, verdict: %s}"
          % (q(a.lab), a.revision, q(now), q(pods_hash), q(result_hash), q(verdict)))
    print("manifest sha256 named by the result: %s" % named_manifest, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
