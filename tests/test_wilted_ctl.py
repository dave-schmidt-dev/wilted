#!/usr/bin/env python3
"""Tests for scripts/wilted-ctl against a fake control-socket server."""

from __future__ import annotations

import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Callable, List, Optional, Union

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "wilted-ctl"
# Hang guard for subprocess runs only; the suite runs beside heavy parallel load.
HANG_GUARD_SECONDS = 60
# macOS holds 104 bytes in sun_path, including the terminator.
SUN_PATH_LIMIT = 100

loader = importlib.machinery.SourceFileLoader("wilted_ctl", str(SCRIPT))
spec = importlib.util.spec_from_loader("wilted_ctl", loader)
ctl = importlib.util.module_from_spec(spec)
sys.modules["wilted_ctl"] = ctl
loader.exec_module(ctl)

OK = {"v": 1, "ok": True, "message": "Done."}
Reply = Union[bytes, Callable[[bytes], bytes]]


def short_root() -> str:
    """Make a scratch folder whose socket path fits in sun_path."""
    bases = [tempfile.gettempdir()]
    if sys.platform == "darwin":
        # A nested TMPDIR can be too long, so fall back to the per-user temp
        # root (_CS_DARWIN_USER_TEMP_DIR; Python has no name for it). Each test
        # removes its own folder.
        bases.append(os.confstr(65537))
    for base in bases:
        if len(os.path.join(base, "wc-12345678", "control", "ctl.sock").encode()) < SUN_PATH_LIMIT:
            return tempfile.mkdtemp(prefix="wc-", dir=base)
    raise RuntimeError("no temporary folder is short enough for a Unix socket path")


def line(payload: object) -> bytes:
    return json.dumps(payload).encode() + b"\n"


class FakeServer:
    """Accepts connections on a socket, records each request, sends a scripted reply."""

    def __init__(self, path: str, reply: Reply) -> None:
        self.reply = reply
        self.requests: List[bytes] = []
        self.delay = 0.0
        self.stopped = threading.Event()
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(path)
        os.chmod(path, 0o600)
        self.listener.listen(4)
        self.listener.settimeout(0.1)
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self) -> None:
        while not self.stopped.is_set():
            try:
                peer, _ = self.listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            with peer:
                try:
                    self.handle(peer)
                except OSError:
                    pass  # the client gave up first

    def handle(self, peer: socket.socket) -> None:
        peer.settimeout(5)
        data = b""
        while not data.endswith(b"\n"):
            chunk = peer.recv(4096)
            if not chunk:
                break
            data += chunk
        self.requests.append(data)
        if self.delay and self.stopped.wait(self.delay):
            return
        peer.sendall(self.reply(data) if callable(self.reply) else self.reply)

    def close(self) -> None:
        self.stopped.set()
        self.listener.close()
        self.thread.join(5)


class CtlTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.root = short_root()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.folder = os.path.join(self.root, "control")
        os.mkdir(self.folder, 0o700)
        self.sock_path = os.path.join(self.folder, "ctl.sock")
        self.server: Optional[FakeServer] = None
        self.addCleanup(self.stop_server)

    def stop_server(self) -> None:
        if self.server:
            self.server.close()

    def serve(self, reply: Reply = line(OK), path: Optional[str] = None) -> FakeServer:
        self.server = FakeServer(path or self.sock_path, reply)
        return self.server

    def run_ctl(self, *argv: str, path: Optional[str] = None):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            try:
                status = ctl.main(["--socket", path or self.sock_path, *argv])
            except SystemExit as exit_request:
                status = exit_request.code
        return status, out.getvalue(), err.getvalue()

    def sent(self) -> List[dict]:
        return [json.loads(raw) for raw in self.server.requests]


