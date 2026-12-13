from datetime import datetime
from typing import Optional
from sqlalchemy import String, Integer, DateTime, Boolean
from sqlalchemy.orm import Mapped, mapped_column

from ..core.database import Base

class User(Base):
    __tablename__ = "users"

    id: Mapped[int] = mapped_column(Integer, primary_key=True, index=True)
    email: Mapped[str] = mapped_column(String, unique=True, index=True, nullable=False)
    username: Mapped[str] = mapped_column(String, unique=True, index=True, nullable=False)
    password_hash: Mapped[str] = mapped_column(String, nullable=False)

    bio: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    avatar_url: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    birthday: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    public_key: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    reset_otp: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    reset_otp_expires_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    google_id: Mapped[Optional[str]] = mapped_column(String, unique=True, index=True, nullable=True)

    # Two-Factor Authentication (2FA)
    is_2fa_enabled: Mapped[bool] = mapped_column(Boolean, default=False)
    two_factor_method: Mapped[str] = mapped_column(String, default="totp")  # "totp", "email"
    totp_secret: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    backup_codes: Mapped[Optional[str]] = mapped_column(String, nullable=True)  # JSON-encoded array of SHA-256 hashes
    email_2fa_otp: Mapped[Optional[str]] = mapped_column(String, nullable=True)
    email_2fa_expires_at: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
    last_totp_time_step: Mapped[Optional[int]] = mapped_column(Integer, nullable=True)
    token_version: Mapped[int] = mapped_column(Integer, default=1, nullable=False)
    last_seen: Mapped[Optional[datetime]] = mapped_column(DateTime, nullable=True)
