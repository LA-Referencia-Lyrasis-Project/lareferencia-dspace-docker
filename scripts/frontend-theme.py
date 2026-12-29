#!/usr/bin/env python3
"""Register a local or Git theme in a DSpace Angular checkout."""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

FRONTEND = Path("dspace-angular")
CACHE = Path(".dspace-themes")
STATE = CACHE / "applied.json"


def git(*args):
    subprocess.run(["git", *args], check=True)


def validate_theme(path):
    theme_files(path)
    for required in ("eager-theme-components.ts", "styles/theme.scss", "lazy-listable-components.ts"):
        if not (path / required).is_file():
            raise ValueError(f"Invalid DSpace theme in {path}: missing {required}.")


def source_theme(source):
    path = Path(source).expanduser()
    is_git_url = bool(re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", source) or
                      re.match(r"^[^/\\]+@[^:]+:", source))
    if not is_git_url:
        if not path.is_dir():
            raise ValueError(f"Theme directory does not exist: {path}")
        path = path.resolve()
        name = path.name
    else:
        name = re.split(r"[/\\:]", source.rstrip("/"))[-1].removesuffix(".git")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name) or name in {"custom", "dspace"}:
        raise ValueError("Use a distinct theme directory or repository name with lowercase letters, digits, hyphens or underscores.")
    if not is_git_url:
        validate_theme(path)
        return path

    parent = CACHE / hashlib.sha256(source.encode()).hexdigest()
    parent.mkdir(parents=True, exist_ok=True)
    checkout = parent / name
    with tempfile.TemporaryDirectory(dir=parent, prefix=".download-") as work:
        staged = Path(work) / name
        git("clone", "--", source, str(staged))
        validate_theme(staged)
        if checkout.exists() or checkout.is_symlink():
            if checkout.is_symlink() or not checkout.is_dir():
                raise ValueError(f"Invalid theme checkout: {checkout}")
            shutil.rmtree(checkout)
        staged.rename(checkout)
    return checkout


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def theme_files(path):
    if not path.is_dir() or path.is_symlink():
        raise ValueError(f"Invalid theme directory: {path}")
    files = {}
    for entry in path.rglob("*"):
        if ".git" in entry.relative_to(path).parts:
            continue
        if entry.is_symlink():
            raise ValueError(f"Theme files must be regular files or directories: {entry}")
        if entry.is_file():
            files[str(entry.relative_to(path))] = digest(entry)
    return files


def configure_yaml(content, name, icons):
    header = re.search(r"^themes:[ \t]*(?:\[\][ \t]*)?(?:#[^\n]*)?$", content, re.M)
    if not header and re.search(r"^themes:", content, re.M):
        raise ValueError("Expected 'themes' to be a block sequence or an empty list.")

    indent = "  "
    if header:
        following = re.split(r"\n[^\s#-]", content[header.end():], maxsplit=1)[0]
        first_item = re.search(r"^( *)-\s", following, re.M)
        if first_item:
            indent = first_item[1]

    lines = [f"{indent}- name: {name}", f"{indent}  prefetch: true"]
    if icons:
        lines.append(f"{indent}  headTags:")
    for icon, mime in icons:
        lines.extend([
            f"{indent}    - tagName: link",
            f"{indent}      attributes:",
            f"{indent}        rel: icon",
            f"{indent}        href: assets/{name}/{icon}",
            f"{indent}        type: {mime}",
        ])
    entry = "\n".join(lines)
    if header:
        heading = header[0]
        if "[]" in heading.partition("#")[0]:
            heading = heading.replace("[]", "", 1)
        following = content[header.end():] or "\n"
        return content[:header.start()] + f"{heading}\n{entry}" + following
    return content.rstrip("\n") + f"\n\nthemes:\n{entry}\n"


def register_components(content, name, entrypoint, export, registry):
    marker = f"export const {registry} = [\n"
    if content.count(marker) != 1:
        raise ValueError(f"DSpace registry {registry} has an unsupported format.")
    reference = "EXTERNAL_THEME_" + export
    return (
        f"import {{ {export} as {reference} }} from './{name}/{entrypoint}';\n"
        + content.replace(marker, f"{marker}  ...{reference},\n", 1)
    )


def registered_files(checkout, originals):
    name = checkout.name
    files = {}

    def original(path):
        if path.is_symlink():
            raise ValueError(f"Expected a regular DSpace file: {path}")
        return originals[path] if path in originals else path.read_bytes()

    angular = FRONTEND / "angular.json"
    config = json.loads(original(angular))
    targets = config["projects"]["dspace-angular"]["architect"]
    style = {"input": f"src/themes/{name}/styles/theme.scss", "inject": False, "bundleName": f"{name}-theme"}
    styles_lists = [targets["build"]["options"]["styles"]]
    if "styles" in targets.get("test", {}).get("options", {}):
        styles_lists.append(targets["test"]["options"]["styles"])
    for styles in styles_lists:
        if any(isinstance(value, dict) and value.get("bundleName") == style["bundleName"] for value in styles):
            raise ValueError(f"Bundle {style['bundleName']} is already registered in {angular}.")
        styles.append(style)
    files[angular] = (json.dumps(config, indent=2, ensure_ascii=False) + "\n").encode()

    for filename, entrypoint, exported, registry in (
        ("eager-themes-components.ts", "eager-theme-components", "COMPONENTS", "EAGER_THEME_COMPONENTS"),
        ("themes-listable-components.ts", "lazy-listable-components", "LISTABLE_COMPONENTS", "THEME_LISTABLE_COMPONENTS"),
    ):
        path = FRONTEND / "src/themes" / filename
        if path.exists() or entrypoint == "eager-theme-components":
            files[path] = register_components(original(path).decode(), name, entrypoint, exported, registry).encode()

    icons = []
    for extension, mime in (("ico", "image/x-icon"), ("png", "image/png"), ("svg", "image/svg+xml")):
        icon = f"images/favicons/favicon.{extension}"
        if (checkout / "assets" / icon).is_file():
            icons.append((icon, mime))
    config_dir = FRONTEND / "config"
    configs = sorted((*config_dir.glob("config.*yml"), *config_dir.glob("config.*yaml")))
    default_config = config_dir / "config.yml"
    if not default_config.exists() and not (config_dir / "config.yaml").exists():
        configs.append(default_config)
    for path in configs:
        content = original(path).decode() if path.exists() or path in originals else ""
        files[path] = configure_yaml(content, name, icons).encode()

    return files