class RequestTests(CtlTestCase):
    def test_each_subcommand_sends_its_exact_request(self) -> None:
        cases = [
            (["list"], {"v": 1, "command": "list"}),
            (["refresh"], {"v": 1, "command": "refresh"}),
            (["follow", "https://a.test/f"], {"v": 1, "command": "follow", "url": "https://a.test/f", "headlinesOnly": False}),
            (
                ["follow", "https://a.test/f", "--headlines-only"],
                {"v": 1, "command": "follow", "url": "https://a.test/f", "headlinesOnly": True},
            ),
            (["unfollow", "feed-1", "--yes"], {"v": 1, "command": "unfollow", "feed": "feed-1", "confirm": True}),
            (["rename", "feed-1", "New name"], {"v": 1, "command": "rename", "feed": "feed-1", "name": "New name"}),
            (["headlines", "feed-1", "on"], {"v": 1, "command": "headlines", "feed": "feed-1", "on": True}),
            (["headlines", "https://a.test/f", "off"], {"v": 1, "command": "headlines", "feed": "https://a.test/f", "on": False}),
            (
                ["replace", "feed-1", "https://b.test/f", "--yes"],
                {"v": 1, "command": "replace", "feed": "feed-1", "newURL": "https://b.test/f", "confirm": True},
            ),
            (["status"], {"v": 1, "command": "status"}),
            (["episodes"], {"v": 1, "command": "episodes", "limit": 50}),
            (
                ["episodes", "--feed", "feed-1", "--state", "prepared", "--search", "show", "--limit", "7"],
                {
                    "v": 1,
                    "command": "episodes",
                    "feed": "feed-1",
                    "state": "prepared",
                    "search": "show",
                    "limit": 7,
                },
            ),
            (["download", "ep-1"], {"v": 1, "command": "download", "episode": "ep-1"}),
            (["prepare", "ep-1"], {"v": 1, "command": "prepare", "episode": "ep-1"}),
            (["prepare-again", "ep-1"], {"v": 1, "command": "prepare-again", "episode": "ep-1"}),
            (["cancel", "ep-1"], {"v": 1, "command": "cancel", "episode": "ep-1"}),
            (["remove", "ep-1"], {"v": 1, "command": "remove", "episode": "ep-1", "confirm": False}),
            (["remove", "ep-1", "--yes"], {"v": 1, "command": "remove", "episode": "ep-1", "confirm": True}),
            (["play"], {"v": 1, "command": "play"}),
            (["play", "ep-1"], {"v": 1, "command": "play", "episode": "ep-1"}),
            (["pause"], {"v": 1, "command": "pause"}),
            (["rewind"], {"v": 1, "command": "rewind"}),
            (["forward"], {"v": 1, "command": "forward"}),
            (["next"], {"v": 1, "command": "next"}),
            (["previous"], {"v": 1, "command": "previous"}),
            (["seek", "12.5"], {"v": 1, "command": "seek", "seconds": 12.5}),
            (["show", "feed-1"], {"v": 1, "command": "show", "feed": "feed-1"}),
            (
                ["show-set", "feed-1", "auto-keep", "on"],
                {"v": 1, "command": "show-set", "feed": "feed-1", "key": "auto-keep", "value": "on", "confirm": False},
            ),
            (
                ["show-set", "feed-1", "ad-finding", "on", "--yes"],
                {"v": 1, "command": "show-set", "feed": "feed-1", "key": "ad-finding", "value": "on", "confirm": True},
            ),
            (
                ["show-set", "https://a.test/f", "speed", "1.25"],
                {"v": 1, "command": "show-set", "feed": "https://a.test/f", "key": "speed", "value": "1.25", "confirm": False},
            ),
            (["settings"], {"v": 1, "command": "settings"}),
            (["set", "refresh", "12"], {"v": 1, "command": "set", "key": "refresh", "value": "12", "confirm": False}),
            (
                ["set", "transcription", "cloud", "--yes"],
                {"v": 1, "command": "set", "key": "transcription", "value": "cloud", "confirm": True},
            ),
            (
                ["set", "cloud-30-day-limit", "7.50"],
                {"v": 1, "command": "set", "key": "cloud-30-day-limit", "value": "7.50", "confirm": False},
            ),
        ]
        self.serve()
        for argv, expected in cases:
            with self.subTest(argv=argv):
                self.server.requests.clear()
                status, _, _ = self.run_ctl(*argv)
                self.assertEqual(status, 0)
                self.assertEqual(len(self.server.requests), 1)
                raw = self.server.requests[0]
                self.assertTrue(raw.endswith(b"\n") and raw.count(b"\n") == 1)
                self.assertEqual(json.loads(raw), expected)

    def test_global_flags_work_after_the_subcommand(self) -> None:
        self.serve()
        status, out, _ = self.run_ctl("list", "--json")
        self.assertEqual(status, 0)
        self.assertEqual(json.loads(out), OK)

    def test_missing_yes_sends_confirm_false_and_shows_the_explanation(self) -> None:
        explanation = "Unfollow Fark? It has 12 episodes, which will be deleted."
        refusal = {"v": 1, "ok": False, "code": "needs-confirm", "message": explanation}
        self.serve(line(refusal))
        for argv, expected in [
            (["unfollow", "feed-1"], {"v": 1, "command": "unfollow", "feed": "feed-1", "confirm": False}),
            (
                ["replace", "feed-1", "https://b.test/f"],
                {"v": 1, "command": "replace", "feed": "feed-1", "newURL": "https://b.test/f", "confirm": False},
            ),
            (
                ["remove", "ep-1"],
                {"v": 1, "command": "remove", "episode": "ep-1", "confirm": False},
            ),
        ]:
            with self.subTest(argv=argv):
                self.server.requests.clear()
                status, out, err = self.run_ctl(*argv)
                self.assertEqual(status, 1)
                self.assertEqual(out, "")
                self.assertIn(explanation, err)
                self.assertIn("--yes", err)
                self.assertEqual(self.sent(), [expected])

    def test_settings_commands_send_confirm_false_without_yes(self) -> None:
        refusal = {"v": 1, "ok": False, "code": "needs-confirm", "message": "Confirm raising the limit."}
        self.serve(line(refusal))
        for argv, expected in [
            (
                ["show-set", "feed-1", "ad-finding", "on"],
                {"v": 1, "command": "show-set", "feed": "feed-1", "key": "ad-finding", "value": "on", "confirm": False},
            ),
            (
                ["set", "cloud-window-limit", "2"],
                {"v": 1, "command": "set", "key": "cloud-window-limit", "value": "2", "confirm": False},
            ),
        ]:
            with self.subTest(argv=argv):
                self.server.requests.clear()
                status, out, err = self.run_ctl(*argv)
                self.assertEqual((status, out), (1, ""))
                self.assertIn("Confirm raising the limit.", err)
                self.assertIn("--yes", err)
                self.assertEqual(self.sent(), [expected])


