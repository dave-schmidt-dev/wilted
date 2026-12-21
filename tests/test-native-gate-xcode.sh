#!/usr/bin/env bash
set -Eeuo pipefail
if [[ "${WILTED_BOUNDED_ENTRY:-0}" != "1" ]]; then
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  source "$repo_root/scripts/lib/test-runner.sh"
  wilted_reexec_bounded "${BASH_SOURCE[0]}" "$@"
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 -B - "$repo_root" <<'PY'
import importlib.util
import json
import re
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time
import unittest
ROOT = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location('native_gate_xcode_fixture', ROOT / 'tests/native_gate_xcode_fixture.py')
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
RUNTIME, TYPE, UDID = fixture.RUNTIME, fixture.TYPE, fixture.UDID

DEVICE_NAME = "wilted-persistent-" + RUNTIME.rsplit(".", 1)[1]
class XcodeLifecycleTests(fixture.XcodeFixture, unittest.TestCase):
    repository_root = ROOT
    def managed_root(self, host=None):
        parent=self.root / 'managed-work'; parent.mkdir(exist_ok=True)
        owner_started=subprocess.check_output(['/bin/ps','-o','lstart=','-p',str(os.getpid())],text=True).strip()
        (self.root / '.wilted-temp-owned').write_text(f'pid={os.getpid()}\nstarted={owner_started}\npath={self.root}\n')
        host=host or subprocess.Popen(['/bin/sleep','60'])
        started=subprocess.check_output(['/bin/ps','-o','lstart=','-p',str(host.pid)],text=True).strip()
        root=parent / 'wilted-mac-test-receipt'; root.mkdir()
        st=root.stat(); receipt=dict(path=str(root),device=st.st_dev,inode=st.st_ino,
            host_pid=host.pid,host_started=started,owner_path=str(self.root),owner_pid=os.getpid(),owner_started=owner_started)
        (root / '.wilted-managed-test-root').write_text(json.dumps(receipt))
        return root,host,receipt

    def cleanup_managed(self, root):
        return self.invoke('bash','-c','source "$1/scripts/lib/mac-test-parent.sh"; wilted_mac_test_cleanup_roots "$2"',
                           '_',str(self.root),str(root.parent))

    def ios_admission_leg(self, label, require_products=False, require_sdk_products=False):
        project = self.root / 'generated' / (self.project_name + '.xcodeproj')
        schemes = project / 'xcshareddata/xcschemes'; schemes.mkdir(parents=True, exist_ok=True)
        scheme = schemes / 'WiltediOS.xcscheme'
        if not scheme.exists():
            inherited = ''.join(f'<EnvironmentVariable key="{key}" value="stale" isEnabled="YES" />' for key in ['WILTED_TEST_TMPDIR', 'WILTED_TEST_OWNER_PID', 'WILTED_TEST_OWNER_STARTED', 'WILTED_TEST_OWNER_PATH'])
            scheme.write_text(f'<Scheme><LaunchAction><EnvironmentVariables>{inherited}</EnvironmentVariables></LaunchAction><TestAction shouldUseLaunchSchemeArgsEnv="YES"><EnvironmentVariables>{inherited}</EnvironmentVariables></TestAction></Scheme>')
            self.original_ios_scheme = scheme.read_bytes()
        capture = self.root / (label + '.json')
        (self.bin / 'xcodebuild').write_text('''#!/usr/bin/env python3
import json,os,sys,subprocess
from pathlib import Path
import xml.etree.ElementTree as ET
args=sys.argv[1:]
with open(os.environ['FAKE_CAPTURE']+'.calls','a') as calls:calls.write(json.dumps(args)+'\\n')
project=Path(args[args.index('-project')+1]);root=ET.parse(project/'xcshareddata/xcschemes/WiltediOS.xcscheme').getroot()
record={'args':args,'project':str(project),'environment':[dict(x.attrib) for x in root.findall('.//EnvironmentVariable')]}
products=[arg.split('=',1)[1] for arg in args if arg.startswith('CONFIGURATION_BUILD_DIR=')]
def expanded(platform):return Path(products[0].replace('$(CONFIGURATION)','Debug').replace('$(EFFECTIVE_PLATFORM_NAME)',platform))
if os.environ.get('FAKE_REQUIRE_OWNED_PRODUCTS'):
 expected=os.environ['FAKE_EXPECTED_PRODUCTS']
 if products != [expected+'/$(CONFIGURATION)$(EFFECTIVE_PLATFORM_NAME)']:
  print('owned-product-admission: missing or incorrect CONFIGURATION_BUILD_DIR',file=sys.stderr);raise SystemExit(69)
 actual=expanded('-iphonesimulator');actual.mkdir(parents=True,exist_ok=True)
 sentinel=actual/'WiltediOS.app'/'Frameworks'/'actual-command-product';sentinel.parent.mkdir(parents=True,exist_ok=True)
 sentinel.write_text('built by this xcodebuild invocation')
 if sentinel.read_text()!='built by this xcodebuild invocation':raise SystemExit(70)
 record['productSentinel']=str(sentinel)

if os.environ.get('FAKE_REQUIRE_SDK_PRODUCTS'):
 if len(products)!=1:raise SystemExit(71)
 phone=expanded('-iphonesimulator');watch=expanded('-watchsimulator')
 (phone/'WiltediOS.app').mkdir(parents=True,exist_ok=True)
 watch_app=watch/'WiltedWatch.app';watch_app.mkdir(parents=True,exist_ok=True)
 (watch_app/'compiled-watch').write_text('built watch SDK product')
 embed=subprocess.run(['/bin/bash','-c',os.environ['FAKE_WATCH_EMBED_SCRIPT']],env=dict(os.environ,
  CONFIGURATION='Debug',PLATFORM_NAME='iphonesimulator',BUILT_PRODUCTS_DIR=str(phone),
  TARGET_BUILD_DIR=str(phone),CONTENTS_FOLDER_PATH='WiltediOS.app'),capture_output=True,text=True)
 if embed.returncode:
  print(embed.stdout+embed.stderr,file=sys.stderr);raise SystemExit(embed.returncode)
 record['phoneProducts']=str(phone);record['watchProducts']=str(watch)
 record['embeddedWatch']=str(phone/'WiltediOS.app/Watch/WiltedWatch.app/compiled-watch')

Path(os.environ['FAKE_CAPTURE']).write_text(json.dumps(record))
''')
        script = self.root / 'ios-admission.sh'
        script.write_text('''#!/bin/bash
set -Eeuo pipefail
repo_root="$1";tmp_root="$1";WILTED_TEMP_LEG_WORK="$1/legs/$2/work";mkdir -p "$WILTED_TEMP_LEG_WORK";build_with_cache="$1/scripts/build-with-cache.py";xcode_test_timeout_seconds=10
source "$1/scripts/lib/test-runner.sh"
source "$1/scripts/lib/mac-test-parent.sh"
source "$1/scripts/lib/native-gate-simulator.sh"
source "$1/tests/lib/gate-harness-stubs.sh"
source "$1/scripts/lib/native-gate-xcode.sh"
GATE_HARNESS_PROJECT_PATH="$repo_root/generated/{project_name}.xcodeproj"
GATE_HARNESS_BUILD_TIMEOUT_SECONDS=10
xcode_test_leg "$2" "$repo_root" WiltediOS "platform=iOS Simulator,id=11111111-1111-1111-1111-111111111111" "$3"
'''.replace('{project_name}', self.project_name))
        source = (ROOT / 'project.yml').read_text()
        embed_block = source.split('      - name: Embed the Watch app (not in Release)\n', 1)[1].split('    settings:', 1)[0]
        embed = '\n'.join(line[10:] for line in embed_block.split('        script: |\n', 1)[1].splitlines())
        target = 'WiltediOSTests' if label == 'ios-unit-tests' else 'WiltediOSUITests/WiltediOSPixelSnapshotTests'
        result = self.invoke('bash', str(script), str(self.root), label, target, env=dict(self.env, FAKE_CAPTURE=str(capture),
            FAKE_REQUIRE_OWNED_PRODUCTS='1' if require_products else '',
            FAKE_REQUIRE_SDK_PRODUCTS='1' if require_sdk_products else '', FAKE_WATCH_EMBED_SCRIPT=embed,
            FAKE_EXPECTED_PRODUCTS=str(self.root / 'legs' / label / 'products')))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(scheme.read_bytes(), self.original_ios_scheme, 'unit project configuration must not mutate shared pixel scheme')
        return json.loads(capture.read_text())

    def test_ios_unit_has_owned_signed_embedded_framework_admission(self):
        self.select()
        record = self.ios_admission_leg('ios-unit-tests')
        self.assertEqual(record['project'], str(self.root / 'ios-unit-tests-project' / (self.project_name + '.xcodeproj')))
        self.assertIn('CODE_SIGNING_ALLOWED=YES', record['args'])
        self.assertIn('CODE_SIGN_IDENTITY=-', record['args'])
        expected = str(self.root / 'legs/ios-unit-tests/products/Debug-iphonesimulator/WiltediOS.app/Frameworks')
        self.assertEqual(record['environment'], [dict(key='DYLD_FRAMEWORK_PATH', value=expected, isEnabled='YES')])
        self.assertIn('-only-testing:WiltediOSTests', record['args'])

    def test_ios_pixel_keeps_original_project_and_default_signing_after_unit(self):
        self.select()
        self.ios_admission_leg('ios-unit-tests')
        record = self.ios_admission_leg('ios-pixel-snapshot-tests')
        self.assertEqual(record['project'], str(self.root / 'generated' / (self.project_name + '.xcodeproj')))
        self.assertFalse(any(arg.startswith('CODE_SIGN') for arg in record['args']))
        self.assertFalse(any(item['key'].startswith('DYLD_') for item in record['environment']))
        self.assertIn('-only-testing:WiltediOSUITests/WiltediOSPixelSnapshotTests', record['args'])

    def test_ios_actual_command_products_are_owned_and_cache_remains_reused(self):
        self.select()
        for label in ['ios-unit-tests', 'ios-pixel-snapshot-tests']:
            with self.subTest(label=label):
                record = self.ios_admission_leg(label, require_products=True)
                products = self.root / 'legs' / label / 'products'
                self.assertEqual([arg for arg in record['args'] if arg.startswith('CONFIGURATION_BUILD_DIR=')],
                                 ['CONFIGURATION_BUILD_DIR=' + str(products) + '/$(CONFIGURATION)$(EFFECTIVE_PLATFORM_NAME)'])
                args = record['args']
                self.assertEqual(args[args.index('-derivedDataPath') + 1], str(self.root / '.build/xcode' / ('native-' + label)))
                sentinel = Path(record['productSentinel'])
                self.assertTrue(sentinel.is_relative_to(products))
                self.assertEqual(sentinel, products / 'Debug-iphonesimulator/WiltediOS.app/Frameworks/actual-command-product')
                self.assertEqual(sentinel.read_text(), 'built by this xcodebuild invocation')
                self.assertEqual(list((self.root / 'legs' / label / 'work').iterdir()), [])
                self.assertEqual(args[args.index('-collect-test-diagnostics') + 1], 'never')
                self.assertIn('test-without-building', args)
                calls = [json.loads(line) for line in (self.root / (label + '.json.calls')).read_text().splitlines()]
                self.assertEqual(len(calls), 2)
                self.assertIn('build-for-testing', calls[0])
                self.assertIn('test-without-building', calls[1])
                for option in ['CONFIGURATION_BUILD_DIR=', '-only-testing:']:
                    self.assertEqual([arg for arg in calls[0] if arg.startswith(option)],
                                     [arg for arg in calls[1] if arg.startswith(option)])
                for option in ['-project', '-destination']:
                    self.assertEqual(calls[0][calls[0].index(option) + 1], calls[1][calls[1].index(option) + 1])

    def test_phone_and_watch_same_configuration_keep_distinct_sdk_products_and_embed(self):
        self.select()
        record = self.ios_admission_leg('ios-pixel-snapshot-tests', require_sdk_products=True)
        base = self.root / 'legs/ios-pixel-snapshot-tests/products'
        self.assertEqual(Path(record['phoneProducts']), base / 'Debug-iphonesimulator')
        self.assertEqual(Path(record['watchProducts']), base / 'Debug-watchsimulator')
        self.assertNotEqual(record['phoneProducts'], record['watchProducts'])
        self.assertEqual(Path(record['embeddedWatch']).read_text(), 'built watch SDK product')
        self.assertEqual(list((self.root / 'legs/ios-pixel-snapshot-tests/work').iterdir()), [])

    def test_package_preflight_failure_prevents_build_and_cached_tests(self):
        self.assert_package_leg(self.package_leg_harness(), 'leg_wiltedkit_tests', preflight=19)

    def test_package_build_failure_never_executes_available_cached_tests(self):
        harness = self.package_leg_harness()
        for name in ['leg_wiltedkit_tests', 'leg_wiltedproducer_tests']:
            for build_status in [65, 17, 124]:
                with self.subTest(package=name, build_status=build_status):
                    self.assert_package_leg(harness, name, build=build_status)

    def test_package_successful_build_preserves_cached_test_status(self):
        harness = self.package_leg_harness()
        for name in ['leg_wiltedkit_tests', 'leg_wiltedproducer_tests']:
            for test_status in [0, 23]:
                with self.subTest(package=name, test_status=test_status):
                    self.assert_package_leg(harness, name, cached=test_status)
        missing = self.invoke('bash', str(harness), 'leg_wiltedproducer_tests', env=dict(self.env, FAKE_REPO=str(self.root), FAKE_BUILD_STATUS='0', FAKE_XCTEST_STATUS='0', FAKE_XCTEST_LOG='/dev/null'))
        self.assertEqual((missing.returncode, 'missing real-audio EOF cases' in missing.stderr), (1, True), missing.stderr)

    def test_shell_function_ignores_here_strings_and_preserves_heredoc_bodies(self):
        samples = [
            "example() {\n  cat <<<EOF\n}\n",
            "example() {\n  cat <<<payload <<'BODY'\n}\nBODY\n}\n",
            "example() {\n  cat <<'BODY'\n}\nBODY\n}\n",
        ]
        for source in samples:
            with self.subTest(source=source):
                expected = source.rstrip('\n')
                self.assertEqual(fixture.shell_function(source, 'example'), expected)

    def test_fake_real_audio_log_uses_only_gate_expected_eof_cases(self):
        expected = [
            'testNaturalEOFCompletesOnceAdvancesAndStopsAtQueueEnd',
            'testHeadlineAtEndCompletesOnceWithoutReplaying',
            'testMidEpisodeHeadlineGivesNoCompletionBeforeEOF',
            'testPauseBetweenEOFAndCompletionTaskRecordsCompletionAndHoldsAdvance',
            'testNewerPlayCommandGivesNoStaleAdvance',
            'testInquiryRealRestartStopsSpeechAndCompletesRestartedRun',
            'testRealEOFWhileHeadlineSpeaksCompletesAfterTheBatch',
        ]
        source = (ROOT / 'scripts/test-gate.sh').read_text()
        source += '\nother_leg() {\n    "testUnrelatedIndentedTestName",\n}\n'
        self.assertEqual(fixture.real_audio_eof_case_names(source), expected)
        log = fixture.real_audio_passing_log()
        logged = re.findall(r"PlaybackControllerRealAudioEOFTests (test\w+)\]' passed", log)
        self.assertEqual(logged, expected)

    def test_cleanup_selftest_preserves_a_live_checkout_shaped_host(self):
        protected=self.root / '.build/xcode/native-macos-unit-tests/Wilted.app/Contents/MacOS/Wilted'
        host=subprocess.Popen(['/bin/bash','-c','exec -a "$1" /bin/sleep 30','_',str(protected)])
        scratch=self.root / 'cleanup-proof';scratch.mkdir()
        try:
            result=self.invoke('bash','-c','source "$1/scripts/lib/mac-test-parent.sh"; wilted_mac_test_host_cleanup_selftest "$2" "$1"',
                               '_',str(self.root),str(scratch))
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)
            self.assertIn('foreign-peer-preserved=1',result.stdout)
            self.assertIsNone(host.poll(),'cleanup selftest must never target an actual checkout host')
        finally:
            if host.poll() is None:host.terminate()
            host.wait()

    def test_scheme_delivers_validated_owner_bundle_and_strips_inheritance(self):
        import xml.etree.ElementTree as ET
        parent=self.root / 'scheme-parent';parent.mkdir()
        start=subprocess.check_output(['/bin/ps','-o','lstart=','-p',str(os.getpid())],text=True).strip()
        marker=self.root / '.wilted-temp-owned'
        marker.write_text(f'pid={os.getpid()}\nstarted={start}\npath={self.root}\n')
        keys=['WILTED_TEST_TMPDIR','WILTED_TEST_OWNER_PID','WILTED_TEST_OWNER_STARTED','WILTED_TEST_OWNER_PATH']
        scheme=self.root / 'scheme.xcscheme'
        inherited=''.join(f'<EnvironmentVariable key="{key}" value="stale" isEnabled="YES" />' for key in keys)
        scheme.write_text(f'<Scheme><LaunchAction><EnvironmentVariables>{inherited}</EnvironmentVariables></LaunchAction><TestAction shouldUseLaunchSchemeArgsEnv="YES"><EnvironmentVariables>{inherited}</EnvironmentVariables></TestAction></Scheme>')
        command='source "$1/scripts/lib/mac-test-parent.sh"; wilted_mac_test_scheme_configure "$2" "$3" "${{@:4}}"'.replace('${{@:4}}','${@:4}')
        def configure(*args):
            return self.invoke('bash','-c',command,'_',str(self.root),str(scheme),str(parent),*args)
        result=configure('WILTED_TEST_TMPDIR='+str(parent));self.assertEqual(result.returncode,0,result.stderr)
        tree=ET.parse(scheme).getroot()
        delivered={x.get('key'):x.get('value') for x in tree.find('TestAction/EnvironmentVariables')}
        self.assertEqual({key:delivered[key] for key in keys},dict(WILTED_TEST_TMPDIR=str(parent),WILTED_TEST_OWNER_PID=str(os.getpid()),WILTED_TEST_OWNER_STARTED=start,WILTED_TEST_OWNER_PATH=str(self.root)))
        self.assertFalse(any(x.get('key') in keys for x in tree.findall('LaunchAction/EnvironmentVariables/EnvironmentVariable')))
        result=configure();self.assertEqual(result.returncode,0,result.stderr)
        self.assertFalse(any(x.get('key') in keys for x in ET.parse(scheme).getroot().findall('.//EnvironmentVariable')))
        marker.unlink()
        result=configure('WILTED_TEST_TMPDIR='+str(parent));self.assertEqual(result.returncode,0,result.stderr)
        delivered={x.get('key'):x.get('value') for x in ET.parse(scheme).getroot().find('TestAction/EnvironmentVariables')}
        expected = dict(WILTED_TEST_TMPDIR=str(parent))
        enclosing = next((p for p in self.root.parents if (p / '.wilted-temp-owned').exists()), None)
        if enclosing is not None:
            owner = dict(line.split('=', 1) for line in (enclosing / '.wilted-temp-owned').read_text().splitlines())
            expected.update(WILTED_TEST_OWNER_PID=owner['pid'].strip(),
                            WILTED_TEST_OWNER_STARTED=owner['started'].strip(),
                            WILTED_TEST_OWNER_PATH=owner['path'].strip())
        self.assertEqual(delivered, expected)

    def test_nested_scheme_prefers_nearest_owner_and_rejects_stale_fallback(self):
        import xml.etree.ElementTree as ET
        outer = self.root / 'enclosing-owner'; inner = outer / 'nearest-owner'
        parent = inner / 'scheme-parent'; parent.mkdir(parents=True)
        started = subprocess.check_output(['/bin/ps', '-o', 'lstart=', '-p', str(os.getpid())], text=True).strip()
        for owner in [outer, inner]:
            (owner / '.wilted-temp-owned').write_text(f'pid={os.getpid()}\nstarted={started}\npath={owner}\n')
        scheme = self.root / 'nested.xcscheme'; scheme.write_text('<Scheme><TestAction /></Scheme>')
        def configure():
            return self.invoke('bash', '-c', 'source "$1/scripts/lib/mac-test-parent.sh"; wilted_mac_test_scheme_configure "$2" "$3" "WILTED_TEST_TMPDIR=$3"', '_', str(self.root), str(scheme), str(parent))
        def assert_owner(owner):
            result = configure(); self.assertEqual(result.returncode, 0, result.stderr)
            delivered = {x.get('key'): x.get('value') for x in ET.parse(scheme).getroot().find('TestAction/EnvironmentVariables')}
            self.assertEqual(delivered, dict(WILTED_TEST_TMPDIR=str(parent), WILTED_TEST_OWNER_PID=str(os.getpid()), WILTED_TEST_OWNER_STARTED=started, WILTED_TEST_OWNER_PATH=str(owner)))
        assert_owner(inner)
        (inner / '.wilted-temp-owned').unlink()
        assert_owner(outer)
        before = scheme.read_bytes()
        (outer / '.wilted-temp-owned').write_text(f'pid={os.getpid()}\nstarted=stale\npath={outer}\n')
        refused = configure(); self.assertNotEqual(refused.returncode, 0)
        self.assertIn('stale controlling owner', refused.stderr)
        self.assertEqual(scheme.read_bytes(), before)

    def test_scheme_refuses_foreign_stale_malformed_and_dangling_owner(self):
        parent=self.root / 'scheme-parent';parent.mkdir()
        scheme=self.root / 'scheme.xcscheme';scheme.write_text('<Scheme><TestAction /></Scheme>')
        marker=self.root / '.wilted-temp-owned'
        foreign=subprocess.Popen(['/bin/sleep','30'])
        try:
            for kind in ['foreign','stale','malformed','dangling','path']:
                with self.subTest(kind=kind):
                    if marker.exists() or marker.is_symlink():marker.unlink()
                    pid=foreign.pid if kind=='foreign' else os.getpid()
                    start=subprocess.check_output(['/bin/ps','-o','lstart=','-p',str(pid)],text=True).strip()
                    if kind=='dangling':marker.symlink_to(self.root / 'missing-owner')
                    elif kind=='malformed':marker.write_text('pid=1\npid=2\n')
                    else:marker.write_text(f"pid={pid}\nstarted={'stale' if kind=='stale' else start}\npath={self.root / 'foreign' if kind=='path' else self.root}\n")
                    before=scheme.read_bytes()
                    result=self.invoke('bash','-c','source "$1/scripts/lib/mac-test-parent.sh"; wilted_mac_test_scheme_configure "$2" "$3" "WILTED_TEST_TMPDIR=$3"','_',str(self.root),str(scheme),str(parent))
                    self.assertNotEqual(result.returncode,0,result.stderr);self.assertEqual(scheme.read_bytes(),before)
        finally:foreign.terminate();foreign.wait()

    def test_managed_root_cleanup_waits_for_success_or_failure_host_terminal(self):
        for status in [0,17]:
            with self.subTest(status=status):
                host=subprocess.Popen([sys.executable,'-c',f'import time; time.sleep(.2); raise SystemExit({status})'])
                root,host,_=self.managed_root(host); self.assertEqual(host.wait(),status)
                result=self.cleanup_managed(root)
                self.assertEqual(result.returncode,0,result.stderr); self.assertFalse(root.exists())

    def test_managed_root_refuses_live_owner_host(self):
        root,host,_=self.managed_root()
        try:
            result=self.cleanup_managed(root)
            self.assertNotEqual(result.returncode,0); self.assertTrue(root.exists())
        finally: host.terminate(); host.wait()

    def test_managed_root_refuses_symlink_replacement_malformed_and_foreign_owner(self):
        for kind in ['symlink','root-symlink','replacement','malformed','foreign']:
            with self.subTest(kind=kind):
                root,host,receipt=self.managed_root(); host.terminate();host.wait()
                marker=root / '.wilted-managed-test-root'
                if kind=='symlink':
                    target=self.root / 'foreign-receipt'; target.write_text(marker.read_text()); marker.unlink(); marker.symlink_to(target)
                elif kind in ['root-symlink','replacement']:
                    held=self.root / ('held-'+kind);root.rename(held)
                    if kind=='root-symlink':root.symlink_to(held)
                    else:root.mkdir();(root / marker.name).write_text(json.dumps(receipt))
                elif kind=='malformed': marker.write_text('{}')
                else:
                    foreign=subprocess.Popen(['/bin/sleep','60']);receipt['owner_pid']=foreign.pid
                    receipt['owner_started']=subprocess.check_output(['/bin/ps','-o','lstart=','-p',str(foreign.pid)],text=True).strip()
                    (self.root / '.wilted-temp-owned').write_text(f"pid={foreign.pid}\nstarted={receipt['owner_started']}\npath={self.root}\n")
                    marker.write_text(json.dumps(receipt))
                try:
                    result=self.cleanup_managed(root);self.assertNotEqual(result.returncode,0);self.assertTrue(root.exists())
                finally:
                    if kind=='foreign': foreign.terminate();foreign.wait()
                    if root.is_symlink(): root.unlink()
                    elif root.exists(): shutil.rmtree(root)

    def test_managed_cleanup_preserves_unknown_files_for_the_audit(self):
        root,host,_=self.managed_root();host.terminate();host.wait()
        checker=self.root / 'scripts/check-temp-leaks.py'
        before=self.root / 'audit-before.json';after=self.root / 'audit-after.json'
        snapshot=self.invoke(sys.executable,str(checker),'snapshot',str(root.parent),str(before))
        self.assertEqual(snapshot.returncode,0,snapshot.stderr)
        unknown=root.parent / 'wilted-unrelated-leak';unknown.write_text('unknown')
        result=self.cleanup_managed(root)
        self.assertEqual(result.returncode,0,result.stderr);self.assertFalse(root.exists());self.assertTrue(unknown.exists())
        snapshot=self.invoke(sys.executable,str(checker),'snapshot',str(root.parent),str(after))
        self.assertEqual(snapshot.returncode,0,snapshot.stderr)
        audit=self.invoke(sys.executable,str(checker),'compare',str(before),str(after),'--label','managed-unknown')
        self.assertEqual(audit.returncode,1,audit.stdout+audit.stderr)
        self.assertIn('wilted-unrelated-leak',audit.stdout+audit.stderr)

    def test_managed_root_cleanup_probes_shared_host_pid_once(self):
        r0,host,rc=self.managed_root(); host.terminate(); host.wait(); roots=[r0]
        for i in range(5):
            r=r0.parent/f'wilted-mac-test-{i}'; r.mkdir(); st=r.stat(); roots.append(r)
            (r/'.wilted-managed-test-root').write_text(json.dumps({**rc,'path':str(r),'device':st.st_dev,'inode':st.st_ino}))
        shim=self.root/'py-shim'; shim.mkdir(); log=self.root/'ps.log'
        (shim/'sitecustomize.py').write_text("import os,subprocess\n_r=subprocess.run\ndef _w(*a,**k):\n c=a[0] if a else k.get('args',())\n if list(c[:3])==['/bin/ps','-o','stat=']:\n  with open(os.environ['PS_LOG'],'a') as f: f.write(str(c[-1])+'\\n')\n return _r(*a,**k)\nsubprocess.run=_w\n")
        res=self.invoke('bash','-c','source "$1/scripts/lib/mac-test-parent.sh"; wilted_mac_test_cleanup_roots "$2"','_',str(self.root),str(r0.parent),env=dict(self.env,PYTHONPATH=str(shim),PS_LOG=str(log)))
        self.assertEqual(res.returncode,0,res.stderr); self.assertEqual(log.read_text().splitlines(),[str(host.pid)])
        for r in roots: self.assertFalse(r.exists())
    def test_managed_root_cleanup_refuses_all_when_one_root_has_open_file(self):
        r0,host,rc=self.managed_root(); host.terminate(); host.wait()
        r1=r0.parent/'wilted-mac-test-other'; r1.mkdir(); st=r1.stat()
        (r1/'.wilted-managed-test-root').write_text(json.dumps({**rc,'path':str(r1),'device':st.st_dev,'inode':st.st_ino}))
        with open(r1/'open.txt','w'):
            res=self.cleanup_managed(r0); self.assertNotEqual(res.returncode,0)
            self.assertIn('root still open or descriptor inspection failed',res.stderr); self.assertTrue(r0.exists()); self.assertTrue(r1.exists())
    def test_managed_root_cleanup_ignores_open_file_outside_candidate_roots(self):
        r0,host,_=self.managed_root(); host.terminate(); host.wait()
        with open(r0.parent/'unrelated-open.txt','w'):
            res=self.cleanup_managed(r0); self.assertEqual(res.returncode,0,res.stderr); self.assertFalse(r0.exists())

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

    def test_mac_unit_delivers_own_embedded_frameworks_with_owner_proof(self):
        expected=self.root / 'products/Debug/Wilted.app/Contents/Frameworks'
        process=self.managed_mac_leg(extra_env=dict(FAKE_REQUIRE_FRAMEWORK='1',FAKE_EXPECTED_FRAMEWORK=str(expected)))
        out,err=process.communicate(timeout=60)
        self.assertEqual(process.returncode,0,err)
        self.assertNotIn('DYLD_PRINT_', (self.root / 'macos-unit-tests-project' / (self.project_name + '.xcodeproj') / 'xcshareddata/xcschemes/WiltedMac.xcscheme').read_text())

    def test_headless_transactions_disable_optional_diagnostics_and_preserve_results(self):
        self.select()
        fake = self.bin / 'xcodebuild'
        original_fake = fake.read_text()
        ios = self.ios_admission_leg('ios-unit-tests')
        mac_capture = self.root / 'mac-diagnostics-args.json'
        source = original_fake.replace('args=sys.argv[1:];', "import json\nPath(os.environ['FAKE_CAPTURE']).write_text(json.dumps(sys.argv[1:]))\nargs=sys.argv[1:];", 1)
        fake.write_text(source)
        process = self.managed_mac_leg(status='65', extra_env=dict(FAKE_CAPTURE=str(mac_capture)))
        out, err = process.communicate(timeout=60)
        self.assertEqual(process.returncode, 65, err)
        mac = json.loads(mac_capture.read_text())
        for label, args, target in [('ios-unit-tests', ios['args'], 'WiltediOSTests'),
                                    ('macos-unit-tests', mac, 'WiltedMacTests')]:
            with self.subTest(label=label):
                self.assertEqual(args.count('-collect-test-diagnostics'), 1)
                self.assertEqual(args[args.index('-collect-test-diagnostics') + 1], 'never')
                if label == 'ios-unit-tests':
                    self.assertEqual(args.count('test-without-building'), 1)
                else:
                    self.assertEqual(args.count('test'), 1)
                self.assertIn('-only-testing:' + target, args)
                self.assertEqual(args[args.index('-resultBundlePath') + 1], str(self.root / (label + '.xcresult')))
        self.assertIn('CODE_SIGNING_ALLOWED=YES', ios['args'])
        self.assertIn('CODE_SIGN_IDENTITY=-', ios['args'])
        self.assertEqual(self.events.read_text().splitlines()[-1], 'audit')
        self.assertFalse((self.root / 'work/wilted-mac-test-from-host').exists())

    def test_current_project_is_built_and_tested_under_one_product_lock(self):
        ready=self.root / 'lane-ready';release=self.root / 'lane-release';product=self.root / 'product'
        (self.bin / 'ui-lock').write_text('#!/bin/bash\nwhile [[ "$1" != -- ]]; do shift; done\nshift\ntouch "$FAKE_LANE_READY"\nwhile [[ ! -f "$FAKE_LANE_RELEASE" ]]; do sleep .05; done\nexec "$@"\n')
        process=self.managed_mac_leg(extra_env=dict(FAKE_LANE_READY=str(ready),FAKE_LANE_RELEASE=str(release),FAKE_PRODUCT_MARKER=str(product),FAKE_CANDIDATE='current'))
        try:
            deadline=time.monotonic()+20
            while not ready.exists() and time.monotonic()<deadline:time.sleep(.02)
            self.assertTrue(ready.exists(),'test lane rendezvous missing')
            peer=self.invoke(sys.executable,str(self.root / 'scripts/build-with-cache.py'),'run','xcode','native-macos-unit-tests','--','xcodebuild','build-for-testing',env=dict(self.env,FAKE_PRODUCT_MARKER=str(product),FAKE_CANDIDATE='peer'))
            self.assertEqual(peer.returncode,0,peer.stderr);self.assertEqual(product.read_text(),'peer')
            release.touch();out,err=process.communicate(timeout=60)
            self.assertEqual(process.returncode,0,err);self.assertEqual(product.read_text(),'current')
        finally:
            release.touch()
            if process.poll() is None:process.terminate();process.communicate(timeout=60)

    def test_managed_root_cleanup_after_bounded_timeout(self):
        process=self.managed_mac_leg(delay='5',budget='1')
        out,err=process.communicate(timeout=60)
        self.assertEqual(process.returncode,124,err)
        self.assertIn('terminal-owned-roots=1',out)
        self.assertEqual(self.events.read_text().splitlines()[-1],'audit')

    def test_managed_root_cleanup_after_term_keeps_live_descriptors_safe(self):
        process=self.managed_mac_leg(delay='60')
        try:
            deadline=time.monotonic()+20
            while (not self.events.exists() or 'root created' not in self.events.read_text()) and time.monotonic()<deadline:time.sleep(.02)
            self.assertTrue((self.root / 'work/wilted-mac-test-from-host').exists())
            process.terminate();out,err=process.communicate(timeout=60)
            self.assertEqual(process.returncode,143,err)
            self.assertIn('terminal-owned-roots=1',out)
            self.assertEqual(self.events.read_text().splitlines()[-1],'audit')
        finally:
            if process.poll() is None:process.terminate();process.communicate(timeout=60)

    def test_testmanagerd_absent_runs_mac_leg_without_sampling(self):
        args=self.root / 'pgrep-args'
        status,err,events=self.run_testmanagerd_leg(pid='',FAKE_PGREP_ARGS=str(args))
        self.assertEqual(status,0,err)
        self.assertEqual(args.read_text().split(),['-U',str(os.getuid()),'-fx','/usr/libexec/testmanagerd'])
        self.assertFalse([e for e in events if e.startswith('sample ')]);self.assertIn('test start',events)

    def test_testmanagerd_healthy_stack_is_sampled_then_mac_leg_runs(self):
        healthy=self.wedged_report[:self.wedged_report.index('    3968 Thread_176065638')]
        self.assertNotIn('XAMLocalAuthenticationProvider',healthy);self.assertNotIn('LAContext evaluatePolicy',healthy)
        status,err,events=self.run_testmanagerd_leg(report=healthy)
        self.assertEqual(status,0,err);self.assertIn('native.testmanagerd.sample pid=66575 seconds=1',err)
        self.assertTrue(events[0].startswith('sample 66575 1 -file '+str(self.root)+'/testmanagerd-sample.'),events)
        self.assertIn('test start',events)

    def test_testmanagerd_wedged_stack_fails_before_build_with_remedy(self):
        status,err,events=self.run_testmanagerd_leg(report=self.wedged_report)
        self.assertEqual(status,1,err)
        for text in ['pid=66575','unanswered authentication prompt','Answer or cancel the prompt','kill -9 66575','SIGTERM is not enough']:
            self.assertIn(text,err)
        self.assertEqual([e for e in events if e.startswith('build') or e.startswith('test')],[],events)

    def test_checkout_in_protected_folder_fails_before_build(self):
        # A Mac test host blocks reading build objects under ~/Documents, so a failing test would hang.
        home=self.root / 'protected-home'; home.mkdir(); (home / 'Documents').symlink_to(self.root.parent)
        status,err,events=self.run_testmanagerd_leg(pid='',WILTED_PROTECTED_HOME=str(home))
        self.assertEqual(status,1,err)
        for text in ['native.mac-host-path.error','privacy-protected folder','native.mac-host-path.remedy']:
            self.assertIn(text,err)
        self.assertEqual([e for e in events if e.startswith('build') or e.startswith('test')],[],events)
        status,err,events=self.run_testmanagerd_leg(pid='',WILTED_PROTECTED_HOME=str(self.root / 'no-such-home'))
        self.assertEqual(status,0,err); self.assertNotIn('mac-host-path',err)

    def test_testmanagerd_sample_failure_warns_and_runs_mac_leg(self):
        status,err,events=self.run_testmanagerd_leg(report=self.wedged_report,FAKE_SAMPLE_STATUS='255')
        self.assertEqual(status,0,err);self.assertIn('native.testmanagerd.warning pid=66575 sample-status=255',err)
        self.assertIn('test start',events)

    def test_testmanagerd_sample_timeout_warns_and_runs_mac_leg(self):
        started=time.monotonic()
        status,err,events=self.run_testmanagerd_leg(report=self.wedged_report,FAKE_SAMPLE_DELAY='30',WILTED_TESTMANAGERD_SAMPLE_TIMEOUT_SECONDS='1')
        self.assertEqual(status,0,err);self.assertIn('native.testmanagerd.warning pid=66575 sample-status=124',err)
        self.assertIn('test start',events);self.assertLess(time.monotonic()-started,25)

    def test_testmanagerd_preflight_skips_simulator_destinations(self):
        self.select();self.env['FAKE_TESTMANAGERD_PID']='66575'
        self.ios_admission_leg('ios-unit-tests')
        self.assertNotIn('sample ',self.events.read_text())

    def test_persistent_reuse_ready_wait_excluded_and_shutdown(self):
        self.assertEqual(self.select(), self.select())
        result = self.session(dict(self.env, FAKE_READY_DELAY='2', WILTED_TEST_TIMEOUT_SECONDS='1', FAKE_TEST_DELAY='.1'))
        self.assertEqual(result.returncode, 0, result.stderr)
        events = self.events.read_text()
        self.assertEqual(events.count('simctl create'), 1)
        self.assertIn('simctl shutdown', events)
        self.assertNotIn('simctl delete', events)
        self.assertEqual(json.loads(self.state.read_text())['devices'][RUNTIME][0]['state'], 'Shutdown')
    def test_unit_and_ui_destinations_serialize_only_test_sessions(self):
        # Event-driven, not timed: the first session holds the lane mid-test until the gate file exists, so host
        # load can slow either session but cannot reorder them or outlast a bound shorter than the work.
        self.select(); gate=self.root / 'release-first'; deadline=time.monotonic()+fixture.SAFETY_SECONDS; sessions=[]
        tests=lambda: [e for e in self.events.read_text().splitlines() if e.startswith('test ')]
        def start(key, **extra):
            err=self.root / (key+'.stderr')
            with open(err, 'w') as handle:
                sessions.append(subprocess.Popen(['bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'run', str(self.root), UDID,
                                                  sys.executable, str(self.root / 'scripts/build-with-cache.py'), 'run', 'xcode', key,
                                                  '--', 'xcodebuild', 'test-without-building'],
                                                 env=dict(self.env, WILTED_TEST_TIMEOUT_SECONDS=str(fixture.SAFETY_SECONDS), **extra),
                                                 stdout=subprocess.DEVNULL, stderr=handle))
            return sessions[-1], err
        try:
            first, first_err=start('native-ios-unit-tests', FAKE_TEST_GATE=str(gate))
            self.wait_for(lambda: tests() or first.poll() is not None, 'first test start', deadline)
            self.assertEqual(tests(), ['test start'], first_err.read_text())
            second, second_err=start('native-ios-pixel-snapshot-tests')
            self.wait_for(lambda: 'native.simulator.wait' in second_err.read_text() or len(tests()) > 1 or second.poll() is not None,
                          'second session lane wait', deadline)
            # The pixel session is queued on the shared lane while the unit session is still mid-test.
            self.assertIn('native.simulator.wait', second_err.read_text()); self.assertEqual(tests(), ['test start'])
            gate.touch()
            for process, err in ((first, first_err), (second, second_err)):
                self.wait_for(lambda: process.poll() is not None, 'session exit', deadline)
                self.assertEqual(process.returncode, 0, err.read_text())
            self.assertEqual(tests(), ['test start', 'test end', 'test start', 'test end'])
        finally:
            gate.touch()
            for process in sessions:
                if process.poll() is None: process.terminate(); process.wait(timeout=fixture.SAFETY_SECONDS)

    def test_exact_owned_selection_rejects_wrong_type_and_duplicate(self):
        wrong={'udid':'22222222-2222-2222-2222-222222222222', 'name':DEVICE_NAME,
               'state':'Shutdown','deviceTypeIdentifier':'wrong-type','isAvailable':True}
        self.state.write_text(json.dumps({'devices': {RUNTIME:[wrong]}}))
        self.assertEqual(self.select(), UDID)
        devices=json.loads(self.state.read_text())['devices'][RUNTIME]
        self.assertEqual(devices[0], wrong)
        # A matching name with a foreign model is not an owned run destination.
        result=self.invoke('bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'run', str(self.root), wrong['udid'], 'true')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('unowned destination', result.stderr)
        # Exact duplicates are refused, rather than taking the first listed one.
        duplicate=dict(devices[1], udid='33333333-3333-3333-3333-333333333333')
        self.state.write_text(json.dumps({'devices': {RUNTIME:devices+[duplicate]}}))
        result=self.invoke('bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'select', str(self.root), RUNTIME, TYPE)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('ambiguous persistent ownership', result.stderr)
    def test_selector_and_python_tool_failures_keep_diagnostics(self):
        code='source "$1/scripts/lib/native-gate-simulator.sh"; select_ios_simulator_spec() { :; }; create_gate_simulator fixture'
        result=self.invoke('bash', '-c', code, '_', str(self.root))
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('selector returned empty runtime/device type purpose=fixture', result.stderr)
        code='source "$1/scripts/lib/native-gate-simulator.sh"; repo_root="$1"; source "$1/tests/lib/gate-harness-stubs.sh"; GATE_HARNESS_MISSING_TOOL=python3; select_ios_simulator_spec'
        result=self.invoke('bash', '-c', code, '_', str(self.root))
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('missing required tool: python3', result.stderr)

    def test_initial_inventory_timeout_reports_phase_and_reaps_descendants(self):
        pids = self.root / 'inventory.pids'
        code = 'set -o pipefail; repo_root="$1"; xcode_build_timeout_seconds=1; source "$1/tests/lib/gate-harness-stubs.sh"; GATE_HARNESS_CHECK_PATH=1; source "$repo_root/scripts/lib/native-gate-simulator.sh"; create_gate_simulator fixture'
        self.select()
        state = json.loads(self.state.read_text())
        state['devices'][RUNTIME].append({'udid': '99999999-9999-9999-9999-999999999999',
                                         'name': 'iPhone 17 Pro', 'state': 'Shutdown',
                                         'deviceTypeIdentifier': TYPE, 'isAvailable': True})
        self.state.write_text(json.dumps(state))
        selected = self.invoke('bash', '-c', code, '_', str(self.root))
        self.assertEqual(selected.returncode, 0, selected.stderr)
        self.assertEqual(selected.stdout.strip(), UDID)
        result = self.invoke('bash', '-c', code, '_', str(self.root),
                             env=dict(self.env, FAKE_INVENTORY_HANG='1', FAKE_INVENTORY_PIDS=str(pids)))
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertIn('phase=simulator-selection', result.stderr)
        self.assertIn('timeout seconds=1', result.stderr)
        self.assertEqual(result.stdout, '')
        owned = [int(pid) for pid in pids.read_text().split()]
        self.assertEqual(len(owned), 2)
        for pid in owned:
            state = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'stat='],
                                   text=True, capture_output=True).stdout.strip()
            self.assertTrue(not state or state.startswith('Z'), f'owned inventory descendant survived: {pid}')

    def test_watch_selector_requires_supported_available_45mm_runtime(self):
        kind='com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-9-45mm'
        runtime='com.apple.CoreSimulator.SimRuntime.watchOS-27-0'
        runtimes=self.root / 'runtimes.json'
        choices=[{'identifier':runtime,'version':'27.0','isAvailable':True,
                  'supportedDeviceTypes':[{'identifier':kind}]},
                 {'identifier':'com.apple.CoreSimulator.SimRuntime.watchOS-28-0','version':'28.0',
                  'isAvailable':True,'supportedDeviceTypes':[]}]
        runtimes.write_text(json.dumps({'runtimes':choices}))
        self.state.write_text(json.dumps({'devices': {runtime: []}}))
        code='repo_root="$1"; source "$1/scripts/lib/native-gate-simulator.sh"; source "$1/tests/lib/gate-harness-stubs.sh"; create_watch_gate_simulator'
        result=self.invoke('bash','-c',code,'_',str(self.root),env=dict(self.env,FAKE_RUNTIMES=str(runtimes)))
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('simctl create wilted-persistent-watchOS-27-0 '+kind+' '+runtime,self.events.read_text())
        choices[0]['isAvailable']=False; runtimes.write_text(json.dumps({'runtimes':choices})); self.events.write_text('')
        result=self.invoke('bash','-c',code,'_',str(self.root),env=dict(self.env,FAKE_RUNTIMES=str(runtimes)))
        self.assertNotEqual(result.returncode,0)
        self.assertIn('no available runtime supports the 45mm Watch',result.stderr)
        self.assertNotIn('simctl create',self.events.read_text())

    def test_watch_owned_lifecycle_preserves_boot_state_and_rejects_wrong_type(self):
        watch_runtime, watch_type='com.apple.CoreSimulator.SimRuntime.watchOS-27-0', 'com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-9-45mm'
        with self.subTest(runtime='watch'):
            self.state.write_text(json.dumps({'devices': {watch_runtime: []}}))
            selected=self.invoke('bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'select', str(self.root), watch_runtime, watch_type)
            self.assertEqual(selected.returncode,0,selected.stderr)
            result=self.session()
            self.assertEqual(result.returncode,0,result.stderr)
            self.assertIn('simctl shutdown '+UDID,self.events.read_text())
            state=json.loads(self.state.read_text()); device=state['devices'][watch_runtime][0]
            self.assertEqual(device['state'],'Shutdown')
            device['state']='Booted'; self.state.write_text(json.dumps(state)); self.events.write_text('')
            result=self.session()
            self.assertEqual(result.returncode,0,result.stderr)
            self.assertNotIn('simctl shutdown',self.events.read_text())
            device['deviceTypeIdentifier']=TYPE; self.state.write_text(json.dumps(state)); self.events.write_text('')
            result=self.session()
            self.assertNotEqual(result.returncode,0)
            self.assertIn('unowned destination',result.stderr)
            self.assertNotIn('simctl boot',self.events.read_text())
        # Merged from test_originally_booted_device_preserved: the phone runtime keeps an already-booted device booted.
        with self.subTest(runtime='phone'):
            self.state.write_text(json.dumps({'devices': {RUNTIME: []}}))
            self.select(); state=json.loads(self.state.read_text()); state['devices'][RUNTIME][0]['state']='Booted'
            self.state.write_text(json.dumps(state)); self.events.write_text('')
            result=self.session()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn('simctl shutdown', self.events.read_text())

    def test_hung_test_diagnostics_and_cleanup(self):
        self.select()
        result=self.session(dict(self.env, WILTED_TEST_TIMEOUT_SECONDS='1', FAKE_TEST_DELAY='5'))
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertIn('phase=test', result.stderr)
        self.assertIn('timeout-evidence path=', result.stderr)
        self.assertEqual([sorted(p.name for p in d.iterdir()) for d in (self.root / '.logs' / 'timeouts').iterdir()], [['gate-lock-owner', 'process-tree', 'sample']])
        self.assertNotIn('FAKE_TEST_DELAY', result.stderr)
        self.assertIn('simctl shutdown', self.events.read_text())
    def test_signal_during_readiness_cleans_up_owned_boot(self):
        self.select()
        process=subprocess.Popen(['bash', str(self.root / 'scripts/lib/native-gate-simulator.sh'), 'run', str(self.root), UDID, 'true'],
                                 env=dict(self.env, FAKE_READY_DELAY='60'), text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            # Signal only once readiness is under way; a fixed 6 s wait sent TERM before boot under load.
            deadline=time.monotonic()+fixture.SAFETY_SECONDS
            while 'simctl bootstatus' not in self.events.read_text() and process.poll() is None and time.monotonic()<deadline: time.sleep(.02)
            self.assertIn('simctl bootstatus', self.events.read_text())
            process.terminate(); out,err=process.communicate(timeout=60)
            self.assertEqual(process.returncode, 143, err)
            self.assertIn('simctl shutdown', self.events.read_text())
        finally:
            if process.poll() is None: process.kill(); process.wait()
    def test_ios_build_precedes_lane_and_test_follows_readiness(self):
        self.select()
        script=self.write_ios_leg_script()
        result=self.invoke('bash', str(script), str(self.root), '1', env=dict(self.env, FAKE_BUILD_DELAY='.3', FAKE_TEST_DELAY='.1', FAKE_READY_DELAY='1.6'))
        self.assertEqual(result.returncode, 0, result.stderr)
        events=self.events.read_text().splitlines()
        lane=next(i for i,x in enumerate(events) if 'simctl boot' in x or 'bootstatus' in x)
        self.assertLess(events.index('build end'), lane)
        self.assertLess(next(i for i,x in enumerate(events) if 'bootstatus' in x), events.index('test start'))
        self.events.write_text('')
        timed=self.invoke('bash',str(script),str(self.root),'1','1',env=dict(self.env,FAKE_BUILD_DELAY='10',FAKE_READY_DELAY='3'))
        self.assertEqual(timed.returncode,124,timed.stderr)
        self.assertIn('phase=build',timed.stderr)
        self.assertNotIn('simctl boot',self.events.read_text())
        # A hung test through the leg still times out and cleans up the owned boot (readiness exclusion is the first run above).
        self.events.write_text('')
        hung=self.invoke('bash',str(script),str(self.root),'1',env=dict(self.env,FAKE_TEST_DELAY='5',FAKE_READY_DELAY='0'))
        self.assertEqual(hung.returncode,124,hung.stderr)
        self.assertIn('phase=test',hung.stderr)
        self.assertIn('simctl shutdown',self.events.read_text())
        # A build longer than the 1 s test budget passes because the build has its own budget.
        self.events.write_text('')
        slow=self.invoke('bash',str(script),str(self.root),'1','8',env=dict(self.env,FAKE_BUILD_DELAY='1.6',FAKE_TEST_DELAY='.1',
                         FAKE_READY_DELAY='0'))
        self.assertEqual(slow.returncode,0,slow.stderr)
        self.assertIn('test end',self.events.read_text().splitlines())

    def test_clone_reaper_removes_only_proven_project_clone(self):
        clone_set=self.root / 'clones'; clone_set.mkdir()
        for name in ['owned', 'foreign']: (clone_set / name / 'data').mkdir(parents=True)
        (self.bin / 'stat').write_text('#!/bin/sh\necho 1\n'); (self.bin / 'stat').chmod(0o755)
        (self.bin / 'xcrun').write_text('#!/bin/sh\nprintf "%s\\n" "$*" >>"$FAKE_EVENTS"\nexit 0\n')
        (self.bin / 'xcrun').chmod(0o755)
        before=self.root / 'before'; before.write_text('')
        code = r'''source "$1/scripts/lib/simctl_gate_lib.sh"
_gate_lib_list_devices() {
 printf 'OWNED\tClone 1 of %s\t%s/owned/data\tShutdown\n' "$GATE_OWNED_SIMULATOR_NAME" "$2"
 printf 'FOREIGN\tClone 2 of peer-app\t%s/foreign/data\tShutdown\n' "$2"
}
_gate_lib_reap_new_clones "$2" "$3" 10
'''
        # Override has no positional args from the parser; bind the fixture set.
        code=code.replace('"$2"\n printf', '"$CLONE_SET"\n printf').replace('"$2"\n}', '"$CLONE_SET"\n}')
        result=self.invoke('bash', '-c', code, '_', str(self.root), str(clone_set), str(before),
                           env=dict(self.env, GATE_PROJECT_OWNED_CLONES_ONLY='1',
                                    GATE_OWNED_SIMULATOR_NAME=DEVICE_NAME, CLONE_SET=str(clone_set)))
        self.assertEqual(result.returncode, 0, result.stderr)
        events=self.events.read_text()
        self.assertIn('delete OWNED', events)
        self.assertNotIn('delete FOREIGN', events)

    def test_stranded_owned_clone_cleanup_preserves_peer(self):
        self.select()
        clone_set=self.root / 'clones'; clone_set.mkdir()
        clones=self.root / 'clones.json'
        clones.write_text(json.dumps({'devices': {RUNTIME: [
            {'udid':'OWNED', 'name':'Clone 1 of ' + DEVICE_NAME, 'state':'Booted', 'dataPath':str(clone_set / 'owned/data')},
            {'udid':'PEER', 'name':'Clone 2 of peer-app', 'state':'Shutdown', 'dataPath':str(clone_set / 'peer/data')}]}}))
        result=self.session(dict(self.env, GATE_XCTEST_DEVICE_SET=str(clone_set), FAKE_CLONE_STATE=str(clones)))
        self.assertEqual(result.returncode, 0, result.stderr)
        remaining=json.loads(clones.read_text())['devices'][RUNTIME]
        self.assertEqual([d['udid'] for d in remaining], ['PEER'])
        self.assertIn('simctl shutdown '+UDID, self.events.read_text())

    def test_test_status_survives_clone_cleanup_failure(self):
        self.select()
        clone_set=self.root / 'clones'; clone_set.mkdir()
        clones=self.root / 'clones.json'
        def reset():
            clones.write_text(json.dumps({'devices': {RUNTIME:[{'udid':'OWNED',
                'name':'Clone 1 of ' + DEVICE_NAME,'state':'Shutdown','dataPath':str(clone_set / 'owned/data')}]}}))
        for test_status, test_delay, expected in [('17','0',17), ('0','5',124), ('0','0',125)]:
            with self.subTest(expected=expected):
                reset()
                result=self.session(dict(self.env, GATE_XCTEST_DEVICE_SET=str(clone_set), FAKE_CLONE_STATE=str(clones),
                    FAKE_CLONE_FAILURE='1', FAKE_TEST_STATUS=test_status, FAKE_TEST_DELAY=test_delay,
                    WILTED_TEST_TIMEOUT_SECONDS='1' if expected == 124 else '3'))
                self.assertEqual(result.returncode, expected, result.stderr)
                self.assertIn('cleanup.failure phase=clones status=23', result.stderr)
                self.assertEqual(json.loads(self.state.read_text())['devices'][RUNTIME][0]['state'],'Shutdown')
    def test_repeated_signal_does_not_abort_semantic_cleanup(self):
        self.select()
        process=subprocess.Popen(['bash',str(self.root / 'scripts/lib/native-gate-simulator.sh'),'run',str(self.root),UDID,'true'],
                                 env=dict(self.env, FAKE_READY_DELAY='60', FAKE_SHUTDOWN_DELAY='2'),
                                 text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            deadline=time.monotonic()+20
            while 'simctl bootstatus' not in self.events.read_text() and time.monotonic()<deadline: time.sleep(.02)
            process.terminate()
            deadline=time.monotonic()+20
            while 'simctl shutdown' not in self.events.read_text() and time.monotonic()<deadline: time.sleep(.02)
            process.terminate()
            out,err=process.communicate(timeout=60)
            self.assertEqual(process.returncode,143,err)
            self.assertEqual(json.loads(self.state.read_text())['devices'][RUNTIME][0]['state'],'Shutdown')
        finally:
            if process.poll() is None: process.kill();process.communicate()

    def test_build_and_cache_wait_excluded_from_test_work(self):
        helper=str(self.root / 'scripts/build-with-cache.py')
        first=subprocess.Popen([sys.executable, helper, 'run', 'xcode', 'native-contended', '--', 'xcodebuild', 'build-for-testing'],
                               env=dict(self.env, FAKE_BUILD_DELAY='2', WILTED_TEST_TIMEOUT_SECONDS='10'), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline=time.monotonic()+5
            while 'build start' not in (self.events.read_text() if self.events.exists() else '') and time.monotonic()<deadline: time.sleep(.02)
            result=self.invoke(sys.executable, helper, 'run', 'xcode', 'native-contended', '--', 'xcodebuild', 'test-without-building',
                               env=dict(self.env, WILTED_TEST_TIMEOUT_SECONDS='1', FAKE_TEST_DELAY='.1'))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('waiting kind=xcode', result.stderr)
            first.communicate(timeout=5); self.assertEqual(first.returncode, 0)
        finally:
            if first.poll() is None: first.terminate(); first.communicate(timeout=5)
# Independent cases run on worker threads: wall time follows the slowest cases, not their sum.
raise SystemExit(0 if fixture.run_in_parallel(XcodeLifecycleTests, int(os.environ.get('WILTED_XCODE_TEST_WORKERS', '6'))) else 1)
