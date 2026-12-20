import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from scan_secrets import check_file


class SecretScanTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def check(self, name, text):
        file = self.root / name
        file.write_text(text)
        return list(check_file(file))

    def test_templates(self):
        self.assertFalse(self.check(".env.example", "ETHERSCAN_API_KEY=\nXFN_KEYSTORE_ACCOUNT=deployer"))
        for name in ["PRIVATE_KEY", "VALIDATOR_A_PRIVATE_KEY", "ETHERSCAN_API_KEY", "PASSWORD"]:
            with self.subTest(name=name):
                self.assertTrue(self.check(".env.example", "# export " + name + "=canary"))
        self.assertTrue(self.check(".env.example", "RPC_URL=https://user:pass@example.com"))
        self.assertTrue(self.check(".env.example", "RPC_URL=https://example.com/?key=value"))

    def test_private_files(self):
        for name in [".env", ".env.production", "release.env", "wallet.jks",
                     "google-services.json", "GoogleService-Info.plist"]:
            self.assertTrue(self.check(name, ""))

    def test_scans_index_and_never_echoes_value(self):
        def git(*args):
            subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True)

        def run():
            return subprocess.run([sys.executable, str(Path(__file__).resolve().with_name("scan_secrets.py"))],
                                  cwd=self.root, capture_output=True, text=True)

        git("init")
        (self.root / "tools").mkdir()
        (self.root / "tools/secret-review.sha256").touch()
        file = self.root / "sample.txt"
        file.write_text("safe")
        git("add", ".")
        self.assertEqual(run().returncode, 0)
        marker = "ghp_" + os.urandom(18).hex()
        file.write_text(marker)
        git("add", ".")
        file.write_text("safe")
        result = run()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("sample.txt", result.stderr)
        self.assertNotIn(marker, result.stdout + result.stderr)
        git("add", ".")
        self.assertEqual(run().returncode, 0)


if __name__ == "__main__":
    unittest.main()
