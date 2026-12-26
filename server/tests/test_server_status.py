"""Tests for the version get_server_status reports (no Altium needed).

Run from server/:  python -m unittest tests.test_server_status -v
"""
import asyncio
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SERVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, SERVER)

import main  # noqa: E402


class ServerStatusTest(unittest.TestCase):
    def test_status_gives_the_manifest_version(self):
        with open(os.path.join(SERVER, "..", "manifest.json"), encoding="utf-8") as f:
            version = json.load(f)["version"]
        with mock.patch.object(main.altium_bridge.config, "discover_altium", return_value=False):
            status = json.loads(asyncio.run(main.get_server_status(None)))
        self.assertEqual(status["version"], version)
        for key in ("server", "altium_exe", "script_path", "altium_found", "script_found"):
            self.assertIn(key, status)

    def test_no_readable_version_gives_none(self):
        with tempfile.TemporaryDirectory() as d:
            manifest = Path(d) / "manifest.json"
            self.assertIsNone(main._server_version(manifest))
            for text in ("{not json", "[1, 2]", "{}", '{"version": 7}'):
                with self.subTest(text=text):
                    manifest.write_text(text, encoding="utf-8")
                    self.assertIsNone(main._server_version(manifest))


if __name__ == "__main__":
    unittest.main()
