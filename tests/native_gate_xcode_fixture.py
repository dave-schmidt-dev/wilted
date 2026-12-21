"""Owned fake Xcode/simctl setup shared by the existing lifecycle meta-suite."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

PROJECT_SPEC = (Path(__file__).resolve().parents[1] / "project.yml").read_text()
IOS_VERSION = re.search(r'^    iOS: "([0-9.]+)"$', PROJECT_SPEC, re.MULTILINE)[1]
RUNTIME = 'com.apple.CoreSimulator.SimRuntime.iOS-' + IOS_VERSION.replace('.', '-')
TYPE = 'com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro'
UDID = '11111111-1111-1111-1111-111111111111'
# Backstop for event-driven waits: far above the whole file's runtime under load, below the 1800 s phase0 leg budget.
SAFETY_SECONDS = 900


def shell_function(source, name):
    """Returns the exact bytes of top-level Bash function `name` in `source`, or None.

    The body ends at the first line that is only `}` outside a heredoc, so a heredoc line that starts
    with `}` (such as the closing brace of an embedded Python dict) never ends the function early.
    Here-strings (`<<<`) are not heredoc starts.
    """
    lines = source.splitlines(keepends=True)
    start = next((i for i, line in enumerate(lines) if line == name + '() {\n'), None)
    if start is None:
        return None
    terminator = None
    for end in range(start + 1, len(lines)):
        line = lines[end]
        if terminator is not None:
            if line.rstrip('\n') == terminator:
                terminator = None
            continue
        if line.rstrip('\n') == '}':
            return ''.join(lines[start:end + 1]).rstrip('\n')
        heredoc = re.search(r"(?<!<)<<-?\s*(['\"]?)(\w+)\1", line)
        if heredoc:
            terminator = heredoc.group(2)
    return None


def real_audio_eof_case_names(test_gate_source):
    """Extract the Producer leg's authoritative real-audio EOF expected set."""
    producer_leg = shell_function(test_gate_source, 'leg_wiltedproducer_tests')
    if producer_leg is None:
        raise ValueError('scripts/test-gate.sh must define leg_wiltedproducer_tests')
    validation = re.search(
        r"<<(['\"]?)PYREALAUDIO\1[^\n]*\n(?P<script>.*?)^PYREALAUDIO$",
        producer_leg,
        re.MULTILINE | re.DOTALL,
    )
    if validation is None:
        raise ValueError('Producer leg must contain the PYREALAUDIO validation script')
    expected = re.search(
        r"^expected\s*=\s*\{\s*\n(?P<entries>.*?)^[ \t]*\}",
        validation.group('script'),
        re.MULTILINE | re.DOTALL,
    )
    if expected is None:
        raise ValueError('PYREALAUDIO validation must define its expected case set')
    names = re.findall(r'^[ \t]*"(test\w+)"\s*,?[ \t]*$', expected.group('entries'), re.MULTILINE)
    if not names:
        raise ValueError('PYREALAUDIO expected case set must not be empty')
    return names


def real_audio_passing_log():
    """An XCTest log in which every real-audio EOF case the Producer leg requires passed."""
    source = (Path(__file__).resolve().parents[1] / 'scripts/test-gate.sh').read_text()
    names = real_audio_eof_case_names(source)
    return ''.join(f"Test Case '-[WiltedProducerTests.PlaybackControllerRealAudioEOFTests {name}]' passed (0.100 seconds).\n"
                   for name in names)


def project_metadata(project_yml):
    """Read the XcodeGen project name from the real spec."""
    source = project_yml.read_text()
    name = re.search(r"(?m)^name:\s*([^\s#]+)", source)
    if name is None:
        raise ValueError('project.yml must define name')
    return name.group(1).strip('"\'')

