#!/usr/bin/env bash
# The persistent simulator lane: one lock for every worktree of the repository,
# and a boot another lane won first is never shut down by this one.
set -Eeuo pipefail
if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 -B - "$repo_root" <<'PY'
import fcntl
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import time
import unittest
ROOT = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('native_gate_xcode_fixture', ROOT / 'tests/native_gate_xcode_fixture.py')
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
RUNTIME, UDID = fixture.RUNTIME, fixture.UDID

class SimulatorLaneTests(fixture.XcodeFixture, unittest.TestCase):
    repository_root = ROOT
    def test_boot_raced_by_another_lane_is_not_shut_down(self):
        self.select()
        result=self.session(dict(self.env, FAKE_BOOT_RACE='1'))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('native.simulator.boot.raced', result.stderr)
        self.assertNotIn('simctl shutdown', self.events.read_text())
        self.assertEqual(json.loads(self.state.read_text())['devices'][RUNTIME][0]['state'], 'Booted')
    def test_ios_build_runs_outside_lane_and_host_ui_locks(self):
        self.select()
        script=self.write_ios_leg_script()
        (self.bin / 'ui-lock').write_text('#!/bin/bash\nwhile [[ "$1" != -- ]]; do shift; done\nshift\necho "ui-lock acquired" >>"$FAKE_EVENTS"\nexec "$@"\n')
        lock_dir=self.root / '.build/simulator-locks'; lock_dir.mkdir(parents=True, exist_ok=True)
        lock_file=(lock_dir / (hashlib.sha256(RUNTIME.encode()).hexdigest()[:16] + '.lock')).open('a+')
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        err_file=self.root / 'leg.stderr'
        with open(err_file, 'w') as err_handle:
            process=subprocess.Popen(['bash', str(script), str(self.root)],
                                     env=dict(self.env, FAKE_BUILD_DELAY='.2', FAKE_TEST_DELAY='.1'),
                                     text=True, stdout=subprocess.PIPE, stderr=err_handle)
        released=False
        try:
            deadline=time.monotonic()+20
            while 'build end' not in self.events.read_text() and time.monotonic()<deadline: time.sleep(.02)
            self.assertIn('build end', self.events.read_text())
            # The lane-wait message proves the leg is queued behind the held lock, so nothing past it has started.
            self.wait_for(lambda: 'native.simulator.wait' in err_file.read_text() or process.poll() is not None, 'lane wait', time.monotonic()+20)
            self.assertIn('native.simulator.wait', err_file.read_text())
            events=self.events.read_text()
            self.assertNotIn('test start', events)
            self.assertNotIn('ui-lock acquired', events)
            self.assertNotIn('simctl boot', events)
            fcntl.flock(lock_file, fcntl.LOCK_UN); released=True
            out,_=process.communicate(timeout=60)
            err=err_file.read_text()
            self.assertEqual(process.returncode, 0, err)
            events=self.events.read_text().splitlines()
            order=['build start', 'build end', 'ui-lock acquired', 'test start', 'test end']
            positions=[events.index(event) for event in order]
            self.assertEqual(positions, sorted(positions))
        finally:
            if process.poll() is None: process.terminate(); process.communicate(timeout=60)
            if not released: fcntl.flock(lock_file, fcntl.LOCK_UN)
            lock_file.close()
    def test_worktrees_of_one_repository_share_the_simulator_lane(self):
        self.select()
        env={k: v for k, v in self.env.items() if not k.startswith('GIT_')}
        git=['git', '-c', 'user.name=fixture', '-c', 'user.email=fixture@example.invalid', '-C', str(self.root)]
        for args in (['init', '-q'], ['add', 'scripts'], ['commit', '-qm', 'fixture'], ['worktree', 'add', '-q', str(self.root / 'wt')]):
            subprocess.run(git + args, env=env, check=True, capture_output=True, timeout=60)
        command=lambda root: ['bash', str(root / 'scripts/lib/native-gate-simulator.sh'), 'run', str(root), UDID,
                              sys.executable, str(root / 'scripts/build-with-cache.py'), 'run', 'xcode', 'native-ios-unit-tests',
                              '--', 'xcodebuild', 'test-without-building']
        gate=self.root / 'release-first-test'
        first_err=self.root / 'first.stderr'
        second_err=self.root / 'second.stderr'
        with open(first_err, 'w') as err_handle:
            first=subprocess.Popen(command(self.root), env=dict(env, FAKE_TEST_GATE=str(gate)),
                                   stdout=subprocess.DEVNULL, stderr=err_handle, text=True)
        second=None
        try:
            # The first worktree must finish simulator setup before contention starts.
            deadline=time.monotonic()+60
            while 'test start' not in self.events.read_text():
                if first.poll() is not None or time.monotonic() >= deadline:
                    self.fail(f'first test never started (exit={first.returncode}): {first_err.read_text()}')
                time.sleep(.05)
            self.assertIsNone(first.poll(), first_err.read_text())
            with open(second_err, 'w') as err_handle:
                second=subprocess.Popen(command(self.root / 'wt'), env=env, stdout=subprocess.DEVNULL, stderr=err_handle, text=True)
            # The second worktree must queue on the shared lane while the first test is still held mid-run.
            self.wait_for(lambda: 'native.simulator.wait' in second_err.read_text() or second.poll() is not None, 'second lane wait', time.monotonic()+20)
            self.assertIn('native.simulator.wait', second_err.read_text())
            self.assertEqual([e for e in self.events.read_text().splitlines() if e.startswith('test ')], ['test start'])
            gate.touch()
            second.wait(timeout=60)
            self.assertEqual(second.returncode, 0, second_err.read_text())
            first.wait(timeout=60)
            self.assertEqual(first.returncode, 0, first_err.read_text())
            events=[e for e in self.events.read_text().splitlines() if e.startswith('test ')]
            self.assertEqual(events, ['test start', 'test end', 'test start', 'test end'])
            self.assertTrue(list((self.root / '.git/wilted-simulator-locks').glob('*.lock')))
            self.assertFalse((self.root / 'wt/.build/simulator-locks').exists())
        finally:
            gate.touch()
            if second is not None and second.poll() is None: second.terminate(); second.wait(timeout=60)
            if first.poll() is None: first.terminate(); first.communicate(timeout=60)

unittest.main(argv=['simulator-lane-tests'], verbosity=2)
PY
