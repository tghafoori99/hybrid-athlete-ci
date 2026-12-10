#!/usr/bin/env python3
"""Tests for the --shard option, the duplicate-edit check and the --changed-since selection of
ci/mutation_check.py. Needs no Swift.

    python3 -I -B ci/test_mutation_shard.py
"""
import ast
import hashlib
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "mutation_check.py"


def load(path=SCRIPT):
    spec = importlib.util.spec_from_file_location("mutation_check", path)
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

    def test_shards_partition_the_kit_set_for_n_1_to_40(self):
        for n in range(1, 41):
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


PKG = mc.KIT
ENTRIES = [
    ("A1", "rule", PKG + "/Sources/Alpha/One.swift", "a", "b"),
    ("A2", "rule", PKG + "/Sources/Alpha/Two.swift", "c", "d"),
    ("B1", "rule", PKG + "/Sources/Beta/One.swift", "e", "f"),
    ("B2", "rule", PKG + "/Sources/Beta/One.swift", "g", "h"),
    ("B3", "rule", PKG + "/Sources/Beta/One.swift", "g", "h"),  # an alias of B2
    ("P1", "rule", "Apps/iOS/View.swift", "i", "j"),
]
ALIASES = {"B3": "B2"}
MODULES = {"Alpha", "Beta", "Gamma"}  # Gamma has tests but no mutation


def select(changed, base=ENTRIES, entries=ENTRIES, harness_changed=False):
    selected, reasons = mc.select_changed(changed, base, entries, ALIASES, MODULES, harness_changed)
    return [m[0] for m in selected], reasons


