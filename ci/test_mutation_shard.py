#!/usr/bin/env python3
"""Tests for the --shard option and the duplicate-edit check of ci/mutation_check.py. Needs no Swift.

    python3 -I -B ci/test_mutation_shard.py
"""
import importlib.util
import subprocess
import sys
import unittest
from collections import Counter
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "mutation_check.py"


def load():
    spec = importlib.util.spec_from_file_location("mutation_check", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


mc = load()
KIT_ENTRIES = mc.SETS["kit"][1]
KIT_ALIASES = mc.ALIASES["kit"]
KIT = mc.runnable(KIT_ENTRIES, KIT_ALIASES)  # the mutations that run


def check(*args):
    return subprocess.run([sys.executable, "-I", "-B", str(SCRIPT), "--set", "kit", "--check", *args],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


class ShardPartition(unittest.TestCase):
    def test_kit_ids_are_unique(self):
        self.assertEqual(len({m[0] for m in KIT_ENTRIES}), len(KIT_ENTRIES))

    def test_the_run_set_is_every_entry_but_the_aliases(self):
        self.assertEqual(KIT_ALIASES, {"V38": "X17"})
        self.assertEqual(len(KIT), len(KIT_ENTRIES) - len(KIT_ALIASES))
        ids = {m[0] for m in KIT}
        self.assertNotIn("V38", ids)
        self.assertIn("X17", ids)

    def test_shards_partition_the_kit_set_for_n_1_to_28(self):
        for n in range(1, 29):
            with self.subTest(n=n):
                shards = [mc.shard(KIT, i, n) for i in range(1, n + 1)]
                runs = Counter(m[0] for s in shards for m in s)
                self.assertEqual(sum(len(s) for s in shards), len(KIT), "no loss, no duplicate")
                self.assertEqual(set(runs), {m[0] for m in KIT}, "no mutation lost")
                self.assertEqual({c for c in runs.values()}, {1}, "each mutation runs exactly once")
                self.assertLessEqual(max(map(len, shards)) - min(map(len, shards)), 1, "balanced")
                self.assertEqual(mc.partition_problems(KIT, n), [])

    def test_one_shard_is_the_whole_set_in_order(self):
        self.assertEqual(mc.shard(KIT, 1, 1), KIT)

    def test_order_within_a_shard_is_deterministic_and_follows_the_list(self):
        position = {m[0]: k for k, m in enumerate(KIT)}
        fresh = load()
        for n in range(1, 7):
            for i in range(1, n + 1):
                with self.subTest(shard=f"{i}/{n}"):
                    first = [m[0] for m in mc.shard(KIT, i, n)]
                    again = [m[0] for m in fresh.shard(fresh.runnable(fresh.SETS["kit"][1], fresh.ALIASES["kit"]), i, n)]
                    self.assertEqual(first, again)
                    self.assertEqual([position[mid] for mid in first],
                                     list(range(i - 1, len(KIT), n)))

    def test_partition_problems_sees_a_duplicate_id(self):
        broken = KIT + [KIT[0]]
        self.assertTrue(any(KIT[0][0] in p for p in mc.partition_problems(broken, 4)))


class ShardArgument(unittest.TestCase):
    def test_good_values_parse(self):
        self.assertEqual(mc.parse_shard("1/4"), (1, 4))
        self.assertEqual(mc.parse_shard("4/4"), (4, 4))
        self.assertEqual(mc.parse_shard("1/1"), (1, 1))

    def test_bad_values_are_rejected(self):
        for text in ["0/4", "5/4", "1/0", "junk", "", "1/", "/4", "-1/4", "1/-4", "1.0/4", " 1/4", "1/4/4", "a/b"]:
            with self.subTest(text=text):
                with self.assertRaises(ValueError):
                    mc.parse_shard(text)

    def test_shard_function_rejects_out_of_range(self):
        for i, n in [(0, 4), (5, 4), (1, 0)]:
            with self.subTest(shard=f"{i}/{n}"):
                with self.assertRaises(ValueError):
                    mc.shard(KIT, i, n)

    def test_command_line_rejects_bad_values(self):
        for text in ["0/4", "5/4", "1/0", "junk"]:
            with self.subTest(text=text):
                result = check("--shard", text)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("--shard", result.stdout)

    def test_command_line_check_passes_for_every_shard_of_4(self):
        sizes = []
        for i in range(1, 5):
            with self.subTest(shard=f"{i}/4"):
                result = check("--shard", f"{i}/4")
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertIn(f"kit: {len(KIT_ENTRIES)} entries, every target text occurs exactly once", result.stdout)
                self.assertIn("kit: V38 is covered by X17 (same edit), so V38 does not run", result.stdout)
                self.assertIn(f"kit: {len(KIT)} mutations run, no two make the same edit", result.stdout)
                self.assertIn(f"kit shard {i}/4: {len(mc.shard(KIT, i, 4))} mutations", result.stdout)
                sizes.append(len(mc.shard(KIT, i, 4)))
        self.assertEqual(sum(sizes), len(KIT))


class DuplicateEdits(unittest.TestCase):
    originals = mc.read_originals(KIT_ENTRIES)

    def problems(self, entries, aliases):
        return mc.edit_problems(entries, self.originals, aliases)

    def entry(self, mid):
        return next(m for m in KIT_ENTRIES if m[0] == mid)

    def test_the_kit_set_with_its_aliases_has_no_duplicate_edit(self):
        self.assertEqual(self.problems(KIT_ENTRIES, KIT_ALIASES), [])

    def test_x17_and_v38_are_the_same_edit_and_rejected_without_the_alias(self):
        problems = self.problems(KIT_ENTRIES, {})
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("X17 and V38 make the same edit", problems[0])

    def test_an_exact_copy_under_a_new_id_is_rejected(self):
        _, rule, rel, old, new = self.entry("K01")
        problems = self.problems(KIT_ENTRIES + [("Z99", rule, rel, old, new)], KIT_ALIASES)
        self.assertEqual(problems, [f"K01 and Z99 make the same edit in {rel}; remove one or list it in ALIASES"])

    def test_an_alias_whose_edit_differs_is_rejected(self):
        problems = self.problems(KIT_ENTRIES, {"V38": "X17", "K02": "K01"})
        self.assertEqual(problems, ["alias K02 names K01, but the two edits differ"])

    def test_an_alias_not_in_the_set_or_naming_an_alias_is_rejected(self):
        self.assertEqual(self.problems(KIT_ENTRIES, {"V38": "X17", "Q00": "X17"}),
                         ["alias Q00 is not in the set"])
        self.assertEqual(self.problems(KIT_ENTRIES, {"V38": "X17", "X17": "V38"}),
                         ["alias V38 names X17, which is not an entry that runs",
                          "alias X17 names V38, which is not an entry that runs"])

    def test_command_line_rejects_a_duplicate_edit(self):
        # Run the real script with the alias removed: the check must fail and name both entries.
        code = ("import importlib.util, sys; "
                f"spec = importlib.util.spec_from_file_location('mc', {str(SCRIPT)!r}); "
                "mc = importlib.util.module_from_spec(spec); spec.loader.exec_module(mc); "
                "mc.ALIASES['kit'] = {}; sys.exit(mc.main(['--set', 'kit', '--check']))")
        result = subprocess.run([sys.executable, "-I", "-B", "-c", code],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("X17 and V38 make the same edit", result.stdout)


if __name__ == "__main__":
    unittest.main()
