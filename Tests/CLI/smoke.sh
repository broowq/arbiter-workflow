#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
    printf '%s\n' 'Usage: bash Tests/CLI/smoke.sh <binary>' >&2
    exit 2
fi

case $1 in
    /*) binary=$1 ;;
    *) binary=$PWD/$1 ;;
esac
sample=$PWD/Examples/workflow.json
pipeline=$PWD/Examples/pipeline.json
status_tests=$PWD/Tests/CLI/status.py
checkpoint=$PWD/Examples/interrupted.checkpoint.json
scratch=$(mktemp -d "${TMPDIR:-/tmp}/arbiter-workflow-cli.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"

assert_status() {
    local expected=$1 status=0
    shift
    "$binary" "$@" > stdout.txt 2> stderr.txt || status=$?
    if [[ $status != "$expected" ]]; then
        printf 'Expected exit %s, got %s (%s)\n' "$expected" "$status" "$*" >&2
        cat stderr.txt >&2
        exit 1
    fi
    if [[ $status != 0 ]]; then
        test ! -s stdout.txt
        test -s stderr.txt
    fi
}

assert_status 0 --help
grep -q 'arbiter-workflow plan <file>' stdout.txt
grep -q 'arbiter-workflow explain <file>' stdout.txt
cp "$sample" 'workflow plan.json'
assert_status 0 validate 'workflow plan.json'
grep -Fxq 'Valid workflow: 2 scopes, 4 jobs, parallel limit 2.' stdout.txt
test ! -s stderr.txt
assert_status 0 plan 'workflow plan.json'
test ! -s stderr.txt
expected='{"dryRun":true,"jobs":[{"goal":"package","project":"build","task":"compile"},{"goal":"guide","project":"docs","task":"draft"}]}'
test "$(tr -d '[:space:]' < stdout.txt)" = "$expected"
cp stdout.txt first-plan.txt
assert_status 0 plan "$sample"
cmp first-plan.txt stdout.txt
cmp "$sample" 'workflow plan.json'

assert_status 2
assert_status 2 run "$sample"
assert_status 4 validate missing.json
assert_status 4 validate .
assert_status 4 validate -
assert_status 4 validate 'https://example.invalid/workflow.json'

printf '%s\n' '{"version":1,"version":1,"maxParallel":1,"scopes":[]}' > duplicate.json
assert_status 3 validate duplicate.json
grep -q 'Duplicate JSON object key' stderr.txt
printf '%s\n' '{"version":1,"maxParallel":1,"scopes":[{"project":"p","goal":"g","tasks":[{"id":"a","dependencies":["b"]},{"id":"b","dependencies":["a"]}]}]}' > cycle.json
assert_status 3 plan cycle.json
printf '%s\n' '{"version":1,"maxParallel":1,"scopes":[{"project":"p","goal":"g","tasks":[{"id":"a","command":"touch launch-marker"}]}]}' > command.json
assert_status 3 plan command.json
grep -Fq "Unknown field 'command'" stderr.txt
printf '%s\n' '{"version":1' > invalid.json
assert_status 3 validate invalid.json
grep -q 'Invalid JSON' stderr.txt
printf '%s\n' '{"maxParallel":1,"scopes":[]}' > missing-key.json
assert_status 3 validate missing-key.json
grep -Fq "Missing required field 'version'" stderr.txt
test "$(find . -type f | LC_ALL=C sort)" = "$(printf '%s\n' ./command.json ./cycle.json ./duplicate.json ./first-plan.txt ./invalid.json ./missing-key.json ./stderr.txt ./stdout.txt './workflow plan.json')"
python3 - "$binary" "$sample" "$pipeline" <<'PYTHON'
import json
from pathlib import Path
import subprocess
import sys

binary, sample, pipeline = sys.argv[1:]
limit = 16 * 1024 * 1024


def directory_snapshot():
    return {path: path.read_bytes() for path in Path(".").iterdir()}


def invoke(status, *args):
    before = directory_snapshot()
    result = subprocess.run([binary, *map(str, args)], capture_output=True, timeout=30)
    assert directory_snapshot() == before, args
    assert result.returncode == status, (args, result.returncode, result.stderr)
    if status:
        assert not result.stdout and result.stderr, (args, result.stderr)
    else:
        assert not result.stderr, result.stderr
    return result.stdout


def explain(path):
    before = Path(path).read_bytes()
    output = invoke(0, "explain", path)
    assert len(output) <= limit and output.endswith(b"\n") and output.count(b"\n") == 1
    assert invoke(0, "explain", path) == output
    report = json.loads(output)
    assert output == json.dumps(report, sort_keys=True, separators=(",", ":")).encode() + b"\n"
    assert set(report) == {"dryRun", "maxParallel", "occupied", "availableSlots", "jobs", "decisions"}
    assert report["dryRun"] is True and report["occupied"] == 0
    assert report["availableSlots"] == report["maxParallel"]
    assert report["jobs"] == json.loads(invoke(0, "plan", path))["jobs"]
    decisions = report["decisions"]
    assert decisions == sorted(decisions, key=lambda row: (
        -row["priority"], *(row["id"][key] for key in ("project", "goal", "task"))))
    assert [row["id"] for row in decisions if row["reason"] == "selected"] == report["jobs"]
    assert all(row["state"] == "queued" for row in decisions)
    assert Path(path).read_bytes() == before
    return report


def task_rows(report):
    return {row["id"]["task"]: row for row in report["decisions"]}


old = task_rows(explain(sample))
assert (old["compile"]["reason"], old["compile"]["rank"]) == ("selected", 1)
assert (old["draft"]["reason"], old["draft"]["rank"]) == ("selected", 2)
for task in ("review", "package"):
    assert old[task]["reason"] == "waitingForWave" and old[task]["blockingWave"] == 0
    assert set(old[task]) == {"id", "state", "priority", "wave", "reason", "blockingWave"}

report = explain(pipeline)
assert report["jobs"] == [{"project": "compiler", "goal": "release", "task": "parse"}]
rows = task_rows(report)
assert rows["parse"]["rank"] == 1 and rows["parse"]["reason"] == "selected"
for task, dependencies in {"lint": ["parse"], "test": ["parse"], "package": ["lint", "test"]}.items():
    row = rows[task]
    assert row["reason"] == "waitingForDependencies" and row["unmetCount"] == len(dependencies)
    assert row["waitingOn"] == dependencies
    assert set(row) == {"id", "state", "priority", "wave", "reason", "waitingOn", "unmetCount"}

fixture = Path("priority plan.json")
scopes = [
    {"project": "z", "goal": "release", "tasks": [{"id": "unit", "priority": 10}]},
    {"project": "a", "goal": "release", "tasks": [
        {"id": "unit", "priority": 10},
        {"id": "finish", "priority": 100, "wave": 2},
    ]},
]
body = {"version": 1, "maxParallel": 1, "scopes": scopes}
fixture.write_text(json.dumps(body), encoding="utf-8")
report = explain(fixture)
assert report["jobs"] == [{"project": "a", "goal": "release", "task": "unit"}]
rows = {(row["id"]["project"], row["id"]["task"]): row for row in report["decisions"]}
assert rows["a", "finish"]["reason"] == "waitingForWave"
assert rows["a", "finish"]["blockingWave"] == 0
assert rows["z", "unit"]["reason"] == "priorityCutoff" and rows["z", "unit"]["rank"] == 2
assert set(rows["z", "unit"]) == {"id", "state", "priority", "wave", "reason", "rank"}
scopes.reverse()
scopes[0]["tasks"].reverse()
fixture.write_text(json.dumps(body), encoding="utf-8")
assert explain(fixture) == report

large = Path("large plan.json")
tasks = [{"id": "parse"}] + [{"id": f"job-{index:05d}", "dependencies": ["parse"]}
                            for index in range(9999)]
large_plan = {"version": 1, "maxParallel": 2, "scopes": [
    {"project": "scale", "goal": "check", "tasks": tasks},
]}
large.write_text(json.dumps(large_plan), encoding="utf-8")
report = explain(large)
assert len(report["decisions"]) == 10_000 and len(report["jobs"]) == 1
assert report["jobs"][0]["task"] == "parse"
tasks.append({"id": "too-many"})
large.write_text(json.dumps(large_plan), encoding="utf-8")

for name in ("duplicate.json", "cycle.json", "command.json", "invalid.json", "missing-key.json", large):
    invoke(3, "explain", name)
invoke(2, "explain")
for name in ("missing.json", ".", "-", "https://example.invalid/workflow.json"):
    invoke(4, "explain", name)
print("Explain smoke passed.")
PYTHON
python3 "$status_tests" "$binary" "$sample" "$checkpoint"
printf '%s\n' 'CLI smoke passed.'