class ChangedSelection(unittest.TestCase):
    def test_rule_1_a_changed_target_file_selects_its_mutations(self):
        ids, reasons = select([PKG + "/Sources/Beta/One.swift"])
        self.assertEqual(ids, ["B1", "B2"])
        self.assertEqual(reasons, ["Sources/Beta: target files changed (2 mutations)"])
        self.assertEqual(select(["Apps/iOS/View.swift"]), (["P1"], ["Apps/iOS/View.swift: target files changed (1 mutations)"]))

    def test_a_changed_file_that_no_mutation_targets_selects_nothing(self):
        self.assertEqual(select([PKG + "/Sources/Alpha/Three.swift"])[0], [])

    def test_rule_2_a_new_entry_is_selected_and_unchanged_ones_in_unchanged_files_are_not(self):
        ids, reasons = select([], base=[m for m in ENTRIES if m[0] != "A2"])
        self.assertEqual(ids, ["A2"])
        self.assertEqual(reasons, ["A2: new entries"])

    def test_new_entries_are_named_as_runs_of_the_list(self):
        ids, reasons = select([], base=[m for m in ENTRIES if m[0] in ("B1", "B2", "B3")])
        self.assertEqual(ids, ["A1", "A2", "P1"])
        self.assertEqual(reasons, ["A1..A2, P1: new entries"])
        self.assertEqual(select([], base=[])[1], ["A1..P1: new entries"])

    def test_rule_2_a_changed_old_new_rule_or_file_of_an_existing_id_is_selected(self):
        for k, text in [(3, "a2"), (4, "b2"), (1, "another rule"), (2, PKG + "/Sources/Alpha/Two.swift")]:
            with self.subTest(field=k):
                base = [m[:k] + (text,) + m[k + 1:] if m[0] == "A1" else m for m in ENTRIES]
                ids, reasons = select([], base=base)
                self.assertEqual(ids, ["A1"])
                self.assertEqual(reasons, ["A1: changed entries"])

    def test_rule_3_changed_tests_of_a_module_select_the_mutations_of_that_module(self):
        ids, reasons = select([PKG + "/Tests/AlphaTests/OneTests.swift"])
        self.assertEqual(ids, ["A1", "A2"])
        self.assertEqual(reasons, ["Tests/AlphaTests changed: 2 mutations of Sources/Alpha"])
        self.assertEqual(select([PKG + "/Tests/AlphaTests/Fixtures/data.json"])[0], ["A1", "A2"])
        self.assertEqual(select([PKG + "/Tests/GammaTests/OneTests.swift"])[0], [])

    def test_rule_4_full_fallback_selects_everything_with_a_reason(self):
        everything = ["A1", "A2", "B1", "B2", "P1"]
        cases = {
            "Package.swift": dict(changed=[PKG + "/Package.swift"]),
            "Package.resolved": dict(changed=[PKG + "/Package.resolved"]),
            "a test folder without a module": dict(changed=[PKG + "/Tests/DeltaTests/OneTests.swift"]),
            "a test folder not named <Module>Tests": dict(changed=[PKG + "/Tests/Helpers/Fake.swift"]),
            "a file directly in Tests": dict(changed=[PKG + "/Tests/AlphaTests"]),
            "the harness": dict(changed=["ci/mutation_check.py"], harness_changed=True),
            "no base entries": dict(changed=[], base=None),
        }
        for case, kwargs in cases.items():
            with self.subTest(case=case):
                ids, reasons = select(**kwargs)
                self.assertEqual(ids, everything)
                self.assertTrue(reasons, "a full run always says why")
                self.assertTrue(all(r.startswith("full run: ") for r in reasons), reasons)

    def test_the_full_fallback_names_its_cause(self):
        self.assertIn("full run: " + PKG + "/Package.swift changed", select([PKG + "/Package.swift"])[1])
        self.assertIn("full run: ci/mutation_check.py changed outside its mutation lists",
                      select([], harness_changed=True)[1])
        self.assertIn("full run: the base version of the mutation set cannot be read", select([], base=None)[1])
        self.assertTrue(any("Helpers/Fake.swift" in r for r in select([PKG + "/Tests/Helpers/Fake.swift"])[1]))

    def test_aliases_never_run_and_the_order_follows_the_list(self):
        changed = ["Apps/iOS/View.swift", PKG + "/Sources/Beta/One.swift", PKG + "/Sources/Alpha/One.swift"]
        self.assertEqual(select(changed)[0], ["A1", "B1", "B2", "P1"])
        ids, _ = select([], base=[m for m in ENTRIES if m[0] != "B3"])  # the alias itself is new
        self.assertEqual(ids, [])

    def test_a_docs_only_change_selects_nothing(self):
        ids, reasons = select(["docs/engineering-workflow.md", "README.md"])
        self.assertEqual(ids, [])
        self.assertEqual(reasons, ["no change touches a mutation entry, its target file or the tests of its module"])

    def test_a_selection_of_the_kit_set_shards_exactly_once_and_deterministically(self):
        base = [m for k, m in enumerate(KIT_ENTRIES) if k % 7]
        changed = [KIT[0][2], PKG + "/Tests/TrainingSyncTests/X.swift"]
        modules = {"TrainingStore", "TrainingSync", "TrainingSession", "TrainingCoach"}
        selected, _ = mc.select_changed(changed, base, KIT_ENTRIES, KIT_ALIASES, modules)
        again, _ = mc.select_changed(list(reversed(changed)), base, KIT_ENTRIES, KIT_ALIASES, modules)
        self.assertEqual(selected, again)
        self.assertTrue(0 < len(selected) < len(KIT))
        position = {m[0]: k for k, m in enumerate(KIT)}
        self.assertEqual([position[m[0]] for m in selected], sorted(position[m[0]] for m in selected))
        for n in range(1, 41):
            with self.subTest(n=n):
                shards = [mc.shard(selected, i, n) for i in range(1, n + 1)]
                runs = Counter(m[0] for s in shards for m in s)
                self.assertEqual(sum(len(s) for s in shards), len(selected), "no loss, no duplicate")
                self.assertEqual(set(runs), {m[0] for m in selected})
                self.assertEqual(set(runs.values()), {1})
                self.assertEqual(mc.partition_problems(selected, n), [])

    def test_plan_shard_count(self):
        for selected, shards in [(0, 1), (1, 1), (12, 1), (13, 2), (1403, 90)]:
            with self.subTest(selected=selected):
                self.assertEqual(mc.plan(selected),
                                 {"selected": selected, "shards": shards, "matrix": list(range(1, shards + 1))})

    def test_command_line_plan_with_a_base_that_cannot_be_resolved_runs_everything(self):
        result = check("--changed-since", "no-such-commit-xyz", "--plan", "--shard", "1/4")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn(f"kit: {len(KIT)} of {len(KIT)} selected since no-such-commit-xyz", result.stdout)
        self.assertIn("  full run: base no-such-commit-xyz cannot be resolved", result.stdout)
        self.assertIn(f"kit shard 1/4: {len(mc.shard(KIT, 1, 4))} mutations", result.stdout)
        self.assertIn(f"(changed since no-such-commit-xyz: {len(KIT)} of {len(KIT)} selected)", result.stdout)
        self.assertEqual(json.loads(result.stdout.strip().splitlines()[-1]),
                         {**mc.plan(len(KIT)), "digest": mc.digest(KIT)})

    def test_an_iterator_of_changed_paths_is_read_once_only(self):
        self.assertEqual(select(iter([PKG + "/Sources/Beta/One.swift"]))[0], ["B1", "B2"])
        self.assertEqual(select(iter([PKG + "/Tests/AlphaTests/OneTests.swift"]))[0], ["A1", "A2"])

    def test_a_base_that_exits_on_import_cannot_be_read(self):
        self.assertIsNone(mc.load_entries(b"raise SystemExit(3)\n", "kit"))
        self.assertIsNone(mc.load_entries(b"SETS = {}\n", "kit"))
        self.assertIsNone(mc.load_entries(b"def (\n", "kit"))
        self.assertIsNone(mc.load_entries(b'SETS = {"kit": (".", [("A1", "r", "f", "a")])}\n', "kit"))
        self.assertEqual(mc.load_entries(b'SETS = {"kit": (".", [("A1", "r", "f", "a", "b")])}\n', "kit"),
                         [("A1", "r", "f", "a", "b")])
        self.assertEqual(mc.load_entries(SCRIPT.read_bytes(), "kit"), [tuple(m) for m in KIT_ENTRIES])


