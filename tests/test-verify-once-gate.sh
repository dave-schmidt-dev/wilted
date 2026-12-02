#!/usr/bin/env bash
# Keeps the verify-once release gate honest: the legs declared in the release adapter,
# the legs scripts/verify-once-gate.sh runs, and the legs scripts/test-gate.sh defines
# must be the same set, every declared input glob must match tracked files, and the
# ui leg must stay out of the headless modes. Nothing here runs a native leg.
set -Eeuo pipefail

if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
central="$repo_root/../apple_developer"
adapter="$repo_root/.release/release-adapter.json"
gate="$repo_root/scripts/verify-once-gate.sh"

fail() { printf 'assertion failed: %s\n' "$*" >&2; exit 1; }
source "$repo_root/scripts/lib/test-temp-state.sh"

bash -n "$gate" || fail 'verify-once-gate.sh does not parse'
bash -n "$repo_root/app/verify-release-ui" || fail 'verify-release-ui does not parse'
bash -n "$repo_root/app/release_local_gate.sh" || fail 'release_local_gate.sh does not parse'
python3 "$repo_root/tests/test_gate_diagnostic.py" >/dev/null 2>&1 || fail 'gate diagnostic tests failed'

# The three leg lists agree. The adapter is JSON, the other two are bash arrays.
python3 - "$repo_root" <<'PY'
import json
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])

def array(text: str, name: str) -> list[str]:
    match = re.search(rf"^{name}=\(([^)]*)\)", text, re.M)
    assert match, name
    return match.group(1).split()

gate_legs = array((root / "scripts/test-gate.sh").read_text(), "leg_names")
script = (root / "scripts/verify-once-gate.sh").read_text()
headless, ui = array(script, "headless_legs"), array(script, "ui_legs")
declared = json.loads((root / ".release/release-adapter.json").read_text())["gateLegs"]["legs"]
kinds = {leg: entry["kind"] for leg, entry in declared.items()}
assert sorted(gate_legs) == sorted(kinds), (gate_legs, sorted(kinds))
assert sorted(headless) == sorted(l for l, k in kinds.items() if k == "headless"), headless
assert sorted(ui) == sorted(l for l, k in kinds.items() if k == "ui"), ui
assert ui == ["macos-ui-tests"], ui
# The concurrent package group is a subset of the headless legs and is never a hosted leg.
package = array(script, "package_legs")
assert package and set(package) <= set(headless), package
hosted = set(re.search(r"HOSTED_LEGS = \{([^}]*)\}", (root / "scripts/lib/host-state.py").read_text()).group(1).replace('"', "").replace(",", " ").split())
assert not hosted & set(package), hosted & set(package)
# The deferred leg in test-gate.sh is the one ui leg.
assert 'is_deferred_leg() {\n  [[ "$1" == "macos-ui-tests"' in (root / "scripts/test-gate.sh").read_text()
# Every variable the adapter names as narrowing a run is refused by release and ui-verify.
refused = set(array(script, "scope_variables"))
for leg, entry in declared.items():
    missing = set(entry.get("scopeEnv", [])) - refused
    assert not missing, (leg, missing)
print(f"verify-once legs agree: headless={len(headless)} ui={len(ui)}")
PY

# The ui leg is never run by a headless mode, and neither mode takes the ui leg's command.
if grep -n 'WILTED_MAC_UI=1' "$gate" | grep -v 'caffeinate -disu' >/dev/null; then
  fail 'WILTED_MAC_UI=1 appears outside the ui leg command'
fi

# Every scheme leg's input globs must cover its build closure from project.yml and
# Package.swift files, plus every existing repository path named in its test sources.
python3 - "$repo_root" <<'PY'
import fnmatch
import json
import re
import subprocess
import sys
from pathlib import Path

