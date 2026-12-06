#!/usr/bin/env python3
import sys
import unittest

sys.dont_write_bytecode = True
from maintainer import BASELINE, MAX_AGE, reusable_checks, selected_checks


class MaintainerTests(unittest.TestCase):
    def test_document_only_and_unknown_changes(self):
        self.assertEqual(selected_checks(["README.md"]), ["public-tree", "diff"])
        self.assertEqual(selected_checks(["README.md"], full=True), list(BASELINE))
        self.assertEqual(selected_checks(["README.md"], unknown=True), list(BASELINE))

    def test_specific_checks_use_existing_scripts(self):
        self.assertEqual(selected_checks(["Sources/PhotoArchiveCore/Hashing.swift"]), list(BASELINE))
        self.assertIn("review-scroll", selected_checks(["Sources/photoarchive-review/ReviewWindowLayout.swift"]))
        self.assertNotIn("review-scroll", selected_checks(["Sources/PhotoArchiveCore/Hashing.swift"]))
        self.assertIn("bisync-service", selected_checks(["Sources/PhotoArchiveCore/FolderSync.swift"]))
        self.assertIn("retention", selected_checks(["Sources/PhotoArchiveCore/OperationArtifactRetention.swift"]))

    def test_receipt_requires_same_source_environment_and_age(self):
        receipt = {"schemaVersion": 1, "sourceFingerprint": "a", "environmentFingerprint": "b",
                   "updatedAt": 100, "results": {
                       "build": {"status": "passed", "verifiedAt": 100},
                       "selftest": {"status": "failed", "verifiedAt": 100},
                       "bisync-service": {"status": "skipped", "verifiedAt": 100},
                       "cli": {"status": "passed", "verifiedAt": 0}}}
        self.assertEqual(set(reusable_checks(receipt, "a", "b", 101)), {"build", "cli"})
        receipt["updatedAt"] = MAX_AGE + 50
        self.assertEqual(set(reusable_checks(receipt, "a", "b", MAX_AGE + 50)), {"build"})
        receipt["updatedAt"] = 100
        self.assertFalse(reusable_checks(receipt, "changed", "b", 101))
        self.assertFalse(reusable_checks(receipt, "a", "changed", 101))
        self.assertFalse(reusable_checks(receipt, None, "b", 101))
        self.assertFalse(reusable_checks(receipt, "a", "b", 101 + MAX_AGE))


if __name__ == "__main__":
    unittest.main()