class PlanDigest(unittest.TestCase):
    def test_the_digest_is_the_sha256_of_the_ids_as_a_json_array_in_order(self):
        self.assertEqual(mc.digest(ENTRIES[:2]), hashlib.sha256(b'["A1","A2"]').hexdigest())
        self.assertNotEqual(mc.digest(ENTRIES[:2]), mc.digest(ENTRIES[1::-1]), "order counts")
        self.assertNotEqual(mc.digest(KIT), mc.digest(KIT[:-1]), "a lost mutation counts")

    def test_the_digest_keeps_the_boundaries_between_ids(self):
        ids = lambda *names: [(name, "rule", "f", "a", "b") for name in names]
        self.assertNotEqual(mc.digest(ids("A\nB", "C")), mc.digest(ids("A", "B\nC")))
        self.assertNotEqual(mc.digest(ids('A","B')), mc.digest(ids("A", "B")))

    def test_a_shard_runs_only_the_plan_it_was_given(self):
        plan = json.loads(check("--plan").stdout.strip().splitlines()[-1])
        self.assertEqual(plan["digest"], mc.digest(KIT))
        good = check("--shard", f"1/{plan['shards']}", "--expect-digest", plan["digest"])
        self.assertEqual(good.returncode, 0, good.stdout)
        refusals = {
            "another digest": ["--shard", f"1/{plan['shards']}", "--expect-digest", "0" * 64],
            "an empty digest": ["--shard", f"1/{plan['shards']}", "--expect-digest", ""],
            "another shard count": ["--shard", "1/4", "--expect-digest", plan["digest"]],
            # A shard whose own selection fell back to every mutation while the plan selected fewer.
            "another selection": ["--shard", "1/90", "--expect-digest", mc.digest(KIT[:740]),
                                  "--changed-since", "no-such-commit-xyz"],
        }
        for case, args in refusals.items():
            with self.subTest(case=case):
                result = check(*args)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertIn("REFUSED, nothing ran", result.stdout.splitlines()[-1])

    def test_expect_digest_needs_a_shard(self):
        result = check("--expect-digest", mc.digest(KIT))
        self.assertEqual(result.returncode, 2, result.stdout)


class SummaryLine(unittest.TestCase):
    def test_fields_5_and_7_are_caught_and_total_for_a_full_and_a_partial_run(self):
        for note in ["", " (changed since 505ad39: 96 of 1402 selected)"]:
            with self.subTest(note=note):
                line = mc.summary("kit shard 3/90", 16, 2, 1, note)
                fields = line.split()
                self.assertEqual(fields[:4], ["summary:", "kit", "shard", "3/90:"])
                self.assertEqual((fields[4], fields[5], fields[6]), ("13", "of", "16"))
                self.assertTrue(line.endswith("2 survived, 1 did not compile" + note), line)


