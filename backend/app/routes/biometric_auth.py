import base64
import json
import os
import secrets
import string
from datetime import datetime, timedelta, timezone
from typing import List, Optional

import httpx
from fastapi import APIRouter, Depends, HTTPException, Request
from sqlalchemy import delete, func, update
from sqlalchemy.orm import Session

from ..core.auth_deps import (
    enforce_production_https,
    get_current_user,
    require_recent_full_auth,
)
from ..core.config import settings
from ..core.database import get_db
from ..core.rate_limiter import (
    biometric_challenge_limiter,
    biometric_enroll_limiter,
    biometric_verify_limiter,
    reauth_limiter,
)
from ..core.security import create_access_token, verify_password
from ..models import BiometricChallenge, BiometricCredential, User
from ..schemas.biometric import (
    BiometricAuthChallengeRequest,
    BiometricAuthVerifyRequest,
    BiometricChallengeResponse,
    BiometricCredentialInfo,
    BiometricEnrollChallengeRequest,
    BiometricEnrollVerifyRequest,
    BiometricRevokeResponse,
    ReauthenticateRequest,
    ReauthenticateResponse,
)
from ..services.android_attestation import (
    AndroidAttestationError,
    verify_android_attestation_chain,
)
from ..services.biometric_auth import (
    audit_biometric_event,
    cleanup_expired_challenges,
    generate_biometric_challenge_record,
    parse_ec_p256_spki,
    verify_ecdsa_p256_signature,
)
from ..services.email_service import send_2fa_otp_email
from ..services.totp import verify_and_consume_backup_code, verify_totp_time_step

router = APIRouter(tags=["Biometric Authentication"])

# Well-formed dummy ECDSA P-256 SPKI used solely to keep timing consistent on missing/revoked lookups
_DUMMY_P256_SPKI = (
    "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE"
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="
)


def _to_utc_iso(dt: Optional[datetime]) -> Optional[str]:
    if not dt:
        return None
    if dt.tzinfo is None:
        return dt.isoformat() + "Z"
    return dt.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _as_utc(dt: datetime) -> datetime:
    return dt.replace(tzinfo=timezone.utc) if dt.tzinfo is None else dt.astimezone(timezone.utc)


def _is_postgres(db: Session) -> bool:
    bind = db.get_bind()
    return bind is not None and bind.dialect.name == "postgresql"


def _serialize_credential(cred: BiometricCredential) -> BiometricCredentialInfo:
    return BiometricCredentialInfo(
        credential_id=str(cred.credential_id),
        device_id=str(cred.device_id),
        device_name=str(cred.device_name),
        platform=str(cred.platform),
        key_algorithm=str(cred.key_algorithm),
        attestation_status=str(cred.attestation_status),
        attestation_security_level=cred.attestation_security_level,
        status=str(cred.status),
        is_active=bool(cred.is_active),
        created_at=_to_utc_iso(cred.created_at) or "",
        last_used_at=_to_utc_iso(cred.last_used_at),
        revoked_at=_to_utc_iso(cred.revoked_at),
        revocation_reason=cred.revocation_reason,
    )


def revoke_all_user_biometric_credentials(
    db: Session,
    user_id: int,
    *,
    reason: str,
) -> int:
    """Atomically revokes all active biometric credentials and cleans open challenges for a user."""
    now = datetime.now(timezone.utc)
    res = db.execute(
        update(BiometricCredential)
        .where(
            BiometricCredential.user_id == user_id,
            BiometricCredential.is_active.is_(True),
        )
        .values(
            is_active=False,
            status="revoked",
            revoked_at=now,
            revocation_reason=reason,
        )
        .execution_options(synchronize_session=False)
    )
    db.execute(
        delete(BiometricChallenge).where(
            BiometricChallenge.user_id == user_id,
            BiometricChallenge.consumed_at.is_(None),
        )
    )
    revoked_count = int(res.rowcount or 0)
    if revoked_count > 0:
        from ..services.signaling_manager import secure_call_manager
        secure_call_manager.revoke_user_sessions_sync(user_id)
        audit_biometric_event(
            "all_credentials_revoked",
            user_id=user_id,
            outcome="success",
            detail=f"reason={reason},count={revoked_count}",
        )
    return revoked_count


