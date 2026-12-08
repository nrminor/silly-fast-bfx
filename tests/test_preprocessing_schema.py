"""Validate preprocessing parameters against the pipeline JSON schema."""

import json
import unittest
from collections.abc import Mapping
from pathlib import Path

from jsonschema import Draft202012Validator

SCHEMA = json.loads(
    (Path(__file__).resolve().parents[1] / "nextflow_schema.json").read_text(
        encoding="utf-8"
    )
)
VALIDATOR = Draft202012Validator(SCHEMA)
SOURCE = {"kind": "local", "path": "/reference.fa"}


class PreprocessingSchemaTest(unittest.TestCase):
    """Exercise defaults, constraints, and preprocessing interactions."""

    def assert_valid(self, params: Mapping[str, object]) -> None:
        """Assert that a preprocessing configuration is accepted."""
        errors = list(VALIDATOR.iter_errors({"input": "samples.csv", **params}))
        self.assertEqual(errors, [], [error.message for error in errors])

    def assert_invalid(self, params: Mapping[str, object]) -> None:
        """Assert that a preprocessing configuration is rejected."""
        self.assertFalse(VALIDATOR.is_valid({"input": "samples.csv", **params}))

    def test_defaults_and_independent_overrides(self) -> None:
        """Accept defaults and independent overrides, including zero and null."""
        defaults = {
            "skip_preprocessing": False,
            "preprocessing_passthrough": False,
            "min_read_length": 50,
            "max_read_ns": 4,
            "min_read_quality_illumina": 20,
            "min_read_quality_ont": 12,
            "trim_min_quality": 0,
            "min_read_entropy": 0,
            "adapter_preset": "none",
            "merge_pairs": False,
            "merge_min_overlap": 10,
            "merge_max_mismatch_rate": 0.2,
            "merge_min_correction_delta_q": 0,
            "quality_bins": None,
            "sort_reads": False,
            "dedup": False,
            "sort_memory_mib": 1024,
            "sort_spill_compression": "zstd",
            "enrich_reference": None,
            "deplete_reference": None,
            "enrich_min_hits": 2,
            "deplete_min_hits": 2,
            "selection_policy": "depletion-veto",
        }
        self.assert_valid({})
        for key, value in defaults.items():
            with self.subTest(key=key):
                self.assertEqual(SCHEMA["properties"][key]["default"], value)
                self.assert_valid({key: value})
        for key, value in {
            "min_read_length": 0,
            "max_read_ns": None,
            "min_read_quality_illumina": 0,
            "min_read_quality_ont": 0,
            "trim_min_quality": 1,
            "min_read_entropy": 1.2,
            "adapter_preset": "illumina-nextera",
            "merge_pairs": True,
            "dedup": True,
            "sort_reads": True,
            "quality_bins": 2,
            "merge_min_overlap": 1,
            "merge_max_mismatch_rate": 0,
            "merge_min_correction_delta_q": 93,
            "sort_memory_mib": 1,
            "preprocessing_passthrough": True,
            "enrich_reference": {"fasta": SOURCE},
            "deplete_reference": {"index": SOURCE},
            "enrich_min_hits": 1,
            "deplete_min_hits": 3,
        }.items():
            with self.subTest(key=key, value=value):
                self.assert_valid({key: value})
        baseline = {
            "min_read_length": 0,
            "max_read_ns": None,
            "min_read_quality_illumina": 93,
            "min_read_quality_ont": 0,
            "enrich_min_hits": 1,
            "deplete_min_hits": 3,
        }
        self.assert_valid({**baseline, "skip_preprocessing": True})
        self.assert_valid({**baseline, "preprocessing_passthrough": True})

    def test_numeric_and_unknown_fields(self) -> None:
        """Enforce bounds and reject the old nested API and unknown fields."""
        for config in (
            {"min_read_length": -1},
            {"max_read_ns": -1},
            {"max_read_ns": 1.5},
            {"min_read_quality_illumina": 94},
            {"min_read_quality_ont": -1},
            {"trim_min_quality": 94},
            {"trim_min_quality": 0.5},
            {"min_read_entropy": 2.1},
            {"min_read_entropy": -0.1},
            {"enrich_min_hits": 0},
            {"deplete_min_hits": 0},
            {"unknown": True},
            {"preprocessing": {}},
            {"preprocessing": {"min_length": 10}},
            {"merge_min_overlap": -1},
            {"merge_min_overlap": 1.5},
            {"merge_max_mismatch_rate": -0.01},
            {"merge_max_mismatch_rate": 1.01},
            {"merge_min_correction_delta_q": -1},
            {"merge_min_correction_delta_q": 256},
            {"merge_min_correction_delta_q": 0.5},
            {"sort_memory_mib": 0},
            {"sort_memory_mib": -1},
            {"sort_memory_mib": 1.5},
            {"quality_bins": 0},
            {"quality_bins": 4},
            {"quality_bins": 2.5},
            {"quality_bins": "3"},
            {"sort_reads": "true"},
        ):
            with self.subTest(config=config):
                self.assert_invalid(config)
        self.assert_valid({"trim_min_quality": 93, "min_read_entropy": 2})
        self.assert_valid({"merge_max_mismatch_rate": 1})
        self.assert_valid({"merge_min_overlap": 0, "merge_min_correction_delta_q": 255})
        for bins in (None, 2, 3, 5):
            with self.subTest(bins=bins):
                self.assert_valid({"quality_bins": bins})

    def test_adapter_presets(self) -> None:
        """Accept the canonical CLI values and reject invented shorthand."""
        for preset in (
            "none",
            "illumina-truseq",
            "illumina-nextera",
            "illumina-truseq-small-rna",
            "illumina-stranded-rna-ligation",
            "illumina-scriptseq-truseq-methylation",
            "mgi-dnbseq",
            "qiaseq-mirna",
        ):
            with self.subTest(preset=preset):
                self.assert_valid({"adapter_preset": preset})
        self.assert_invalid({"adapter_preset": "illumina"})

    def test_sort_spill_compression_is_a_closed_string_enum(self) -> None:
        """Accept exactly the supported codec names without enabling sorting."""
        codecs = ("zstd", "lz4", "snappy", "none")
        field = SCHEMA["properties"]["sort_spill_compression"]
        self.assertEqual(field["type"], "string")
        self.assertCountEqual(field["enum"], codecs)
        for codec in codecs:
            with self.subTest(codec=codec):
                self.assert_valid({"sort_spill_compression": codec})
        for invalid in ("gzip", "ZSTD", None, 1, True, ["zstd"]):
            with self.subTest(value=invalid):
                self.assert_invalid({"sort_spill_compression": invalid})

    def test_reference_shapes_and_policy(self) -> None:
        """Require exactly one source and permit builds only for FASTA."""
        for role in ("enrich_reference", "deplete_reference"):
            for reference in (
                {"fasta": SOURCE, "build": {"kmer_length": 31}},
                {"index": SOURCE},
                None,
            ):
                self.assert_valid({role: reference})
            for reference in (
                {},
                {"fasta": SOURCE, "index": SOURCE},
                {"index": SOURCE, "build": {}},
                {"fasta": SOURCE, "min_hits": 2},
                {"fasta": SOURCE, "extra": True},
                {"fasta": {"kind": "local", "path": "relative"}},
            ):
                with self.subTest(role=role, reference=reference):
                    self.assert_invalid({role: reference})
        self.assert_valid(
            {
                "selection_policy": "enrichment-rescue",
                "enrich_reference": {"fasta": SOURCE},
                "deplete_reference": {"index": SOURCE},
            }
        )
        for config in (
            {"selection_policy": "enrichment-rescue"},
            {
                "selection_policy": "enrichment-rescue",
                "enrich_reference": {"fasta": SOURCE},
            },
            {
                "selection_policy": "enrichment-rescue",
                "enrich_reference": None,
                "deplete_reference": {"index": SOURCE},
            },
            {"selection_policy": "unknown"},
        ):
            self.assert_invalid(config)

    def test_bypass_and_passthrough_conflicts(self) -> None:
        """Optional transforms conflict with both bypass and passthrough."""
        for option in (
            {"merge_pairs": True},
            {"dedup": True},
            {"sort_reads": True},
            {"quality_bins": 2},
            {"quality_bins": 3},
            {"quality_bins": 5},
            {"trim_min_quality": 1},
            {"min_read_entropy": 0.1},
            {"adapter_preset": "illumina-nextera"},
            {"enrich_reference": {"fasta": SOURCE}},
            {"deplete_reference": {"index": SOURCE}},
        ):
            with self.subTest(option=option):
                self.assert_invalid({**option, "skip_preprocessing": True})
                self.assert_invalid({**option, "preprocessing_passthrough": True})
        self.assert_invalid(
            {"preprocessing_passthrough": True, "skip_preprocessing": True}
        )
        self.assert_valid(
            {"selection_policy": "depletion-veto", "skip_preprocessing": True}
        )
        for mode in ("skip_preprocessing", "preprocessing_passthrough"):
            with self.subTest(mode=mode):
                self.assert_valid(
                    {
                        mode: True,
                        "merge_min_overlap": 25,
                        "merge_max_mismatch_rate": 0.1,
                        "merge_min_correction_delta_q": 5,
                        "sort_memory_mib": 1,
                        "sort_spill_compression": "snappy",
                        "quality_bins": None,
                        "sort_reads": False,
                        "dedup": False,
                    }
                )
        self.assert_invalid(
            {
                "selection_policy": "enrichment-rescue",
                "enrich_reference": {"fasta": SOURCE},
                "deplete_reference": {"index": SOURCE},
                "skip_preprocessing": True,
            }
        )


if __name__ == "__main__":
    unittest.main()
