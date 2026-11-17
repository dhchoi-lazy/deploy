#!/usr/bin/env python3
"""Check a project's pinned Node/pnpm or Python/uv Docker build inputs."""

import argparse
import json
import re
import shlex
import sys
from dataclasses import dataclass, field
from pathlib import Path


VERSION = r"(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)"
DIGEST = r"@sha256:[0-9a-f]{64}"
OFFICIAL = r"(?:(?:docker\.io|index\.docker\.io)/)?(?:library/)?"
VARIABLE = re.compile(r"\$\{([A-Za-z_][\w]*)(?:(:-|-)([^}]*))?\}|\$([A-Za-z_][\w]*)")
SOURCE = re.compile(r"(?:--from=|(?:^|,)from=)([^,\s]+)")


class Unsupported(ValueError):
    pass


def expand(value, args):
    def replace(match):
        name, operator, fallback, bare = match.groups()
        key = name or bare
        if key not in args or (operator == ":-" and args[key] == ""):
            return fallback if fallback is not None else match[0]
        return args[key]

    return VARIABLE.sub(replace, value)


def instructions(text):
    if re.search(r"(?im)^\s*#\s*escape\s*=\s*`", text):
        raise Unsupported("Dockerfile uses a non-default escape character")
    pending = ""
    for line in text.splitlines():
        line = line.strip()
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
            raise Unsupported("Dockerfile heredoc syntax requires manual review")
        yield keyword.upper(), value.strip()
    if pending:
        raise ValueError("Dockerfile ends in a continuation")


@dataclass
class Stage:
    name: str
    image: str
    args: dict
    dependencies: set = field(default_factory=set)
    operations: list = field(default_factory=list)
    external_sources: set = field(default_factory=set)


def set_arg(args, inherited, overrides, value):
    name, equals, raw = value.partition("=")
    name = name.strip()
    if name in overrides:
        args[name] = overrides[name]
    elif equals:
        args[name] = expand(raw.strip().strip("\"'"), args)
    elif name in inherited:
        args.setdefault(name, inherited[name])


def parse_stages(text, overrides):
    initial = {}
    stages = {}
    aliases = {}
    current = None
    for keyword, value in instructions(text):
        if keyword == "ARG":
            args = initial if current is None else current.args
            set_arg(args, initial, overrides, value)
        elif keyword == "FROM":
            parts = shlex.split(value)
            if parts and parts[0].startswith("--platform="):
                parts.pop(0)
            if len(parts) not in {1, 3} or (len(parts) == 3 and parts[1].lower() != "as"):
                raise Unsupported("unrecognized FROM syntax")
            source = expand(parts[0], initial)
            index = str(len(stages))
            name = parts[2].lower() if len(parts) == 3 else index
            if name in stages:
                raise ValueError(f"duplicate stage {name}")
            parent = aliases.get(source.lower())
            parent_stage = stages[parent] if parent is not None else None
            current = Stage(name, parent_stage.image if parent_stage else source,
                            parent_stage.args.copy() if parent_stage else {})
            if parent is not None:
                current.dependencies.add(parent)
            stages[name] = current
            aliases[index] = name
            aliases[name] = name
        elif current is not None and keyword in {"COPY", "RUN", "ADD"}:
            resolved = expand(value, current.args)
            current.operations.append((keyword, resolved))
            tokens = resolved.split()
            flags = []
            for token in tokens:
                if not token.startswith("--"):
                    break
                flags.append(token)
            for token in flags:
                sources = SOURCE.findall(token.removeprefix("--mount="))
                for source in sources:
                    if source.lower() in aliases:
                        current.dependencies.add(aliases[source.lower()])
                    else:
                        current.external_sources.add(source)
    return stages


def reachable_stages(stages, target):
    if not stages:
        raise ValueError("Dockerfile contains no FROM stages")
    name = target.lower() if target else next(reversed(stages))
    if name not in stages:
        raise ValueError(f"Dockerfile target {target!r} does not exist")
    reachable = set()
    pending = [name]
    while pending:
        stage = stages[pending.pop()]
        if stage.name not in reachable:
            reachable.add(stage.name)
            pending.extend(stage.dependencies)
    return [stage for stage in stages.values() if stage.name in reachable]


def read_version(root, name):
    version = (root / name).read_text().strip()
    if not re.fullmatch(VERSION, version):
        raise ValueError(f"{name} must contain an exact stable version")
    return version


def assign_argument(raw):
    name, equals, value = raw.partition("=")
    if not equals or not re.fullmatch(r"[A-Za-z_]\w*", name):
        raise argparse.ArgumentTypeError("build argument must be NAME=VALUE")
    return name, value


def image_profile(image, profile):
    return re.match(OFFICIAL + profile + r"(?=[:@]|$)", image) is not None


