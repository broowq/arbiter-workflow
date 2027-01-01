"""Smoke-test the public status command against synthetic version 1 checkpoints."""
import copy
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile


MIB = 1024 * 1024
ATTEMPT = "00000000-0000-4000-8000-000000000001"
ONE_MORE_ATTEMPT = "00000000-0000-4000-8000-000000000002"
MIXED_CASE_ATTEMPT = "abcdef01-2345-4678-9abc-def012345678"


def snapshot(directory):
    entries = {}
    for path in directory.iterdir():
        info = path.lstat()
        content = None
        if stat.S_ISREG(info.st_mode):
            digest = hashlib.sha256()
            with path.open("rb") as reader:
                for chunk in iter(lambda: reader.read(MIB), b""):
                    digest.update(chunk)
            content = digest.hexdigest()
        elif path.is_symlink():
            content = os.readlink(path)
        entries[path.name] = (info.st_mode, info.st_size, info.st_mtime_ns, info.st_ino, content)
    return entries


def write_json(path, value):
    path.write_text(json.dumps(value), encoding="utf-8")


def check_report(data, expected):
    assert len(data) <= 16 * MIB
    assert json.loads(data) == expected
    assert data == json.dumps(expected, sort_keys=True, separators=(",", ":")).encode() + b"\n"


def job(project, goal, task):
    return {"project": project, "goal": goal, "task": task}


def decision(identity, state, priority, wave, reason, **details):
    return dict(id=identity, state=state, priority=priority, wave=wave, reason=reason, **details)