async def _verify_google_reauth(
    user: User,
    id_token: Optional[str],
    _access_token: Optional[str],
) -> bool:
    """Strictly validates a Google OIDC ID token for sensitive reauthentication."""
    if not id_token or not id_token.strip():
        return False
    token_info = None
    try:
        async with httpx.AsyncClient(timeout=10.0) as client:
            resp = await client.get(
                "https://oauth2.googleapis.com/tokeninfo",
                params={"id_token": id_token.strip()},
            )
            if resp.status_code != 200:
                return False
            token_info = resp.json()
            if token_info.get("iss") not in ("accounts.google.com", "https://accounts.google.com"):
                return False
            expected_client_id = os.getenv("GOOGLE_CLIENT_ID", "").strip()
            if expected_client_id:
                if token_info.get("aud") != expected_client_id:
                    return False
            elif settings.is_production():
                # Never accept unpinned audience tokens in production
                return False
    except Exception:
        return False

    if not token_info:
        return False
    if str(token_info.get("email_verified")).lower() not in ("true", "1"):
        return False
    sub = token_info.get("sub")
    email = (token_info.get("email") or "").strip().lower()
    if user.google_id and sub and str(user.google_id) == str(sub):
        return True
    return bool(email and email == str(user.email).strip().lower())


# ── 1. Recent Full Reauthentication Endpoint ─────────────────────────────────

