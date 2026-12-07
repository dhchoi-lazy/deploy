#!/usr/bin/env python3

import argparse
import json
import re
import shlex
import sys
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path

VERSION = r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)"
DIGEST = r"@sha256:[0-9a-f]{64}"
OFFICIAL = r"(?:(?:docker\.io|index\.docker\.io)/)?(?:library/)?"
VARIABLE = re.compile(r"\$\{([A-Za-z_][\w]*)(?:(:-|-)([^}]*))?\}|\$([A-Za-z_][\w]*)")
SOURCE = re.compile(r"(?:--from=|(?:^|,)from=)([^,\s]+)")
DEFAULT_VERSIONS_FILE = Path(__file__).with_name("build-versions.json")


class UnsupportedError(ValueError):
    pass


class ContractError(ValueError):
    pass


def expand(value: str, args: dict[str, str]) -> str:
    def replace(match: re.Match[str]) -> str:
        name, operator, fallback, bare = match.groups()
        key = name or bare
        if key not in args or (operator == ":-" and args[key] == ""):
            return fallback if fallback is not None else match[0]
        return args[key]

    return VARIABLE.sub(replace, value)


def instructions(text: str) -> Iterator[tuple[str, str]]:
    if re.search(r"(?im)^\s*#\s*escape\s*=\s*`", text):
        msg = "Dockerfile uses a non-default escape character"
        raise UnsupportedError(msg)
    pending = ""
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.endswith("\\"):
            pending += line[:-1] + " "
            continue
        line = pending + line
        pending = ""
        parts = line.split(maxsplit=1)
        keyword, value = parts[0], parts[1] if len(parts) == 2 else ""
        if keyword.upper() in {"RUN", "COPY", "ADD"} and re.search(r"(?:^|\s)<<-?[\w'\"]", value):
            msg = "Dockerfile heredoc syntax requires manual review"
            raise UnsupportedError(msg)
        yield keyword.upper(), value.strip()
    if pending:
        msg = "Dockerfile ends in a continuation"
        raise ContractError(msg)


@dataclass
class Stage:
    name: str
    image: str
    args: dict[str, str]
    dependencies: set[str] = field(default_factory=set)
    operations: list[tuple[str, str]] = field(default_factory=list)
    external_sources: set[str] = field(default_factory=set)


def set_arg(
    args: dict[str, str],
    inherited: dict[str, str],
    overrides: dict[str, str],
    value: str,
) -> None:
    name, equals, raw = value.partition("=")
    name = name.strip()
    if name in overrides:
        args[name] = overrides[name]
    elif equals:
        args[name] = expand(raw.strip().strip("\"'"), args)
    elif name in inherited:
        args.setdefault(name, inherited[name])


def parse_stages(text: str, overrides: dict[str, str]) -> dict[str, Stage]:
    initial: dict[str, str] = {}
    stages: dict[str, Stage] = {}
    aliases: dict[str, str] = {}
    current: Stage | None = None
    for keyword, value in instructions(text):
        if keyword == "ARG":
            set_arg(initial if current is None else current.args, initial, overrides, value)
        elif keyword == "FROM":
            parts = shlex.split(value)
            if parts and parts[0].startswith("--platform="):
                parts.pop(0)
            if len(parts) not in {1, 3} or (len(parts) == 3 and parts[1].lower() != "as"):
                msg = "unrecognized FROM syntax"
                raise UnsupportedError(msg)
            source = expand(parts[0], initial)
            index = str(len(stages))
            name = parts[2].lower() if len(parts) == 3 else index
            if name in stages:
                msg = f"duplicate stage {name}"
                raise ContractError(msg)
            parent = aliases.get(source.lower())
            parent_stage = stages[parent] if parent is not None else None
            current = Stage(
                name,
                parent_stage.image if parent_stage else source,
                parent_stage.args.copy() if parent_stage else {},
            )
            if parent is not None:
                current.dependencies.add(parent)
            stages[name] = current
            aliases[index] = name
            aliases[name] = name
        elif current is not None and keyword in {"COPY", "RUN", "ADD"}:
            resolved = expand(value, current.args)
            current.operations.append((keyword, resolved))
            for token in resolved.split():
                if not token.startswith("--"):
                    break
                for source in SOURCE.findall(token.removeprefix("--mount=")):
                    if source.lower() in aliases:
                        current.dependencies.add(aliases[source.lower()])
                    else:
                        current.external_sources.add(source)
    return stages


def reachable_stages(stages: dict[str, Stage], target: str | None) -> list[Stage]:
    if not stages:
        msg = "Dockerfile contains no FROM stages"
        raise ContractError(msg)
    name = target.lower() if target else next(reversed(stages))
    if name not in stages:
        msg = f"Dockerfile target {target!r} does not exist"
        raise ContractError(msg)
    reachable: set[str] = set()
    pending = [name]
    while pending:
        stage = stages[pending.pop()]
        if stage.name not in reachable:
            reachable.add(stage.name)
            pending.extend(stage.dependencies)
    return [stage for stage in stages.values() if stage.name in reachable]


