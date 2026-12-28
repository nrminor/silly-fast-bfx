"""Check compressed lane assembly independently of FASTQ parsing."""

import contextlib
import gzip
import io
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from bin.prepare_nuclease_lanes import prepare


class PrepareLanesTest(unittest.TestCase):
    """Use a private task directory and the real gzip validator."""

    def setUp(self) -> None:
        """Supply unequal lane sizes and multiple gzip members in nonlexical order."""
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(contextlib.chdir(directory))
        self.enterContext(contextlib.redirect_stderr(io.StringIO()))
        self.paths = [Path(name) for name in ("z 1.gz", "a'1.gz", "z 2.gz", "a'2.gz")]
        for path in self.paths:
            path.write_bytes(gzip.compress(path.name.encode()))
        with self.paths[0].open("ab") as stream:
            stream.write(gzip.compress(b""))

    def test_short_writes_preserve_compressed_ranges(self) -> None:
        """Retry partial writes and compare bytes, not just decompressed content."""
        write = os.pwrite

        def partial(fd: int, block: memoryview, pos: int) -> int:
            return write(fd, block[:5], pos)

        with patch("os.pwrite", partial):
            prepare(self.paths, 2, 2, verify=True)
        for mate, lanes in enumerate((self.paths[:2], self.paths[2:]), start=1):
            target = Path(f"input{mate}.fq.gz")
            self.assertFalse(target.is_symlink())
            self.assertEqual(
                target.read_bytes(), b"".join(p.read_bytes() for p in lanes)
            )

    def test_readback_catches_same_size_corruption(self) -> None:
        """Writing the promised size is insufficient for independent verification."""
        write = os.pwrite

        def corrupt(fd: int, block: memoryview, pos: int) -> int:
            return write(fd, bytes(len(block)), pos)

        with patch("os.pwrite", corrupt), self.assertRaisesRegex(OSError, "Different"):
            prepare(self.paths, 2, 2, verify=True)
        self.assertCountEqual(Path().iterdir(), self.paths)

    def test_failed_write_cleans_both_mates(self) -> None:
        """Never retry indefinitely or publish a partial input after a zero write."""
        with (
            patch("os.pwrite", return_value=0),
            self.assertRaisesRegex(OSError, "Short"),
        ):
            prepare(self.paths, 2, 2, verify=False)
        self.assertCountEqual(Path().iterdir(), self.paths)

    def test_rejects_empty_lane_without_readback(self) -> None:
        """A missing gzip member is not equivalent to a valid empty member."""
        self.paths[2].write_bytes(b"")
        with self.assertRaisesRegex(OSError, "z 2.gz"):
            prepare(self.paths, 2, 2, verify=False)
        self.assertCountEqual(Path().iterdir(), self.paths)
