"""Durable, epoch-fenced authority ledger for the isolated synthetic server."""

from __future__ import annotations

import contextlib
import json
import hashlib
import os
import re
import sqlite3
import tempfile
import threading
from pathlib import Path
from typing import Any, Callable, Iterator, TypeVar

from Server.authority_snapshot import MAX_RECORDS, PROTOCOL_VERSION, SnapshotError, make_snapshot, validate_scope, validate_snapshot
from Server.devices import IOS_LISTENER, lookup_device


class AuthorityRejected(ValueError):
    """A request is outside the feed's current owner, producer, or epoch fence."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


Result = TypeVar("Result")
_SNAPSHOT_DIGEST = re.compile(r"sha256:[0-9a-f]{64}\Z")
_REVISION_ID = re.compile(r"rev-[A-Za-z0-9._:-]{1,124}\Z")


class SQLiteAuthorityStore:
    """SQLite authority store that can only attach to an explicit temp fixture."""

    _TEST_MARKER = "wilted-authority-sqlite-test-v1\n"

    @classmethod
    def create_synthetic_test_directory(cls, directory: Path) -> None:
        """Create a fresh, explicitly named test root and its marker."""
        root = directory.absolute()
        temp_root = Path(tempfile.gettempdir()).resolve(strict=True)
        if not root.name.startswith("wilted-authority-test-") or not root.parent.resolve(strict=True).is_relative_to(temp_root):
            raise AuthorityRejected("synthetic_directory_required")
        root.mkdir(mode=0o700, parents=False, exist_ok=False)
        marker = root / ".wilted-authority-server-test"
        marker.write_text(cls._TEST_MARKER, encoding="utf-8")
        marker.chmod(0o600)

    @classmethod
    def for_synthetic_test_directory(cls, directory: Path) -> "SQLiteAuthorityStore":
        return cls(directory)

    @classmethod
    def _verified_root(cls, directory: Path) -> Path:
        try:
            root = directory.resolve(strict=True)
        except OSError as error:
            raise AuthorityRejected("synthetic_directory_required") from error
        temp_root = Path(tempfile.gettempdir()).resolve(strict=True)
        if not root.name.startswith("wilted-authority-test-") or not root.is_relative_to(temp_root):
            raise AuthorityRejected("synthetic_directory_required")
        marker = root / ".wilted-authority-server-test"
        try:
            root_stat = root.stat()
            marker_stat = marker.lstat()
            if (not root.is_dir() or root_stat.st_uid != os.geteuid() or root_stat.st_mode & 0o077
                    or not marker.is_file() or marker.is_symlink() or marker_stat.st_uid != os.geteuid()
                    or marker_stat.st_mode & 0o077 or marker.read_text(encoding="utf-8") != cls._TEST_MARKER):
                raise AuthorityRejected("synthetic_directory_required")
        except OSError as error:
            raise AuthorityRejected("synthetic_directory_required") from error
        return root

    def __init__(self, directory: Path) -> None:
        root = self._verified_root(directory)
        self._directory = root
        self._database_path = root / "authority.sqlite3"
        if self._database_path.is_symlink():
            raise AuthorityRejected("synthetic_directory_required")
        self._lock = threading.RLock()
        self._initialize()

    def _connect(self) -> sqlite3.Connection:
        connection = sqlite3.connect(self._database_path, timeout=5, isolation_level=None)
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA foreign_keys = ON")
        connection.execute("PRAGMA synchronous = FULL")
        return connection

    def _initialize(self) -> None:
        with contextlib.closing(self._connect()) as connection:
            connection.execute("PRAGMA journal_mode = WAL")
            connection.executescript(
                """
                CREATE TABLE IF NOT EXISTS authority (
                    owner_id TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    feed_id TEXT NOT NULL,
                    producer_id TEXT NOT NULL,
                    epoch INTEGER NOT NULL,
                    protocol_version INTEGER NOT NULL,
                    phase TEXT NOT NULL,
                    transfer_id TEXT,
                    journal_id TEXT,
                    journal_generation INTEGER NOT NULL,
                    transfer_digest TEXT,
                    transfer_count INTEGER,
                    baseline_snapshot_json TEXT,
                    baseline_snapshot_digest TEXT,
                    baseline_snapshot_count INTEGER,
                    snapshot_json TEXT,
                    snapshot_digest TEXT,
                    snapshot_count INTEGER,
                    last_return_transfer_id TEXT,
                    last_return_journal_id TEXT,
                    last_return_request_generation INTEGER,
                    PRIMARY KEY (owner_id, project_id, feed_id)
                );
                CREATE TABLE IF NOT EXISTS claims (
                    claim_id TEXT PRIMARY KEY,
                    owner_id TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    feed_id TEXT NOT NULL,
                    producer_id TEXT NOT NULL,
                    epoch INTEGER NOT NULL,
                    episode_id TEXT NOT NULL,
                    intent_id TEXT NOT NULL,
                    claim_token TEXT NOT NULL,
                    status TEXT NOT NULL,
                    revision_id TEXT,
                    UNIQUE (owner_id, project_id, feed_id, epoch, episode_id, intent_id)
                );
                CREATE TABLE IF NOT EXISTS device_keys (
                    device_id TEXT PRIMARY KEY,
                    owner_id TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    public_key BLOB NOT NULL CHECK(length(public_key)=32),
                    role TEXT NOT NULL CHECK(role IN ('mac-owner','ios-listener')),
                    key_version INTEGER NOT NULL CHECK(key_version > 0),
                    revoked_at INTEGER,
                    updated_at INTEGER NOT NULL
                );
                CREATE UNIQUE INDEX IF NOT EXISTS device_public_keys_unique ON device_keys(public_key);
                CREATE TABLE IF NOT EXISTS device_key_history (
                    public_key BLOB PRIMARY KEY CHECK(length(public_key)=32),
                    device_id TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    revoked_at INTEGER
                );
                CREATE TABLE IF NOT EXISTS request_nonces (
                    device_id TEXT NOT NULL,
                    nonce TEXT NOT NULL,
                    expires_at INTEGER NOT NULL,
                    PRIMARY KEY (device_id, nonce)
                );
                """
            )
            columns = {row["name"] for row in connection.execute("PRAGMA table_info(authority)")}
            for name, type_name in (("baseline_snapshot_json", "TEXT"),
                                    ("baseline_snapshot_digest", "TEXT"),
                                    ("baseline_snapshot_count", "INTEGER")):
                if name not in columns:
                    connection.execute(f"ALTER TABLE authority ADD COLUMN {name} {type_name}")
            connection.commit()

    @contextlib.contextmanager
    def _transaction(self) -> Iterator[sqlite3.Connection]:
        # BEGIN IMMEDIATE is the linearization boundary for freeze, claim and
        # publication. No worker can slip between the phase check and commit.
        with self._lock:
            connection = self._connect()
            try:
                connection.execute("BEGIN IMMEDIATE")
                yield connection
                connection.commit()
            except BaseException:
                connection.rollback()
                raise
            finally:
                connection.close()

    def register_local_scope(self, scope: dict[str, Any]) -> None:
        """Seed one synthetic Local owner before the first transfer."""
        value = validate_scope(scope)
        with self._transaction() as connection:
            row = self._row(connection, value)
            if row is not None:
                if self._scope(row) == value and row["phase"] == "local":
                    return
                raise AuthorityRejected("scope_already_registered")
            connection.execute(
                "INSERT INTO authority(owner_id,project_id,feed_id,producer_id,epoch,protocol_version,phase,journal_generation) "
                "VALUES(?,?,?,?,?,?, 'local', 0)",
                (value["ownerID"], value["projectID"], value["feedID"], value["producerID"], value["epoch"], value["protocolVersion"]),
            )

    def seed_missing_local_scope(self, scope: dict[str, Any]) -> None:
        """Seed only a missing synthetic identity for the offline bridge."""
        value = validate_scope(scope)
        with self._transaction() as connection:
            if self._row(connection, value) is None:
                connection.execute(
                    "INSERT INTO authority(owner_id,project_id,feed_id,producer_id,epoch,protocol_version,phase,journal_generation) "
                    "VALUES(?,?,?,?,?,?, 'local', 0)",
                    (value["ownerID"], value["projectID"], value["feedID"], value["producerID"], value["epoch"], value["protocolVersion"]),
                )

    def provision_synthetic_device(self, *, device_id: str, owner_id: str, project_id: str,
                                   public_key: bytes, role: str) -> None:
        """Provision public test identity material before any offline request."""
        if (not self._directory.name.startswith("wilted-authority-test-")
                or len(public_key) != 32 or role not in {"mac-owner", "ios-listener"}):
            raise AuthorityRejected("synthetic_device_required")
        with self._transaction() as connection:
            row = connection.execute("SELECT * FROM device_keys WHERE device_id=?", (device_id,)).fetchone()
            if row is not None:
                if (row["revoked_at"] is None and
                    (row["owner_id"], row["project_id"], bytes(row["public_key"]), row["role"]) == (
                    owner_id, project_id, bytes(public_key), role
                    )):
                    return
                raise AuthorityRejected("device_already_provisioned")
            historical = connection.execute(
                "SELECT 1 FROM device_key_history WHERE public_key=?", (bytes(public_key),)
            ).fetchone()
            if historical is not None:
                raise AuthorityRejected("device_key_reused")
            connection.execute(
                "INSERT INTO device_keys(device_id,owner_id,project_id,public_key,role,key_version,revoked_at,updated_at) "
                "VALUES(?,?,?,?,?,1,NULL,0)",
                (device_id, owner_id, project_id, bytes(public_key), role),
            )
            connection.execute(
                "INSERT INTO device_key_history(public_key,device_id,created_at,revoked_at) VALUES(?,?,0,NULL)",
                (bytes(public_key), device_id),
            )

    def rejected_reply(self, request: Any, error: AuthorityRejected) -> dict[str, Any]:
        """Encode an explicit denial using the currently durable server state."""
        scope = validate_scope(request.get("scope") if isinstance(request, dict) else None)
        with self._transaction() as connection:
            return self._reply(connection, scope, accepted=False, error_code=error.code)

    @staticmethod
    def _validated_request(request: Any) -> tuple[dict[str, Any], str]:
        scope = validate_scope(request.get("scope") if isinstance(request, dict) else None)
        if (not isinstance(request, dict) or type(request.get("protocolVersion")) is not int
                or request.get("protocolVersion") != scope["protocolVersion"]):
            raise AuthorityRejected("unsupported_protocol")
        operation = request.get("operation")
        if not isinstance(operation, str):
            raise AuthorityRejected("invalid_request")
        allowed = {
            "status": {"protocolVersion", "operation", "scope"},
            "beginOptIn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID", "snapshot"},
            "activateOptIn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID", "snapshotDigest", "snapshotCount"},
            "beginReturn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID"},
            "finishReturn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID", "snapshot"},
            "claim": {"protocolVersion", "operation", "scope", "claimID", "episodeID", "intentID"},
            "publish": {"protocolVersion", "operation", "scope", "claimID", "claimToken", "revisionID"},
            "abandonClaim": {"protocolVersion", "operation", "scope", "claimID", "claimToken"},
        }.get(operation)
        if allowed is None or set(request) != allowed:
            raise AuthorityRejected("invalid_request")
        if operation in {"beginOptIn", "activateOptIn", "beginReturn", "finishReturn"}:
            SQLiteAuthorityStore._transfer_fields(request)
        if operation in {"beginOptIn", "finishReturn"}:
            validate_snapshot(request.get("snapshot"), scope)
        if operation == "activateOptIn":
            count = request.get("snapshotCount")
            if (not isinstance(request.get("snapshotDigest"), str)
                    or _SNAPSHOT_DIGEST.fullmatch(request["snapshotDigest"]) is None
                    or type(count) is not int or not 0 <= count <= MAX_RECORDS):
                raise AuthorityRejected("invalid_request")
        token_fields = {
            "claim": ("claimID", "episodeID", "intentID"),
            "publish": ("claimID", "claimToken", "revisionID"),
            "abandonClaim": ("claimID", "claimToken"),
        }.get(operation, ())
        for key in token_fields:
            SQLiteAuthorityStore._token(request.get(key), "invalid_request")
        if operation == "publish" and _REVISION_ID.fullmatch(request["revisionID"]) is None:
            raise AuthorityRejected("invalid_request")
        return scope, operation

    def _dispatch(self, connection: sqlite3.Connection, request: dict[str, Any],
                  scope: dict[str, Any], operation: str) -> dict[str, Any]:
        if operation == "status":
            row = self._require_row(connection, scope)
            return self._reply(connection, self._scope(row))
        if operation == "beginOptIn":
            return self._begin_opt_in(connection, request, scope)
        if operation == "activateOptIn":
            return self._activate_opt_in(connection, request, scope)
        if operation == "beginReturn":
            return self._begin_return(connection, request, scope)
        if operation == "finishReturn":
            return self._finish_return(connection, request, scope)
        if operation == "claim":
            return self._claim(connection, request, scope)
        if operation == "publish":
            return self._publish(connection, request, scope)
        return self._abandon_claim(connection, request, scope)

    def handle(self, request: Any) -> dict[str, Any]:
        """Run a synthetic-fixture command through the authority engine."""
        try:
            scope, operation = self._validated_request(request)
            with self._transaction() as connection:
                return self._dispatch(connection, request, scope, operation)
        except SnapshotError as error:
            raise AuthorityRejected("invalid_snapshot") from error

    def handle_authorized(self, request: Any, authorize: Callable[[sqlite3.Connection, dict[str, Any]], None]) -> dict[str, Any]:
        """Verify device state and apply the command in one SQLite transaction."""
        try:
            scope, operation = self._validated_request(request)
        except SnapshotError as error:
            raise AuthorityRejected("invalid_snapshot") from error
        rejection: Exception | None = None
        with self._transaction() as connection:
            authorize(connection, scope)
            connection.execute("SAVEPOINT authorized_business")
            try:
                result = self._dispatch(connection, request, scope, operation)
            except (AuthorityRejected, SnapshotError) as error:
                connection.execute("ROLLBACK TO SAVEPOINT authorized_business")
                connection.execute("RELEASE SAVEPOINT authorized_business")
                rejection = error
            else:
                connection.execute("RELEASE SAVEPOINT authorized_business")
        if rejection is not None:
            raise AuthorityRejected("request_denied") from rejection
        return result

    def require_current_device_scope(self, connection: sqlite3.Connection, scope: dict[str, Any],
                                    *, revocation_device_id: str | None = None) -> None:
        """Fence enrollment and narrowly scoped listener revocation to the current feed epoch."""
        value = validate_scope(scope)
        row = self._row(connection, value)
        if row is None:
            raise AuthorityRejected("unknown_scope")
        self._require_identity(row, value)
        if row["epoch"] != value["epoch"]:
            raise AuthorityRejected("stale_epoch")
        if row["phase"] in {"local", "activeCloud"}:
            return
        if row["phase"] not in {"frozenToCloud", "frozenToLocal"} or revocation_device_id is None:
            raise AuthorityRejected("authority_frozen")
        target = lookup_device(connection, revocation_device_id)
        if (target is None or target.owner_id != value["ownerID"]
                or target.project_id != value["projectID"] or target.role != IOS_LISTENER
                or target.revoked_at is not None):
            raise AuthorityRejected("authority_frozen")

    def authorized_transaction(self, action: Callable[[sqlite3.Connection], Result]) -> Result:
        """Run enrollment or lifecycle changes under the store's serial fence."""
        with self._transaction() as connection:
            return action(connection)

    def with_active_scope_transaction(
        self, scope: dict[str, Any], operation: Callable[[sqlite3.Connection, dict[str, Any], dict[str, Any]], Result]
    ) -> Result:
        """Run queue/lease work at the active-feed SQLite linearization point.

        The synchronous callback runs inside ``BEGIN IMMEDIATE`` after current
        owner, producer, feed, epoch and active-phase checks. It may update
        auxiliary worker tables on the supplied connection and should use
        ``replace_active_snapshot`` for snapshot changes. It must not await or
        perform network I/O. Activation proof columns are checked again before
        commit and cannot be changed by this primitive.
        """
        value = validate_scope(scope)
        with self._transaction() as connection:
            row = self._require_active(connection, value)
            proof = self._activation_proof(row)
            current = self._snapshot(row)
            result = operation(connection, value, current)
            final = self._row(connection, value)
            if final is None or final["phase"] != "activeCloud" or final["epoch"] != value["epoch"]:
                raise AuthorityRejected("stale_epoch")
            self._require_identity(final, value)
            if self._activation_proof(final) != proof:
                raise AuthorityRejected("activation_proof_changed")
            return result

    def is_current_active_scope_reference(self, connection: sqlite3.Connection, *, owner_id: str,
                                          project_id: str, feed_id: str,
                                          producer_id: str, epoch: int) -> bool:
        """Check another feed lease's active owner and epoch inside a transaction."""
        if not connection.in_transaction:
            raise AuthorityRejected("transaction_required")
        row = connection.execute(
            "SELECT phase,producer_id,epoch FROM authority WHERE owner_id=? AND project_id=? AND feed_id=?",
            (owner_id, project_id, feed_id),
        ).fetchone()
        return (row is not None and row["phase"] == "activeCloud"
                and row["producer_id"] == producer_id and row["epoch"] == epoch)

    def replace_active_snapshot(
        self, connection: sqlite3.Connection, scope: dict[str, Any], expected_digest: str,
        replacement: dict[str, Any]
    ) -> dict[str, Any]:
        """CAS the live snapshot on a connection from the active transaction."""
        if not connection.in_transaction:
            raise AuthorityRejected("transaction_required")
        value = validate_scope(scope)
        row = self._require_active(connection, value)
        current = self._snapshot(row)
        if current["digest"] != expected_digest:
            raise AuthorityRejected("snapshot_conflict")
        updated = validate_snapshot(replacement, value)
        cursor = connection.execute(
            "UPDATE authority SET snapshot_json=?,snapshot_digest=?,snapshot_count=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND phase='activeCloud' AND epoch=? AND snapshot_digest=?",
            (self._json(updated), updated["digest"], updated["recordCount"], value["ownerID"],
             value["projectID"], value["feedID"], value["epoch"], expected_digest),
        )
        if cursor.rowcount != 1:
            raise AuthorityRejected("snapshot_conflict")
        return updated

    @staticmethod
    def _activation_proof(row: sqlite3.Row) -> tuple[Any, ...]:
        return (row["owner_id"], row["project_id"], row["feed_id"], row["producer_id"],
                row["epoch"], row["protocol_version"], row["phase"], row["transfer_id"],
                row["journal_id"], row["journal_generation"], row["baseline_snapshot_digest"],
                row["baseline_snapshot_count"])

    def _begin_opt_in(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        journal_id, generation, transfer_id = self._transfer_fields(request)
        snapshot = validate_snapshot(request.get("snapshot"), scope)
        row = self._row(connection, scope)
        if row is None:
            raise AuthorityRejected("unknown_scope")
        self._require_identity(row, scope)
        if row["phase"] == "local":
            if scope["epoch"] != row["epoch"]:
                raise AuthorityRejected("stale_epoch")
            # Swift first durably freezes Local (generation +1), drains its
            # already admitted work, then writes the network-ready snapshot
            # (generation +2) before contacting this service.
            if scope["epoch"] != row["epoch"] or generation != row["journal_generation"] + 2:
                raise AuthorityRejected("stale_epoch")
            connection.execute(
                "UPDATE authority SET phase='frozenToCloud',transfer_id=?,journal_id=?,journal_generation=?,"
                "transfer_digest=?,transfer_count=?,snapshot_json=?,snapshot_digest=?,snapshot_count=? "
                "WHERE owner_id=? AND project_id=? AND feed_id=?",
                (transfer_id, journal_id, generation, snapshot["digest"], snapshot["recordCount"],
                 self._json(snapshot), snapshot["digest"], snapshot["recordCount"],
                 scope["ownerID"], scope["projectID"], scope["feedID"]),
            )
        elif row["phase"] in {"frozenToCloud", "activeCloud"}:
            self._require_identity(row, scope)
            expected_epoch = row["epoch"] if row["phase"] == "frozenToCloud" else row["epoch"] - 1
            if (row["transfer_id"] != transfer_id or row["journal_id"] != journal_id
                    or row["journal_generation"] != (generation if row["phase"] == "frozenToCloud" else generation + 1)
                    or scope["epoch"] != expected_epoch or row["transfer_digest"] != snapshot["digest"]
                    or row["transfer_count"] != snapshot["recordCount"]):
                raise AuthorityRejected("transfer_conflict")
        else:
            raise AuthorityRejected("authority_frozen")
        return self._reply(connection, scope, accepted=True)

    def _activate_opt_in(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        journal_id, generation, transfer_id = self._transfer_fields(request)
        row = self._row(connection, scope)
        if row is None:
            raise AuthorityRejected("unknown_scope")
        self._require_identity(row, scope)
        if row["phase"] == "activeCloud":
            if (scope["epoch"] != row["epoch"] - 1
                    or row["transfer_id"] != transfer_id or row["journal_id"] != journal_id
                    or row["journal_generation"] != generation + 1
                    or row["transfer_digest"] != request.get("snapshotDigest")
                    or row["transfer_count"] != request.get("snapshotCount")):
                raise AuthorityRejected("transfer_conflict")
            return self._reply(connection, self._scope(row), accepted=True)
        if row["phase"] != "frozenToCloud" or scope["epoch"] != row["epoch"]:
            raise AuthorityRejected("stale_epoch")
        self._require_transfer(row, journal_id, generation, transfer_id)
        if request.get("snapshotDigest") != row["transfer_digest"] or request.get("snapshotCount") != row["transfer_count"]:
            raise AuthorityRejected("snapshot_mismatch")
        if row["epoch"] >= 2**63 - 1:
            raise AuthorityRejected("stale_epoch")
        active_scope = dict(scope, epoch=row["epoch"] + 1)
        active_snapshot = self._snapshot(row)
        active_snapshot = self._rebind(active_snapshot, active_scope)
        connection.execute(
            "UPDATE authority SET phase='activeCloud',epoch=?,journal_generation=?,snapshot_json=?,snapshot_digest=?,snapshot_count=?,"
            "baseline_snapshot_json=?,baseline_snapshot_digest=?,baseline_snapshot_count=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=?",
            (active_scope["epoch"], generation + 1, self._json(active_snapshot), active_snapshot["digest"],
             active_snapshot["recordCount"], self._json(active_snapshot), active_snapshot["digest"],
             active_snapshot["recordCount"], scope["ownerID"], scope["projectID"], scope["feedID"]),
        )
        return self._reply(connection, active_scope, accepted=True)

    def _begin_return(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        journal_id, generation, transfer_id = self._transfer_fields(request)
        row = self._require_row(connection, scope)
        if row["phase"] == "frozenToLocal":
            if (row["transfer_id"] != transfer_id or row["journal_id"] != journal_id
                    or row["journal_generation"] != generation):
                raise AuthorityRejected("transfer_conflict")
            return self._reply(connection, scope, accepted=True, include_snapshot=True)
        if row["phase"] != "activeCloud" or scope["epoch"] != row["epoch"]:
            raise AuthorityRejected("stale_epoch")
        if row["journal_id"] != journal_id or row["transfer_id"] != transfer_id:
            raise AuthorityRejected("wrong_scope")
        if generation != row["journal_generation"] + 1:
            raise AuthorityRejected("stale_epoch")
        connection.execute(
            "UPDATE authority SET phase='frozenToLocal',journal_generation=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=?",
            (generation, scope["ownerID"], scope["projectID"], scope["feedID"]),
        )
        connection.execute(
            "UPDATE claims SET status='fenced' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND status='claimed'",
            (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
        )
        return self._reply(connection, scope, accepted=True, include_snapshot=True)

    def _finish_return(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        journal_id, generation, transfer_id = self._transfer_fields(request)
        snapshot = validate_snapshot(request.get("snapshot"), scope)
        row = self._row(connection, scope)
        if row is None:
            raise AuthorityRejected("unknown_scope")
        self._require_identity(row, scope)
        if row["phase"] == "local" and row["last_return_transfer_id"] == transfer_id:
            if (scope["epoch"] != row["epoch"] - 1
                    or row["last_return_journal_id"] != journal_id
                    or row["last_return_request_generation"] != generation
                    or row["snapshot_digest"] != snapshot["digest"]
                    or row["snapshot_count"] != snapshot["recordCount"]):
                raise AuthorityRejected("transfer_conflict")
            return self._reply(connection, self._scope(row), accepted=True)
        if row["phase"] != "frozenToLocal" or row["epoch"] != scope["epoch"]:
            raise AuthorityRejected("stale_epoch")
        if row["journal_id"] != journal_id or row["transfer_id"] != transfer_id:
            raise AuthorityRejected("wrong_scope")
        if generation != row["journal_generation"] + 1:
            raise AuthorityRejected("stale_epoch")
        saved_snapshot = self._snapshot(row)
        if saved_snapshot["digest"] != snapshot["digest"] or saved_snapshot != snapshot:
            raise AuthorityRejected("snapshot_mismatch")
        if row["epoch"] >= 2**63 - 1 or generation >= 2**63 - 1:
            raise AuthorityRejected("stale_epoch")
        local_scope = dict(scope, epoch=row["epoch"] + 1)
        confirmed_generation = generation + 1
        connection.execute(
            "UPDATE authority SET phase='local',epoch=?,journal_generation=?,transfer_id=NULL,"
            "transfer_digest=NULL,transfer_count=NULL,baseline_snapshot_json=NULL,baseline_snapshot_digest=NULL,"
            "baseline_snapshot_count=NULL,snapshot_json=?,snapshot_digest=?,snapshot_count=?,"
            "last_return_transfer_id=?,last_return_journal_id=?,last_return_request_generation=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=?",
            (local_scope["epoch"], confirmed_generation, self._json(snapshot), snapshot["digest"], snapshot["recordCount"],
             transfer_id, journal_id, generation, scope["ownerID"], scope["projectID"], scope["feedID"]),
        )
        return self._reply(connection, local_scope, accepted=True)

    def _claim(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        row = self._require_active(connection, scope)
        claim_id = self._token(request.get("claimID"), "invalid_request")
        episode_id = self._token(request.get("episodeID"), "invalid_request")
        intent_id = self._token(request.get("intentID"), "invalid_request")
        existing = connection.execute("SELECT * FROM claims WHERE claim_id=?", (claim_id,)).fetchone()
        if existing is not None:
            if not self._claim_matches(existing, scope, episode_id, intent_id):
                raise AuthorityRejected("claim_conflict")
            if existing["status"] == "published":
                return self._reply(connection, scope, accepted=True, claim_token=existing["claim_token"])
            if existing["status"] != "claimed":
                raise AuthorityRejected("stale_claim")
            snapshot = self._snapshot(row)
            if not self._episode_is_admitted(snapshot, episode_id):
                raise AuthorityRejected("episode_not_admitted")
            return self._reply(connection, scope, accepted=True, claim_token=existing["claim_token"])
        duplicate = connection.execute(
            "SELECT * FROM claims WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? "
            "AND claim_id<>? AND (intent_id=? OR status IN ('claimed','published'))",
            (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], episode_id,
             claim_id, intent_id),
        ).fetchone()
        if duplicate is not None:
            raise AuthorityRejected("claim_exists")
        snapshot = self._snapshot(row)
        if not self._episode_is_admitted(snapshot, episode_id):
            raise AuthorityRejected("episode_not_admitted")
        # The token is deliberately not a bearer secret. It is the opaque
        # claim identifier repeated for wire compatibility; every operation
        # still rechecks producer, epoch, phase and claim ownership inside
        # the same BEGIN IMMEDIATE transaction.
        token = claim_id
        connection.execute(
            "INSERT INTO claims(claim_id,owner_id,project_id,feed_id,producer_id,epoch,episode_id,intent_id,claim_token,status) "
            "VALUES(?,?,?,?,?,?,?,?,?,'claimed')",
            (claim_id, scope["ownerID"], scope["projectID"], scope["feedID"], scope["producerID"], scope["epoch"], episode_id, intent_id, token),
        )
        return self._reply(connection, scope, accepted=True, claim_token=token)

    def _publish(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        row = self._require_active(connection, scope)
        claim_id = self._token(request.get("claimID"), "invalid_request")
        claim_token = self._token(request.get("claimToken"), "invalid_request")
        revision_id = self._token(request.get("revisionID"), "invalid_request")
        claim = connection.execute("SELECT * FROM claims WHERE claim_id=?", (claim_id,)).fetchone()
        if claim is None or not self._claim_matches(claim, scope, claim["episode_id"], claim["intent_id"]):
            raise AuthorityRejected("stale_claim")
        if claim["claim_token"] != claim_token or claim["status"] not in {"claimed", "published"}:
            raise AuthorityRejected("stale_claim")
        if claim["status"] == "published":
            if claim["revision_id"] != revision_id:
                raise AuthorityRejected("claim_conflict")
            return self._reply(connection, scope, accepted=True)
        snapshot = self._snapshot(row)
        if not self._episode_is_admitted(snapshot, claim["episode_id"]):
            raise AuthorityRejected("episode_not_admitted")
        records = [dict(record) for record in snapshot["records"]]
        found = False
        for record in records:
            if record["kind"] == "episode" and record["id"] == claim["episode_id"]:
                record["episode"] = dict(record["episode"], preparedRevisionID=revision_id)
                found = True
                break
        if not found:
            raise AuthorityRejected("episode_not_admitted")
        updated = make_snapshot(scope, records)
        updated_row = connection.execute(
            "UPDATE authority SET snapshot_json=?,snapshot_digest=?,snapshot_count=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND phase='activeCloud' AND epoch=? AND snapshot_digest=?",
            (self._json(updated), updated["digest"], updated["recordCount"],
             scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], snapshot["digest"]),
        )
        if updated_row.rowcount != 1:
            raise AuthorityRejected("snapshot_conflict")
        connection.execute("UPDATE claims SET status='published',revision_id=? WHERE claim_id=?", (revision_id, claim_id))
        return self._reply(connection, scope, accepted=True)

    def _abandon_claim(self, connection: sqlite3.Connection, request: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        self._require_active(connection, scope)
        claim_id = self._token(request.get("claimID"), "invalid_request")
        token = self._token(request.get("claimToken"), "invalid_request")
        claim = connection.execute("SELECT * FROM claims WHERE claim_id=?", (claim_id,)).fetchone()
        if claim is None or claim["claim_token"] != token or not self._claim_matches(claim, scope, claim["episode_id"], claim["intent_id"]):
            raise AuthorityRejected("stale_claim")
        if claim["status"] == "abandoned":
            return self._reply(connection, scope, accepted=True)
        if claim["status"] != "claimed":
            raise AuthorityRejected("stale_claim")
        connection.execute("UPDATE claims SET status='abandoned' WHERE claim_id=? AND status='claimed'", (claim_id,))
        return self._reply(connection, scope, accepted=True)

    @staticmethod
    def _episode_is_admitted(snapshot: dict[str, Any], episode_id: str) -> bool:
        """Check the current live row before issuing or committing a worker result."""
        episode = next((record["episode"] for record in snapshot["records"]
                        if record["kind"] == "episode" and record["id"] == episode_id), None)
        if (episode is None or episode["eligibility"] != "eligible" or episode["decision"] == "skip"
                or episode.get("preparedRevisionID") is not None
                or episode["duplicateState"] in {"held", "same"}):
            return False
        # Same-as and unresolved rows remain local exclusions. The Mac's
        # per-row Skip/Remove and Different choices decide each identity;
        # cloud processing must not invent a representative or relink them.
        return True

    def _reply(self, connection: sqlite3.Connection, requested_scope: dict[str, Any], *, accepted: bool = True,
               include_snapshot: bool = False, claim_token: str | None = None,
               error_code: str | None = None) -> dict[str, Any]:
        row = self._row(connection, requested_scope)
        if row is None:
            state = {
                "scope": requested_scope, "phase": "local", "journalGeneration": 0,
            }
        else:
            scope = self._scope(row)
            state = {
                "scope": scope, "phase": row["phase"],
                "journalGeneration": row["journal_generation"],
            }
            if row["journal_id"] is not None:
                state["journalID"] = row["journal_id"]
            if row["phase"] != "local":
                if row["phase"] == "frozenToCloud":
                    digest_value, count_value = row["transfer_digest"], row["transfer_count"]
                else:
                    digest_value = row["baseline_snapshot_digest"] or row["transfer_digest"]
                    count_value = row["baseline_snapshot_count"] or row["transfer_count"]
                state.update({"transferID": row["transfer_id"], "snapshotDigest": digest_value,
                              "snapshotCount": count_value})
        reply: dict[str, Any] = {"protocolVersion": PROTOCOL_VERSION, "accepted": accepted, "state": state}
        if include_snapshot and row is not None:
            reply["snapshot"] = self._snapshot(row)
            state["snapshotDigest"] = reply["snapshot"]["digest"]
            state["snapshotCount"] = reply["snapshot"]["recordCount"]
        if claim_token is not None:
            reply["claimToken"] = claim_token
        if error_code is not None:
            reply["errorCode"] = error_code
        return reply

    def _require_active(self, connection: sqlite3.Connection, scope: dict[str, Any]) -> sqlite3.Row:
        row = self._require_row(connection, scope)
        if row["phase"] != "activeCloud" or row["epoch"] != scope["epoch"]:
            raise AuthorityRejected("stale_epoch")
        return row

    @staticmethod
    def _require_transfer(row: sqlite3.Row, journal_id: str, generation: int, transfer_id: str) -> None:
        if (row["journal_id"] != journal_id or row["journal_generation"] != generation
                or row["transfer_id"] != transfer_id):
            raise AuthorityRejected("transfer_conflict")

    def _require_row(self, connection: sqlite3.Connection, scope: dict[str, Any]) -> sqlite3.Row:
        row = self._row(connection, scope)
        if row is None:
            raise AuthorityRejected("unknown_scope")
        self._require_identity(row, scope)
        if row["epoch"] != scope["epoch"]:
            raise AuthorityRejected("stale_epoch")
        return row

    @staticmethod
    def _require_identity(row: sqlite3.Row, scope: dict[str, Any]) -> None:
        if (row["owner_id"] != scope["ownerID"] or row["project_id"] != scope["projectID"]
                or row["feed_id"] != scope["feedID"] or row["producer_id"] != scope["producerID"]
                or row["protocol_version"] != scope["protocolVersion"]):
            raise AuthorityRejected("wrong_scope")

    def _row(self, connection: sqlite3.Connection, scope: dict[str, Any]) -> sqlite3.Row | None:
        return connection.execute(
            "SELECT * FROM authority WHERE owner_id=? AND project_id=? AND feed_id=?",
            (scope["ownerID"], scope["projectID"], scope["feedID"]),
        ).fetchone()

    @staticmethod
    def _scope(row: sqlite3.Row) -> dict[str, Any]:
        return {"ownerID": row["owner_id"], "projectID": row["project_id"], "producerID": row["producer_id"],
                "feedID": row["feed_id"], "epoch": row["epoch"], "protocolVersion": row["protocol_version"]}

    def _snapshot(self, row: sqlite3.Row) -> dict[str, Any]:
        if row["snapshot_json"] is None:
            raise AuthorityRejected("snapshot_missing")
        try:
            return validate_snapshot(json.loads(row["snapshot_json"]))
        except (json.JSONDecodeError, SnapshotError) as error:
            raise AuthorityRejected("snapshot_corrupt") from error

    @staticmethod
    def _rebind(snapshot: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any]:
        return make_snapshot(scope, snapshot["records"])

    @staticmethod
    def _json(value: dict[str, Any]) -> str:
        return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)

    @staticmethod
    def _transfer_fields(request: dict[str, Any]) -> tuple[str, int, str]:
        journal_id = SQLiteAuthorityStore._token(request.get("journalID"), "invalid_request")
        generation = request.get("journalGeneration")
        transfer_id = SQLiteAuthorityStore._token(request.get("transferID"), "invalid_request")
        if type(generation) is not int or generation <= 0 or generation >= 2**63:
            raise AuthorityRejected("invalid_request")
        return journal_id, generation, transfer_id

    @staticmethod
    def _token(value: Any, code: str) -> str:
        if not isinstance(value, str) or not value or len(value.encode("utf-8")) > 128 or any(ord(ch) < 32 for ch in value):
            raise AuthorityRejected(code)
        return value

    @staticmethod
    def _claim_matches(claim: sqlite3.Row, scope: dict[str, Any], episode_id: str, intent_id: str) -> bool:
        return (claim["owner_id"] == scope["ownerID"] and claim["project_id"] == scope["projectID"]
                and claim["feed_id"] == scope["feedID"] and claim["producer_id"] == scope["producerID"]
                and claim["epoch"] == scope["epoch"] and claim["episode_id"] == episode_id
                and claim["intent_id"] == intent_id)
