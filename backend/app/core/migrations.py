from datetime import datetime, timezone
from typing import Callable, List, Tuple
from sqlalchemy import inspect, text
from sqlalchemy.engine import Connection, Engine

from .database import Base


def _migration_v1_baseline(conn: Connection, target_engine: Engine) -> None:
    """Idempotent baseline column reconciliation for pre-existing tables."""
    inspector = inspect(conn)
    is_sqlite = target_engine.url.drivername.startswith("sqlite")
    bool_default = "0" if is_sqlite else "FALSE"

    if inspector.has_table("messages"):
        msg_cols = {c["name"] for c in inspector.get_columns("messages")}
        if "is_edited" not in msg_cols:
            conn.execute(text(f"ALTER TABLE messages ADD COLUMN is_edited BOOLEAN DEFAULT {bool_default};"))
        if "nonce" not in msg_cols:
            conn.execute(text("ALTER TABLE messages ADD COLUMN nonce TEXT;"))
        if "is_encrypted" not in msg_cols:
            conn.execute(text(f"ALTER TABLE messages ADD COLUMN is_encrypted BOOLEAN DEFAULT {bool_default};"))

    if inspector.has_table("users"):
        user_cols = {c["name"] for c in inspector.get_columns("users")}
        if "public_key" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN public_key TEXT;"))
        if "avatar_url" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN avatar_url TEXT;"))
        if "reset_otp" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN reset_otp TEXT;"))
        if "reset_otp_expires_at" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN reset_otp_expires_at TIMESTAMP;"))
        if "is_2fa_enabled" not in user_cols:
            conn.execute(text(f"ALTER TABLE users ADD COLUMN is_2fa_enabled BOOLEAN DEFAULT {bool_default};"))
        if "two_factor_method" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN two_factor_method TEXT DEFAULT 'totp';"))
        if "totp_secret" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN totp_secret TEXT;"))
        if "backup_codes" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN backup_codes TEXT;"))
        if "email_2fa_otp" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN email_2fa_otp TEXT;"))
        if "email_2fa_expires_at" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN email_2fa_expires_at TIMESTAMP;"))
        if "last_totp_time_step" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN last_totp_time_step INTEGER;"))
        if "google_id" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN google_id TEXT;"))
        if "last_seen" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN last_seen TIMESTAMP;"))

    if inspector.has_table("media"):
        media_cols = {c["name"] for c in inspector.get_columns("media")}
        if "is_encrypted" not in media_cols:
            conn.execute(text(f"ALTER TABLE media ADD COLUMN is_encrypted BOOLEAN DEFAULT {bool_default};"))
        if "is_view_once" not in media_cols:
            conn.execute(text(f"ALTER TABLE media ADD COLUMN is_view_once BOOLEAN DEFAULT {bool_default};"))
        if "is_expired" not in media_cols:
            conn.execute(text(f"ALTER TABLE media ADD COLUMN is_expired BOOLEAN DEFAULT {bool_default};"))
        if "viewed_at" not in media_cols:
            conn.execute(text("ALTER TABLE media ADD COLUMN viewed_at TIMESTAMP;"))
        if "encrypted_media_key" not in media_cols:
            conn.execute(text("ALTER TABLE media ADD COLUMN encrypted_media_key TEXT;"))
        if "encryption_nonce" not in media_cols:
            conn.execute(text("ALTER TABLE media ADD COLUMN encryption_nonce TEXT;"))
        if "ciphertext_hash" not in media_cols:
            conn.execute(text("ALTER TABLE media ADD COLUMN ciphertext_hash TEXT;"))

    if inspector.has_table("diary_memories"):
        dm_cols = {c["name"] for c in inspector.get_columns("diary_memories")}
        if "is_encrypted" not in dm_cols:
            conn.execute(text(f"ALTER TABLE diary_memories ADD COLUMN is_encrypted BOOLEAN DEFAULT {bool_default};"))
        if "content_nonce" not in dm_cols:
            conn.execute(text("ALTER TABLE diary_memories ADD COLUMN content_nonce TEXT;"))
        if "photo_nonce" not in dm_cols:
            conn.execute(text("ALTER TABLE diary_memories ADD COLUMN photo_nonce TEXT;"))

    if inspector.has_table("connection_pins"):
        pin_cols = {c["name"] for c in inspector.get_columns("connection_pins")}
        if "created_at" not in pin_cols:
            conn.execute(text("ALTER TABLE connection_pins ADD COLUMN created_at TIMESTAMP;"))
        if "expires_at" not in pin_cols:
            conn.execute(text("ALTER TABLE connection_pins ADD COLUMN expires_at TIMESTAMP;"))
        if "is_consumed" not in pin_cols:
            conn.execute(text(f"ALTER TABLE connection_pins ADD COLUMN is_consumed BOOLEAN DEFAULT {bool_default};"))

    if inspector.has_table("call_sessions"):
        call_cols = {c["name"] for c in inspector.get_columns("call_sessions")}
        if "rejection_reason" not in call_cols:
            conn.execute(text("ALTER TABLE call_sessions ADD COLUMN rejection_reason TEXT;"))
        if "ended_reason" not in call_cols:
            conn.execute(text("ALTER TABLE call_sessions ADD COLUMN ended_reason TEXT;"))


def _migration_v2_biometric_auth(conn: Connection, target_engine: Engine) -> None:
    """Adds token_version and ensures biometric credential/challenge columns and indexes exist."""
    inspector = inspect(conn)
    if inspector.has_table("users"):
        user_cols = {c["name"] for c in inspector.get_columns("users")}
        if "token_version" not in user_cols:
            conn.execute(text("ALTER TABLE users ADD COLUMN token_version INTEGER NOT NULL DEFAULT 1;"))


MIGRATIONS: List[Tuple[int, str, Callable[[Connection, Engine], None]]] = [
    (1, "baseline_schema_columns", _migration_v1_baseline),
    (2, "biometric_auth_and_token_version", _migration_v2_biometric_auth),
]


def run_versioned_migrations(target_engine: Engine) -> List[int]:
    """
    Safely creates any missing tables (preserving existing data) and applies
    unapplied versioned migrations recorded in schema_migrations.
    Returns a list of newly applied migration version numbers.
    """
    # Ensure ORM models are imported before create_all
    from .. import models  # noqa: F401

    Base.metadata.create_all(bind=target_engine)
    applied_now: List[int] = []

    with target_engine.begin() as conn:
        existing_rows = conn.execute(text("SELECT version FROM schema_migrations")).fetchall()
        applied_versions = {int(row[0]) for row in existing_rows}

        for version, name, fn in MIGRATIONS:
            if version in applied_versions:
                continue
            fn(conn, target_engine)
            conn.execute(
                text(
                    "INSERT INTO schema_migrations (version, name, applied_at) "
                    "VALUES (:version, :name, :applied_at)"
                ),
                {
                    "version": version,
                    "name": name,
                    "applied_at": datetime.now(timezone.utc),
                },
            )
            applied_now.append(version)

    return applied_now
