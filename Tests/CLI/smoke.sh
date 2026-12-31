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
printf '%s\n' 'CLI smoke passed.'
