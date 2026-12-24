"""The chart checks' scratch-file steps each keep their files in a folder of
their own. Each step named in STEPS must open with the folder line and then
the exit trap that removes the folder, and hold no /tmp name of its own. No
other step may hold a fixed /tmp name either, except those in EXCEPTIONS.
The runner's temp folder counts as /tmp: RUNNER_TEMP is allowed only in a
listed step's folder line, so a fixed file written under it fails too.

A fixed name under a shared temp folder lets one step read another step's
leftovers, or a stale file from an earlier run on the same runner, and pass
on it. The folder from mktemp is fresh and the trap removes it, on failure
too.

The produces declarations red-check still writes fixed names. Its own folder
is a separate change, so it is a declared exception here, printed on every
run. An exception that no longer applies fails, so it is removed rather than
left to hide a later regression in that step.

The check also runs on copies of the workflow with one fault planted in
each, held in memory. Each copy must fail with its own message, so a check
that has stopped being able to fail fails the test.

    python3 scripts/tests/red_check_step_shape.py [workflow.yml]

Exit 0 when the workflow holds the shape and every plant is caught, 1
otherwise.
"""
import copy
import os
import re
import sys

import yaml

STEPS = [
    "Deployment-layer users red-check",
    "Tier tree red-check",
    "Algorithms guard red-check",
    "Entity assignment red-check",
    "Bundle sources red-check",
    "Mirror coverage, link control on",
    "Mirror coverage red-check",
    "Mirror coverage red-check, pass 4",
    "Mirror coverage red-check, pass 5",
]
EXCEPTIONS = {
    "Produces declarations red-check":
        "writes fixed /tmp names; its own folder is a separate change",
}
FOLDER = re.compile(r'^t="\$\(mktemp -d "\$\{RUNNER_TEMP:-/tmp\}/[a-z-]+\.XXXXXX"\)"$')
TRAP = "trap 'rm -rf \"$t\"' EXIT"


def steps_of(doc):
    return [s for job in (doc.get("jobs") or {}).values()
            for s in (job.get("steps") or [])]


def fixed_name(run):
    """/tmp or the runner's temp folder named anywhere in run. The folder line
    a listed step opens with is the one place either may stand; check() keeps
    that line out of what it hands here."""
    return "/tmp" in run or "RUNNER_TEMP" in run


def check(doc):
    """Return (failures, exceptions) for a parsed workflow."""
    fails, noted = [], []
    steps = steps_of(doc)
    by_name = {s.get("name"): s for s in steps}
    for name in STEPS:
        step = by_name.get(name)
        if step is None or "run" not in step:
            fails.append("%s: no such step with a run body" % name)
            continue
        lines = step["run"].splitlines()
        if not lines or not FOLDER.match(lines[0]):
            fails.append("%s: does not open with its own mktemp folder line" % name)
        if len(lines) < 2 or lines[1] != TRAP:
            fails.append("%s: its second line is not the trap that removes the folder" % name)
        if fixed_name("\n".join(lines[1:])) or (
                lines and not FOLDER.match(lines[0]) and fixed_name(lines[0])):
            fails.append("%s: holds a fixed /tmp name" % name)
    for step in steps:
        name = step.get("name")
        if "run" not in step or name in STEPS:
            continue
        if name in EXCEPTIONS:
            if fixed_name(step["run"]):
                noted.append("%s: %s" % (name, EXCEPTIONS[name]))
            else:
                fails.append("%s: is an exception but holds no fixed /tmp name; remove it "
                             "from EXCEPTIONS" % name)
        elif fixed_name(step["run"]):
            lines = step["run"].splitlines()
            if FOLDER.match(lines[0]) and not fixed_name("\n".join(lines[1:])):
                # The right shape in a step this test does not list: its trap
                # goes unchecked until it is listed.
                fails.append("%s: opens with its own folder but is not in STEPS; list it "
                             "so its trap is checked" % (name or "(unnamed step)"))
            else:
                fails.append("%s: holds a fixed /tmp name" % (name or "(unnamed step)"))
    for name in EXCEPTIONS:
        if name not in by_name:
            fails.append("%s: is an exception but there is no such step; remove it "
                         "from EXCEPTIONS" % name)
    return fails, noted


