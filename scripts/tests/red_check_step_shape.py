"""The chart checks' scratch-file steps each keep their files in a folder of
their own. Each step named in STEPS must open with the folder line, set the
exit trap that removes the folder before any later line uses the folder (the
trap may first remove named files, one `rm -f` each, and do nothing else),
set or reset the exit trap on no other line, and hold no /tmp name of its
own. No other step may hold a fixed /tmp name either, except those in
EXCEPTIONS.
The runner's temp folder counts as /tmp: RUNNER_TEMP is allowed only in a
listed step's folder line, so a fixed file written under it fails too.

A fixed name under a shared temp folder lets one step read another step's
leftovers, or a stale file from an earlier run on the same runner, and pass
on it. The folder from mktemp is fresh and the trap removes it, on failure
too.

A step that cannot take its own folder yet may be a declared exception,
printed on every run. The list is empty: the produces declarations red-check,
the last one, now takes its folder from the render library and names no /tmp.
An exception that no longer applies fails, so it is removed rather than left
to hide a later regression in that step. A plant hands the check a stale
exception, so that path stays able to fail while the list is empty.

Every other workflow file in the repo is read too. No step there may hold a
/tmp name. A step there that names the runner's temp folder is printed as a
NOTE on every run, not failed: a file handed from one step to a later one
lives there, and a folder of the step's own, removed when the step exits,
cannot carry it. The runner's temp folder counts by its variable or by its
`runner.temp` expression, here and in the chart checks alike.

Every string value under a step's `with:` and `env:` is read as well, in the
chart checks and in every other workflow file, with or without a run body. A
/tmp name there fails, named by file, step and key: an action's input or a
step's variable hands a path to code this test never sees. The runner's temp
folder is allowed there, since an upload or download path under it is how a
file crosses from one step to a later one. Job-level and workflow-level env:
values are read the same way, and a /tmp name there fails named by file and
job, or by file alone at workflow level: every step of the job, or of the
workflow, inherits it.

The check also runs on copies of the workflow with one fault planted in
each, held in memory, and on a copy of the publish workflow. Each copy must
fail with its own message, so a check that has stopped being able to fail
fails the test.

    python3 scripts/tests/red_check_step_shape.py [chart-checks.yml]

The argument replaces the chart checks workflow; the other files are always
read from the repo's workflow folder. Exit 0 when the workflows hold the
shape and every plant is caught, 1 otherwise.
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
    "Render tests filter Secrets red-check",
    "Render guard temp folder red-check",
    "Render guard Secret filter red-check",
    "Render guard URL count red-check",
    "Broker kind entity operator red-check",
    "Bundle loader security context red-check",
    "Bundle loader call-site red-check",
    "Bundle loader marking and per-pod count red-checks",
]
EXCEPTIONS = {}
FOLDER = re.compile(r'^t="\$\(mktemp -d "\$\{RUNNER_TEMP:-/tmp\}/[a-z-]+\.XXXXXX"\)"$')
TRAP = "trap 'rm -rf \"$t\"' EXIT"
# The trap may remove named files first, one `rm -f` each, as long as the
# folder goes last and the trap does nothing else. A named file is a quoted
# variable ("$p", "${p}") or a literal path with no glob, space or quote, so a
# trap that exits, or removes a pattern, before the folder's removal fails.
NAMED_FILE = r'(?:"\$\{?[A-Za-z_][A-Za-z0-9_]*\}?"|[A-Za-z0-9_./-]+)'
TRAP_LINE = re.compile(r"""^trap '(?:rm -f %s; )*rm -rf "\$t"' EXIT$""" % NAMED_FILE)
# Any other line that sets or resets the exit trap: `trap` at a command
# position with EXIT or 0 among its signals. The shell reads a signal name in
# any case and with an optional SIG prefix. A command position is the line's
# start, a place after ; & | ( { or a backquote, or a place after a word that
# starts a command (then, do, else, elif, if, while, until, !, time) or runs the
# builtin by another route (builtin, command, exec). A sed argument holding the
# text "a trap '...' EXIT" is not at a command position and does not count.
# A line that runs eval with trap text counts too, whatever its signals. When
# unsure, flag: a false alarm is fixed by a listed exception, a miss is not seen.
CMD_START = (r"(?:^|[;&|({`]|(?<![A-Za-z0-9_.-])(?:then|do|else|elif|if|while|until|time"
             r"|builtin|command|exec)(?=\s)|(?<![^\s;&|({`])!(?=\s))")
OTHER_TRAP = re.compile(CMD_START + r"\s*trap(?:\s+(?:'[^']*'|\"[^\"]*\"|[^\s;&|]+))*?\s+"
                        r"(?:SIG)?(?:EXIT|0)(?![A-Za-z0-9_])", re.IGNORECASE)
EVAL_TRAP = re.compile(r"(?<![A-Za-z0-9_.-])eval(?![A-Za-z0-9_.-]).*?(?<![A-Za-z0-9_])trap(?![A-Za-z0-9_])"
                       r"|(?<![A-Za-z0-9_])trap(?![A-Za-z0-9_]).*?(?<![A-Za-z0-9_.-])eval(?![A-Za-z0-9_.-])")

USES_FOLDER = re.compile(r"\$\{?t(?![A-Za-z0-9_])")
RUNNER_TEMP_EXPR = re.compile(r"\brunner\.temp\b")
WORKFLOWS = os.path.join(".github", "workflows")
FULL = "chart-checks.yml"
PUBLISH, PACKAGE = "publish-chart.yml", "Package chart"
NO_TRAP = "sets no trap that removes the folder before the folder's first use"
TRAP_AGAIN = "sets or resets the exit trap on a line other than its own trap line"
# Other forms of the exit trap's reset, each planted on its own copy: the
# shell obeys every one, so each must fail the step.
OTHER_TRAP_FORMS = [
    ("the signal name in lower case", "trap - exit"),
    ("the signal name with the SIG prefix", "trap - SIGEXIT"),
    ("the signal given as 0", "trap - 0"),
    ("a trap after then", "if true; then trap - EXIT; fi"),
    ("a trap after do", "for x in 1; do trap - EXIT; done"),
    ("a trap after else", "if false; then :; else trap - EXIT; fi"),
    ("a trap in a brace group", "{ trap - EXIT; }"),
    ("a trap in a subshell", "( trap - EXIT )"),
    ("a trap run by eval", 'eval "trap - EXIT"'),
    ("a trap continued over two lines", "trap - \\\nEXIT"),
]


def other_trap_lines(lines, trap_at):
    """Indexes of the lines, other than trap_at, that set or reset the exit
    trap. A line ending in a backslash is read joined to the next."""
    found, i = [], 0
    while i < len(lines):
        j, text = i, lines[i]
        while text.endswith("\\") and j + 1 < len(lines):
            j += 1
            text = text[:-1] + " " + lines[j]
        if i != trap_at and (OTHER_TRAP.search(text) or EVAL_TRAP.search(text)):
            found.append(i)
        i = j + 1
    return found


def steps_of(doc):
    return [s for job in (doc.get("jobs") or {}).values()
            for s in (job.get("steps") or [])]


def runner_temp(run):
    """The runner's temp folder, named by its variable or by its expression."""
    return "RUNNER_TEMP" in run or RUNNER_TEMP_EXPR.search(run) is not None