@router.post("/auth/reauthenticate", response_model=ReauthenticateResponse)
async def reauthenticate_for_sensitive_action(
    req: ReauthenticateRequest,
    request: Request,
    current_user: dict = Depends(get_current_user),
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    reauth_limiter.check_dimensions(request, [("user", str(user_id))])

    user = db.query(User).filter(User.id == user_id).first()
    if not user:
        raise HTTPException(status_code=404, detail="User not found")

    first_factor_verified = False
    reauth_method = None

    if req.password:
        if verify_password(req.password, str(user.password_hash)):
            first_factor_verified = True
            reauth_method = "password"
    elif req.google_id_token:
        if await _verify_google_reauth(user, req.google_id_token, None):
            first_factor_verified = True
            reauth_method = "google"

    if not first_factor_verified:
        audit_biometric_event("reauth_failed", user_id=user_id, outcome="rejected", detail="bad_first_factor")
        raise HTTPException(status_code=401, detail="Invalid credentials for reauthentication")

    if user.is_2fa_enabled:
        code_clean = (req.two_factor_code or "").strip()
        if not code_clean:
            raise HTTPException(
                status_code=401,
                detail="Two-factor verification code required for reauthentication",
            )
        second_valid = False
        if user.totp_secret and len(code_clean) == 6 and code_clean.isdigit():
            ok, step = verify_totp_time_step(
                str(user.totp_secret), code_clean, last_time_step=user.last_totp_time_step
            )
            if ok:
                second_valid = True
                user.last_totp_time_step = step
                db.commit()

        if not second_valid and user.email_2fa_otp and user.email_2fa_otp == code_clean:
            now = datetime.now(timezone.utc)
            if user.email_2fa_expires_at and now <= _as_utc(user.email_2fa_expires_at):
                second_valid = True
                user.email_2fa_otp = None
                user.email_2fa_expires_at = None
                db.commit()

        if not second_valid and user.backup_codes:
            hashed_list = json.loads(str(user.backup_codes or "[]"))
            ok, updated = verify_and_consume_backup_code(code_clean, hashed_list)
            if ok:
                second_valid = True
                user.backup_codes = json.dumps(updated)
                db.commit()

        if not second_valid:
            audit_biometric_event("reauth_failed", user_id=user_id, outcome="rejected", detail="bad_2fa")
            raise HTTPException(status_code=401, detail="Invalid two-factor verification code")

    now_ts = int(datetime.now(timezone.utc).timestamp())
    reauth_claims = {
        "sub": str(user.id),
        "type": "biometric_reauth",
        "aud": "twoofus:biometric-reauth",
        "purpose": "biometric_management",
        "jti": secrets.token_hex(16),
        "amr": [reauth_method] + (["2fa"] if user.is_2fa_enabled else []),
        "auth_time": now_ts,
        "ver": int(getattr(user, "token_version", 1) or 1),
    }
    if current_user.get("sid"):
        reauth_claims["sid"] = str(current_user["sid"])
    reauth_token = create_access_token(
        data=reauth_claims,
        expires_delta=timedelta(minutes=5),
    )
    audit_biometric_event("reauth_succeeded", user_id=user_id, outcome="success")
    return ReauthenticateResponse(reauth_token=reauth_token, expires_in_seconds=300)


# ── 2. Enrollment Challenge & Verification (Proof of Possession + Attestation) ─

@router.post("/auth/biometric/enroll/challenge", response_model=BiometricChallengeResponse)
def create_biometric_enroll_challenge(
    req: BiometricEnrollChallengeRequest,
    request: Request,
    current_user: dict = Depends(require_recent_full_auth),
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    biometric_enroll_limiter.check_dimensions(
        request,
        [("user", str(user_id)), ("device", req.device_id)],
    )

    cleanup_expired_challenges(db)

    # Server-assigned unique credential ID prevents duplicate or client-chosen ID collisions
    credential_id = secrets.token_hex(16)
    challenge = generate_biometric_challenge_record(
        user_id=user_id,
        credential_id=credential_id,
        purpose="enroll",
        device_id=req.device_id.strip(),
        device_name=req.device_name.strip(),
        platform=req.platform.strip().lower(),
    )
    db.add(challenge)
    db.commit()

    from ..services.signaling_manager import secure_call_manager
    secure_call_manager.revoke_user_sessions_sync(user_id, cred_id=credential_id)

    audit_biometric_event(
        "enroll_challenge_issued",
        user_id=user_id,
        credential_id=credential_id,
        platform=req.platform,
        outcome="success",
    )

    att_challenge_b64 = base64.b64encode(challenge.challenge_payload.encode("utf-8")).decode("ascii")
    return BiometricChallengeResponse(
        challenge_id=challenge.id,
        credential_id=credential_id,
        challenge_payload=challenge.challenge_payload,
        attestation_challenge_b64=att_challenge_b64,
        expires_in_seconds=60,
    )


@router.post("/auth/biometric/enroll/verify", response_model=BiometricCredentialInfo)
def verify_biometric_enrollment(
    req: BiometricEnrollVerifyRequest,
    request: Request,
    current_user: dict = Depends(require_recent_full_auth),
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    biometric_enroll_limiter.check_dimensions(
        request,
        [("user", str(user_id)), ("cred", req.credential_id)],
    )

    now = datetime.now(timezone.utc)
    challenge = (
        db.query(BiometricChallenge)
        .filter(
            BiometricChallenge.id == req.challenge_id,
            BiometricChallenge.credential_id == req.credential_id,
            BiometricChallenge.user_id == user_id,
            BiometricChallenge.purpose == "enroll",
        )
        .first()
    )

    if not challenge or challenge.consumed_at is not None or now > _as_utc(challenge.expires_at):
        audit_biometric_event(
            "enroll_rejected",
            user_id=user_id,
            credential_id=req.credential_id,
            outcome="rejected",
            detail="invalid_or_expired_challenge",
        )
        raise HTTPException(status_code=400, detail="Enrollment challenge is invalid or expired")

    def _burn_challenge():
        db.execute(
            update(BiometricChallenge)
            .where(BiometricChallenge.id == challenge.id, BiometricChallenge.consumed_at.is_(None))
            .values(consumed_at=now)
            .execution_options(synchronize_session=False)
        )
        db.commit()

    # Validate ECDSA P-256 SPKI format
    try:
        _, canonical_spki_der = parse_ec_p256_spki(req.public_key_spki)
        canonical_spki_b64 = base64.b64encode(canonical_spki_der).decode("ascii")
    except ValueError as exc:
        _burn_challenge()
        audit_biometric_event(
            "enroll_rejected",
            user_id=user_id,
            credential_id=req.credential_id,
            platform=challenge.platform,
            outcome="rejected",
            detail="malformed_public_key",
        )
        raise HTTPException(status_code=400, detail=str(exc))

    # Prevent duplicate credential IDs or key replacement / cross-account public key reuse
    duplicate = (
        db.query(BiometricCredential)
        .filter(
            (BiometricCredential.credential_id == req.credential_id)
            | (BiometricCredential.public_key_spki == canonical_spki_b64)
        )
        .first()
    )
    if duplicate:
        _burn_challenge()
        audit_biometric_event(
            "enroll_rejected",
            user_id=user_id,
            credential_id=req.credential_id,
            platform=challenge.platform,
            outcome="rejected",
            detail="duplicate_credential_or_key",
        )
        raise HTTPException(status_code=409, detail="Credential ID or public key is already registered")

    platform = str(challenge.platform or "android").lower()
    attestation_status = "unverified"
    attestation_level: Optional[str] = None
    attestation_verified_at: Optional[datetime] = None

    require_android_attestation = bool(settings.ANDROID_REQUIRE_ATTESTATION)
    strict_crl = bool(settings.ANDROID_ATTESTATION_STRICT_CRL)

    if platform == "android":
        if req.attestation_chain:
            try:
                att_res = verify_android_attestation_chain(
                    req.attestation_chain,
                    expected_public_key_spki_der=canonical_spki_der,
                    expected_challenge=str(challenge.challenge_payload).encode("utf-8"),
                    now=now,
                    strict_crl=strict_crl,
                    require_verified_boot=bool(settings.ANDROID_REQUIRE_VERIFIED_BOOT),
                    expected_package_names=settings.ANDROID_EXPECTED_PACKAGE_NAMES or None,
                    expected_signing_digests=settings.ANDROID_EXPECTED_SIGNING_DIGESTS or None,
                    configured_trusted_roots=settings.ANDROID_ATTESTATION_TRUSTED_ROOTS or None,
                )
                attestation_status = att_res.attestation_status
                attestation_level = att_res.security_level
                attestation_verified_at = now
            except AndroidAttestationError as exc:
                _burn_challenge()
                audit_biometric_event(
                    "enroll_rejected",
                    user_id=user_id,
                    credential_id=req.credential_id,
                    platform=platform,
                    outcome="rejected",
                    detail="invalid_android_attestation",
                )
                raise HTTPException(status_code=400, detail=f"Hardware key attestation failed: {exc}")
        elif require_android_attestation:
            _burn_challenge()
            audit_biometric_event(
                "enroll_rejected",
                user_id=user_id,
                credential_id=req.credential_id,
                platform=platform,
                outcome="rejected",
                detail="missing_required_android_attestation",
            )
            raise HTTPException(
                status_code=400,
                detail="Android Key Attestation certificate chain is required by server policy",
            )
        else:
            attestation_status = "unverified"
            attestation_level = None
    elif platform == "ios":
        if req.attestation_chain:
            _burn_challenge()
            raise HTTPException(status_code=400, detail="Unsupported attestation payload for iOS")
        # iOS Secure Enclave SecKey cannot produce remote hardware certificate attestation
        # without App Attest; explicitly record this distinction server-side.
        attestation_status = "ios_secure_enclave_unattested"
        attestation_level = "secure_enclave_claimed"

    # Proof-of-possession: verify signature created by the newly generated hardware private key
    if not verify_ecdsa_p256_signature(
        canonical_spki_b64,
        str(challenge.challenge_payload),
        req.signature,
    ):
        _burn_challenge()
        audit_biometric_event(
            "enroll_rejected",
            user_id=user_id,
            credential_id=req.credential_id,
            platform=platform,
            outcome="rejected",
            detail="invalid_pop_signature",
        )
        raise HTTPException(status_code=400, detail="Invalid enrollment proof-of-possession signature")

    # Atomically consume enrollment challenge to prevent replay
    consume_res = db.execute(
        update(BiometricChallenge)
        .where(
            BiometricChallenge.id == challenge.id,
            BiometricChallenge.credential_id == req.credential_id,
            BiometricChallenge.user_id == user_id,
            BiometricChallenge.purpose == "enroll",
            BiometricChallenge.consumed_at.is_(None),
            BiometricChallenge.expires_at >= now,
        )
        .values(consumed_at=now)
        .execution_options(synchronize_session=False)
    )
    if int(consume_res.rowcount or 0) != 1:
        db.rollback()
        raise HTTPException(status_code=409, detail="Enrollment challenge already consumed")

    cred = BiometricCredential(
        user_id=user_id,
        credential_id=req.credential_id,
        device_id=str(challenge.device_id or "unknown"),
        device_name=str(challenge.device_name or "Mobile Device"),
        platform=platform,
        key_algorithm="ECDSA_P256_SHA256",
        public_key_spki=canonical_spki_b64,
        attestation_status=attestation_status,
        attestation_security_level=attestation_level,
        attestation_verified_at=attestation_verified_at,
        status="active",
        is_active=True,
        created_at=now,
    )
    db.add(cred)
    db.commit()
    db.refresh(cred)

    audit_biometric_event(
        "enroll_verified",
        user_id=user_id,
        credential_id=cred.credential_id,
        platform=platform,
        outcome="success",
        detail=f"attestation={attestation_status}",
    )
    return _serialize_credential(cred)


# ── 3. Biometric Authentication Challenge & Verification ─────────────────────

@router.post("/auth/biometric/challenge", response_model=BiometricChallengeResponse)
def issue_biometric_auth_challenge(
    req: BiometricAuthChallengeRequest,
    request: Request,
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    biometric_challenge_limiter.check_dimensions(
        request,
        [("cred", req.credential_id), ("user", str(req.user_id))],
    )

    cleanup_expired_challenges(db)

    cred = (
        db.query(BiometricCredential)
        .filter(
            BiometricCredential.credential_id == req.credential_id,
            BiometricCredential.user_id == req.user_id,
            BiometricCredential.is_active.is_(True),
            BiometricCredential.revoked_at.is_(None),
        )
        .first()
    )
    user = db.query(User).filter(User.id == req.user_id).first() if cred else None

    unattested_android_blocked = bool(
        cred
        and settings.ANDROID_REQUIRE_ATTESTATION
        and str(cred.platform).lower() == "android"
        and str(cred.attestation_status) not in ("verified_tee", "verified_strongbox")
    )

    if not cred or not user or unattested_android_blocked:
        # Uniform dummy cryptographic/CSPRNG work to minimize timing differences
        secrets.token_bytes(32)
        verify_ecdsa_p256_signature(_DUMMY_P256_SPKI, "dummy", "")
        audit_biometric_event(
            "auth_challenge_rejected",
            user_id=req.user_id,
            credential_id=req.credential_id,
            outcome="rejected",
            detail="unattested_android_policy" if unattested_android_blocked else None,
        )
        raise HTTPException(
            status_code=401,
            detail="Biometric authentication unavailable. Please sign in with your password.",
        )

    challenge = generate_biometric_challenge_record(
        user_id=user.id,
        credential_id=str(cred.credential_id),
        purpose="login",
        device_id=str(cred.device_id),
        platform=str(cred.platform),
    )
    db.add(challenge)
    db.commit()

    audit_biometric_event(
        "auth_challenge_issued",
        user_id=user.id,
        credential_id=str(cred.credential_id),
        platform=str(cred.platform),
        outcome="success",
    )
    att_challenge_b64 = base64.b64encode(challenge.challenge_payload.encode("utf-8")).decode("ascii")
    return BiometricChallengeResponse(
        challenge_id=challenge.id,
        credential_id=str(cred.credential_id),
        challenge_payload=challenge.challenge_payload,
        attestation_challenge_b64=att_challenge_b64,
        expires_in_seconds=60,
    )


@router.post("/auth/biometric/verify")
def verify_biometric_auth(
    req: BiometricAuthVerifyRequest,
    request: Request,
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    biometric_verify_limiter.check_dimensions(
        request,
        [("cred", req.credential_id), ("user", str(req.user_id))],
    )

    now = datetime.now(timezone.utc)
    auth_error = HTTPException(
        status_code=401,
        detail="Biometric authentication failed. Please sign in with your password.",
    )

    cred_query = db.query(BiometricCredential).filter(
        BiometricCredential.credential_id == req.credential_id,
        BiometricCredential.user_id == req.user_id,
    )
    if _is_postgres(db):
        cred_query = cred_query.with_for_update()
    cred = cred_query.first()

    chal_query = db.query(BiometricChallenge).filter(
        BiometricChallenge.id == req.challenge_id,
        BiometricChallenge.credential_id == req.credential_id,
        BiometricChallenge.user_id == req.user_id,
        BiometricChallenge.purpose == "login",
    )
    if _is_postgres(db):
        chal_query = chal_query.with_for_update()
    challenge = chal_query.first()

    unattested_verify_blocked = bool(
        cred
        and settings.ANDROID_REQUIRE_ATTESTATION
        and str(cred.platform).lower() == "android"
        and str(cred.attestation_status) not in ("verified_tee", "verified_strongbox")
    )

    if (
        not cred
        or not cred.is_active
        or cred.revoked_at is not None
        or unattested_verify_blocked
        or not challenge
        or challenge.consumed_at is not None
        or now > _as_utc(challenge.expires_at)
    ):
        verify_ecdsa_p256_signature(_DUMMY_P256_SPKI, "dummy", req.signature)
        db.rollback()
        audit_biometric_event(
            "auth_failed",
            user_id=req.user_id,
            credential_id=req.credential_id,
            outcome="rejected",
            detail="invalid_credential_or_challenge",
        )
        raise auth_error

    # Verify ECDSA P-256 signature BEFORE consuming for token issuance
    sig_ok = verify_ecdsa_p256_signature(
        str(cred.public_key_spki),
        str(challenge.challenge_payload),
        req.signature,
    )
    if not sig_ok:
        db.execute(
            update(BiometricChallenge)
            .where(BiometricChallenge.id == challenge.id, BiometricChallenge.consumed_at.is_(None))
            .values(consumed_at=now)
            .execution_options(synchronize_session=False)
        )
        db.commit()
        audit_biometric_event(
            "auth_failed",
            user_id=req.user_id,
            credential_id=req.credential_id,
            platform=str(cred.platform),
            outcome="rejected",
            detail="invalid_signature",
        )
        raise auth_error

    # Atomically consume challenge & confirm credential remains unrevoked
    chal_update = db.execute(
        update(BiometricChallenge)
        .where(
            BiometricChallenge.id == challenge.id,
            BiometricChallenge.credential_id == req.credential_id,
            BiometricChallenge.user_id == req.user_id,
            BiometricChallenge.purpose == "login",
            BiometricChallenge.consumed_at.is_(None),
            BiometricChallenge.expires_at >= now,
        )
        .values(consumed_at=now)
        .execution_options(synchronize_session=False)
    )
    cred_update = db.execute(
        update(BiometricCredential)
        .where(
            BiometricCredential.id == cred.id,
            BiometricCredential.is_active.is_(True),
            BiometricCredential.revoked_at.is_(None),
        )
        .values(last_used_at=now)
        .execution_options(synchronize_session=False)
    )
    if int(chal_update.rowcount or 0) != 1 or int(cred_update.rowcount or 0) != 1:
        db.rollback()
        audit_biometric_event(
            "auth_failed",
            user_id=req.user_id,
            credential_id=req.credential_id,
            outcome="rejected",
            detail="concurrent_replay_or_revocation",
        )
        raise auth_error

    user = db.query(User).filter(User.id == req.user_id).first()
    if not user:
        db.rollback()
        raise auth_error

    db.commit()

    now_ts = int(now.timestamp())
    token_ver = int(getattr(user, "token_version", 1) or 1)
    session_id = secrets.token_hex(16)
    audit_biometric_event(
        "auth_verified",
        user_id=user.id,
        credential_id=str(cred.credential_id),
        platform=str(cred.platform),
        outcome="success",
        detail=f"2fa={bool(user.is_2fa_enabled)}",
    )

    # Integrate seamlessly with existing 2FA policy: never bypass 2FA
    if user.is_2fa_enabled:
        temp_token = create_access_token(
            data={
                "sub": str(user.id),
                "email": user.email,
                "type": "2fa_pending",
                "amr": ["biometric"],
                "first_factor_method": "biometric",
                "auth_time": now_ts,
                "cred_id": str(cred.credential_id),
                "sid": session_id,
                "ver": token_ver,
            },
            expires_delta=timedelta(minutes=10),
        )
        method = user.two_factor_method or "totp"
        if method == "email":
            otp = "".join(secrets.choice(string.digits) for _ in range(6))
            user.email_2fa_otp = otp
            user.email_2fa_expires_at = datetime.now(timezone.utc) + timedelta(minutes=10)
            db.commit()
            send_2fa_otp_email(to_email=str(user.email), username=str(user.username), code=otp)

        return {
            "requires_2fa": True,
            "two_factor_method": method,
            "temp_token": temp_token,
            "user_id": user.id,
        }

    access_token = create_access_token(
        data={
            "sub": str(user.id),
            "email": user.email,
            "amr": ["biometric"],
            "first_factor_method": "biometric",
            "auth_time": now_ts,
            "cred_id": str(cred.credential_id),
            "sid": session_id,
            "ver": token_ver,
        }
    )

    return {
        "access_token": access_token,
        "token_type": "bearer",
        "user_id": user.id,
        "email": user.email,
        "username": user.username,
        "auth_method": "biometric",
    }


# ── 4. Credential Listing & Revocation ───────────────────────────────────────

@router.get("/auth/biometric/credentials", response_model=List[BiometricCredentialInfo])
def list_biometric_credentials(
    request: Request,
    current_user: dict = Depends(get_current_user),
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    creds = (
        db.query(BiometricCredential)
        .filter(BiometricCredential.user_id == user_id)
        .order_by(BiometricCredential.created_at.desc())
        .all()
    )
    return [_serialize_credential(c) for c in creds]


@router.delete("/auth/biometric/credentials/{credential_id}", response_model=BiometricRevokeResponse)
def revoke_single_biometric_credential(
    credential_id: str,
    request: Request,
    current_user: dict = Depends(require_recent_full_auth),
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    now = datetime.now(timezone.utc)

    cred_query = db.query(BiometricCredential).filter(
        BiometricCredential.credential_id == credential_id,
        BiometricCredential.user_id == user_id,
    )
    if _is_postgres(db):
        cred_query = cred_query.with_for_update()
    cred = cred_query.first()

    if not cred:
        raise HTTPException(status_code=404, detail="Biometric credential not found")

    if not cred.is_active:
        return BiometricRevokeResponse(
            success=True,
            message="Biometric credential already revoked.",
            revoked_count=0,
            invalidated_sessions=True,
        )

    res = db.execute(
        update(BiometricCredential)
        .where(
            BiometricCredential.id == cred.id,
            BiometricCredential.user_id == user_id,
            BiometricCredential.is_active.is_(True),
        )
        .values(
            is_active=False,
            status="revoked",
            revoked_at=now,
            revocation_reason="user_revoked",
        )
        .execution_options(synchronize_session=False)
    )
    db.execute(
        delete(BiometricChallenge).where(
            BiometricChallenge.credential_id == credential_id,
            BiometricChallenge.user_id == user_id,
            BiometricChallenge.consumed_at.is_(None),
        )
    )
    db.commit()

    from ..services.signaling_manager import secure_call_manager
    secure_call_manager.revoke_user_sessions_sync(user_id, cred_id=credential_id)

    audit_biometric_event(
        "credential_revoked",
        user_id=user_id,
        credential_id=credential_id,
        platform=str(cred.platform),
        outcome="success",
    )

    return BiometricRevokeResponse(
        success=True,
        message="Biometric credential revoked. Active sessions created with this device credential have been invalidated.",
        revoked_count=int(res.rowcount or 0),
        invalidated_sessions=True,
    )


@router.delete("/auth/biometric/credentials", response_model=BiometricRevokeResponse)
def revoke_all_biometric_credentials(
    request: Request,
    current_user: dict = Depends(require_recent_full_auth),
    db: Session = Depends(get_db),
):
    enforce_production_https(request)
    user_id = int(current_user["sub"])
    revoked = revoke_all_user_biometric_credentials(db, user_id, reason="user_revoked_all")
    db.commit()
    return BiometricRevokeResponse(
        success=True,
        message=f"Revoked {revoked} biometric credential(s). Active biometric sessions have been invalidated.",
        revoked_count=revoked,
        invalidated_sessions=True,
    )
