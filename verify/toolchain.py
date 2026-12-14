"""Resolve the toolchain from the verification package and workspace files."""

import argparse
import json
import re
from pathlib import Path


LOCKFILES = {
    "pnpm": "pnpm-lock.yaml",
    "yarn": "yarn.lock",
    "npm": "package-lock.json",
}

VERIFY_CONFIG_PATHS = (
    ".verify/features.yaml",
    ".verify/features.yml",
    "verify.features.yaml",
    "verify.features.yml",
)


def detect_verify_config(root):
    for candidate in VERIFY_CONFIG_PATHS:
        if (root / candidate).is_file():
            return candidate
    return ""


def matches(requested, pinned):
    requested = requested.removeprefix("v")
    pinned = pinned.removeprefix("v")
    return requested == pinned or (
        re.fullmatch(r"\d+(?:\.\d+)?", requested) and pinned.startswith(f"{requested}.")
    )


def resolve(root, verify_dir, node_input, pnpm_input):
    package_dir = (root / verify_dir).resolve()
    if not package_dir.is_relative_to(root) or not (package_dir / "package.json").is_file():
        raise ValueError(f"verify_dir must contain package.json inside checkout: {verify_dir}")
    ancestors = [package_dir, *package_dir.parents]
    ancestors = ancestors[:ancestors.index(root) + 1]

    for directory in ancestors:
        for manager, filename in LOCKFILES.items():
            lockfile = directory / filename
            if lockfile.is_file():
                break
        else:
            continue
        break
    else:
        raise ValueError(f"no package manager lockfile from {verify_dir} to workspace root")

    manifest = directory / "package.json"
    package_manager = json.loads(manifest.read_text()).get("packageManager", "")
    manager_version = ""
    if package_manager:
        name, _, manager_version = package_manager.partition("@")
        if name != manager or not manager_version:
            raise ValueError(f"packageManager in {manifest.relative_to(root)} disagrees with {lockfile.name}")
        manager_version = re.sub(r"\+sha(?:224|256|384|512)\.[0-9a-f]+$", "", manager_version)

    if manager == "pnpm":
        if pnpm_input and manager_version and not matches(pnpm_input, manager_version):
            raise ValueError(
                f"pnpm_version {pnpm_input} conflicts with packageManager {package_manager} "
                f"in {manifest.relative_to(root)}"
            )
        manager_version = manager_version or pnpm_input or "10"

    version_file = next(
        (parent / ".node-version" for parent in ancestors if (parent / ".node-version").is_file()),
        None,
    )
    node_version = node_input or "22"
    if version_file:
        node_version = version_file.read_text().strip()
        if not re.fullmatch(r"v?\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?", node_version):
            raise ValueError(f"{version_file.relative_to(root)} must contain an exact Node version")
        if node_input and not matches(node_input, node_version):
            raise ValueError(
                f"node_version {node_input} conflicts with Node {node_version} "
                f"in {version_file.relative_to(root)}"
            )

    return {
        "node_version": node_version,
        "manager": manager,
        "manager_version": manager_version,
        "lockfile": str(lockfile.relative_to(root)),
        "install_dir": str(directory.relative_to(root)),
        "verify_config": detect_verify_config(root),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("workspace", type=Path)
    parser.add_argument("verify_dir")
    parser.add_argument("node_version")
    parser.add_argument("pnpm_version")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        result = resolve(args.workspace.resolve(), args.verify_dir, args.node_version, args.pnpm_version)
        with args.output.open("a") as output:
            for key, value in result.items():
                if "\n" in value or "\r" in value:
                    raise ValueError(f"invalid line break in {key}")
                print(f"{key}={value}", file=output)
    except (OSError, ValueError) as error:
        parser.exit(1, f"::error::{error}\n")


if __name__ == "__main__":
    main()