root = Path(sys.argv[1])
project = json.loads(
    subprocess.check_output(
        ["ruby", "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.load_file(ARGV[0]))", str(root / "project.yml")],
        text=True,
    )
)
declared = json.loads((root / ".release/release-adapter.json").read_text())["gateLegs"]["legs"]
top_entries = {p.name for p in root.iterdir() if not p.name.startswith(".")}
string_re = re.compile(r'"([^"\n\\]+)"')
pkg_dep_re = re.compile(r'\.package\s*\(\s*path\s*:\s*"([^"]+)"')
path_context_re = re.compile(r"appendingPathComponent|sourceRoot|contentsOf|enumerator|searched|scanned|loadPlist|#filePath")

def expand_globs(patterns: list[str]) -> set[str]:
    matched: set[str] = set()
    for pat in patterns:
        for p in root.glob(pat):
            if p.is_file():
                matched.add(p.relative_to(root).as_posix())
    return matched

def package_closure(pkg_rel: str, seen: set[str]) -> set[str]:
    pkg_dir = (root / pkg_rel).resolve()
    rel_dir = pkg_dir.relative_to(root.resolve()).as_posix()
    if rel_dir in seen:
        return set()
    seen.add(rel_dir)
    files: set[str] = set()
    manifest = pkg_dir / "Package.swift"
    if manifest.is_file():
        files.add(manifest.relative_to(root.resolve()).as_posix())
        for m in pkg_dep_re.finditer(manifest.read_text()):
            dep_dir = (pkg_dir / m.group(1)).resolve().relative_to(root.resolve()).as_posix()
            files |= package_closure(dep_dir, seen)
    sources_dir = pkg_dir / "Sources"
    if sources_dir.is_dir():
        for p in sources_dir.rglob("*"):
            if p.is_file():
                files.add(p.relative_to(root.resolve()).as_posix())
    return files

def entry_files(entry) -> set[str]:
    path_str = entry if isinstance(entry, str) else entry["path"]
    excludes = [] if isinstance(entry, str) else entry.get("excludes", [])
    target = root / path_str
    if target.is_file():
        return {path_str}
    if not target.is_dir():
        return set()
    out: set[str] = set()
    for p in target.rglob("*"):
        if not p.is_file():
            continue
        rel_in_entry = p.relative_to(target).as_posix()
        if any(fnmatch.fnmatch(rel_in_entry, ex) or fnmatch.fnmatch(p.name, ex) for ex in excludes):
            continue
        out.add(p.relative_to(root).as_posix())
    return out

def staged_worker_files() -> set[str]:
    script = root / "scripts/stage-worker-sources.sh"
    files = {"scripts/stage-worker-sources.sh"}
    m = re.search(r"worker_sources=\(([^)]*)\)", script.read_text(), re.S)
    assert m, "worker_sources array not found in stage-worker-sources.sh"
    for item in m.group(1).split():
        if (root / item).is_file():
            files.add(item)
    return files

leg_schemes = {
    "macos-unit-tests": "WiltedMac",
    "ios-unit-tests": "WiltediOS",
    "ios27-appintents-tests": "WiltediOS27",
    "ios-pixel-snapshot-tests": "WiltediOS",
}
targets = project["targets"]
packages = project["packages"]