class XcodeFixture:
    """Copy canonical helpers and provision fake tools inside an owned temp root."""
    def setUp(self):
        pid = os.getpid()
        started = subprocess.check_output(['/bin/ps', '-o', 'lstart=', '-p', str(pid)], text=True).strip()
        self.temp = tempfile.TemporaryDirectory(prefix='wilted-xcode-meta-', dir=os.environ['TMPDIR'])
        self.addCleanup(self.temp.cleanup)
        owner = Path(self.temp.name).resolve()
        (owner / '.wilted-temp-owned').write_text(f'pid={pid}\nstarted={started}\npath={owner}\n')
        # Scheme tests modify their own markers. Keep the runner's proof outside their workspace.
        self.root = owner / 'case'
        self.root.mkdir()
        self.project_name = project_metadata(self.repository_root / 'project.yml')
        (self.root / 'project.yml').write_bytes((self.repository_root / 'project.yml').read_bytes())
        stubs = self.root / 'tests/lib'; stubs.mkdir(parents=True)
        shutil.copy(self.repository_root / 'tests/lib/gate-harness-stubs.sh', stubs / 'gate-harness-stubs.sh')
        scripts = self.root / 'scripts'; (scripts / 'lib').mkdir(parents=True)
        for path in ['run-bounded.py', 'build-with-cache.py', 'check-temp-leaks.py', 'lib/native-gate-simulator.sh', 'lib/simctl_gate_lib.sh', 'lib/native-gate-xcode.sh', 'lib/mac-test-parent.sh', 'lib/test-runner.sh', 'lib/canonical-path.sh', 'lib/canonical_path.py', 'select-ios-simulator.py']:
            shutil.copy(self.repository_root / 'scripts' / path, scripts / path)
        self.bin = self.root / 'bin'; self.bin.mkdir()
        self.state = self.root / 'devices.json'; self.events = self.root / 'events'
        self.state.write_text(json.dumps({'devices': {RUNTIME: []}}))
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ['PATH'],
                        TMPDIR=str(self.root), FAKE_STATE=str(self.state), FAKE_EVENTS=str(self.events),
                        APPLE_UI_TEST_LOCK=str(self.bin / 'ui-lock'), GATE_XCTEST_DEVICE_SET=str(self.root / 'no-clones'),
                        WILTED_BOUNDED_HEARTBEAT_SECONDS='.1', WILTED_TESTMANAGERD_PGREP=str(self.bin / 'testmanagerd-pgrep'),
                        WILTED_TESTMANAGERD_SAMPLE=str(self.bin / 'testmanagerd-sample'))
        (self.bin / 'ui-lock').write_text('#!/bin/bash\nwhile [[ "$1" != -- ]]; do shift; done\nshift\nexec "$@"\n')
        # Hermetic host daemon: no testmanagerd unless a case names one, so no test samples the real host.
        (self.bin / 'testmanagerd-pgrep').write_text('''#!/bin/bash
[[ -z "${FAKE_PGREP_ARGS:-}" ]] || printf '%s\\n' "$@" >"$FAKE_PGREP_ARGS"
[[ -n "${FAKE_TESTMANAGERD_PID:-}" ]] || exit 1
printf '%s\\n' "$FAKE_TESTMANAGERD_PID"
''')
        (self.bin / 'testmanagerd-sample').write_text('''#!/bin/bash
printf 'sample %s\\n' "$*" >>"$FAKE_EVENTS"
sleep "${FAKE_SAMPLE_DELAY:-0}"
[[ "${FAKE_SAMPLE_STATUS:-0}" == 0 ]] || exit "$FAKE_SAMPLE_STATUS"
cp "$FAKE_SAMPLE_REPORT" "$4"
''')
        (self.bin / 'xcrun').write_text('''#!/usr/bin/env python3
import json, os, subprocess, sys, time
from pathlib import Path
p=Path(os.environ['FAKE_STATE']); state=json.loads(p.read_text()); args=sys.argv[1:]
with open(os.environ['FAKE_EVENTS'],'a') as f: f.write(' '.join(args)+'\\n')
devices=next(iter(state['devices'].values()))
if args[:2]==['simctl','--set']:
 clone_path=Path(os.environ['FAKE_CLONE_STATE']); clones=json.loads(clone_path.read_text()); clone_devices=next(iter(clones['devices'].values()))
 if args[3]=='list': print(json.dumps(clones))
 elif args[3]=='shutdown':
  next(d for d in clone_devices if d['udid']==args[4])['state']='Shutdown'; clone_path.write_text(json.dumps(clones))
 elif args[3]=='delete':
  if os.environ.get('FAKE_CLONE_FAILURE'): raise SystemExit(23)
  clone_devices[:]=[d for d in clone_devices if d['udid']!=args[4]]; clone_path.write_text(json.dumps(clones))
 else: raise SystemExit(2)
 raise SystemExit(0)
if args[:3]==['simctl','list','runtimes']:
 print(Path(os.environ['FAKE_RUNTIMES']).read_text()); raise SystemExit(0)
if args[:3]==['simctl','list','devices']:
 if os.environ.get('FAKE_INVENTORY_HANG'):
  child=subprocess.Popen([sys.executable,'-c','import time; time.sleep(60)'])
  Path(os.environ['FAKE_INVENTORY_PIDS']).write_text(str(os.getpid())+' '+str(child.pid))
  time.sleep(60)
 print(json.dumps(state))
elif args[1]=='create':
 devices.append({'udid':'11111111-1111-1111-1111-111111111111','name':args[2],
 'deviceTypeIdentifier':args[3],'state':'Shutdown','isAvailable':True}); p.write_text(json.dumps(state)); print(devices[-1]['udid'])
elif args[1]=='boot':
 devices[0]['state']='Booted'; p.write_text(json.dumps(state))
 # Another lane booted it first: real simctl reports SimError 405 as exit 149.
 if os.environ.get('FAKE_BOOT_RACE'): raise SystemExit(149)
elif args[1]=='bootstatus': time.sleep(float(os.environ.get('FAKE_READY_DELAY','0')))
elif args[1]=='shutdown':
 time.sleep(float(os.environ.get('FAKE_SHUTDOWN_DELAY','0')))
 devices[0]['state']='Shutdown'; p.write_text(json.dumps(state))
else: raise SystemExit(2)
''')
        (self.bin / 'xcodebuild').write_text('''#!/usr/bin/env python3
import os, sys, time
from pathlib import Path
args=sys.argv[1:]; phase='build' if 'build-for-testing' in args else 'test'
if os.environ.get('FAKE_REQUIRE_FRAMEWORK'):
 import xml.etree.ElementTree as ET
 scheme=Path(args[args.index('-project')+1]) / 'xcshareddata/xcschemes/WiltedMac.xcscheme'
 values={x.get('key'):x.get('value') for x in ET.parse(scheme).getroot().findall('TestAction/EnvironmentVariables/EnvironmentVariable') if x.get('isEnabled')=='YES'}
 expected=str(Path(os.environ['FAKE_EXPECTED_FRAMEWORK']))
 if values.get('DYLD_FRAMEWORK_PATH')!=expected: raise SystemExit(41)
 if values.get('WILTED_TEST_TMPDIR')!=os.environ['FAKE_MANAGED_PARENT']: raise SystemExit(43)
 if not all(values.get(k) for k in ['WILTED_TEST_OWNER_PID','WILTED_TEST_OWNER_STARTED','WILTED_TEST_OWNER_PATH']): raise SystemExit(44)
if os.environ.get('FAKE_PRODUCT_MARKER'):
 marker=Path(os.environ['FAKE_PRODUCT_MARKER']); candidate=os.environ['FAKE_CANDIDATE']
 if phase=='build' or 'test' in args: marker.write_text(candidate)
 elif marker.read_text()!=candidate: raise SystemExit(42)
if 'test' in args:
 with open(os.environ['FAKE_EVENTS'],'a') as f:f.write('build start\\n')
 time.sleep(float(os.environ.get('FAKE_BUILD_DELAY','0')))
 with open(os.environ['FAKE_EVENTS'],'a') as f:f.write('build end\\n')
with open(os.environ['FAKE_EVENTS'],'a') as f: f.write(phase+' start\\n')
if phase=='test' and os.environ.get('FAKE_TEST_GATE'):
 gate=Path(os.environ['FAKE_TEST_GATE']); deadline=time.monotonic()+900
 while not gate.exists():
  if time.monotonic()>=deadline:
   print('fake xcodebuild: timed out waiting for FAKE_TEST_GATE:', gate, file=sys.stderr); raise SystemExit(97)
  time.sleep(0.05)
if phase=='test' and os.environ.get('FAKE_MANAGED_PARENT'):
 import json,subprocess
 parent=Path(os.environ['FAKE_MANAGED_PARENT']);root=parent / 'wilted-mac-test-from-host';root.mkdir()
 owner=dict(line.split('=',1) for line in (parent.parent / '.wilted-temp-owned').read_text().splitlines())
 st=root.stat();started=subprocess.check_output(['/bin/ps','-o','lstart=','-p',str(os.getpid())],text=True).strip()
 (root / '.wilted-managed-test-root').write_text(json.dumps(dict(path=str(root),device=st.st_dev,inode=st.st_ino,host_pid=os.getpid(),host_started=started,owner_path=str(parent.parent),owner_pid=int(owner['pid']),owner_started=owner['started'].strip())))
 with open(os.environ['FAKE_EVENTS'],'a') as f:f.write('root created\\n')
time.sleep(float(os.environ.get('FAKE_'+phase.upper()+'_DELAY','0')))
with open(os.environ['FAKE_EVENTS'],'a') as f: f.write(phase+' end\\n')
raise SystemExit(int(os.environ.get('FAKE_TEST_STATUS','0')) if phase=='test' else 0)
''')
        for p in self.bin.iterdir(): p.chmod(0o755)
        self.wedged_report = (self.repository_root / 'tests/fixtures/testmanagerd-wedged-sample.txt').read_text()
    def package_leg_harness(self):
        # Execute canonical function bytes under the same conditional-call Bash semantics as run_leg.
        source = (self.repository_root / 'scripts/test-gate.sh').read_text()
        functions = []
        for name in ['leg_wiltedkit_tests', 'leg_wiltedproducer_tests']:
            function = shell_function(source, name)
            self.assertIsNotNone(function, name); functions.append(function)
        for manifest in self.repository_root.glob('*/Package.swift'):
            (self.root / manifest.parent.name / 'Tests').mkdir(parents=True, exist_ok=True)
        authority = self.repository_root / 'contracts/fixtures'
        manifest, = self.repository_root.glob('*/Tests/*/Fixtures/FixtureManifest.json')
        for directory in [authority, manifest.parent]:
            shutil.copytree(directory, self.root / directory.relative_to(self.repository_root), dirs_exist_ok=True)
        (self.root / 'real-audio-pass.log').write_text(real_audio_passing_log())
        harness = self.root / 'package-leg.sh'
        harness.write_text("""#!/bin/bash
set -Eeuo pipefail
repo_root="$FAKE_REPO"; tmp_root="$FAKE_REPO"
fail() { echo "$1" >&2; exit 91; }
GATE_HARNESS_CACHE_PATH="$FAKE_REPO/cache"
GATE_HARNESS_BUILD_EVENTS_FILE="$FAKE_EVENTS"
GATE_HARNESS_BUILD_STATUS="$FAKE_BUILD_STATUS"
source "$repo_root/tests/lib/gate-harness-stubs.sh"
run_bounded_native_command() {
 [[ "$#" == 5 && "$1" == env && "$2" == WILTED_BOUNDED_ENTRY=1 && "$3" == bash &&
    "$4" == "$repo_root/tests/test-cloud-journey.sh" && "$5" == --preflight-only ]] ||
   fail "unexpected package prerequisite"
 echo preflight >>"$FAKE_EVENTS"
 return "${FAKE_PREFLIGHT_STATUS:-0}"
}
run_package_xctest_bundles() {
 echo cached >>"$FAKE_EVENTS"
 printf '%s\\n' 'testFixtureManifestPinsAllAuthoritativeCopies' 'testPublishDecodeFixture' >"$3"
 if [[ "$1" == WiltedKit ]]; then
  printf '%s\n' "Test Case '-[WiltedKitTests.CloudCatalogInteropTests testLinuxParakeetPublishesOneRevisionToPhoneAndMacWithVerifiedRanges]' passed (0.100 seconds)." >>"$3"
  printf '%s\n' 'cloud-journey.passed linuxReady=true journey=complete renderCount=1 duplicatePoll=true revisionCount=1 phoneMacRanges=verified handoff=exact-revision progress=published receipts=durable completion=tombstoned receiptReplay=verified phoneRelaunch=verified localStart=verified localTraffic=none phoneEnrolled=owner-signed consentedSnapshot=verified activated=true schedulerAfterActivation=true phoneDownload=deliberate offlinePause=7.25 phoneRelaunchVerified=true macAfterPhone=true returnResponseLost=true returnRecovered=true returnedLocal=true noWorkAfterReturn=true' >>"$3"
 fi
 cat "${FAKE_XCTEST_LOG:-$FAKE_REPO/real-audio-pass.log}" >>"$3"
 return "$FAKE_XCTEST_STATUS"
}
""" + '\n'.join(functions) + '\nresult=0; if "$1"; then result=0; else result=$?; fi; exit "$result"\n')
        return harness

    def assert_package_leg(self, harness, name, *, preflight=0, build=0, cached=0):
        """Check the first failing exit and the exact build steps reached before it."""
        self.events.write_text('')
        env = dict(self.env, FAKE_REPO=str(self.root), FAKE_PREFLIGHT_STATUS=str(preflight),
                   FAKE_BUILD_STATUS=str(build), FAKE_XCTEST_STATUS=str(cached))
        result = self.invoke('bash', str(harness), name, env=env)
        expected = ['preflight'] if name == 'leg_wiltedkit_tests' else []
        if not preflight:
            expected.append('build')
            if not build:
                expected.append('cached')
        events = self.events.read_text().splitlines()
        self.assertEqual(result.returncode, preflight or build or cached, result.stderr + repr(events))
        self.assertEqual(events, expected, 'no build or cached tests may follow a failed step')

    def wait_for(self, predicate, what, deadline):
        """Poll until an observed event holds; fail at the safety deadline instead of falling through."""
        while not predicate():
            if time.monotonic() >= deadline: self.fail('timed out waiting for ' + what)
            time.sleep(.05)
    def invoke(self, *args, env=None, timeout=60):
        return subprocess.run(args, env=env or self.env, text=True, capture_output=True, timeout=timeout)
    def select(self):
        result = self.invoke('bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'select', str(self.root), RUNTIME, TYPE)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()
    def write_ios_leg_script(self):
        project = self.root / 'generated' / (self.project_name + '.xcodeproj')
        schemes = project / 'xcshareddata/xcschemes'
        schemes.mkdir(parents=True, exist_ok=True)
        (schemes / 'WiltediOS.xcscheme').write_text('<Scheme><TestAction /></Scheme>')
        script = self.root / 'leg.sh'
        script.write_text('''#!/bin/bash
set -Eeuo pipefail
repo_root="$1"; tmp_root="$repo_root"; native_project="$repo_root/generated/__PROJECT_NAME__.xcodeproj"
build_with_cache="$repo_root/scripts/build-with-cache.py"
xcode_test_timeout_seconds="${2:-3}"; WILTED_TEMP_LEG_WORK="$repo_root"; integration_root="$repo_root"
source "$repo_root/scripts/lib/test-runner.sh"
source "$repo_root/scripts/lib/mac-test-parent.sh"
source "$repo_root/scripts/lib/native-gate-simulator.sh"
source "$repo_root/scripts/lib/native-gate-xcode.sh"
source "$repo_root/tests/lib/gate-harness-stubs.sh"
status() { printf '%s\\n' "$1" >&2; }
GATE_HARNESS_PROJECT_PATH="$native_project"
GATE_HARNESS_BUILD_TIMEOUT_SECONDS="${3:-10}"
xcode_test_leg ios-unit-tests "$repo_root" WiltediOS "platform=iOS Simulator,id=11111111-1111-1111-1111-111111111111" WiltediOSTests
'''.replace('__PROJECT_NAME__', self.project_name))
        return script
    def session(self, env=None, key="native-ios-unit-tests"):
        return self.invoke('bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'run', str(self.root), UDID,
                           sys.executable, str(self.root / 'scripts/build-with-cache.py'), 'run', 'xcode', key,
                           '--', 'xcodebuild', 'test-without-building', env=env)
    def managed_mac_leg(self, delay='0', status='0', extra_env=None, budget='2'):
        parent=self.root / 'work';parent.mkdir(exist_ok=True)
        project=self.root / 'generated' / (self.project_name + '.xcodeproj')
        (project / 'xcshareddata/xcschemes').mkdir(parents=True,exist_ok=True)
        (project / 'xcshareddata/xcschemes/WiltedMac.xcscheme').write_text('<Scheme><TestAction /></Scheme>')
        script=self.root / 'mac-leg.sh'
        script.write_text('''#!/bin/bash
set -Eeuo pipefail
repo_root="$1";tmp_root="$1";WILTED_TEMP_LEG_WORK="$1/work";build_with_cache="$1/scripts/build-with-cache.py"
native_project="$repo_root/generated/{project_name}.xcodeproj"
source "$1/scripts/lib/test-runner.sh"
source "$1/scripts/lib/simctl_gate_lib.sh"
source "$1/scripts/lib/mac-test-parent.sh"
source "$1/tests/lib/gate-harness-stubs.sh"
source "$1/scripts/lib/native-gate-xcode.sh"
printf 'pid=%s\\nstarted=%s\\npath=%s\\n' "$$" "$(ps -o lstart= -p "$$")" "$1" >"$1/.wilted-temp-owned"
trap '[[ ! -e "$repo_root/work/wilted-mac-test-from-host" ]] || exit 125; echo audit >>"$FAKE_EVENTS"; exit 143' TERM
GATE_HARNESS_PROJECT_PATH="$native_project"
xcode_test_timeout_seconds="${2:-2}"
result=0
xcode_test_leg macos-unit-tests "$repo_root" WiltedMac platform=macOS WiltedMacTests || result=$?
[[ ! -e "$1/work/wilted-mac-test-from-host" ]] || exit 125
echo audit >>"$FAKE_EVENTS"
exit "$result"
'''.replace('{project_name}', self.project_name))
        return subprocess.Popen(['bash',str(script),str(self.root),budget],env=dict(self.env,FAKE_MANAGED_PARENT=str(parent),FAKE_TEST_DELAY=delay,FAKE_TEST_STATUS=status,**(extra_env or {})),text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)

    def run_testmanagerd_leg(self, pid='66575', report='', **extra):
        """Run the Mac unit leg against a fake host testmanagerd; the preflight leaves no scratch behind."""
        report_path = self.root / 'testmanagerd-report.txt'; report_path.write_text(report)
        process = self.managed_mac_leg(extra_env=dict(FAKE_TESTMANAGERD_PID=pid, FAKE_SAMPLE_REPORT=str(report_path), **extra))
        out, err = process.communicate(timeout=60)
        self.assertEqual(list(self.root.glob('testmanagerd-sample.*')), [], err)
        return process.returncode, err, self.events.read_text().splitlines() if self.events.exists() else []


def run_in_parallel(case_class, workers):
    """Run each case in its own worker thread; every case owns its temp root, fake tools and process patterns."""
    import concurrent.futures, io, threading, unittest
    cases = list(unittest.defaultTestLoader.loadTestsFromTestCase(case_class))
    lock = threading.Lock()
    def one(case):
        stream = io.StringIO()
        result = unittest.TextTestRunner(stream=stream, verbosity=2).run(case)
        with lock:
            sys.stderr.write(stream.getvalue().split('\nRan ')[0].strip() + '\n'); sys.stderr.flush()
        return result.wasSuccessful()
    started = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        outcomes = list(pool.map(one, cases))
    sys.stderr.write('\nRan %d tests in %.1fs with %d workers\n%s\n' % (
        len(cases), time.monotonic() - started, workers, 'OK' if all(outcomes) else 'FAILED'))
    return all(outcomes)