def planted(doc, name, edit):
    doc = copy.deepcopy(doc)
    for step in steps_of(doc):
        if step.get("name") == name:
            edit(step)
            return doc
    raise LookupError(name)


def drop_line(n):
    def edit(step):
        lines = step["run"].splitlines()
        del lines[n]
        step["run"] = "\n".join(lines) + "\n"
    return edit


def main():
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        root, ".github", "workflows", "chart-checks.yml")
    with open(path, encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)

    fails, noted = check(doc)
    for line in noted:
        print("EXCEPTION %s" % line)
    for line in fails:
        print("FAIL %s" % line)
    if not fails:
        print("PASS the %d steps open with their own folder and trap; no other step "
              "holds a fixed /tmp name" % len(STEPS))

    # Plants, each on a copy of this workflow in memory. A plant whose step is
    # missing is itself a failure: the shape above has already named it.
    unlisted = next((s.get("name") for s in steps_of(doc)
                     if "run" in s and s.get("name") and s.get("name") not in STEPS
                     and s.get("name") not in EXCEPTIONS and not fixed_name(s["run"])), None)
    folder_line = 't="$(mktemp -d "${RUNNER_TEMP:-/tmp}/planted.XXXXXX")"'
    plants = [
        ("the folder line removed", STEPS[0], drop_line(0),
         "%s: does not open with its own mktemp folder line" % STEPS[0]),
        ("the trap line removed", STEPS[0], drop_line(1),
         "%s: its second line is not the trap that removes the folder" % STEPS[0]),
        ("a fixed name in a listed step", STEPS[1],
         lambda s: s.update(run=s["run"] + "echo x > /tmp/planted.log\n"),
         "%s: holds a fixed /tmp name" % STEPS[1]),
        ("a fixed name in an unlisted step", unlisted,
         lambda s: s.update(run=s["run"] + "\necho x > /tmp/planted.log\n"),
         "%s: holds a fixed /tmp name" % unlisted),
        ("a fixed name under the runner's temp folder in a listed step", STEPS[3],
         lambda s: s.update(run=s["run"] + 'echo x > "${RUNNER_TEMP:-/tmp}/planted.log"\n'),
         "%s: holds a fixed /tmp name" % STEPS[3]),
        ("a fixed name under the runner's temp folder in an unlisted step", unlisted,
         lambda s: s.update(run=s["run"] + '\necho x > "$RUNNER_TEMP/planted.log"\n'),
         "%s: holds a fixed /tmp name" % unlisted),
        ("an unlisted step given its own folder", unlisted,
         lambda s: s.update(run=folder_line + "\n" + TRAP + "\n" + s["run"]),
         "%s: opens with its own folder but is not in STEPS" % unlisted),
        ("a listed step renamed", STEPS[2], lambda s: s.update(name=s["name"] + " (renamed)"),
         "%s: no such step with a run body" % STEPS[2]),
    ]
    for name in EXCEPTIONS:
        plants.append(("the exception's fixed names removed", name,
                       lambda s: s.update(run=s["run"].replace("/tmp", "$t")),
                       "%s: is an exception but holds no fixed /tmp name" % name))
    plant_fail = 0
    for label, step, edit, want in plants:
        try:
            got, _ = check(planted(doc, step, edit))
        except LookupError:
            print("FAIL plant (%s): no step %r to plant in" % (label, step))
            plant_fail = 1
            continue
        if any(g.startswith(want) for g in got):
            print("PASS plant (%s): caught" % label)
        else:
            print("FAIL plant (%s): not caught, want %r" % (label, want))
            plant_fail = 1

    sys.exit(1 if fails or plant_fail else 0)


if __name__ == "__main__":
    main()