for leg, scheme_name in leg_schemes.items():
    scheme = project["schemes"][scheme_name]
    matched = expand_globs(declared[leg]["inputs"])
    queue = list(scheme.get("build", {}).get("targets", {}).keys())
    test_targets = [t if isinstance(t, str) else t["name"] for t in scheme.get("test", {}).get("targets", [])]
    queue.extend(test_targets)

    closure: set[str] = {"project.yml"}
    seen_targets: set[str] = set()
    seen_pkgs: set[str] = set()
    while queue:
        tname = queue.pop(0)
        if tname in seen_targets or tname not in targets:
            continue
        seen_targets.add(tname)
        tdef = targets[tname]
        for src in tdef.get("sources", []):
            closure |= entry_files(src)
        for phase in ("preBuildScripts", "postBuildScripts"):
            for script in tdef.get(phase, []):
                if "stage-worker-sources.sh" in script.get("script", ""):
                    closure |= staged_worker_files()
        settings = tdef.get("settings", {})
        cfgs = [settings.get("base", {})] + list(settings.get("configs", {}).values())
        for cfg in cfgs:
            for key in ("INFOPLIST_FILE", "CODE_SIGN_ENTITLEMENTS"):
                val = cfg.get(key)
                if isinstance(val, str) and val and (root / val).is_file():
                    closure.add(val)
        for dep in tdef.get("dependencies", []):
            if "target" in dep:
                queue.append(dep["target"])
            elif "package" in dep:
                closure |= package_closure(packages[dep["package"]]["path"], seen_pkgs)

    missing_closure = sorted(closure - matched)
    assert not missing_closure, (leg, "missing build closure paths:", missing_closure[:10])

    test_files: set[str] = set()
    for tname in test_targets:
        for src in targets[tname].get("sources", []):
            test_files |= {f for f in entry_files(src) if f.endswith(".swift")}
    missing_runtime: list[tuple[str, str]] = []
    for tf in sorted(test_files):
        for line in (root / tf).read_text(errors="replace").splitlines():
            for m in string_re.finditer(line):
                val = m.group(1)
                first = val.split("/")[0]
                if first not in top_entries:
                    continue
                if "/" in val:
                    candidate = root / val
                elif path_context_re.search(line):
                    candidate = root / val
                else:
                    continue
                if candidate.is_file():
                    if val not in matched:
                        missing_runtime.append((tf, val))
                elif candidate.is_dir():
                    dir_files = {p.relative_to(root).as_posix() for p in candidate.rglob("*") if p.is_file()}
                    if not dir_files.issubset(matched):
                        missing_runtime.append((tf, val))
    assert not missing_runtime, (leg, "missing runtime test paths:", missing_runtime[:10])

print(f"verify-once leg inputs verified: schemes={len(leg_schemes)}")
PY

# The package legs run as a background group beside the hosted legs. A fixture copy of the
# wrapper runs against stub legs and a stub receipt layer (no native leg, no real receipts).
concurrency_fixture="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-verify-once-fixture.XXXXXX")"; wilted_temp_mark_owned "$concurrency_fixture"
trap 'rm -rf "${tmp:-}" "${concurrency_fixture:-}"' EXIT
fx="$concurrency_fixture"
mkdir -p "$fx/wilted/scripts" "$fx/wilted/.release" "$fx/apple_developer/release_tools/templates" "$fx/bin" "$fx/scratch"
cp "$gate" "$fx/wilted/scripts/verify-once-gate.sh"
ln -s "$repo_root/scripts/lib" "$fx/wilted/scripts/lib"
cat >"$fx/wilted/scripts/select-ios-simulator.py" <<'PYSTUB'
import sys
sys.stdin.read()
print("runtime-stub\tname")
PYSTUB
cat >"$fx/wilted/scripts/run-bounded.py" <<'PYSTUB'
import os, sys
os.execvp(sys.argv[sys.argv.index("--") + 1], sys.argv[sys.argv.index("--") + 1:])
PYSTUB
printf '%s\n' '#!/usr/bin/env bash' 'echo "{}"' >"$fx/bin/xcrun"
chmod +x "$fx/bin/xcrun"
# Stub receipt layer: records each passing leg and the legs the wrapper ended up using.
cat >"$fx/apple_developer/release_tools/templates/gate_receipts.sh" <<'STUB'
gate_legs_init() { GATE_LEGS_USED=(); GATE_LEGS_DEFERRED=(); }
gate_leg() {
  local id=$1; shift
  while [ "$1" != -- ]; do shift; done; shift
  "$@" || return $?
  printf '%s\n' "$id" >>"$STUB_RECEIPTS"
  GATE_LEGS_USED+=("$id=digest")
  printf 'gate-leg %s: passed, receipt recorded\n' "$id"
}
gate_legs_finish() { printf '%s\n' "${GATE_LEGS_USED[@]}" | sort >"$STUB_USED"; }
STUB
# Stub gate: wiltedkit-tests and xcodegen-reproducible each wait for the other, so both can
# only pass when the package group and the hosted legs really overlap.
cat >"$fx/wilted/scripts/test-gate.sh" <<'STUB'
#!/usr/bin/env bash
leg="$WILTED_GATE_LEGS"
echo "stub-leg-output $leg"
wait_for() { for _ in $(seq 1 100); do [ -e "$1" ] && return 0; sleep 0.1; done; return 1; }
case "$leg" in
  wiltedkit-tests) : >"$STUB_DIR/pkg-started"; wait_for "$STUB_DIR/hosted-started" || { echo "stub: no overlap" >&2; exit 3; } ;;
  xcodegen-reproducible) : >"$STUB_DIR/hosted-started"; wait_for "$STUB_DIR/pkg-started" || { echo "stub: no overlap" >&2; exit 3; } ;;