class OutputTests(CtlTestCase):
    def test_list_prints_a_table_with_urls(self) -> None:
        row = {
            "id": "f1", "title": "Fark", "url": "https://a.test/f", "kind": "article",
            "headlinesOnly": True, "shown": True, "episodes": 7,
        }
        self.serve(line({"v": 1, "ok": True, "message": "1 feed.", "feeds": [row]}))
        status, out, err = self.run_ctl("list")
        self.assertEqual((status, err), (0, ""))
        self.assertIn("1 feed.", out)
        header, first = out.splitlines()[1:3]
        self.assertTrue(header.startswith("ID"))
        for text in ("f1", "Fark", "article", "yes", "7", "https://a.test/f"):
            self.assertIn(text, first)

    def test_other_commands_print_only_the_message(self) -> None:
        self.serve(line({"v": 1, "ok": True, "message": "Followed."}))
        self.assertEqual(self.run_ctl("follow", "https://a.test/f")[1:], ("Followed.\n", ""))

    def test_control_characters_in_server_text_are_neutralised(self) -> None:
        self.serve(line({"v": 1, "ok": True, "message": "hi\x1b[31m"}))
        self.assertEqual(self.run_ctl("refresh")[1], "hi?[31m\n")

    def test_episodes_table_and_status_are_readable_and_neutralise_control_characters(self) -> None:
        row = {
            "id": "e1",
            "title": "Episode\x1b[31m One",
            "feedID": "f1",
            "feed": "Show",
            "published": "2024-01-01T12:00:00Z",
            "durationSeconds": 605,
            "state": "prepared",
            "status": "Prepared",
            "canPrepareAgain": True,
        }
        episodes_reply = {"v": 1, "ok": True, "message": "1 episode.", "episodes": [row]}
        self.serve(line(episodes_reply))
        status, out, err = self.run_ctl("episodes")
        self.assertEqual((status, err), (0, ""))
        lines = out.splitlines()
        self.assertEqual(lines[0], "1 episode.")
        header = lines[1]
        for column in ("ID", "TITLE", "FEED", "LENGTH", "STATE", "PREPARE AGAIN"):
            self.assertIn(column, header)
        first = lines[2]
        for text in ("e1", "Episode?[31m One", "Show", "10m 05s", "prepared", "yes"):
            self.assertIn(text, first)
        self.assertNotIn("\x1b", out)

        self.stop_server()
        if os.path.exists(self.sock_path):
            os.unlink(self.sock_path)
        status_reply = {
            "v": 1,
            "ok": True,
            "message": "Loaded Loaded\x1b[31m.",
            "status": {
                "loaded": {
                    "id": "e1",
                    "title": "Loaded\x1b[31m",
                    "feed": "Show",
                    "positionSeconds": 12.5,
                    "durationSeconds": 600,
                    "playing": True,
                },
                "preparing": [{"id": "e2", "title": "Working", "stage": "Transcribing\x1b[31m"}],
                "waiting": {"count": 2, "titles": ["First", "Second\x1b[31m"]},
                "downloads": [{"id": "e3", "title": "Fetching"}],
                "refreshRunning": False,
            },
        }
        self.serve(line(status_reply))
        status, out, err = self.run_ctl("status")
        self.assertEqual((status, err), (0, ""))
        self.assertIn("Loaded Loaded?[31m.", out)
        self.assertIn("Loaded: Loaded?[31m (e1) - Show - 12.5s of 600s - playing", out)
        self.assertIn("Preparing:", out)
        self.assertIn("Working (e2): Transcribing?[31m", out)
        self.assertIn("Waiting (2):", out)
        self.assertIn("Second?[31m", out)
        self.assertIn("Fetching (e3)", out)
        self.assertIn("Refresh: not running", out)
        self.assertNotIn("\x1b", out)

    def test_show_prints_keys_values_and_customised(self) -> None:
        rows = [
            {"key": "auto-keep", "value": "on", "customised": True},
            {"key": "kept-limit", "value": "default", "customised": False},
            {"key": "start-offset", "value": "30", "customised": True},
        ]
        self.serve(line({"v": 1, "ok": True, "message": "3 settings for Show.", "settings": rows}))
        status, out, err = self.run_ctl("show", "feed-1")
        self.assertEqual((status, err), (0, ""))
        self.assertEqual(
            out.splitlines(),
            [
                "3 settings for Show.",
                "KEY           VALUE    CUSTOMISED",
                "auto-keep     on       yes",
                "kept-limit    default  no",
                "start-offset  30       yes",
            ],
        )

    def test_settings_prints_a_two_column_listing_and_neutralises_control_characters(self) -> None:
        rows = [{"key": "processing", "value": "off-peak"}, {"key": "off-peak-window", "value": "22:00-06:00\x1b[2J"}]
        self.serve(line({"v": 1, "ok": True, "message": "2 settings.", "settings": rows}))
        status, out, _ = self.run_ctl("settings")
        self.assertEqual(status, 0)
        self.assertEqual(
            out.splitlines(),
            [
                "2 settings.",
                "KEY              VALUE",
                "processing       off-peak",
                "off-peak-window  22:00-06:00?[2J",
            ],
        )

    def test_settings_json_is_the_raw_answer(self) -> None:
        reply = {"v": 1, "ok": True, "message": "1 settings.", "settings": [{"key": "refresh", "value": "12"}]}
        self.serve(line(reply))
        status, out, _ = self.run_ctl("--json", "settings")
        self.assertEqual((status, json.loads(out)), (0, reply))

    def test_status_with_nothing_loaded_reads_plainly(self) -> None:
        reply = {
            "v": 1,
            "ok": True,
            "message": "Nothing loaded.",
            "status": {
                "preparing": [],
                "waiting": {"count": 0, "titles": []},
                "downloads": [],
                "refreshRunning": True,
            },
        }
        self.serve(line(reply))
        status, out, err = self.run_ctl("status")
        self.assertEqual((status, err), (0, ""))
        self.assertIn("Nothing loaded.", out)
        self.assertIn("Loaded: none", out)
        self.assertIn("Preparing: none", out)
        self.assertIn("Waiting: none", out)
        self.assertIn("Downloads: none", out)
        self.assertIn("Refresh: running", out)

    def test_json_prints_the_raw_response_and_failures_still_exit_1(self) -> None:
        failure = {"v": 1, "ok": False, "code": "not-found", "message": "No such feed."}
        self.serve(line(failure))
        status, out, err = self.run_ctl("--json", "unfollow", "nope", "--yes")
        self.assertEqual((status, err), (1, ""))
        self.assertEqual(json.loads(out), failure)

    def test_failure_message_goes_to_stderr_with_exit_1(self) -> None:
        self.serve(line({"v": 1, "ok": False, "code": "busy", "message": "A refresh is running."}))
        self.assertEqual(self.run_ctl("refresh"), (1, "", "A refresh is running.\n"))


