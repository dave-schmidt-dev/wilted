"""Bounded change journal for the authenticated listener catalog."""

from __future__ import annotations

import sqlite3

from Server.store import ensure_schema


_HISTORY_PER_FEED = 10_000


def ensure_catalog_schema(connection: sqlite3.Connection) -> None:
    """Install scoped catalog change and deletion records on the feed ledger."""
    if not connection.in_transaction:
        raise RuntimeError("catalog schema requires a transaction")
    ensure_schema(connection)
    connection.execute(
        """CREATE TABLE IF NOT EXISTS cloud_catalog_events (
        event_id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL,
        epoch INTEGER NOT NULL, episode_id TEXT NOT NULL, event_kind TEXT NOT NULL)"""
    )
    connection.execute(
        "CREATE INDEX IF NOT EXISTS cloud_catalog_scope_event_idx "
        "ON cloud_catalog_events(owner_id,project_id,feed_id,epoch,event_id)"
    )
    connection.execute(
        """CREATE TABLE IF NOT EXISTS cloud_catalog_order (
        server_sequence INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL,
        producer_id TEXT NOT NULL, episode_id TEXT NOT NULL,
        UNIQUE(owner_id,project_id,feed_id,producer_id,episode_id))"""
    )
    connection.execute(
        """CREATE TABLE IF NOT EXISTS cloud_catalog_tombstones (
        owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL,
        epoch INTEGER NOT NULL, episode_id TEXT NOT NULL, event_id INTEGER NOT NULL,
        reason TEXT NOT NULL,
        PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id))"""
    )
    connection.execute(
        """CREATE TABLE IF NOT EXISTS cloud_catalog_initialized (
        owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
        initialized_event INTEGER NOT NULL,
        PRIMARY KEY(owner_id,project_id,feed_id,epoch))"""
    )
    connection.execute(
        """CREATE TABLE IF NOT EXISTS cloud_listener_operations (
        operation_sequence INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL,
        producer_id TEXT NOT NULL, operation_id TEXT NOT NULL, episode_id TEXT NOT NULL,
        revision_id TEXT NOT NULL, expected_epoch INTEGER NOT NULL, accepted_epoch INTEGER NOT NULL,
        action TEXT NOT NULL, result_code TEXT NOT NULL, receipt_json TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        UNIQUE(owner_id,project_id,operation_id))"""
    )
    connection.execute(
        "CREATE INDEX IF NOT EXISTS cloud_listener_episode_idx ON cloud_listener_operations "
        "(owner_id,project_id,feed_id,producer_id,episode_id,accepted_epoch,created_at_ms)"
    )
    statements = (
        f"""
        CREATE TRIGGER IF NOT EXISTS cloud_catalog_insert AFTER INSERT ON feed_catalog BEGIN
          INSERT OR IGNORE INTO cloud_catalog_order(owner_id,project_id,feed_id,producer_id,episode_id)
          SELECT NEW.owner_id,NEW.project_id,NEW.feed_id,producer_id,NEW.episode_id FROM feed_state
          WHERE owner_id=NEW.owner_id AND project_id=NEW.project_id
            AND feed_id=NEW.feed_id AND epoch=NEW.epoch;
          INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind)
          VALUES(NEW.owner_id,NEW.project_id,NEW.feed_id,NEW.epoch,NEW.episode_id,'row');
          DELETE FROM cloud_catalog_events WHERE event_id IN (
            SELECT event_id FROM cloud_catalog_events WHERE owner_id=NEW.owner_id
              AND project_id=NEW.project_id AND feed_id=NEW.feed_id AND epoch=NEW.epoch
            ORDER BY event_id DESC LIMIT -1 OFFSET {_HISTORY_PER_FEED});
        END;
        """,
        f"""
        CREATE TRIGGER IF NOT EXISTS cloud_catalog_update AFTER UPDATE ON feed_catalog BEGIN
          INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind)
          VALUES(NEW.owner_id,NEW.project_id,NEW.feed_id,NEW.epoch,NEW.episode_id,'row');
          DELETE FROM cloud_catalog_events WHERE event_id IN (
            SELECT event_id FROM cloud_catalog_events WHERE owner_id=NEW.owner_id
              AND project_id=NEW.project_id AND feed_id=NEW.feed_id AND epoch=NEW.epoch
            ORDER BY event_id DESC LIMIT -1 OFFSET {_HISTORY_PER_FEED});
        END;
        """,
        f"""
        CREATE TRIGGER IF NOT EXISTS cloud_catalog_delete AFTER DELETE ON feed_catalog BEGIN
          INSERT OR IGNORE INTO cloud_catalog_order(owner_id,project_id,feed_id,producer_id,episode_id)
          SELECT OLD.owner_id,OLD.project_id,OLD.feed_id,producer_id,OLD.episode_id FROM feed_state
          WHERE owner_id=OLD.owner_id AND project_id=OLD.project_id
            AND feed_id=OLD.feed_id AND epoch=OLD.epoch;
          INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind)
          VALUES(OLD.owner_id,OLD.project_id,OLD.feed_id,OLD.epoch,OLD.episode_id,'deleted');
          INSERT OR REPLACE INTO cloud_catalog_tombstones(owner_id,project_id,feed_id,epoch,episode_id,event_id,reason)
          SELECT OLD.owner_id,OLD.project_id,OLD.feed_id,OLD.epoch,OLD.episode_id,event_id,'removed'
          FROM cloud_catalog_events WHERE owner_id=OLD.owner_id AND project_id=OLD.project_id
            AND feed_id=OLD.feed_id AND epoch=OLD.epoch AND episode_id=OLD.episode_id
          ORDER BY event_id DESC LIMIT 1;
          DELETE FROM cloud_catalog_events WHERE event_id IN (
            SELECT event_id FROM cloud_catalog_events WHERE owner_id=OLD.owner_id
              AND project_id=OLD.project_id AND feed_id=OLD.feed_id AND epoch=OLD.epoch
            ORDER BY event_id DESC LIMIT -1 OFFSET {_HISTORY_PER_FEED});
        END;
        """,
        f"""
        CREATE TRIGGER IF NOT EXISTS cloud_revision_insert AFTER INSERT ON feed_revisions BEGIN
          INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind)
          VALUES(NEW.owner_id,NEW.project_id,NEW.feed_id,NEW.epoch,NEW.episode_id,'row');
          DELETE FROM cloud_catalog_events WHERE event_id IN (
            SELECT event_id FROM cloud_catalog_events WHERE owner_id=NEW.owner_id
              AND project_id=NEW.project_id AND feed_id=NEW.feed_id AND epoch=NEW.epoch
            ORDER BY event_id DESC LIMIT -1 OFFSET {_HISTORY_PER_FEED});
        END;
        """,
    )
    for statement in statements:
        connection.execute(statement)