esac
[[ "$leg" != "${STUB_HANG_LEG:-}" ]] || { echo "$$" >"$STUB_DIR/hang-pid"; sleep 60; }
[[ "$leg" != "${STUB_FAIL_LEG:-}" ]] || { echo "stub-failure $leg" >&2; exit 1; }
STUB
touch "$fx/wilted/.release/release-adapter.json"
run_wrapper() {
  rm -f "$fx"/pkg-started "$fx"/hosted-started "$fx"/receipts "$fx"/used
  (cd "$fx/wilted" && env PATH="$fx/bin:$PATH" TMPDIR="$fx/scratch" STUB_DIR="$fx" STUB_RECEIPTS="$fx/receipts" STUB_USED="$fx/used" \
    STUB_FAIL_LEG="${1:-}" bash scripts/verify-once-gate.sh headless) >"$fx/out" 2>&1
}
if run_wrapper; then :; else cat "$fx/out" >&2; fail 'the concurrent package group run failed (or the groups did not overlap)'; fi
for leg in xcodegen-reproducible wiltedkit-tests cloudsync-tests playback-tests wiltedproducer-tests macos-unit-tests ios-unit-tests ios27-appintents-tests ios-pixel-snapshot-tests; do
  grep -Fxq "$leg" "$fx/receipts" || fail "no receipt recorded for $leg"
  grep -Fxq "$leg=digest" "$fx/used" || fail "$leg missing from the legs the wrapper used"
  grep -Fq "stub-leg-output $leg" "$fx/out" || fail "no output for $leg"
done
[[ -z "$(ls -A "$fx/scratch")" ]] || fail "the wrapper left temp state behind: $(ls -A "$fx/scratch")"
if run_wrapper wiltedproducer-tests; then cat "$fx/out" >&2; fail 'a failing package leg did not fail the run'; fi
grep -Fq 'failed legs: wiltedproducer-tests' "$fx/out" || { cat "$fx/out" >&2; fail 'the failing package leg was not named'; }
grep -Fq 'stub-failure wiltedproducer-tests' "$fx/out" || fail 'the failing package leg output was lost'
for leg in macos-unit-tests ios-pixel-snapshot-tests cloudsync-tests; do
  grep -Fxq "$leg" "$fx/receipts" || fail "$leg did not report after a package leg failed"
done
[[ -z "$(ls -A "$fx/scratch")" ]] || fail 'a failed run left temp state behind'
if run_wrapper macos-unit-tests; then cat "$fx/out" >&2; fail 'a failing hosted leg did not fail the run'; fi
grep -Fxq wiltedproducer-tests "$fx/receipts" || fail 'package legs did not finish after a hosted failure'
# An interrupted run stops the package group's process group and leaves no temp state.
rm -f "$fx/hang-pid"
(cd "$fx/wilted" && exec env PATH="$fx/bin:$PATH" TMPDIR="$fx/scratch" STUB_DIR="$fx" STUB_RECEIPTS="$fx/receipts" STUB_USED="$fx/used" \
  STUB_HANG_LEG=cloudsync-tests bash scripts/verify-once-gate.sh headless) >"$fx/out" 2>&1 &
