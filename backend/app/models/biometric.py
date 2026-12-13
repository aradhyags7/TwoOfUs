from datetime import datetime
from typing import Optional
from sqlalchemy import String, Integer, DateTime, Boolean, ForeignKey, Text, Index
from sqlalchemy.orm import Mapped, mapped_column

from ..core.database import Base


class SchemaMigration(Base):
    __tablename__ = "schema_migrations"

    version: Mapped[int] = mapped_column(Integer, primary_key=True)
    name: Mapped[str] = mapped_column(String(128), nullable=False)
    applied_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)


class BiometricCredential(Base):
    __tablename__ = "biometric_credentials"
    __table_args__ = (
        Index("ix_bio_cred_user_active", "user_id", "is_active"),
        Index("ix_bio_cred_user_device", "user_id", "device_id"),
    )

    id: Mapped[int] = mapped_column(Integer, primary_key=True, index=True)
    user_id: Mapped[int] = mapped_column(
        Integer,
        ForeignKey("users.id", ondelete="CASCADE"),
        nullable=False,
        index=True,
    )
    credential_id: Mapped[str] = mapped_column(String(64), unique=True, nullable=False, index=True)
    device_id: Mapped[str] = mapped_column(String(128), nullable=False, index=True)
    device_name: Mapped[str] = mapped_column(String(128), nullable=False)
    platform: Mapped[str] = mapped_column(String(32), nullable=False)  # "android" | "ios"
    key_algorithm: Mapped[str] = mapped_column(String(32), default="ECDSA_P256_SHA256", nullable=False)
    public_key_spki: Mapped[str] = mapped_column(Text, nullable=False)

    # Server-evaluated hardware attestation status (never blindly mirrors client booleans)
    attestation_status: Mapped[str] = mapped_column(String(64), default="unverified", nullable=False)
    attestation_security_level: Mapped[Optional[str]] = mapped_column(String(32), nullable=True)
    attestation_verified_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)

    status: Mapped[str] = mapped_column(String(32), default="active", nullable=False)
    is_active: Mapped[bool] = mapped_column(Boolean, default=True, nullable=False, index=True)
    created_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)
    last_used_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    revoked_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    revocation_reason: Mapped[Optional[str]] = mapped_column(String(128), nullable=True)


class BiometricChallenge(Base):
    __tablename__ = "biometric_challenges"
    __table_args__ = (
        Index("ix_bio_chal_cred_purpose", "credential_id", "purpose"),
    )

    id: Mapped[str] = mapped_column(String(64), primary_key=True)
    user_id: Mapped[int] = mapped_column(
        Integer,
        ForeignKey("users.id", ondelete="CASCADE"),
        nullable=False,
        index=True,
    )
    credential_id: Mapped[str] = mapped_column(String(64), nullable=False, index=True)
    purpose: Mapped[str] = mapped_column(String(32), nullable=False)  # "enroll" | "login"
    app_id: Mapped[str] = mapped_column(String(32), default="twoofus", nullable=False)
    nonce_b64: Mapped[str] = mapped_column(String(64), nullable=False)
    challenge_payload: Mapped[str] = mapped_column(Text, nullable=False)

    # Pending enrollment metadata (only populated for purpose == "enroll")
    device_id: Mapped[Optional[str]] = mapped_column(String(128), nullable=True)
    device_name: Mapped[Optional[str]] = mapped_column(String(128), nullable=True)
    platform: Mapped[Optional[str]] = mapped_column(String(32), nullable=True)

    created_at: Mapped[datetime] = mapped_column(DateTime, nullable=False)
    expires_at: Mapped[datetime] = mapped_column(DateTime, nullable=False, index=True)
    consumed_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