def fixed_name(run):
    """/tmp or the runner's temp folder named anywhere in run. The folder line
    a listed step opens with is the one place either may stand; check() keeps
    that line out of what it hands here."""
    return "/tmp" in run or runner_temp(run)


def value_keys(step):
    """Each `with.<key>` and `env.<key>` of one step whose value is a string
    holding a /tmp name."""
    keys = []
    for block in ("with", "env"):
        values = step.get(block)
        if not isinstance(values, dict):
            continue
        for key, value in values.items():
            if isinstance(value, str) and "/tmp" in value:
                keys.append("%s.%s" % (block, key))
    return keys


def tmp_keys(values):
    """Each key of an env: block whose value is a string holding a /tmp name."""
    if not isinstance(values, dict):
        return []
    return [key for key, value in values.items() if isinstance(value, str) and "/tmp" in value]


def value_fails(doc, fname):
    """A failure for each /tmp name in an env: value at workflow level, named
    by file; in a job's env:, named by file and job; and in a step's with: or
    env: values, named by file, step and key."""
    fails = ["%s: env.%s holds a fixed /tmp name" % (fname, key) for key in tmp_keys(doc.get("env"))]
    for job_id, job in (doc.get("jobs") or {}).items():
        if isinstance(job, dict):
            fails += ["%s: job %s: env.%s holds a fixed /tmp name" % (fname, job_id, key)
                      for key in tmp_keys(job.get("env"))]
    return fails + ["%s: %s: %s holds a fixed /tmp name" % (fname, step.get("name") or "(unnamed step)", key)
                    for step in steps_of(doc) for key in value_keys(step)]


