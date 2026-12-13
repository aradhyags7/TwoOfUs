import base64
import logging
import secrets
from datetime import datetime, timedelta, timezone
from typing import Optional

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import (
    Encoding,
    PublicFormat,
    load_der_public_key,
)
from sqlalchemy import delete
from sqlalchemy.orm import Session

from ..models.biometric import BiometricChallenge

APP_ID = "twoofus"
CHALLENGE_PROTOCOL_VERSION = "twoofus:biometric-auth:v1"
CHALLENGE_TTL_SECONDS = 60

logger = logging.getLogger("twoofus.security.biometric")


def audit_biometric_event(
    event: str,
    *,
    user_id: Optional[int] = None,
    credential_id: Optional[str] = None,
    platform: Optional[str] = None,
    outcome: str = "info",
    detail: Optional[str] = None,
) -> None:
    """Emit structured biometric security audit logs without sensitive material."""
    cred_hint = (credential_id[:8] + "...") if credential_id and len(credential_id) > 8 else credential_id
    parts = [f"event={event}", f"outcome={outcome}"]
    if user_id is not None:
        parts.append(f"user_id={user_id}")
    if cred_hint:
        parts.append(f"cred={cred_hint}")
    if platform:
        parts.append(f"platform={platform}")
    if detail:
        parts.append(f"detail={detail}")
    logger.info("[AUDIT][BIOMETRIC] %s", " ".join(parts))


def parse_ec_p256_spki(public_key_spki_b64: str) -> tuple[ec.EllipticCurvePublicKey, bytes]:
    """
    Strictly decodes and validates a Base64 X.509 SubjectPublicKeyInfo (DER)
    ECDSA P-256 (secp256r1) public key. Rejects weak curves, RSA, Ed25519, or malformed keys.
    """
    if not public_key_spki_b64 or not isinstance(public_key_spki_b64, str):
        raise ValueError("Missing public_key_spki")
    try:
        spki_der = base64.b64decode(public_key_spki_b64.strip(), validate=True)
    except Exception as exc:
        raise ValueError("Malformed Base64 public key") from exc

    if len(spki_der) < 64 or len(spki_der) > 256:
        raise ValueError("Invalid public key length")

    try:
        pub = load_der_public_key(spki_der)
    except Exception as exc:
        raise ValueError("Invalid X.509 SPKI public key") from exc

    if not isinstance(pub, ec.EllipticCurvePublicKey):
        raise ValueError("Public key must be an elliptic curve key")

    if not isinstance(pub.curve, ec.SECP256R1):
        raise ValueError("Elliptic curve must be P-256 (secp256r1)")

    canonical_der = pub.public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo)
    return pub, canonical_der


def verify_ecdsa_p256_signature(
    public_key_spki_b64: str,
    challenge_payload: str,
    signature_b64: str,
) -> bool:
    """
    Verifies a Base64 ASN.1 DER ECDSA P-256 SHA-256 signature over the exact
    UTF-8 encoded canonical challenge payload.
    """
    if not signature_b64 or not challenge_payload:
        return False
    try:
        pub, _ = parse_ec_p256_spki(public_key_spki_b64)
        sig_der = base64.b64decode(signature_b64.strip(), validate=True)
    except Exception:
        return False

    # ASN.1 DER ECDSA P-256 signatures are typically 68-72 bytes (never > 80)
    if len(sig_der) < 64 or len(sig_der) > 80:
        return False

    try:
        pub.verify(sig_der, challenge_payload.encode("utf-8"), ec.ECDSA(hashes.SHA256()))
        return True
    except InvalidSignature:
        return False
    except Exception:
        return False


def build_canonical_challenge_payload(
    *,
    challenge_id: str,
    credential_id: str,
    user_id: int,
    purpose: str,
    nonce_b64: str,
    expires_at: datetime,
) -> str:
    """
    Constructs a domain-separated, unambiguous canonical challenge string bound
    to application, version, challenge_id, credential_id, user_id, purpose,
    32-byte CSPRNG nonce, and expiration timestamp.
    """
    if "|" in challenge_id or "|" in credential_id or "|" in purpose or "|" in nonce_b64:
        raise ValueError("Invalid delimiter character in challenge field")
    exp_utc = expires_at.astimezone(timezone.utc) if expires_at.tzinfo else expires_at.replace(tzinfo=timezone.utc)
    exp_iso = exp_utc.isoformat().replace("+00:00", "Z")
    return "|".join([
        CHALLENGE_PROTOCOL_VERSION,
        APP_ID,
        purpose,
        challenge_id,
        credential_id,
        str(user_id),
        nonce_b64,
        exp_iso,
    ])


def generate_biometric_challenge_record(
    *,
    user_id: int,
    credential_id: str,
    purpose: str,
    device_id: Optional[str] = None,
    device_name: Optional[str] = None,
    platform: Optional[str] = None,
    ttl_seconds: int = CHALLENGE_TTL_SECONDS,
) -> BiometricChallenge:
    """Creates an unconsumed BiometricChallenge with 32-byte CSPRNG nonce and <= 60s lifetime."""
    capped_ttl = max(1, min(ttl_seconds, CHALLENGE_TTL_SECONDS))
    now = datetime.now(timezone.utc)
    expires_at = now + timedelta(seconds=capped_ttl)
    challenge_id = secrets.token_urlsafe(24)
    nonce_bytes = secrets.token_bytes(32)
    nonce_b64 = base64.b64encode(nonce_bytes).decode("ascii")

    payload = build_canonical_challenge_payload(
        challenge_id=challenge_id,
        credential_id=credential_id,
        user_id=user_id,
        purpose=purpose,
        nonce_b64=nonce_b64,
        expires_at=expires_at,
    )

    return BiometricChallenge(
        id=challenge_id,
        user_id=user_id,
        credential_id=credential_id,
        purpose=purpose,
        app_id=APP_ID,
        nonce_b64=nonce_b64,
        challenge_payload=payload,
        device_id=device_id,
        device_name=device_name,
        platform=platform,
        created_at=now,
        expires_at=expires_at,
        consumed_at=None,
    )


def cleanup_expired_challenges(db: Session, *, grace_seconds: int = 300) -> int:
    """Removes expired or long-consumed biometric challenges to prevent unbounded table growth."""
    now = datetime.now(timezone.utc)
    consumed_cutoff = now - timedelta(seconds=grace_seconds)
    stmt = (
        delete(BiometricChallenge)
        .where(
            (BiometricChallenge.expires_at < now)
            | (
                BiometricChallenge.consumed_at.is_not(None)
                & (BiometricChallenge.consumed_at < consumed_cutoff)
            )
        )
        .execution_options(synchronize_session=False)
    )
    res = db.execute(stmt)
    return int(res.rowcount or 0)