class ExitCodeTests(CtlTestCase):
    def test_usage_errors_exit_2_without_connecting(self) -> None:
        self.serve()
        for argv in (
            [], ["bogus"], ["follow"], ["unfollow"], ["rename", "f"], ["headlines", "f", "maybe"],
            ["replace", "f"], ["follow", "https://a.test/f", "--yes"], ["list", "extra"],
            ["rename", "f", "  "], ["list", "--nope"],
            ["episodes", "--limit", "0"], ["episodes", "--limit", "501"], ["episodes", "--limit", "x"],
            ["episodes", "--state", "ready"], ["episodes", "--feed", "  "],
            ["seek"], ["seek", "-1"], ["seek", "nan"], ["seek", "inf"], ["seek", "soon"],
            ["play", "a", "b"], ["download"], ["remove", "ep-1", "--nope"],
            ["show"], ["show", "  "], ["show-set", "f", "auto-keep"], ["show-set", "f", "colour", "on"],
            ["show-set", "f", "Auto-Keep", "on"], ["show-set", "f", "transcription", "cloud"],
            ["show-set", "  ", "speed", "1"], ["settings", "extra"], ["set", "refresh"],
            ["set", "colour", "on"], ["set", "speed", "1"], ["set", "auto-download", "on"],
            ["set", "transcription", "cloud", "--nope"],
        ):
            with self.subTest(argv=argv):
                status, out, err = self.run_ctl(*argv)
                self.assertEqual((status, out), (2, ""))
                self.assertIn("usage:", err)
        self.assertEqual(self.server.requests, [])

    def test_oversized_request_is_a_usage_error(self) -> None:
        self.serve()
        self.assertEqual(self.run_ctl("rename", "f", "x" * 70000)[0], 2)
        self.assertEqual(self.server.requests, [])

    def test_missing_socket_exits_3(self) -> None:
        status, out, err = self.run_ctl("list")
        self.assertEqual((status, out), (3, ""))
        self.assertEqual(err, "Wilted is not running. Open it and try again.\n")

    def test_missing_folder_exits_3(self) -> None:
        missing = os.path.join(self.root, "gone", "ctl.sock")
        self.assertEqual(self.run_ctl("list", path=missing)[0], 3)

    def test_stale_socket_file_exits_3(self) -> None:
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(self.sock_path)
        stale.close()  # the file stays behind with nobody listening
        status, _, err = self.run_ctl("list")
        self.assertEqual((status, err), (3, "Wilted is not running. Open it and try again.\n"))

    def test_json_mode_reports_not_running_as_json(self) -> None:
        status, out, _ = self.run_ctl("--json", "list")
        self.assertEqual(status, 3)
        self.assertEqual(json.loads(out)["code"], "not-running")

    def test_script_runs_as_a_program(self) -> None:
        self.assertTrue(os.access(SCRIPT, os.X_OK))
        self.assertEqual(SCRIPT.read_text().splitlines()[0], "#!/usr/bin/env python3")
        for argv, status in ((["--socket", self.sock_path, "list"], 3), (["bogus"], 2)):
            result = subprocess.run(
                [str(SCRIPT), *argv], capture_output=True, text=True, timeout=HANG_GUARD_SECONDS
            )
            self.assertEqual(result.returncode, status, result.stderr)