def initialize_catalog_scope(connection: sqlite3.Connection, scope: dict[str, object]) -> None:
    """Seed a nonzero initial watermark for rows published before triggers existed."""
    connection.execute(
        "INSERT OR IGNORE INTO cloud_catalog_order(owner_id,project_id,feed_id,producer_id,episode_id) "
        "SELECT c.owner_id,c.project_id,c.feed_id,f.producer_id,c.episode_id FROM feed_catalog c "
        "JOIN feed_state f ON f.owner_id=c.owner_id AND f.project_id=c.project_id "
        "AND f.feed_id=c.feed_id AND f.epoch=c.epoch "
        "WHERE c.owner_id=? AND c.project_id=? AND c.feed_id=? "
        "ORDER BY c.epoch,c.sequence,c.episode_id",
        (scope["ownerID"], scope["projectID"], scope["feedID"]),
    )
    connection.execute(
        "INSERT OR IGNORE INTO cloud_catalog_order(owner_id,project_id,feed_id,producer_id,episode_id) "
        "SELECT t.owner_id,t.project_id,t.feed_id,f.producer_id,t.episode_id "
        "FROM cloud_catalog_tombstones t JOIN feed_state f ON f.owner_id=t.owner_id "
        "AND f.project_id=t.project_id AND f.feed_id=t.feed_id AND f.epoch=t.epoch "
        "WHERE t.owner_id=? AND t.project_id=? AND t.feed_id=? ORDER BY t.epoch,t.event_id,t.episode_id",
        (scope["ownerID"], scope["projectID"], scope["feedID"]),
    )
    identity = (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"])
    marker = connection.execute(
        "SELECT 1 FROM cloud_catalog_initialized WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        identity,
    ).fetchone()
    if marker is not None:
        return
    connection.execute(
        "INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind) "
        "VALUES(?,?,?,?,'','baseline')", identity,
    )
    connection.execute(
        "INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind) "
        "SELECT owner_id,project_id,feed_id,epoch,episode_id,'row' FROM feed_catalog "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        identity,
    )
    connection.execute(
        "INSERT INTO cloud_catalog_initialized(owner_id,project_id,feed_id,epoch,initialized_event) "
        "SELECT ?,?,?,?,COALESCE(MAX(event_id),0) FROM cloud_catalog_events "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        (*identity, *identity),
    )


def ensure_episode_order(connection: sqlite3.Connection, scope: dict[str, object], episode_id: str) -> int:
    """Persist one stable order number for an episode across epochs."""
    if not connection.in_transaction:
        raise RuntimeError("episode order requires a transaction")
    key = (scope["ownerID"], scope["projectID"], scope["feedID"], scope["producerID"], episode_id)
    connection.execute(
        "INSERT OR IGNORE INTO cloud_catalog_order(owner_id,project_id,feed_id,producer_id,episode_id) "
        "VALUES(?,?,?,?,?)", key,
    )
    row = connection.execute(
        "SELECT server_sequence FROM cloud_catalog_order WHERE owner_id=? AND project_id=? "
        "AND feed_id=? AND producer_id=? AND episode_id=?", key,
    ).fetchone()
    if row is None:
        raise RuntimeError("episode order was not persisted")
    return int(row["server_sequence"])
