import json
from pathlib import Path
import tempfile
import unittest

from musescore_mcp.score_snapshot import Snapshot, load_snapshot
from musescore_mcp.snapshot_transfer import write_snapshot

FIXTURE = Path(__file__).parent / "fixtures/core.snapshot.json"


class SnapshotTransferTests(unittest.TestCase):
    def test_artifact_validates_without_overwriting_files_or_symlinks(self):
        raw = json.loads(FIXTURE.read_bytes())
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "snapshot.json"
            receipt = write_snapshot(str(path), raw)
            snapshot = load_snapshot(path.read_bytes())
            self.assertEqual(receipt["snapshot_id"], snapshot.snapshot_id)
            self.assertEqual(receipt["tone_count"], 17)
            self.assertNotIn("events", receipt)
            original = path.read_bytes()
            with self.assertRaises(FileExistsError):
                write_snapshot(str(path), raw)
            self.assertEqual(path.read_bytes(), original)
            missing = Path(directory) / "missing.json"
            link = Path(directory) / "link.json"
            link.symlink_to(missing)
            with self.assertRaises(FileExistsError):
                write_snapshot(str(link), raw)
            self.assertFalse(missing.exists())

    def test_invalid_snapshot_creates_no_artifact_and_packaged_schema_matches(self):
        raw = json.loads(FIXTURE.read_bytes())
        raw["events"][0]["duration"]["denominator"] = 0
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "bad.json"
            with self.assertRaises(ValueError):
                write_snapshot(str(path), raw)
            self.assertFalse(path.exists())
        schema_path = Path(__file__).parents[1] / "src/musescore_mcp/score-snapshot.schema.json"
        self.assertEqual(json.loads(schema_path.read_text()), Snapshot.model_json_schema())