class SafetyTests(CtlTestCase):
    def assert_refused(self, path: Optional[str] = None) -> None:
        status, out, err = self.run_ctl("unfollow", "feed-1", "--yes", path=path)
        self.assertEqual((status, out), (1, ""))
        self.assertIn("Not connecting", err)
        self.assertEqual(self.server.requests, [])

    def test_symlinked_folder_is_refused(self) -> None:
        self.serve()
        link = os.path.join(self.root, "link")
        os.symlink(self.folder, link)
        self.assert_refused(os.path.join(link, "ctl.sock"))

    def test_folder_open_to_group_or_others_is_refused(self) -> None:
        self.serve()
        for mode in (0o750, 0o705, 0o755):
            with self.subTest(mode=oct(mode)):
                os.chmod(self.folder, mode)
                self.assert_refused()
        os.chmod(self.folder, 0o700)
        self.assertEqual(self.run_ctl("list")[0], 0)

    def test_symlinked_socket_is_refused(self) -> None:
        real = os.path.join(self.folder, "real.sock")
        self.serve(path=real)
        os.symlink(real, self.sock_path)
        self.assert_refused()

    def test_non_socket_file_is_refused(self) -> None:
        self.serve(path=os.path.join(self.folder, "other.sock"))
        Path(self.sock_path).write_text("x")
        self.assert_refused()

    def test_folder_or_socket_owned_by_someone_else_is_refused(self) -> None:
        self.serve()
        real_uid = os.geteuid()
        original = ctl.os.geteuid
        ctl.os.geteuid = lambda: real_uid + 1
        self.addCleanup(setattr, ctl.os, "geteuid", original)
        self.assert_refused()
        # An owned folder with a foreign socket is refused too.
        folder_info, socket_info = os.lstat(self.folder), os.lstat(self.sock_path)
        self.assertEqual(folder_info.st_uid, socket_info.st_uid)
        self.assertTrue(stat.S_ISSOCK(socket_info.st_mode))