def check_other(doc, fname):
    """Return (failures, notes) for a workflow file other than the chart
    checks. A /tmp name fails, named by file and step. A step that names the
    runner's temp folder is noted, not failed: a file handed from one step to
    a later one lives there, and a folder of the step's own, removed when the
    step exits, cannot carry it."""
    fails, notes = value_fails(doc, fname), []
    for step in steps_of(doc):
        run = step.get("run")
        if not isinstance(run, str):
            continue
        name = step.get("name") or "(unnamed step)"
        if "/tmp" in run:
            fails.append("%s: %s: holds a fixed /tmp name" % (fname, name))
        elif runner_temp(run):
            notes.append("%s: %s: names the runner's temp folder" % (fname, name))
    return fails, notes


def check(doc, exceptions=None):
    """Return (failures, exceptions) for a parsed workflow."""
    if exceptions is None:
        exceptions = EXCEPTIONS
    fails, noted = value_fails(doc, FULL), []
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
        trap_at = next((i for i, l in enumerate(lines) if i and TRAP_LINE.match(l)), None)
        first_use = next((i for i, l in enumerate(lines)
                          if i and not TRAP_LINE.match(l) and USES_FOLDER.search(l)), None)
        if trap_at is None or (first_use is not None and first_use < trap_at):
            fails.append("%s: %s" % (name, NO_TRAP))
        if other_trap_lines(lines, trap_at):
            fails.append("%s: %s" % (name, TRAP_AGAIN))
        if fixed_name("\n".join(lines[1:])) or (
                lines and not FOLDER.match(lines[0]) and fixed_name(lines[0])):
            fails.append("%s: holds a fixed /tmp name" % name)
    for step in steps:
        name = step.get("name")
        if "run" not in step or name in STEPS:
            continue
        if name in exceptions:
            if fixed_name(step["run"]):
                noted.append("%s: %s" % (name, exceptions[name]))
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
    for name in exceptions:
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