def installed(discard_theme_changes=False):
    if not STATE.exists():
        return None, {}
    state = json.loads(STATE.read_text())
    folder = FRONTEND / "src/themes" / Path(state["checkout"]).name
    if not discard_theme_changes and theme_files(folder) != state["theme_files"]:
        raise ValueError(f"Local changes found in {folder}. Save them in the theme repository before continuing.")
    originals = {}
    for filename, info in state["files"].items():
        path = Path(filename)
        if path.is_symlink() or not path.is_file() or digest(path) != info["applied"]:
            raise ValueError(f"{path} changed after applying the theme. Restore the generated version before continuing.")
        originals[path] = None if info["original"] is None else info["original"].encode()
    return state, originals


def write(path, content):
    if content is None:
        path.unlink(missing_ok=True)
        return
    mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o644
    if path == STATE:
        mode = 0o600
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temporary = Path(temp.name)
        try:
            temp.write(content)
            temp.close()
            temporary.chmod(mode)
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def install(checkout, discard_theme_changes=False):
    validate_theme(checkout)
    state, originals = installed(discard_theme_changes)
    name = checkout.name
    destination = FRONTEND / "src/themes" / name
    old_destination = FRONTEND / "src/themes" / Path(state["checkout"]).name if state else None
    if destination != old_destination and (destination.exists() or destination.is_symlink()):
        raise ValueError(f"The frontend already contains {destination}.")

    files = registered_files(checkout, {path: data or b"" for path, data in originals.items()})
    previous = {path: path.read_bytes() if path.exists() else None for path in originals.keys() | files.keys()}
    file_state = {}
    for path, content in files.items():
        before = originals.get(path, previous[path])
        file_state[str(path)] = {
            "original": before.decode() if before is not None else None,
            "applied": hashlib.sha256(content).hexdigest(),
        }
    new_state = {"checkout": str(checkout), "files": file_state}
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".theme-") as work:
        staged = Path(work) / "new"
        backup = Path(work) / "old"
        shutil.copytree(checkout, staged, ignore=shutil.ignore_patterns(".git"), symlinks=True)
        new_state["theme_files"] = theme_files(staged)
        if old_destination:
            old_destination.rename(backup)
        installed_theme = False
        try:
            staged.rename(destination)
            installed_theme = True
            for path, content in (originals | files).items():
                write(path, content)
            write(STATE, json.dumps(new_state, indent=2).encode())
        except BaseException:
            if installed_theme:
                destination.rename(staged)
            if old_destination:
                backup.rename(old_destination)
            for path, content in previous.items():
                write(path, content)
            raise
    print(f"Applied theme '{name}' to {FRONTEND}.")


def detach():
    state, originals = installed()
    if not state:
        return
    checkout = state["checkout"]
    folder = FRONTEND / "src/themes" / Path(checkout).name
    previous = {path: path.read_bytes() for path in originals}
    with tempfile.TemporaryDirectory(dir=folder.parent, prefix=".theme-") as work:
        backup = Path(work) / "old"
        folder.rename(backup)
        try:
            for path, content in originals.items():
                write(path, content)
            STATE.unlink()
        except BaseException:
            backup.rename(folder)
            for path, content in previous.items():
                write(path, content)
            raise
    print(checkout)


def translation_source():
    if STATE.is_file():
        state = json.loads(STATE.read_text())
        name = Path(state["checkout"]).name
        if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name):
            raise ValueError("Invalid name for the applied theme.")
        source = Path("src/themes") / name / "assets/i18n"
        if (FRONTEND / source).is_dir():
            print(source.as_posix())


def main():
    action, *args = sys.argv[1:]
    CACHE.mkdir(exist_ok=True)
    with (CACHE / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action == "apply":
            checkout = source_theme(args[0])
            if STATE.is_file():
                state = json.loads(STATE.read_text())
                print(f"{Path(state['checkout']).name} is already installed.")
            else:
                install(checkout)
        elif action == "update":
            if not STATE.is_file():
                raise ValueError("No theme is installed. Run apply-theme first.")
            installed(discard_theme_changes=True)
            install(source_theme(args[0]), discard_theme_changes=True)
        elif action == "detach":
            detach()
        elif action == "restore":
            install(Path(args[0]))
        elif action == "translation-source":
            translation_source()


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Error applying frontend theme: {error}")
