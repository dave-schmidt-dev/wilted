"""Private stdin/stdout transport for real Swift-to-Python auth tests."""

from __future__ import annotations

import argparse
import base64
import json
import re
import signal
import sys
from pathlib import Path
from typing import Any

from Server.api import APIService
from Server.authority_store import SQLiteAuthorityStore
from Server.bridge_journey import CloudJourney, IOS_DEVICE, MAC_DEVICE
from Server.devices import MAC_OWNER
from Server.ingress import IngressRejected, decode_bridge_request
from Server.pilot_fixture import JourneyControlRejected
from Server.tokens import SyntheticTokenVerifier


MAX_LINE_BYTES = 3_000_000
_B64URL = re.compile(r"[A-Za-z0-9_-]{43}\Z")
_TEST_DEVICES = {MAC_DEVICE: MAC_OWNER, IOS_DEVICE: "ios-listener"}


def _public_key(value: Any) -> bytes:
    if not isinstance(value, str) or not _B64URL.fullmatch(value):
        raise ValueError("invalid test setup")
    decoded = base64.urlsafe_b64decode(value + "=")
    if len(decoded) != 32 or base64.urlsafe_b64encode(decoded).decode("ascii").rstrip("=") != value:
        raise ValueError("invalid test setup")
    return decoded


def _read_line(stream, *, maximum: int = MAX_LINE_BYTES) -> bytes:
    raw = stream.readline(maximum + 1)
    if not raw or len(raw) > maximum or not raw.endswith(b"\n"):
        raise ValueError("invalid stdin frame")
    return raw[:-1]


def _json_line(value: Any) -> None:
    encoded = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"),
                         allow_nan=False).encode("utf-8")
    sys.stdout.buffer.write(encoded + b"\n")
    sys.stdout.buffer.flush()


def _setup(value: Any, *, store_dir: Path) -> APIService:
    if store_dir != Path("/work/wilted-authority-test-cloud-interop"):
        raise ValueError("invalid test store")
    if not isinstance(value, dict) or set(value) != {"issuerPublicKey", "deviceKeys"}:
        raise ValueError("invalid test setup")
    public_keys = value["deviceKeys"]
    if (not isinstance(public_keys, dict) or MAC_DEVICE not in public_keys
            or not set(public_keys) <= set(_TEST_DEVICES)):
        raise ValueError("invalid test setup")
    fixture_path = Path(__file__).parent / "tests" / "fixtures" / "authority.json"
    fixture = json.loads(fixture_path.read_text(encoding="utf-8"))
    scope = fixture["snapshot"]["scope"]
    SQLiteAuthorityStore.create_synthetic_test_directory(store_dir)
    store = SQLiteAuthorityStore.for_synthetic_test_directory(store_dir)
    store.seed_missing_local_scope(scope)
    for device_id, encoded_key in public_keys.items():
        store.provision_synthetic_device(device_id=device_id, owner_id=scope["ownerID"],
                                         project_id=scope["projectID"],
                                         public_key=_public_key(encoded_key), role=_TEST_DEVICES[device_id])
    verifier = SyntheticTokenVerifier(_public_key(value["issuerPublicKey"]))
    return APIService(store, verifier, project_id=scope["projectID"])


def _setup_journey(value: Any, *, store_dir: Path) -> CloudJourney:
    if store_dir != Path("/work/wilted-authority-test-cloud-interop"):
        raise ValueError("invalid test store")
    if not isinstance(value, dict) or set(value) != {"issuerPublicKey", "deviceKeys"}:
        raise ValueError("invalid test setup")
    public_keys = value["deviceKeys"]
    if not isinstance(public_keys, dict) or set(public_keys) != set(_TEST_DEVICES):
        raise ValueError("invalid test setup")
    return CloudJourney({
        "issuerPublicKey": _public_key(value["issuerPublicKey"]),
        "deviceKeys": {device_id: _public_key(encoded) for device_id, encoded in public_keys.items()},
    }, sample_path=Path("/fixture/sample.raw"), model_dir=Path("/model"))


def main() -> int:
    signal.alarm(300)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store-dir", required=True, type=Path)
    parser.add_argument("--cloud-journey", action="store_true")
    args = parser.parse_args()
    journey = None
    try:
        setup_value = json.loads(_read_line(sys.stdin.buffer))
        if args.cloud_journey:
            journey = _setup_journey(setup_value, store_dir=args.store_dir)
            service = journey.service
            _json_line(journey.evidence)
        else:
            service = _setup(setup_value, store_dir=args.store_dir)
            _json_line({"ready": True})
        while raw := sys.stdin.buffer.readline(MAX_LINE_BYTES + 1):
            if len(raw) > MAX_LINE_BYTES or not raw.endswith(b"\n"):
                raise ValueError("invalid stdin frame")
            try:
                value = json.loads(raw, object_pairs_hook=_unique_pairs)
                if args.cloud_journey and isinstance(value, dict) and "control" in value:
                    try:
                        _json_line(journey.controls.apply(value))
                    except JourneyControlRejected as error:
                        _json_line({"accepted": False, "control": value.get("control"),
                                    "errorCode": str(error)})
                    except Exception as error:
                        # The reply stays generic; the test log says what broke. All input is synthetic.
                        print(f"cloud-journey.control.failed {type(error).__name__}: {error}",
                              file=sys.stderr, flush=True)
                        _json_line({"accepted": False, "control": value.get("control"),
                                    "errorCode": "journey_control_failed"})
                    continue
                request = decode_bridge_request(value)
                response = service.handle(request)
                _json_line({
                    "status": response.status,
                    "headers": [[name, item] for name, item in getattr(response, "headers", ())],
                    "body": base64.urlsafe_b64encode(response.body).decode("ascii").rstrip("="),
                })
            except (ValueError, TypeError, json.JSONDecodeError, IngressRejected):
                _json_line({"status": 400, "headers": [], "body": "eyJhY2NlcHRlZCI6ZmFsc2UsImVycm9yQ29kZSI6ImludmFsaWRfcmVxdWVzdCIsInByb3RvY29sVmVyc2lvbiI6MX0"})
        return 0
    except (ValueError, OSError, json.JSONDecodeError, SQLiteError):
        sys.stdout.buffer.write(b'{"ready":false}\n')
        sys.stdout.buffer.flush()
        return 2
    finally:
        if journey is not None:
            journey.close()


def _unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    value: dict[str, Any] = {}
    for key, child in pairs:
        if key in value:
            raise ValueError("duplicate frame key")
        value[key] = child
    return value


try:
    import sqlite3 as _sqlite3
    SQLiteError = _sqlite3.Error
except ImportError:  # pragma: no cover - CPython always supplies sqlite3
    SQLiteError = OSError


if __name__ == "__main__":
    raise SystemExit(main())