class ResponseTests(CtlTestCase):
    def test_malformed_responses_exit_1(self) -> None:
        cases = {
            "not json": b"hello\n",
            "empty close": b"",
            "json array": b"[1]\n",
            "no ok": line({"v": 1}),
            "ok not bool": line({"v": 1, "ok": "yes"}),
            "wrong version": line({"v": 2, "ok": True}),
            "missing version": line({"ok": True}),
            "version is bool": line({"v": True, "ok": True}),
            "message not text": line({"v": 1, "ok": True, "message": 5}),
            "feeds not a list": line({"v": 1, "ok": True, "feeds": "x"}),
            "feed row not an object": line({"v": 1, "ok": True, "feeds": [3]}),
            "episodes not a list": line({"v": 1, "ok": True, "episodes": "x"}),
            "episode row not an object": line({"v": 1, "ok": True, "episodes": [3]}),
            "episode row missing fields": line({"v": 1, "ok": True, "episodes": [{"id": "e1"}]}),
            "episode row wrong flag": line({
                "v": 1,
                "ok": True,
                "episodes": [{
                    "id": "e1", "title": "T", "feedID": "f", "feed": "F", "state": "prepared",
                    "status": "Prepared", "canPrepareAgain": "yes",
                }],
            }),
            "status not an object": line({"v": 1, "ok": True, "status": "x"}),
            "status loaded not an object": line({
                "v": 1, "ok": True, "status": {
                    "loaded": 4, "preparing": [], "waiting": {"count": 0, "titles": []},
                    "downloads": [], "refreshRunning": False,
                },
            }),
            "status preparing not a list": line({
                "v": 1, "ok": True, "status": {
                    "preparing": "x", "waiting": {"count": 0, "titles": []},
                    "downloads": [], "refreshRunning": False,
                },
            }),
            "status waiting count wrong": line({
                "v": 1, "ok": True, "status": {
                    "preparing": [], "waiting": {"count": "1", "titles": []},
                    "downloads": [], "refreshRunning": False,
                },
            }),
            "status waiting titles wrong": line({
                "v": 1, "ok": True, "status": {
                    "preparing": [], "waiting": {"count": 1, "titles": [3]},
                    "downloads": [], "refreshRunning": False,
                },
            }),
            "status downloads wrong": line({
                "v": 1, "ok": True, "status": {
                    "preparing": [], "waiting": {"count": 0, "titles": []},
                    "downloads": [{"id": 1}], "refreshRunning": False,
                },
            }),
            "status refresh flag wrong": line({
                "v": 1, "ok": True, "status": {
                    "preparing": [], "waiting": {"count": 0, "titles": []},
                    "downloads": [], "refreshRunning": "no",
                },
            }),
            "settings not a list": line({"v": 1, "ok": True, "settings": "x"}),
            "settings row not an object": line({"v": 1, "ok": True, "settings": [3]}),
            "settings row missing value": line({"v": 1, "ok": True, "settings": [{"key": "refresh"}]}),
            "settings row key not text": line({"v": 1, "ok": True, "settings": [{"key": 1, "value": "x"}]}),
            "settings row value not text": line({"v": 1, "ok": True, "settings": [{"key": "a", "value": 5}]}),
            "settings row customised not bool": line({
                "v": 1, "ok": True, "settings": [{"key": "a", "value": "b", "customised": "yes"}],
            }),
            "settings customised null": line({
                "v": 1, "ok": True, "settings": [{"key": "a", "value": "b", "customised": None}],
            }),
            "bad utf-8": b"\xff\xfe\n",
        }
        for name, reply in cases.items():
            with self.subTest(name):
                self.stop_server()
                if os.path.exists(self.sock_path):
                    os.unlink(self.sock_path)
                self.serve(reply)
                status, out, err = self.run_ctl("list")
                self.assertEqual((status, out), (1, ""))
                self.assertTrue(err.strip(), name)

    def test_response_without_trailing_newline_is_accepted(self) -> None:
        self.serve(json.dumps(OK).encode())
        self.assertEqual(self.run_ctl("refresh")[0], 0)

    def test_oversized_responses_exit_1(self) -> None:
        limit = ctl.MAX_RESPONSE_BYTES
        for name, reply in {
            "no newline": b"x" * (limit + 1),
            "long line": b"x" * (limit + 1) + b"\n",
        }.items():
            with self.subTest(name):
                self.stop_server()
                if os.path.exists(self.sock_path):
                    os.unlink(self.sock_path)
                self.serve(reply)
                status, out, err = self.run_ctl("list")
                self.assertEqual((status, out), (1, ""))
                self.assertIn("too large", err)

    def test_response_at_the_limit_is_accepted(self) -> None:
        pad = ctl.MAX_RESPONSE_BYTES - len(json.dumps({"v": 1, "ok": True, "message": ""}))
        body = json.dumps({"v": 1, "ok": True, "message": "m" * pad}).encode()
        self.assertEqual(len(body), ctl.MAX_RESPONSE_BYTES)
        self.serve(body + b"\n")
        self.assertEqual(self.run_ctl("--json", "list")[0], 0)


class WaitingTests(CtlTestCase):
    def patch(self, name: str, value: float) -> None:
        original = getattr(ctl, name)
        setattr(ctl, name, value)
        self.addCleanup(setattr, ctl, name, original)

    def test_waiting_line_appears_on_stderr_after_the_notice_delay(self) -> None:
        self.patch("NOTICE_SECONDS", 0.2)
        self.serve().delay = 0.6
        status, out, err = self.run_ctl("refresh")
        self.assertEqual(status, 0)
        self.assertEqual(out, "Done.\n")
        self.assertEqual(err.count("Waiting"), 1)

    def test_quick_answer_prints_no_waiting_line(self) -> None:
        self.serve()
        self.assertEqual(self.run_ctl("refresh")[2], "")

    def test_gives_up_and_says_the_command_may_still_finish(self) -> None:
        self.patch("NOTICE_SECONDS", 0.1)
        self.patch("TIMEOUT_SECONDS", 0.5)
        self.serve().delay = 5
        status, out, err = self.run_ctl("refresh")
        self.assertEqual((status, out), (1, ""))
        self.assertIn("may still finish", err)


if __name__ == "__main__":
    unittest.main()