class CanonicalPaths(unittest.TestCase):
    def test_the_real_sets_use_canonical_paths(self):
        for name, (_, entries) in mc.SETS.items():
            with self.subTest(set=name):
                self.assertEqual(mc.path_problems(entries), [])

    def test_other_spellings_of_a_path_are_refused(self):
        for rel in ["./" + PKG + "/Sources/Alpha/One.swift", PKG + "/Sources/../Sources/Alpha/One.swift",
                    PKG + "\\Sources\\Alpha\\One.swift", "/" + PKG + "/Sources/Alpha/One.swift",
                    PKG + "//Sources/Alpha/One.swift", PKG + "/Sources/./Alpha/One.swift", "",
                    "C:/Repo/" + PKG + "/Sources/Alpha/One.swift", "C:" + PKG + "/Sources/Alpha/One.swift",
                    "file:" + PKG + "/Sources/Alpha/One.swift"]:
            with self.subTest(rel=rel):
                problems = mc.path_problems([("Z1", "rule", rel, "a", "b")])
                self.assertEqual(len(problems), 1)
                self.assertIn("Z1", problems[0])

    def test_a_path_through_a_symlink_is_refused(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name) / "repo"
        source = root / PKG / "Sources" / "Alpha" / "One.swift"
        source.parent.mkdir(parents=True)
        source.write_text("let one_a = 1\n", encoding="utf-8")
        (root / "ci").mkdir()
        outside = Path(folder.name) / "outside.swift"
        outside.write_text("let x = 1\n", encoding="utf-8")
        try:
            (root / "ci" / "link.swift").symlink_to(source)
            (root / "Linked").symlink_to(root / PKG, target_is_directory=True)
            (root / "ci" / "out.swift").symlink_to(outside)
        except (OSError, NotImplementedError) as error:
            self.skipTest(f"symlinks cannot be made here: {error}")
        self.assertEqual(mc.path_problems([("A1", "rule", PKG + "/Sources/Alpha/One.swift", "a", "b")], root), [])
        for rel in ["ci/link.swift", "Linked/Sources/Alpha/One.swift", "ci/out.swift"]:
            with self.subTest(rel=rel):
                problems = mc.path_problems([("Z1", "rule", rel, "a", "b")], root)
                self.assertEqual(len(problems), 1)
                self.assertIn("symlink", problems[0])

    def test_command_line_check_refuses_a_path_that_is_not_canonical(self):
        code = ("import importlib.util, sys; "
                f"spec = importlib.util.spec_from_file_location('mc', {str(SCRIPT)!r}); "
                "mc = importlib.util.module_from_spec(spec); spec.loader.exec_module(mc); "
                "m = mc.SETS['kit'][1][0]; mc.SETS['kit'][1].append(('Z1', m[1], './' + m[2], m[3], m[4])); "
                "sys.exit(mc.main(['--set', 'kit', '--check']))")
        result = subprocess.run([sys.executable, "-I", "-B", "-c", code],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("Z1: file './Packages/", result.stdout)

    def test_command_line_rejects_plan_without_check_and_a_base_for_the_reference_set(self):
        for args in (["--set", "kit", "--plan"], ["--set", "reference", "--check", "--changed-since", "HEAD"]):
            with self.subTest(args=args):
                result = subprocess.run([sys.executable, "-I", "-B", str(SCRIPT), *args],
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
                self.assertEqual(result.returncode, 2, result.stdout)


HARNESS = '''"""doc"""
import re
KIT = "Pkg"
KIT_A = KIT + "/Sources/A/a.swift"
LIST = [
    ("A1", "rule", KIT_A, "x", "y"),
]
SETS = {"kit": (KIT, LIST)}
ALIASES = {"kit": {}}
ROOT_NAME = "Root"
PREFIX = ROOT_NAME + "/Tests/"


def run(x):
    return PREFIX + x
'''


class HarnessChange(unittest.TestCase):
    def changed(self, old, new):
        self.assertEqual(HARNESS.count(old), 1, old)
        return mc.harness_changed(HARNESS, HARNESS.replace(old, new))

    def test_list_and_path_constant_changes_are_not_the_harness(self):
        self.assertFalse(mc.harness_changed(HARNESS, HARNESS))
        self.assertFalse(self.changed('"x", "y"),\n', '"x", "y"),\n    ("A2", "rule", KIT_A, "p", "q"),\n'))
        new_constant = HARNESS.replace('KIT_A = KIT + "/Sources/A/a.swift"\n',
                                       'KIT_A = KIT + "/Sources/A/a.swift"\nKIT_B = KIT_A + "/../b.swift"\n')
        new_constant = new_constant.replace('"x", "y"),\n', '"x", "y"),\n    ("B1", "rule", KIT_B, "p" "q", "r" + KIT),\n')
        self.assertFalse(mc.harness_changed(HARNESS, new_constant), "a new entry and a constant only it reads")
        self.assertFalse(self.changed('KIT_A = KIT + "/Sources/A/a.swift"', 'KIT_A = KIT + "/Sources/A/other.swift"'))
        self.assertFalse(self.changed('    return PREFIX + x\n', '    # why\n    return PREFIX + x\n'))

    def test_a_list_in_another_slot_of_sets_is_the_harness(self):
        # Review of fix round 0: the package root came from a list, and changing it selected nothing.
        source = ('ROOTS = ["Packages/HybridAthleteKit"]\n'
                  'DATA = [("A1", "rule", "x.swift", "a", "b")]\n'
                  'SETS = {"kit": (ROOTS[0], DATA)}\n')
        self.assertTrue(mc.harness_changed(source, source.replace('["Packages/HybridAthleteKit"]', '["."]')))
        self.assertFalse(mc.harness_changed(source, source.replace('"a", "b"', '"a", "c"')))

    def test_a_value_read_through_globals_is_the_harness(self):
        # Review of fix round 1: each changes only the value read dynamically, and selected nothing.
        entry_list = ('REF_DATA = [("R1", "rule", "Sources/x.swift", "a", "PkgA")]\n'
                      'KIT_DATA = [("K1", "rule", "Pkg/x.swift", "b", "c")]\n'
                      'SETS = {"reference": (".", REF_DATA), "kit": (globals()["REF_DATA"][0][4], KIT_DATA)}\n')
        self.assertTrue(mc.harness_changed(entry_list, entry_list.replace('"PkgA"', '"PkgB"')))
        constant = ('import builtins\n'
                    'ROOT_SETTING = "PkgA"\n'
                    'DATA = [("A1", "rule", "x.swift", "a", "b")]\n'
                    'SETS = {"kit": (builtins.globals()["ROOT_SETTING"], DATA)}\n')
        self.assertTrue(mc.harness_changed(constant, constant.replace('"PkgA"', '"PkgB"')))

    def test_any_dynamic_access_makes_every_statement_the_harness(self):
        uses = ['getattr(re, "KIT_A")', "G = globals()", "import builtins\nG = builtins.globals()",
                "setattr(re, 'X', 1)", "V = vars()", "L = locals()", "E = eval('1')", "exec('1')",
                "C = compile('1', 'f', 'eval')", "M = __import__('re')", "import importlib",
                "from builtins import eval as e", "D = re.__dict__", "import sys\nS = sys.modules",
                "B = __builtins__", "F = re.purge('globals')", "N = ['vars']"]
        for use in uses:
            with self.subTest(use=use):
                source = HARNESS + use + "\n"
                self.assertTrue(mc.harness_changed(source, source.replace('"x", "y"', '"x", "z"')), "entry list")
                self.assertTrue(mc.harness_changed(source, source.replace('/Sources/A/a.swift', '/Sources/A/b.swift')),
                                "path constant")

    def test_unfamiliar_shapes_are_the_harness(self):
        cases = {
            "an entry list read by the code": HARNESS + "COUNT = len(LIST)\n",
            "an entry that is not a 5-tuple": HARNESS.replace('"x", "y"),', '"x"),'),
            "an entry with a computed text": HARNESS.replace('"x", "y"),', '"x", "y".upper()),'),
            "an entry with an f-string": HARNESS.replace('"x", "y"),', '"x", f"{KIT}"),'),
            "a constant bound twice": HARNESS + 'KIT_A = "Other"\n',
            "a constant a function shadows": HARNESS + "def KIT_A():\n    return 1\n",
        }
        for case, source in cases.items():
            with self.subTest(case=case):
                # With the unfamiliar shape in both versions, a change to the list or to KIT_A is harness.
                self.assertTrue(mc.harness_changed(source, source.replace('"x", "y"', '"x", "z"')
                                                   .replace('"x"),', '"z"),')
                                                   .replace('KIT + "/Sources/A/a.swift"', 'KIT + "/Sources/A/b.swift"')))

    def test_code_aliases_docstring_and_constants_the_code_reads_are_the_harness(self):
        self.assertTrue(self.changed("return PREFIX + x", "return PREFIX + x + x"))
        self.assertTrue(self.changed('ALIASES = {"kit": {}}', 'ALIASES = {"kit": {"A1": "A1"}}'))
        self.assertTrue(self.changed('KIT = "Pkg"', 'KIT = "Other"'))
        self.assertTrue(self.changed('"""doc"""', '"""other doc"""'))
        self.assertTrue(self.changed("import re\n", "import re\nimport os\n"))
        self.assertTrue(self.changed('PREFIX = ROOT_NAME + "/Tests/"', 'PREFIX = ROOT_NAME + "/Other/"'))
        self.assertTrue(self.changed('ROOT_NAME = "Root"', 'ROOT_NAME = "Other"'))  # the code reads it through PREFIX

    def test_a_base_that_does_not_parse_counts_as_changed(self):
        self.assertTrue(mc.harness_changed("def (", HARNESS))

    def test_the_real_script_keeps_its_lists_out_of_the_harness(self):
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertFalse(mc.harness_changed(source, source))
        self.assertNotIn("CT96", mc.harness(source))
        self.assertNotIn("KIT_GATE", mc.harness(source))
        self.assertIn("select_changed", mc.harness(source))


def script_with(entries, tail=""):
    """This script with the kit entries replaced by entries, no aliases, and tail added at the end."""
    source = SCRIPT.read_text(encoding="utf-8")
    lines = source.splitlines(keepends=True)
    items = "".join(f"    ({m[0]!r}, {m[1]!r}, KIT + {m[2][len(PKG):]!r}, {m[3]!r}, {m[4]!r}),\n" for m in entries)
    replace = {"NATIVE_STORE": "NATIVE_STORE = [\n" + items + "]\n",
               "ALIASES": 'ALIASES = {"reference": {}, "kit": {}}\n'}
    nodes = [n for n in ast.parse(source).body if mc._assigned(n) in replace]
    for node in sorted(nodes, key=lambda n: n.lineno, reverse=True):
        lines[node.lineno - 1:node.end_lineno] = [replace[mc._assigned(node)]]
    return "".join(lines) + tail


@unittest.skipIf(shutil.which("git") is None, "git is not installed")
class ChangedSinceWithGit(unittest.TestCase):
    """changed_since in a real repository of two commits, through a copy of this script in it."""
    ENTRIES = [
        ("A1", "rule", PKG + "/Sources/Alpha/One.swift", "one_a = 1", "one_a = 0"),
        ("A2", "rule", PKG + "/Sources/Alpha/Two.swift", "two_a = 2", "two_a = 0"),
        ("B1", "rule", PKG + "/Sources/Beta/One.swift", "one_b = 1", "one_b = 0"),
    ]
    SOURCES = {
        "Sources/Alpha/One.swift": "let one_a = 1\nlet three_a = 3\n",
        "Sources/Alpha/Two.swift": "let two_a = 2\n",
        "Sources/Beta/One.swift": "let one_b = 1\n",
        "Tests/AlphaTests/AlphaTests.swift": "// tests\n",
        "Tests/BetaTests/BetaTests.swift": "// tests\n",
    }

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        # No global or system git configuration: no signing, hooks or line-ending changes of the user.
        config = Path(folder.name) / "gitconfig"
        config.write_text("", encoding="utf-8")
        self.env = {**os.environ, "GIT_CONFIG_GLOBAL": str(config), "GIT_CONFIG_NOSYSTEM": "1"}
        self.root = Path(folder.name) / "repo"
        for rel, text in self.SOURCES.items():
            self.write(PKG + "/" + rel, text)
        self.write("docs/notes.md", "notes\n")
        self.write("ci/mutation_check.py", script_with(self.ENTRIES))
        self.git("init", "-q")
        self.base = self.commit()
        self.module = load(self.root / "ci" / "mutation_check.py")

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode("utf-8"))

    def git(self, *args):
        done = subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test", *args],
                              cwd=self.root, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(done.returncode, 0, done.stdout)
        return done.stdout.decode().strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "change")
        return self.git("rev-parse", "HEAD")

    def selected(self, entries=ENTRIES):
        selected, reasons = self.module.changed_since(self.base, "kit", entries, {})
        return [m[0] for m in selected], reasons

    def cli(self, *args):
        """The copy's own command line, as CI runs it."""
        done = subprocess.run([sys.executable, "-I", "-B", str(self.root / "ci" / "mutation_check.py"),
                               "--set", "kit", "--check", *args], cwd=self.root, env=self.env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        return done.returncode, done.stdout

    def test_a_target_only_change(self):
        self.write(PKG + "/Sources/Alpha/Two.swift", "let two_a = 2\n// changed\n")
        self.commit()
        self.assertEqual(self.selected(), (["A2"], ["Sources/Alpha: target files changed (1 mutations)"]))

    def test_the_command_line_plans_and_shards_a_change_against_a_valid_base(self):
        self.write(PKG + "/Sources/Alpha/Two.swift", "let two_a = 2\n// changed\n")
        self.commit()
        code, out = self.cli("--plan", "--changed-since", self.base)
        self.assertEqual(code, 0, out)
        self.assertIn(f"kit: 1 of 3 selected since {self.base}\n  Sources/Alpha: target files changed (1 mutations)\n",
                      out)
        plan = json.loads(out.strip().splitlines()[-1])
        self.assertEqual(plan, {"selected": 1, "shards": 1, "matrix": [1], "digest": mc.digest([("A2",)])})
        code, out = self.cli("--shard", "1/1", "--expect-digest", plan["digest"], "--changed-since", self.base)
        self.assertEqual(code, 0, out)
        self.assertIn(f"kit shard 1/1: 1 mutations, A2 to A2 (changed since {self.base}: 1 of 3 selected)", out)
        code, out = self.cli("--plan")
        self.assertEqual(json.loads(out.strip().splitlines()[-1])["selected"], 3, out)

    def test_a_change_in_the_tests_of_a_module(self):
        self.write(PKG + "/Tests/BetaTests/BetaTests.swift", "// changed\n")
        self.commit()
        self.assertEqual(self.selected(), (["B1"], ["Tests/BetaTests changed: 1 mutations of Sources/Beta"]))

    def test_a_test_file_moved_between_modules(self):
        self.git("mv", PKG + "/Tests/AlphaTests/AlphaTests.swift", PKG + "/Tests/BetaTests/AlphaTests.swift")
        self.commit()
        self.assertEqual(self.selected()[0], ["A1", "A2", "B1"])

    def test_a_new_entry(self):
        entries = self.ENTRIES + [("A3", "rule", PKG + "/Sources/Alpha/One.swift", "three_a = 3", "three_a = 0")]
        self.write("ci/mutation_check.py", script_with(entries))
        self.commit()
        self.assertEqual(self.selected(entries), (["A3"], ["A3: new entries"]))

    def test_a_docs_only_change_selects_nothing(self):
        self.write("docs/notes.md", "changed\n")
        self.commit()
        self.assertEqual(self.selected(), ([], ["no change touches a mutation entry, its target file or the tests "
                                                "of its module"]))

    def test_a_base_script_that_cannot_be_loaded_selects_everything(self):
        self.write("ci/mutation_check.py", script_with(self.ENTRIES, tail="raise SystemExit(3)\n"))
        self.base = self.commit()
        self.write("ci/mutation_check.py", script_with(self.ENTRIES))
        self.commit()
        ids, reasons = self.selected()
        self.assertEqual(ids, ["A1", "A2", "B1"])
        self.assertIn("full run: the base version of the mutation set cannot be read", reasons)


if __name__ == "__main__":
    unittest.main()