wrapper_pid=$!
for _ in $(seq 1 100); do [[ -s "$fx/hang-pid" ]] && break; sleep 0.1; done
[[ -s "$fx/hang-pid" ]] || { cat "$fx/out" >&2; kill "$wrapper_pid" 2>/dev/null; fail 'the hanging package leg never started'; }
hang_pid="$(cat "$fx/hang-pid")"
kill -TERM "$wrapper_pid"
wait "$wrapper_pid" 2>/dev/null || true
! kill -0 "$hang_pid" 2>/dev/null || { kill "$hang_pid" 2>/dev/null; fail 'an interrupted run left the package group running'; }
[[ -z "$(ls -A "$fx/scratch")" ]] || fail 'an interrupted run left temp state behind'
printf 'verify-once package group contract passed\n'

if [[ ! -f "$central/release_tools/templates/gate_receipts.sh" ]]; then
  printf 'test-verify-once-gate: apple_developer sibling not found; skipped receipt checks\n' >&2
  printf 'verify-once gate contract passed (receipt checks skipped)\n'
  exit 0
fi

# Every declared input glob matches tracked files in this checkout, and the central
# tool accepts the adapter: `begin` computes each leg's digest without running anything.
for leg in xcodegen-reproducible wiltedkit-tests cloudsync-tests playback-tests wiltedproducer-tests \
  macos-unit-tests ios-unit-tests ios27-appintents-tests ios-pixel-snapshot-tests macos-ui-tests; do
  output="$(cd "$repo_root" && PYTHONPATH="$central" python3 -m release_tools gate-receipt --action begin \
    --adapter .release/release-adapter.json --repository . --leg "$leg" -- \
    env "WILTED_GATE_LEGS=$leg" bash scripts/test-gate.sh 2>&1)" || { printf '%s\n' "$output" >&2; fail "begin failed for $leg"; }
  grep -Eq '"digest":"[0-9a-f]{64}"' <<<"$output" || { printf '%s\n' "$output" >&2; fail "no digest for $leg"; }
done

# A leg narrowed by the environment, or the ui leg's own selector, is refused before it runs.
for name in WILTED_GATE_LEGS WILTED_MAC_UNIT_SELECTORS WILTED_MAC_UI_SELECTOR NATIVE_SELF_TEST; do
  status=0
  output="$(env "$name=x" bash "$gate" release 0.0.0-0 2>&1)" || status=$?
  [[ "$status" -eq 2 ]] || { printf '%s\n' "$output" >&2; fail "$name was not refused (status $status)"; }
  grep -Fq "$name is set" <<<"$output" || fail "$name refusal did not name the variable"
done

# The install-time check honours its documented override and says so loudly.
output="$(WILTED_SKIP_UI_RECEIPT=1 bash "$gate" check-ui 2>&1)" || fail 'check-ui override failed'
grep -Fq 'WARNING skipped=true' <<<"$output" || fail 'check-ui override did not warn'

# The failure diagnostic the local gate writes is accepted by the release runner's own validator.
source "$repo_root/scripts/lib/test-temp-state.sh"
tmp="$(mktemp -d "${TMPDIR:?TMPDIR must be set}/wilted-verify-once.XXXXXX")"; wilted_temp_mark_owned "$tmp"
trap 'rm -rf "${tmp:-}" "${concurrency_fixture:-}"' EXIT
printf "Test Case '-[WiltedMacTests.FooTests testBar]' failed (0.1 seconds).\n" >"$tmp/attempt.log"
(cd "$tmp" && python3 "$repo_root/scripts/gate-diagnostic.py" --log attempt.log --output out.json --failed-legs macos-unit-tests)
PYTHONPATH="$central" python3 - "$tmp/out.json" <<'PY'
import json
import sys
from types import SimpleNamespace

from release_tools.adapter_evidence import validate_operation_diagnostic

document = json.load(open(sys.argv[1]))
accepted = validate_operation_diagnostic(SimpleNamespace(operation_id="local-gate"), document)
assert accepted["failingTests"] == ["FooTests/testBar"], accepted
PY

printf 'verify-once gate contract passed\n'