def load(path):
    with open(path, encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def main():
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, WORKFLOWS, FULL)
    doc = load(path)

    fails, noted = check(doc)
    for line in noted:
        print("EXCEPTION %s" % line)
    for line in fails:
        print("FAIL %s" % line)
    if not fails:
        print("PASS the %d steps open with their own folder and trap; no other step "
              "holds a fixed /tmp name" % len(STEPS))

    # Every other workflow file in the repo: no /tmp name in any step, and each
    # step that names the runner's temp folder printed, so it is never silent.
    folder = os.path.join(root, WORKFLOWS)
    others = {f: load(os.path.join(folder, f)) for f in sorted(os.listdir(folder))
              if f.endswith((".yml", ".yaml")) and f != FULL}
    other_fails = []
    for fname, odoc in others.items():
        ofails, onotes = check_other(odoc, fname)
        for line in onotes:
            print("NOTE %s" % line)
        for line in ofails:
            print("FAIL %s" % line)
        other_fails += ofails
    if not other_fails:
        print("PASS the other %d workflow files hold no fixed /tmp name" % len(others))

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
         "%s: %s" % (STEPS[0], NO_TRAP)),
        ("a trap that leaves the folder", STEPS[0],
         lambda s: s.update(run="\n".join([("trap 'rm -f \"$t/x\"' EXIT" if TRAP_LINE.match(l) else l)
                                           for l in s["run"].splitlines()]) + "\n"),
         "%s: %s" % (STEPS[0], NO_TRAP)),
        ("the trap moved below the folder's first use", STEPS[0],
         lambda s: s.update(run="\n".join([l for l in s["run"].splitlines() if not TRAP_LINE.match(l)]
                                          + [TRAP]) + "\n"),
         "%s: %s" % (STEPS[0], NO_TRAP)),
        ("a trap that runs another command before the folder's removal", STEPS[0],
         lambda s: s.update(run="\n".join([("trap 'exit 0; rm -rf \"$t\"' EXIT" if TRAP_LINE.match(l) else l)
                                           for l in s["run"].splitlines()]) + "\n"),
         "%s: %s" % (STEPS[0], NO_TRAP)),
        ("the exit trap reset by a later line", STEPS[0],
         lambda s: s.update(run=s["run"] + "trap - EXIT\n"),
         "%s: %s" % (STEPS[0], TRAP_AGAIN)),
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
        ("a fixed name in an env: value of a listed step", STEPS[1],
         lambda s: s.setdefault("env", {}).update(PLANTED="/tmp/planted.log"),
         "%s: %s: env.PLANTED holds a fixed /tmp name" % (FULL, STEPS[1])),
        ("the runner's temp folder by its expression in an unlisted step", unlisted,
         lambda s: s.update(run=s["run"] + '\necho x > "${{ runner.temp }}/planted.log"\n'),
         "%s: holds a fixed /tmp name" % unlisted),
    ]
    for label, line in OTHER_TRAP_FORMS:
        plants.append(("the exit trap reset: %s" % label, STEPS[0],
                       (lambda line: lambda s: s.update(run=s["run"] + line + "\n"))(line),
                       "%s: %s" % (STEPS[0], TRAP_AGAIN)))
    for name in EXCEPTIONS:
        plants.append(("the exception's fixed names removed", name,
                       lambda s: s.update(run=s["run"].replace("/tmp", "$t")),
                       "%s: is an exception but holds no fixed /tmp name" % name))
    # A stale exception: an unlisted step with no fixed name, declared anyway.
    stale = {unlisted: "planted"}
    plants.append(("a stale exception", unlisted, lambda s: None,
                   "%s: is an exception but holds no fixed /tmp name" % unlisted))
    plant_fail = 0
    # A plant on the workflow itself, not on a step: a /tmp name in its own env:.
    wdoc = copy.deepcopy(doc)
    wdoc["env"] = dict(wdoc.get("env") or {}, PLANTED="/tmp/planted.log")
    want = "%s: env.PLANTED holds a fixed /tmp name" % FULL
    if want in check(wdoc)[0]:
        print("PASS plant (a fixed name in a workflow-level env: value): caught")
    else:
        print("FAIL plant (a fixed name in a workflow-level env: value): not caught, want %r" % want)
        plant_fail = 1
    for label, step, edit, want in plants:
        try:
            got, _ = check(planted(doc, step, edit),
                           stale if label == "a stale exception" else None)
        except LookupError:
            print("FAIL plant (%s): no step %r to plant in" % (label, step))
            plant_fail = 1
            continue
        if any(g.startswith(want) for g in got):
            print("PASS plant (%s): caught" % label)
        else:
            print("FAIL plant (%s): not caught, want %r" % (label, want))
            plant_fail = 1

    # Plants in a second workflow file, on a copy of it in memory: a /tmp name
    # fails by file and step, and the runner's temp folder named by its
    # expression in a step that named no temp folder is noted.
    pub = others.get(PUBLISH) or {}
    quiet = next((s.get("name") for s in steps_of(pub)
                  if isinstance(s.get("run"), str) and s.get("name")
                  and not fixed_name(s["run"])), None)
    other_plants = [
        ("a fixed name in another workflow file", PACKAGE,
         lambda s: s.update(run=s["run"] + "\necho x > /tmp/planted.log\n"), 0,
         "%s: %s: holds a fixed /tmp name" % (PUBLISH, PACKAGE)),
        ("a fixed name in a with: value in another workflow file", PACKAGE,
         lambda s: s.setdefault("with", {}).update(path="/tmp/planted"), 0,
         "%s: %s: with.path holds a fixed /tmp name" % (PUBLISH, PACKAGE)),
        ("the runner's temp folder by its expression in another workflow file", quiet,
         lambda s: s.update(run=s["run"] + '\necho x > "${{ runner.temp }}/planted.log"\n'), 1,
         "%s: %s: names the runner's temp folder" % (PUBLISH, quiet)),
    ]
    # A plant on a job of the publish workflow: a /tmp name in the job's env:.
    job_id = next(iter(pub.get("jobs") or {}), None)
    if job_id is None:
        print("FAIL plant (a fixed name in a job-level env: value in another workflow file): "
              "no job in %s to plant in" % PUBLISH)
        plant_fail = 1
    else:
        jdoc = copy.deepcopy(pub)
        jdoc["jobs"][job_id]["env"] = dict(jdoc["jobs"][job_id].get("env") or {}, PLANTED="/tmp/planted.log")
        want = "%s: job %s: env.PLANTED holds a fixed /tmp name" % (PUBLISH, job_id)
        if want in check_other(jdoc, PUBLISH)[0]:
            print("PASS plant (a fixed name in a job-level env: value in another workflow file): caught")
        else:
            print("FAIL plant (a fixed name in a job-level env: value in another workflow file): "
                  "not caught, want %r" % want)
            plant_fail = 1
    for label, step, edit, kind, want in other_plants:
        try:
            if step is None:
                raise LookupError(step)
            got = check_other(planted(pub, step, edit), PUBLISH)[kind]
        except LookupError:
            print("FAIL plant (%s): no step %r in %s to plant in" % (label, step, PUBLISH))
            plant_fail = 1
            continue
        if want in got:
            print("PASS plant (%s): caught" % label)
        else:
            print("FAIL plant (%s): not caught, want %r" % (label, want))
            plant_fail = 1

    sys.exit(1 if fails or other_fails or plant_fail else 0)


if __name__ == "__main__":
    main()
