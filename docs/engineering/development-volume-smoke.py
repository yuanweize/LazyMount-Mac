#!/usr/bin/env python3
"""Compare disposable Git and file I/O on two macOS volumes. No mount actions."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import stat
import statistics
import subprocess
import tempfile
import time

MIB = 1024 * 1024
FILE_COUNT = 2000
UPDATED = 500
SEQ_MIB = 32


def run_trial(root, is_mount):
    root = root.resolve(strict=True)
    if not root.is_dir() or (is_mount and not root.is_mount()):
        raise RuntimeError("The test root is not the expected mounted directory")
    identity = root.stat().st_dev

    def guard():
        if root.stat().st_dev != identity or (is_mount and not root.is_mount()):
            raise RuntimeError("Mount changed during test; stop and inspect before continuing")

    if shutil.disk_usage(root).free < 256 * MIB:
        raise RuntimeError("At least 256 MiB free is required")
    scratch = Path(tempfile.mkdtemp(prefix="lazymount-dev-smoke-", dir=root))
    try:
        # Keep Git config, identity, templates and any hooks isolated from real checkouts.
        home, empty = scratch / "home", scratch / "empty"
        home.mkdir()
        empty.mkdir()
        env = {
            "PATH": os.defpath + ":/opt/homebrew/bin:/usr/local/bin",
            "HOME": str(home), "XDG_CONFIG_HOME": str(home),
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_OPTIONAL_LOCKS": "0", "LC_ALL": "C"
        }
        def git(cwd, *args):
            guard()
            return subprocess.run(
                ["git", "-c", f"core.hooksPath={empty}", "-c", "user.name=Smoke test",
                 "-c", "user.email=smoke@invalid.example", *args], cwd=cwd,
                env=env, capture_output=True, check=True, timeout=90, text=True
            ).stdout

        def timed(fn):
            guard()
            start = time.perf_counter_ns()
            result = fn()
            guard()
            return round((time.perf_counter_ns() - start) / 1e6, 2), result

        file = scratch / "payload.partial"
        final = scratch / "payload.bin"
        block = os.urandom(MIB)
        expected = hashlib.sha256()
        for _ in range(SEQ_MIB):
            expected.update(block)

        def put():
            with file.open("xb") as f:
                for _ in range(SEQ_MIB):
                    f.write(block)
                f.flush()
                os.fsync(f.fileno())
            os.replace(file, final)

        def readback():
            digest = hashlib.sha256()
            with final.open("rb") as f:
                for slot in iter(lambda: f.read(MIB), b""):
                    digest.update(slot)
            return digest.hexdigest()

        put_ms, _ = timed(put)
        read_ms, actual = timed(readback)
        if actual != expected.hexdigest() or final.stat().st_size != SEQ_MIB * MIB:
            raise RuntimeError("Readback mismatch")
        try:
            fd = os.open(final, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            pass
        else:
            os.close(fd)
            raise RuntimeError("The filesystem allowed an exclusive create over an existing file")

        repo = scratch / "repo"
        repo.mkdir()
        git(repo, "init", "-q", "--initial-branch=main", f"--template={empty}")
        for i in range(FILE_COUNT):
            (repo / f"piece-{i:04d}").write_bytes(f"{i:04d}".encode() * 256)
        added, _ = timed(lambda: git(repo, "add", "."))
        commit, _ = timed(lambda: git(repo, "commit", "-qm", "Smoke-test fixture"))
        for i in range(UPDATED):
            (repo / f"piece-{i:04d}").write_bytes(f"{i:04d}".encode() * 255 + b"edit")
        edited, _ = timed(lambda: git(repo, "add", "."))
        git(repo, "commit", "-qm", "Update 500 fixture files")
        statuses = []
        for _ in range(5):
            n, out = timed(lambda: git(repo, "status", "--porcelain"))
            if out:
                raise RuntimeError("Synthetic repository is unexpectedly dirty")
            statuses.append(n)
        git(repo, "branch", "prior", "HEAD^")
        switches = []
        for branch in ("prior", "main", "prior", "main"):
            n, _ = timed(lambda branch=branch: git(repo, "switch", "-q", branch))
            switches.append(n)
        cloned = scratch / "clone"
        clone, _ = timed(lambda: git(scratch, "clone", "-q", "--no-local", "repo", "clone"))
        fsck, _ = timed(lambda: git(cloned, "fsck", "--full", "--no-reflogs"))
        if git(repo, "rev-parse", "HEAD") != git(cloned, "rev-parse", "HEAD"):
            raise RuntimeError("Clone HEAD mismatch")
        return {
            "payload_mib": SEQ_MIB, "readback_sha256_match": True,
            "write_fsync_rename_ms": put_ms, "warm_read_hash_ms": read_ms,
            "exclusive_existing_file_rejected": True, "git_initial_add_ms": added,
            "git_commit_ms": commit, "git_update_add_ms": edited,
            "git_status_samples_ms": statuses, "git_status_median_ms": statistics.median(statuses),
            "git_switch_samples_ms": switches, "git_switch_median_ms": statistics.median(switches),
            "git_local_transport_clone_ms": clone, "git_fsck_ms": fsck, "git_heads_match": True
        }
    finally:
        guard()
        if scratch.parent != root or not stat.S_ISDIR(scratch.lstat().st_mode):
            raise RuntimeError("Scratch directory identity changed; not removing it")
        shutil.rmtree(scratch)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--local", type=Path, required=True, help="directory on the local SSD")
    parser.add_argument("--mounted", type=Path, required=True, help="root of the expected, already-mounted volume")
    args = parser.parse_args()
    if args.local.resolve().stat().st_dev == args.mounted.resolve().stat().st_dev:
        parser.error("Expected two different filesystems")
    if not args.mounted.resolve().is_mount():
        parser.error("Not a mount point: refusing to write into a fallback directory")
    print(json.dumps({
        "method": "single attached-volume session, warm readback, not a recovery test",
        "platform": platform.system(), "machine": platform.machine(),
        "fixture": {"files": FILE_COUNT, "updates": UPDATED, "payload_mib": SEQ_MIB},
        "local": run_trial(args.local, False), "mounted": run_trial(args.mounted, True)
    }, indent=2))


if __name__ == "__main__":
    main()
