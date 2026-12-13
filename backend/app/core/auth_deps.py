import hmac
from datetime import datetime, timezone
from fastapi import Depends, HTTPException, Request
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy.orm import Session

from .config import settings
from .database import get_db
from .security import decode_access_token
from ..models import BiometricCredential, User

REAUTH_WINDOW_SECONDS = 300  # 5 minutes

security = HTTPBearer()


def is_production_env() -> bool:
    return settings.is_production()


def enforce_production_https(request: Request) -> None:
    """Reject non-HTTPS authentication traffic when running in production."""
    if not is_production_env():
        return
    forwarded_proto = (request.headers.get("x-forwarded-proto") or "").split(",")[0].strip().lower()
    scheme = forwarded_proto or request.url.scheme.lower()
    if scheme != "https":
        raise HTTPException(
            status_code=403,
            detail="HTTPS is required for authentication requests in production.",
        )


def validate_session_claims(payload: dict, db: Session) -> User:
    """
    Validates JWT subject, token_version, biometric credential revocation state,
    and strict Android attestation enforcement for active sessions.
    """
    if not payload or not payload.get("sub"):
        raise HTTPException(status_code=401, detail="Invalid token")
    try:
        user_id = int(payload["sub"])
    except (TypeError, ValueError):
        raise HTTPException(status_code=401, detail="Invalid token")

    user = db.query(User).filter(User.id == user_id).first()
    if not user:
        raise HTTPException(status_code=401, detail="Invalid token")

    current_ver = int(getattr(user, "token_version", 1) or 1)
    token_ver = payload.get("ver")
    if token_ver is not None:
        try:
            if int(token_ver) != current_ver:
                raise HTTPException(
                    status_code=401,
                    detail="Session expired or revoked. Please sign in again.",
                )
        except (TypeError, ValueError):
            raise HTTPException(status_code=401, detail="Invalid token")
    elif current_ver > 1:
        raise HTTPException(
            status_code=401,
            detail="Session expired or revoked. Please sign in again.",
        )

    cred_id = payload.get("cred_id")
    if cred_id:
        cred = (
            db.query(BiometricCredential)
            .filter(
                BiometricCredential.credential_id == str(cred_id),
                BiometricCredential.user_id == user.id,
                BiometricCredential.is_active.is_(True),
                BiometricCredential.revoked_at.is_(None),
            )
            .first()
        )
        if not cred:
            raise HTTPException(
                status_code=401,
                detail="Biometric session revoked. Please sign in again.",
            )
        if (
            settings.ANDROID_REQUIRE_ATTESTATION
            and str(cred.platform).lower() == "android"
            and str(cred.attestation_status) not in ("verified_tee", "verified_strongbox")
        ):
            raise HTTPException(
                status_code=401,
                detail="Biometric credential does not meet production Android hardware attestation policy. Please re-enroll.",
            )

    return user


def get_current_user(
    credentials: HTTPAuthorizationCredentials = Depends(security),
    db: Session = Depends(get_db),
):
    token = credentials.credentials
    payload = decode_access_token(token)

    if payload is None:
        raise HTTPException(status_code=401, detail="Invalid token")

    token_type = payload.get("type")
    if token_type == "2fa_pending":
        raise HTTPException(status_code=401, detail="Two-factor authentication required")
    if token_type == "biometric_reauth":
        raise HTTPException(status_code=401, detail="Invalid token type")

    validate_session_claims(payload, db)
    return payload


def require_recent_full_auth(
    request: Request,
    current_user: dict = Depends(get_current_user),
    db: Session = Depends(get_db),
) -> dict:
    """
    Requires either a dedicated short-lived session-bound X-Reauth-Token issued
    by POST /auth/reauthenticate, or a recent non-biometric full authentication
    (within 5 minutes).
    """
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    now_ts = int(datetime.now(timezone.utc).timestamp())

    reauth_token = request.headers.get("X-Reauth-Token")
    if reauth_token:
        reauth_payload = decode_access_token(
            reauth_token.strip(),
            audience="twoofus:biometric-reauth",
        )
        if (
            not reauth_payload
            or reauth_payload.get("type") != "biometric_reauth"
            or reauth_payload.get("aud") != "twoofus:biometric-reauth"
            or reauth_payload.get("purpose") != "biometric_management"
            or str(reauth_payload.get("sub")) != str(user_id)
        ):
            raise HTTPException(
                status_code=403,
                detail="Invalid or expired reauthentication token. Please reauthenticate.",
            )

        reauth_amr = reauth_payload.get("amr") or []
        if "biometric" in reauth_amr:
            raise HTTPException(
                status_code=403,
                detail="Biometric tokens cannot satisfy full reauthentication.",
            )

        # Session binding: if either bearer session or reauth token includes sid, require exact match
        session_sid = current_user.get("sid")
        reauth_sid = reauth_payload.get("sid")
        if session_sid or reauth_sid:
            if not session_sid or not reauth_sid or not hmac.compare_digest(
                str(session_sid), str(reauth_sid)
            ):
                raise HTTPException(
                    status_code=403,
                    detail="Reauthentication token does not belong to this active session.",
                )

        try:
            r_auth_time = int(reauth_payload.get("auth_time"))  # type: ignore[arg-type]
        except (TypeError, ValueError):
            raise HTTPException(
                status_code=403,
                detail="Invalid reauthentication timestamp.",
            )
        if now_ts - r_auth_time < -5 or now_ts - r_auth_time > REAUTH_WINDOW_SECONDS:
            raise HTTPException(
                status_code=403,
                detail="Reauthentication window expired. Please confirm your credentials again.",
            )

        validate_session_claims(reauth_payload, db)
        return current_user

    amr = current_user.get("amr") or []
    first_factor = current_user.get("first_factor_method")
    auth_time = current_user.get("auth_time")

    is_biometric_session = (first_factor == "biometric") or ("biometric" in amr)
    if is_biometric_session or auth_time is None:
        raise HTTPException(
            status_code=403,
            detail="Recent full reauthentication required before managing biometric credentials.",
        )

    try:
        elapsed = now_ts - int(auth_time)
    except (TypeError, ValueError):
        raise HTTPException(status_code=403, detail="Recent full reauthentication required.")

    if elapsed < -5 or elapsed > REAUTH_WINDOW_SECONDS:
        raise HTTPException(
            status_code=403,
            detail="Full authentication window expired. Please re-enter your password to continue.",
        )

    return current_user
