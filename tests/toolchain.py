"""Check version ownership and compatibility with legacy callers."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

MODULE = Path(__file__).resolve().parents[1] / "verify/toolchain.py"
SPEC = importlib.util.spec_from_file_location("toolchain", MODULE)
TOOLCHAIN = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(TOOLCHAIN)


class ToolchainTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.app = self.root / "apps/web"
        self.app.mkdir(parents=True)
        (self.app / "package.json").write_text("{}")

    def test_workspace_pins_used_from_nested_package(self):
        (self.root / ".node-version").write_text("26.13.1\n")
        (self.root / "pnpm-lock.yaml").touch()
        (self.root / "package.json").write_text('{"packageManager":"pnpm@12.21.0"}')
        result = TOOLCHAIN.resolve(self.root, "apps/web", "26", "12")
        self.assertEqual(result, {
            "node_version": "26.13.1",
            "manager": "pnpm",
            "manager_version": "12.21.0",
            "lockfile": "pnpm-lock.yaml",
            "install_dir": ".",
            "verify_config": "",
        })
        with self.assertRaisesRegex(ValueError, r"node_version 22 conflicts .* \.node-version"):
            TOOLCHAIN.resolve(self.root, "apps/web", "22", "")
        with self.assertRaisesRegex(ValueError, r"pnpm_version 10 conflicts .* package\.json"):
            TOOLCHAIN.resolve(self.root, "apps/web", "", "10")

    def test_legacy_nested_package_defaults(self):
        (self.app / "pnpm-lock.yaml").touch()
        result = TOOLCHAIN.resolve(self.root, "apps/web", "", "")
        self.assertEqual(result["node_version"], "22")
        self.assertEqual(result["manager_version"], "10")
        self.assertEqual(result["install_dir"], "apps/web")
        result = TOOLCHAIN.resolve(self.root, "apps/web", "24", "9.15.9")
        self.assertEqual(result["node_version"], "24")
        self.assertEqual(result["manager_version"], "9.15.9")

    def test_existing_package_manager_and_integrity_pin(self):
        lockfile = self.app / "yarn.lock"
        lockfile.touch()
        (self.app / "package.json").write_text('{"packageManager":"yarn@4.13.0+sha224.abc123"}')
        result = TOOLCHAIN.resolve(self.root, "apps/web", "", "")
        self.assertEqual(result["manager"], "yarn")
        self.assertEqual(result["manager_version"], "4.13.0")
        lockfile.unlink()
        (self.app / "package-lock.json").touch()
        (self.app / "package.json").write_text('{"packageManager":"npm@11.7.0"}')
        result = TOOLCHAIN.resolve(self.root, "apps/web", "", "")
        self.assertEqual(result["manager"], "npm")
        self.assertEqual(result["manager_version"], "11.7.0")

    def test_verify_config_detection_order_and_absence(self):
        (self.root / "pnpm-lock.yaml").touch()
        (self.root / "package.json").write_text('{"packageManager":"pnpm@12.21.0"}')

        # Absent: empty string (no behavior change for repos without a feature map).
        self.assertEqual(TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"], "")

        # Config inside verify_dir is not treated as repo-root config.
        (self.app / "verify.features.yaml").write_text("schemaVersion: verify.features/v1\n")
        self.assertEqual(TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"], "")

        # All 4 repo-root candidates detected in priority order.
        (self.root / "verify.features.yml").write_text("schemaVersion: verify.features/v1\n")
        self.assertEqual(
            TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"],
            "verify.features.yml",
        )

        (self.root / "verify.features.yaml").write_text("schemaVersion: verify.features/v1\n")
        self.assertEqual(
            TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"],
            "verify.features.yaml",
        )

        (self.root / ".verify").mkdir()
        (self.root / ".verify/features.yml").write_text("schemaVersion: verify.features/v1\n")
        self.assertEqual(
            TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"],
            ".verify/features.yml",
        )

        # A directory with a candidate name is ignored, falling through to the next file.
        (self.root / ".verify/features.yaml").mkdir()
        self.assertEqual(
            TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"],
            ".verify/features.yml",
        )
        (self.root / ".verify/features.yaml").rmdir()

        (self.root / ".verify/features.yaml").write_text("schemaVersion: verify.features/v1\n")
        self.assertEqual(
            TOOLCHAIN.resolve(self.root, "apps/web", "", "")["verify_config"],
            ".verify/features.yaml",
        )

    def test_cli_writes_verify_config_output(self):
        import subprocess
        import sys

        (self.root / "pnpm-lock.yaml").touch()
        (self.root / "package.json").write_text('{"packageManager":"pnpm@12.21.0"}')
        out_empty = self.root / "out-empty.txt"
        subprocess.run(
            [sys.executable, "-B", str(MODULE), str(self.root), "apps/web", "", "", str(out_empty)],
            check=True,
        )
        self.assertIn("verify_config=\n", out_empty.read_text())

        (self.root / "verify.features.yaml").write_text("schemaVersion: verify.features/v1\n")
        out_present = self.root / "out-present.txt"
        subprocess.run(
            [sys.executable, "-B", str(MODULE), str(self.root), "apps/web", "", "", str(out_present)],
            check=True,
        )
        self.assertIn("verify_config=verify.features.yaml\n", out_present.read_text())


if __name__ == "__main__":
    unittest.main()