def with_fixture(binary, sample_path, checkpoint_path, work):
    def invoke(status, *args, forbidden=(ATTEMPT, ONE_MORE_ATTEMPT)):
        before = snapshot(work)
        result = subprocess.run([binary, *map(str, args)], cwd=work, capture_output=True, timeout=30)
        assert snapshot(work) == before, args
        assert result.returncode == status, (args, result.returncode, result.stderr)
        assert (bool(result.stdout), bool(result.stderr)) == (status == 0, status != 0), args
        for token in forbidden:
            assert token.lower().encode() not in result.stdout.lower(), args
            assert token.lower().encode() not in result.stderr.lower(), args
        return result.stdout, result.stderr

    plan_path = work / "workflow plan.json"
    saved_path = work / "interrupted checkpoint.json"
    variant = work / "variant.json"
    plan_path.write_bytes(sample_path.read_bytes())
    saved_path.write_bytes(checkpoint_path.read_bytes())
    checkpoint = json.loads(saved_path.read_bytes())
    compile_job = job("build", "package", "compile")
    package_job = job("build", "package", "package")
    draft_job = job("docs", "guide", "draft")
    review_job = job("docs", "guide", "review")
    interrupted = dict(
        dryRun=True, maxParallel=2, occupied=1, availableSlots=1, jobs=[draft_job],
        decisions=[
            decision(compile_job, "needsReview", 90, 0, "needsReview"),
            decision(draft_job, "queued", 50, 0, "selected", rank=1),
            decision(package_job, "queued", 0, 1, "scopeReview"),
            decision(review_job, "queued", 0, 1, "waitingForWave", blockingWave=0),
        ],
    )
    first, _ = invoke(0, "status", plan_path, saved_path)
    check_report(first, interrupted)
    assert invoke(0, "status", plan_path, saved_path)[0] == first

    before = snapshot(work)
    read_fd, write_fd = os.pipe()
    os.close(read_fd)
    try:
        broken_pipe = subprocess.run(
            [binary, "status", str(plan_path), str(saved_path)],
            cwd=work, stdout=write_fd, stderr=subprocess.PIPE, timeout=30,
        )
    finally:
        os.close(write_fd)
    assert snapshot(work) == before
    assert broken_pipe.returncode == 4, (broken_pipe.returncode, broken_pipe.stderr)
    assert broken_pipe.stderr == b"Output error.\n"
    reordered = copy.deepcopy(checkpoint)
    reordered["jobs"].reverse()
    reordered["plan"]["scopes"].reverse()
    for scope in reordered["plan"]["scopes"]:
        scope["tasks"].reverse()
    write_json(variant, reordered)
    assert invoke(0, "status", plan_path, variant)[0] == first

    complete = copy.deepcopy(checkpoint)
    for row in complete["jobs"]:
        if row["id"] == compile_job:
            row["state"] = "integrated"
        elif row["id"]["project"] == "docs":
            row["state"] = "cancelled"
    write_json(variant, complete)
    finished = dict(
        dryRun=True, maxParallel=2, occupied=0, availableSlots=2, jobs=[package_job],
        decisions=[
            decision(compile_job, "integrated", 90, 0, "integrated"),
            decision(draft_job, "cancelled", 50, 0, "cancelled"),
            decision(package_job, "queued", 0, 1, "selected", rank=1),
            decision(review_job, "cancelled", 0, 1, "cancelled"),
        ],
    )
    check_report(invoke(0, "status", plan_path, variant)[0], finished)

    for args in [(), (plan_path,), (plan_path, saved_path, "extra")]:
        invoke(2, "status", *args)

    changed_plan = json.loads(plan_path.read_bytes())
    changed_plan["maxParallel"] = 1
    write_json(variant, changed_plan)
    _, mismatch = invoke(3, "status", variant, saved_path)
    assert mismatch == b"Checkpoint plan differs from the requested plan.\n"
    suspicious_plan = json.loads(plan_path.read_bytes())
    suspicious_plan[ATTEMPT] = "unknown plan field"
    write_json(variant, suspicious_plan)
    invoke(3, "status", variant, saved_path)

    duplicate = saved_path.read_text(encoding="utf-8").replace('"version": 1', '"version": 1, "version": 1', 1)
    invalid_history = copy.deepcopy(checkpoint)
    for row in invalid_history["jobs"]:
        if row["id"] == package_job:
            row.update(state="running", token=ONE_MORE_ATTEMPT)
    suspicious = copy.deepcopy(checkpoint)
    suspicious[ATTEMPT] = "unknown checkpoint field"
    unknown_job = copy.deepcopy(checkpoint)
    unknown_job["jobs"][0]["id"]["task"] = ATTEMPT
    for invalid in [duplicate, "{", json.dumps(invalid_history), json.dumps(suspicious), json.dumps(unknown_job)]:
        variant.write_text(invalid, encoding="utf-8")
        invoke(3, "status", plan_path, variant)

    # An attempt UUID can also occur inside a valid job identifier.
    colliding = copy.deepcopy(checkpoint)
    identifier = "job-" + MIXED_CASE_ATTEMPT.upper() + "-suffix"
    for scope in colliding["plan"]["scopes"]:
        if scope["project"] == "docs":
            scope["tasks"][0]["id"] = identifier
            scope["tasks"][1]["dependencies"] = [identifier]
    for row in colliding["jobs"]:
        if row["id"] == compile_job:
            row["token"] = MIXED_CASE_ATTEMPT
        elif row["id"] == draft_job:
            row["id"]["task"] = identifier

    collision_plan = work / "identifier plan.json"
    write_json(collision_plan, colliding["plan"])
    write_json(variant, colliding)
    invoke(3, "status", collision_plan, variant, forbidden=(MIXED_CASE_ATTEMPT,))
    # A UUID-shaped ID unrelated to any attempt is a valid public job ID.
    for row in colliding["jobs"]:
        if row["id"] == compile_job:
            row["token"] = ATTEMPT
    write_json(variant, colliding)
    allowed, _ = invoke(0, "status", collision_plan, variant)
    assert json.loads(allowed)["jobs"][0]["task"] == identifier

    # This file is larger than the plan limit and still below the checkpoint limit.
    variant.write_bytes(saved_path.read_bytes() + b" " * (16 * MIB + 1))
    assert invoke(0, "status", plan_path, variant)[0] == first
    for path, limit in [(plan_path, 16 * MIB), (saved_path, 64 * MIB)]:
        with variant.open("wb") as file:
            file.truncate(limit + 1)
        args = (variant, saved_path) if path == plan_path else (plan_path, variant)
        invoke(4, "status", *args)
    variant.unlink()
    link = work / "link.json"
    link.symlink_to(saved_path.name)
    fifo = work / "pipe"
    os.mkfifo(fifo)
    for rejected in [link, fifo, work, work / "missing.json", "-", "https://example.invalid/status"]:
        invoke(4, "status", plan_path, rejected)
        invoke(4, "status", rejected, saved_path)


if __name__ == "__main__":
    binary_path, example_plan, example_checkpoint = [Path(arg).resolve(strict=True) for arg in sys.argv[1:]]
    with tempfile.TemporaryDirectory(prefix="arbiter-status-") as directory:
        with_fixture(binary_path, example_plan, example_checkpoint, Path(directory))
    print("Status smoke passed.")