def read_version(root: Path, name: str) -> str:
    version = (root / name).read_text().strip()
    if not re.fullmatch(VERSION, version):
        msg = f"{name} must contain an exact stable version"
        raise ContractError(msg)
    return version


def load_build_versions(versions_file: Path) -> dict[str, object]:
    if not versions_file.is_file():
        msg = f"missing build versions file: {versions_file}"
        raise ContractError(msg)
    data = json.loads(versions_file.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        msg = "build-versions.json must be a JSON object"
        raise ContractError(msg)
    return data


def get_canonical_image_map(versions: dict[str, object], key: str) -> dict[str, str]:
    result: dict[str, str] = {}
    entries: list[object] = [versions.get(key)]
    candidates = versions.get("candidates")
    if isinstance(candidates, dict):
        entries.append(candidates.get(key))
    for entry in entries:
        if isinstance(entry, dict):
            image = entry.get("image")
            if isinstance(image, str) and "@" in image:
                ref_tag, ref_digest = image.split("@", 1)
                result[ref_tag] = f"@{ref_digest}"
    return result


def assign_argument(raw: str) -> tuple[str, str]:
    name, equals, value = raw.partition("=")
    if not equals or not re.fullmatch(r"[A-Za-z_]\w*", name):
        msg = "build argument must be NAME=VALUE"
        raise argparse.ArgumentTypeError(msg)
    return name, value


def image_profile(image: str, profile: str) -> bool:
    return re.match(OFFICIAL + profile + r"(?=[:@]|$)", image) is not None


def check_images(
    stages: list[Stage],
    profile: str,
    expected: str,
    canonical_images: dict[str, str],
    errors: set[str],
    unsupported: set[str],
) -> None:
    images: set[tuple[str, str]] = set()
    for stage in stages:
        if "$" in stage.image:
            unsupported.add(f"stage {stage.name}: unresolved base image arguments")
            continue
        match = re.fullmatch(OFFICIAL + profile + r":([^@]+)(@.*)?", stage.image)
        if not match:
            if image_profile(stage.image, profile):
                errors.add(
                    f"stage {stage.name}: {profile} image must pin {expected} and a sha256 digest"
                )
            continue
        tag, digest = match.groups()
        version = re.match(VERSION + r"(?=-|$)", tag)
        if version is None or version[0] != expected:
            errors.add(f"stage {stage.name}: {profile} image tag must pin {expected}")
        if not digest or not re.fullmatch(DIGEST, digest):
            errors.add(f"stage {stage.name}: {profile} image must pin a sha256 digest")
        if version and digest and re.fullmatch(DIGEST, digest):
            images.add((tag[version.end() :], digest))
            canonical_key = f"{profile}:{tag}"
            expected_digest = canonical_images.get(canonical_key)
            if expected_digest is not None and digest != expected_digest:
                errors.add(
                    f"stage {stage.name}: {canonical_key} digest {digest} does not match "
                    f"build-versions.json ({expected_digest})"
                )
    if not images and not errors:
        unsupported.add(f"no reachable pinned official {profile} stage")
    if len(images) > 1:
        errors.add(f"reachable {profile} stages must use the same distro tag suffix and digest")
    if not image_profile(stages[-1].image, profile):
        unsupported.add(f"target {stages[-1].name}: base is outside the {profile} runtime profile")


def check_node(
    root: Path,
    stages: list[Stage],
    versions: dict[str, object],
    errors: set[str],
    unsupported: set[str],
) -> None:
    manifest = json.loads((root / "package.json").read_text())
    package_manager = manifest.get("packageManager", "")
    if not isinstance(package_manager, str):
        msg = "package.json packageManager must be a string"
        raise ContractError(msg)
    manager = re.fullmatch(
        r"pnpm@(" + VERSION + r")(?:\+sha(?:224|256|384|512)\.[a-fA-F0-9]+)?",
        package_manager,
    )
    if manager is None:
        if package_manager.startswith(("npm@", "yarn@")):
            msg = "npm or yarn project uses a separate package-manager contract"
            raise UnsupportedError(msg)
        msg = "package.json packageManager must pin an exact pnpm version"
        raise ContractError(msg)
    version = read_version(root, ".node-version")
    pnpm = manager[1]
    if not (root / "pnpm-lock.yaml").is_file():
        errors.add("missing pnpm-lock.yaml at the packageManager owner")
    if int(pnpm.split(".")[0]) >= 11 and not (root / "pnpm-workspace.yaml").is_file():
        errors.add("missing pnpm-workspace.yaml at the packageManager owner")
    canonical_node = get_canonical_image_map(versions, "node")
    check_images(stages, "node", version, canonical_node, errors, unsupported)
    installs = [
        (stage, re.findall(r"\bpnpm@([^\s\"'&;|]+)", command))
        for stage in stages
        for keyword, command in stage.operations
        if keyword == "RUN"
        and re.search(r"\b(?:npm (?:install|i|add)|corepack (?:prepare|install|use))\b", command)
    ]
    pins = [(stage, pin) for stage, values in installs for pin in values]
    if not pins:
        unsupported.add("could not verify the pnpm installation version")
    for stage, pin in pins:
        if "$" in pin:
            unsupported.add(f"stage {stage.name}: unresolved pnpm installation version")
        elif pin != pnpm:
            errors.add(f"stage {stage.name}: pnpm install pin must match packageManager ({pnpm})")


def check_python(
    root: Path,
    stages: list[Stage],
    versions: dict[str, object],
    errors: set[str],
    unsupported: set[str],
) -> None:
    version = read_version(root, ".python-version")
    for name in ["pyproject.toml", "uv.lock"]:
        if not (root / name).is_file():
            errors.add(f"missing {name} at the .python-version owner")
    check_images(
        stages, "python", version, get_canonical_image_map(versions, "python"), errors, unsupported
    )
    sources = {stage.image for stage in stages}
    for stage in stages:
        sources.update(stage.external_sources)
    uv_images = [source for source in sources if source.startswith("ghcr.io/astral-sh/uv:")]
    pins = [
        pin
        for stage in stages
        for keyword, command in stage.operations
        if keyword == "RUN"
        for pin in re.findall(r"\b(?:pip[\d.]* install)\b[^\n;&|]*\buv==([^\s\"'&;|]+)", command)
    ]
    canonical_uv = versions.get("uv")
    canonical_uv_image = canonical_uv.get("image") if isinstance(canonical_uv, dict) else None
    for image in uv_images:
        match = re.fullmatch(
            r"ghcr\.io/astral-sh/uv:(" + VERSION + r")(?:-[^@]+)?(" + DIGEST + ")", image
        )
        if match is None:
            errors.add("uv image must pin an exact version and sha256 digest")
        else:
            pins.append(match[1])
            if (
                isinstance(canonical_uv_image, str)
                and canonical_uv_image.startswith(f"ghcr.io/astral-sh/uv:{match[1]}@")
                and image != canonical_uv_image
            ):
                errors.add(
                    f"uv image {image} does not match build-versions.json ({canonical_uv_image})"
                )
    if not pins:
        unsupported.add("could not verify the uv installation version")
    if any(not re.fullmatch(VERSION, pin) for pin in pins):
        errors.add("uv install must pin an exact version")
    if len(set(pins)) > 1:
        errors.add("reachable stages disagree on the uv version")


def select_profile(stages: list[Stage], explicit_profile: str | None) -> str:
    if explicit_profile is not None:
        return explicit_profile
    profiles = [c for c in ("node", "python") if image_profile(stages[-1].image, c)]
    if not profiles:
        msg = "target has no recognized Node or Python base image"
        raise UnsupportedError(msg)
    return profiles[0]


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Check pinned Node/pnpm or Python/uv Docker build inputs."
    )
    parser.add_argument("--project-root", type=Path, default=Path.cwd())
    parser.add_argument("--dockerfile", type=Path, default=Path("Dockerfile"))
    parser.add_argument("--target", help="effective Docker build target (default: final stage)")
    parser.add_argument("--build-arg", action="append", default=[], type=assign_argument)
    parser.add_argument("--profile", choices=["node", "python"])
    parser.add_argument("--allow-unsupported", action="store_true")
    parser.add_argument("--versions-file", type=Path, default=DEFAULT_VERSIONS_FILE)
    args = parser.parse_args()
    root = args.project_root.resolve()
    dockerfile = root / args.dockerfile
    errors: set[str] = set()
    unsupported: set[str] = set()
    stages: list[Stage] = []
    profile = args.profile
    try:
        versions = load_build_versions(args.versions_file)
        stages = reachable_stages(
            parse_stages(dockerfile.read_text(), dict(args.build_arg)), args.target
        )
        profile = select_profile(stages, profile)
        checks = {"node": check_node, "python": check_python}
        checks[profile](root, stages, versions, errors, unsupported)
    except UnsupportedError as exc:
        unsupported.add(str(exc))
    except (OSError, ValueError, TypeError, AttributeError) as exc:
        errors.add(str(exc))
    for message in sorted(unsupported):
        sys.stderr.write(f"{dockerfile}: unsupported: {message}\n")
    for message in sorted(errors):
        sys.stderr.write(f"{dockerfile}: error: {message}\n")
    if errors:
        return 1
    if unsupported:
        return 0 if args.allow_unsupported else 2
    sys.stdout.write(f"{dockerfile}: build contract passed ({profile}, target {stages[-1].name})\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
