#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = []
# ///

"""Validate each gzip lane while assembling regular split inputs in caller order."""

import argparse
import hashlib
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import asdict, dataclass
from pathlib import Path
from tempfile import TemporaryDirectory
from time import perf_counter

CHUNK = 1 << 20
MAX_WORKERS = 6
MIN_CPUS = 2
MATES = (Path("input1.fq.gz"), Path("input2.fq.gz"))


@dataclass(frozen=True)
class Lane:
    """One source and its exclusive byte range in a prepared mate."""

    path: Path
    fd: int
    offset: int
    size: int


@dataclass(frozen=True)
class Measurement:
    """Per-lane wall times, including time blocked on the validator pipe."""

    start: float
    end: float
    read: float
    pipe: float
    write: float
    hashing: float
    sha: str


def stamp(path: Path) -> tuple[int, int, int, int]:
    """Follow staged symlinks and detect replacement, resizing or modification."""
    info = path.stat()
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


def write_at(lane: Lane, block: bytes, pos: int) -> int:
    """Handle short writes without ever crossing into the next lane."""
    if pos + len(block) > lane.offset + lane.size:
        message = f"Lane grew during preparation: {lane.path}"
        raise OSError(message)
    view = memoryview(block)
    while view:
        written = os.pwrite(lane.fd, view, pos)
        if written <= 0:
            message = f"Short positioned write for {lane.path}"
            raise OSError(message)
        pos += written
        view = view[written:]
    return pos


def forward(lane: Lane, start: float) -> Measurement:
    """Feed the same compressed bytes to gzip, scratch and the checksum."""
    begin = perf_counter()
    read = pipe = write = hashing = 0.0
    pos = lane.offset
    checksum = hashlib.sha256()
    # Keep gzip's diagnostics and identify the source even if it closes stdin early.
    with (
        lane.path.open("rb", buffering=0) as source,
        subprocess.Popen(
            ["gzip", "-t"],  # noqa: S607 - use the same task PATH as the shell validation
            stdin=subprocess.PIPE,
        ) as validator,
    ):
        if validator.stdin is None:
            message = "Missing gzip input pipe"
            raise RuntimeError(message)
        try:
            with validator.stdin as sink:
                while True:
                    tick = perf_counter()
                    block = source.read(CHUNK)
                    read += perf_counter() - tick
                    if not block:
                        break
                    tick = perf_counter()
                    if sink.write(block) != len(block):
                        message = f"Short gzip write for {lane.path}"
                        raise OSError(message)
                    pipe += perf_counter() - tick
                    tick = perf_counter()
                    pos = write_at(lane, block, pos)
                    write += perf_counter() - tick
                    tick = perf_counter()
                    checksum.update(block)
                    hashing += perf_counter() - tick
        except BrokenPipeError as error:
            message = f"gzip: {lane.path}: validator closed its input"
            raise OSError(message) from error
        if validator.wait() or pos != lane.offset + lane.size:
            message = f"gzip: {lane.path}: invalid or truncated lane"
            raise OSError(message)
    return Measurement(
        begin - start,
        perf_counter() - start,
        read,
        pipe,
        write,
        hashing,
        checksum.hexdigest(),
    )


def verify_mate(target: Path, checks: list[tuple[int, str]]) -> str:
    """Read sequentially in original lane order, independently of write offsets."""
    full = hashlib.sha256()
    with target.open("rb", buffering=0) as source:
        for size, expected in checks:
            digest = hashlib.sha256()
            left = size
            while left:
                block = source.read(min(CHUNK, left))
                if not block:
                    message = f"Short prepared mate: {target}"
                    raise OSError(message)
                full.update(block)
                digest.update(block)
                left -= len(block)
            if digest.hexdigest() != expected:
                message = f"Different compressed bytes or lane order: {target}"
                raise OSError(message)
        if source.read(1):
            message = f"Trailing bytes in {target}"
            raise OSError(message)
    return full.hexdigest()


def prepare(paths: list[Path], count: int, workers: int, *, verify: bool) -> None:
    """Finish validation and optional readback before exposing either mate."""
    if any(mate.exists() or mate.is_symlink() for mate in MATES):
        message = "Prepared input already exists"
        raise FileExistsError(message)
    start = perf_counter()
    before = [stamp(path) for path in paths]
    sizes = [info[2] for info in before]
    with TemporaryDirectory(dir=".") as root:
        targets = [Path(root) / mate for mate in MATES]
        jobs = []
        with ExitStack() as stack:
            for mate, target in enumerate(targets):
                output = stack.enter_context(target.open("xb", buffering=0))
                offset = 0
                for i in range(mate * count, (mate + 1) * count):
                    if not sizes[i]:
                        message = f"gzip: {paths[i]}: zero-byte lane"
                        raise OSError(message)
                    jobs.append(Lane(paths[i], output.fileno(), offset, sizes[i]))
                    offset += sizes[i]
            # The executor must drain before the shared descriptors close.
            with ThreadPoolExecutor(max_workers=workers) as pool:
                futures = [pool.submit(forward, lane, start) for lane in jobs]
                results = [future.result() for future in futures]
        for path, original in zip(paths, before, strict=True):
            if stamp(path) != original:
                message = f"Source changed during preparation: {path}"
                raise OSError(message)
        expected = [sum(sizes[:count]), sum(sizes[count:])]
        if [p.stat().st_size for p in targets] != expected:
            message = "Wrong prepared mate size"
            raise OSError(message)
        finish = perf_counter()
        lanes = [
            {"lane": i, "size": job.size, "offset": job.offset, **asdict(result)}
            for i, (job, result) in enumerate(zip(jobs, results, strict=True))
        ]
        event = {
            "event": "fused",
            "wall": finish - start,
            "workers": workers,
            "nbytes": sum(sizes),
            "lanes": lanes,
        }
        sys.stderr.write(json.dumps(event) + "\n")
        if verify:
            checks = [(size, row.sha) for size, row in zip(sizes, results, strict=True)]
            with ThreadPoolExecutor(max_workers=min(len(MATES), workers)) as pool:
                hashes = list(
                    pool.map(verify_mate, targets, [checks[:count], checks[count:]])
                )
            checked = {
                "event": "checked",
                "sha": hashes,
                "seconds": perf_counter() - finish,
            }
            sys.stderr.write(json.dumps(checked) + "\n")
        # Nuclease starts only after this foreground command succeeds.
        targets[0].rename(MATES[0])
        try:
            targets[1].rename(MATES[1])
        except OSError:
            MATES[0].unlink()
            raise


def main() -> None:
    """Budget one feeder and one validator per active lane."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cpus", type=int, required=True)
    parser.add_argument("--r1-count", type=int, required=True)
    parser.add_argument(
        "--verify", action="store_true", help="reread and verify lane hashes"
    )
    parser.add_argument(
        "lanes", type=Path, nargs="+", help="all R1 paths followed by all R2 paths"
    )
    args = parser.parse_args()
    if (
        args.cpus < MIN_CPUS
        or args.r1_count < 1
        or len(args.lanes) != 2 * args.r1_count
    ):
        parser.error("expected at least two CPUs and equal numbers of R1 and R2 lanes")
    workers = min(MAX_WORKERS, args.cpus // 2, len(args.lanes))
    try:
        prepare(args.lanes, args.r1_count, workers, verify=args.verify)
    except OSError as error:
        raise SystemExit(str(error)) from error


if __name__ == "__main__":
    main()
