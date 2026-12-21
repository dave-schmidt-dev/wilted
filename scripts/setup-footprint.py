#!/usr/bin/env python3
"""Read-only inventory of what a self-contained Wilted Mac setup needs on disk.

Measures the app bundle, the parts of it that ship (worker, Python, media
tools), and the pieces that live outside it (runtime venv, media tools on
PATH, model directories). It never installs, downloads, deletes, or writes
anywhere except the optional ``--json`` output file.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import stat
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_APP = "/Applications/Wilted.app"
DEFAULT_TOOLS = ("ffmpeg", "ffprobe")


def measure(path: Path) -> dict[str, int]:
    """Measure a file or tree without following symlinks.

    Args:
        path: File, symlink, or directory to measure. A symlink counts as itself.

    Returns:
        Dict with apparent_bytes (sum of st_size), allocated_bytes
        (sum of st_blocks * 512), files (non-directory entries), and
        unreadable (entries that could not be read).
    """
    totals = {"apparent_bytes": 0, "allocated_bytes": 0, "files": 0, "unreadable": 0}

    def add(info: os.stat_result) -> None:
        totals["apparent_bytes"] += info.st_size
        totals["allocated_bytes"] += getattr(info, "st_blocks", 0) * 512
        if not stat.S_ISDIR(info.st_mode):
            totals["files"] += 1

    try:
        root = path.lstat()
    except OSError:
        totals["unreadable"] += 1
        return totals
    add(root)
    stack = [path] if stat.S_ISDIR(root.st_mode) else []
    while stack:
        current = stack.pop()
        try:
            children = list(os.scandir(current))
        except OSError:
            totals["unreadable"] += 1
            continue
        for child in children:
            try:
                info = child.stat(follow_symlinks=False)
            except OSError:
                totals["unreadable"] += 1
                continue
            add(info)
            if stat.S_ISDIR(info.st_mode):
                stack.append(Path(child.path))
    return totals


def component(name: str, kind: str, path: Path, size: dict[str, int] | None = None) -> dict:
    """Build one report row; ``missing`` rows carry zero sizes."""
    zero = {"apparent_bytes": 0, "allocated_bytes": 0, "files": 0, "unreadable": 0}
    if size is None:
        size = measure(path) if kind != "missing" else zero
    return {"name": name, "kind": kind, "path": str(path), **size}


def inside_checkout(path: Path) -> bool:
    """Return True when a parent directory of ``path`` contains ``.git``."""
    return any((parent / ".git").exists() for parent in path.parents)


def bundle_components(app: Path, tools: list[str]) -> list[dict]:
    """Find the shipped worker/python resource dirs and media tools in a bundle."""
    rows: list[dict] = []
    resources = app / "Contents" / "Resources"
    try:
        entries = sorted(os.scandir(resources), key=lambda e: e.name)
    except OSError:
        entries = []
    for entry in entries:
        lowered = entry.name.lower()
        if entry.is_dir(follow_symlinks=False) and ("worker" in lowered or "python" in lowered):
            rows.append(component(f"bundle:Resources/{entry.name}", "ships", Path(entry.path)))
    for dirpath, dirnames, filenames in os.walk(app / "Contents", followlinks=False):
        dirnames.sort()
        for filename in sorted(filenames):
            full = Path(dirpath) / filename
            if filename in tools and not full.is_symlink() and os.access(full, os.X_OK):
                rows.append(component(f"bundle-tool:{filename}", "ships", full))
    return rows


def venv_component(venv: Path) -> dict:
    """Report the runtime venv and whether its interpreter lives in a checkout."""
    if not venv.is_dir():
        return component("runtime-venv", "missing", venv)
    row = component("runtime-venv", "external", venv)
    interpreter = venv / "bin" / "python3"
    try:
        resolved = interpreter.resolve(strict=True)
    except OSError:
        row.update(interpreter=None, interpreter_in_source_checkout=None)
        return row
    row.update(interpreter=str(resolved), interpreter_in_source_checkout=inside_checkout(resolved))
    return row


def tool_component(tool: str, app: Path) -> dict:
    """Report a media tool found on PATH outside the app bundle, else missing."""
    found = shutil.which(tool)
    if found is not None:
        located = Path(found)
        resolved = located.resolve()
        if not resolved.is_relative_to(app.resolve()):
            return component(f"media-tool:{tool}", "external", located, measure(resolved))
    return component(f"media-tool:{tool}", "missing", Path(found or tool))


def build_report(app: Path, venv: Path, models: list[Path], tools: list[str]) -> dict:
    """Assemble all components and the summary for the given locations."""
    rows = [component("app-bundle", "ships" if app.is_dir() else "missing", app)]
    if app.is_dir():
        rows.extend(bundle_components(app, tools))
    rows.append(venv_component(venv))
    rows.extend(tool_component(tool, app) for tool in tools)
    for model in models:
        rows.append(component(f"model-dir:{model.name}", "external" if model.is_dir() else "missing", model))
    summary: dict[str, object] = {"estimate_note": "peak_setup_bytes_estimate is an estimate"}
    for suffix, key in (("", "allocated_bytes"), ("_apparent", "apparent_bytes")):
        # Only the app-bundle row counts toward ships: bundle sub-rows are inside it.
        ships = rows[0][key] if rows[0]["kind"] == "ships" else 0
        external = sum(r[key] for r in rows if r["kind"] == "external")
        largest = max((r[key] for r in rows if r["name"].startswith("model-dir:") and r["kind"] == "external"), default=0)
        summary[f"total_ships{suffix}_bytes"] = ships
        summary[f"total_external{suffix}_bytes"] = external
        summary[f"peak_setup{suffix}_bytes_estimate"] = ships + external + largest
    return {"components": rows, "summary": summary}


def format_text(report: dict) -> str:
    """Render the report as one line per component then the summary."""
    lines = [
        f"{r['kind']:8} {r['name']:34} apparent={r['apparent_bytes']} allocated={r['allocated_bytes']} "
        f"files={r['files']} unreadable={r['unreadable']} {r['path']}"
        + (f" interpreter={r['interpreter']} in_checkout={r['interpreter_in_source_checkout']}" if "interpreter" in r else "")
        for r in report["components"]
    ]
    lines.extend(f"{key}: {value}" for key, value in report["summary"].items())
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    """Run the CLI. Exit 0 when the app bundle exists, 1 when missing, 2 on usage error."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", default=DEFAULT_APP)
    parser.add_argument("--runtime-venv", default=str(REPO_ROOT / "Producer" / "Runtime" / ".venv"))
    parser.add_argument("--model-dir", action="append", default=[])
    parser.add_argument("--media-tool", action="append", default=None)
    parser.add_argument("--json", dest="json_out", default=None)
    args = parser.parse_args(argv)
    app = Path(os.path.abspath(args.app))
    report = build_report(
        app,
        Path(os.path.abspath(args.runtime_venv)),
        [Path(os.path.abspath(m)) for m in args.model_dir],
        args.media_tool or list(DEFAULT_TOOLS),
    )
    print(format_text(report))
    if args.json_out:
        try:
            Path(args.json_out).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        except OSError as error:
            print(f"cannot write {args.json_out}: {error}", file=sys.stderr)
            return 2
    if not app.is_dir():
        print(f"app bundle missing: {app}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