def check_images(stages, profile, expected, errors, unsupported):
    images = set()
    for stage in stages:
        if "$" in stage.image:
            unsupported.add(f"stage {stage.name}: unresolved base image arguments")
            continue
        match = re.fullmatch(OFFICIAL + profile + r":([^@]+)(@.*)?", stage.image)
        if not match:
            if image_profile(stage.image, profile):
                errors.add(f"stage {stage.name}: {profile} image must pin {expected} and a sha256 digest")
            continue
        tag, digest = match.groups()
        version = re.match(VERSION + r"(?=-|$)", tag)
        if version is None or version[0] != expected:
            errors.add(f"stage {stage.name}: {profile} image tag must pin {expected}")
        if not digest or not re.fullmatch(DIGEST, digest):
            errors.add(f"stage {stage.name}: {profile} image must pin a sha256 digest")
        if version and digest and re.fullmatch(DIGEST, digest):
            images.add((tag[version.end():], digest))
    if not images and not errors:
        unsupported.add(f"no reachable pinned official {profile} stage")
    if len(images) > 1:
        errors.add(f"reachable {profile} stages must use the same distro tag suffix and digest")
    if not image_profile(stages[-1].image, profile):
        unsupported.add(f"target {stages[-1].name}: base is outside the {profile} runtime profile")


def check_node(root, stages, errors, unsupported):
    manifest = json.loads((root / "package.json").read_text())
    package_manager = manifest.get("packageManager", "")
    if not isinstance(package_manager, str):
        raise ValueError("package.json packageManager must be a string")
    manager = re.fullmatch(r"pnpm@(" + VERSION + r")(?:\+sha(?:224|256|384|512)\.[a-fA-F0-9]+)?", package_manager)
    if manager is None:
        if package_manager.startswith(("npm@", "yarn@")):
            raise Unsupported("npm or yarn project uses a separate package-manager contract")
        raise ValueError("package.json packageManager must pin an exact pnpm version")
    version = read_version(root, ".node-version")
    pnpm = manager[1]
    if not (root / "pnpm-lock.yaml").is_file():
        errors.add("missing pnpm-lock.yaml at the packageManager owner")
    if int(pnpm.split(".")[0]) >= 11 and not (root / "pnpm-workspace.yaml").is_file():
        errors.add("missing pnpm-workspace.yaml at the packageManager owner")
    check_images(stages, "node", version, errors, unsupported)
    installs = [
        (stage, re.findall(r"\bpnpm@([^\s\"'&;|]+)", command))
        for stage in stages for keyword, command in stage.operations
        if keyword == "RUN" and re.search(r"\b(?:npm (?:install|i|add)|corepack (?:prepare|install|use))\b", command)
    ]
    pins = [(stage, pin) for stage, values in installs for pin in values]
    if not pins:
        unsupported.add("could not verify the pnpm installation version")
    for stage, pin in pins:
        if "$" in pin:
            unsupported.add(f"stage {stage.name}: unresolved pnpm installation version")
        elif pin != pnpm:
            errors.add(f"stage {stage.name}: pnpm install pin must match packageManager ({pnpm})")


def check_python(root, stages, errors, unsupported):
    version = read_version(root, ".python-version")
    for name in ["pyproject.toml", "uv.lock"]:
        if not (root / name).is_file():
            errors.add(f"missing {name} at the .python-version owner")
    check_images(stages, "python", version, errors, unsupported)
    sources = {stage.image for stage in stages}
    for stage in stages:
        sources.update(stage.external_sources)
    uv_images = [source for source in sources if source.startswith("ghcr.io/astral-sh/uv:")]
    pins = [pin for stage in stages for keyword, command in stage.operations
            if keyword == "RUN" for pin in re.findall(r"\b(?:pip[\d.]* install)\b[^\n;&|]*\buv==([^\s\"'&;|]+)", command)]
    for image in uv_images:
        match = re.fullmatch(r"ghcr\.io/astral-sh/uv:(" + VERSION + r")(?:-[^@]+)?(" + DIGEST + ")", image)
        if match is None:
            errors.add("uv image must pin an exact version and sha256 digest")
        else:
            pins.append(match[1])
    if not pins:
        unsupported.add("could not verify the uv installation version")
    if any(not re.fullmatch(VERSION, pin) for pin in pins):
        errors.add("uv install must pin an exact version")
    if len(set(pins)) > 1:
        errors.add("reachable stages disagree on the uv version")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", type=Path, default=Path.cwd())
    parser.add_argument("--dockerfile", type=Path, default=Path("Dockerfile"))
    parser.add_argument("--target", help="effective Docker build target (default: final stage)")
    parser.add_argument("--build-arg", action="append", default=[], type=assign_argument)
    parser.add_argument("--profile", choices=["node", "python"])
    parser.add_argument("--allow-unsupported", action="store_true", help="report unsupported cases without failing")
    args = parser.parse_args()
    root = args.project_root.resolve()
    dockerfile = root / args.dockerfile
    errors = set()
    unsupported = set()
    try:
        stages = reachable_stages(parse_stages(dockerfile.read_text(), dict(args.build_arg)), args.target)
        profile = args.profile
        if profile is None:
            profiles = [profile for profile in ("node", "python")
                        if image_profile(stages[-1].image, profile)]
            if not profiles:
                raise Unsupported("target has no recognized Node or Python base image")
            profile = profiles[0]
        checks = {"node": check_node, "python": check_python}
        checks[profile](root, stages, errors, unsupported)
    except Unsupported as exc:
        unsupported.add(str(exc))
    except (OSError, ValueError, AttributeError) as exc:
        errors.add(str(exc))
    for message in sorted(unsupported):
        print(f"{dockerfile}: unsupported: {message}", file=sys.stderr)
    for message in sorted(errors):
        print(f"{dockerfile}: error: {message}", file=sys.stderr)
    if errors:
        return 1
    if unsupported:
        return 0 if args.allow_unsupported else 2
    print(f"{dockerfile}: build contract passed ({profile}, target {stages[-1].name})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
