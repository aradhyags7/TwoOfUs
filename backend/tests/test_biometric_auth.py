import base64
import hashlib
import os
import sys
import tempfile
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from unittest.mock import patch

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import NameOID, ObjectIdentifier
from fastapi.testclient import TestClient
from sqlalchemy.dialects import postgresql
from sqlalchemy.orm import sessionmaker

backend_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
root_dir = os.path.dirname(backend_dir)
if backend_dir not in sys.path:
    sys.path.insert(0, backend_dir)
if root_dir not in sys.path:
    sys.path.insert(0, root_dir)

from backend.app.core import config as core_config
from backend.app.core import database as core_database
from backend.app.core import migrations as core_migrations
from backend.app.core import rate_limiter as rl
from backend.app.core.security import create_access_token, decode_access_token
from backend.app.main import app
from backend.app.models.biometric import BiometricChallenge, BiometricCredential
from backend.app.models.user import User
from backend.app.services import android_attestation as att_svc
from backend.app.services.biometric_auth import (
    build_canonical_challenge_payload,
    cleanup_expired_challenges,
)
from backend.app.services.totp import generate_totp_code

client = TestClient(app)
_ModuleSessionLocal = None
_module_engine = None


# ─────────────────────────────────────────────────────────────────────────────
# Minimal DER / Android Key Attestation builder for test X.509 chains
# ─────────────────────────────────────────────────────────────────────────────

def _der_len(n: int) -> bytes:
    if n < 0x80:
        return bytes([n])
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(raw)]) + raw


def _tlv(tag: int, val: bytes) -> bytes:
    return bytes([tag]) + _der_len(len(val)) + val


def _der_int(n: int) -> bytes:
    if n == 0:
        return _tlv(0x02, b"\x00")
    raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
    if raw[0] & 0x80:
        raw = b"\x00" + raw
    return _tlv(0x02, raw)


def _der_enum(n: int) -> bytes:
    return _tlv(0x0A, bytes([n]))


def _der_ctx(tag_num: int, val: bytes) -> bytes:
    if tag_num < 31:
        tag_bytes = bytes([0xA0 | tag_num])
    else:
        parts = [tag_num & 0x7F]
        rem = tag_num >> 7
        while rem > 0:
            parts.append(0x80 | (rem & 0x7F))
            rem >>= 7
        tag_bytes = bytes([0xBF]) + bytes(reversed(parts))
    return tag_bytes + _der_len(len(val)) + val


def _build_attestation_extension_der(
    challenge: bytes,
    security_level: int = 1,  # 0=software, 1=TEE, 2=StrongBox
    user_auth_type: int | None = 2,  # 2=BIOMETRIC_STRONG
    sw_user_auth_type: int | None = None,
    include_no_auth_required: bool = False,
    auth_timeout: int | None = None,
    include_all_applications: bool = False,
    origin: int = 0,
    root_of_trust: tuple[bool, int] | None = None,  # (device_locked, verified_boot_state)
    app_id: tuple[str, bytes] | None = None,  # (package_name, signing_digest_bytes)
) -> bytes:
    tee_fields = [
        _der_ctx(1, _tlv(0x31, _der_int(2))),  # purpose = SIGN (2)
        _der_ctx(2, _der_int(3)),              # algorithm = EC (3)
        _der_ctx(3, _der_int(256)),            # keySize = 256
        _der_ctx(5, _tlv(0x31, _der_int(4))),  # digest = SHA_2_256 (4)
        _der_ctx(10, _der_int(1)),             # ecCurve = P-256 (1)
    ]
    if include_no_auth_required:
        tee_fields.append(_der_ctx(503, _tlv(0x05, b"")))
    if user_auth_type is not None:
        tee_fields.append(_der_ctx(504, _der_int(user_auth_type)))
    if auth_timeout is not None:
        tee_fields.append(_der_ctx(505, _der_int(auth_timeout)))
    if include_all_applications:
        tee_fields.append(_der_ctx(600, _tlv(0x05, b"")))
    tee_fields.append(_der_ctx(701, _der_int(origin)))
    if root_of_trust is not None:
        locked, boot_state = root_of_trust
        rot_seq = _tlv(
            0x30,
            _tlv(0x04, b"\xaa" * 32)
            + _tlv(0x01, b"\xff" if locked else b"\x00")
            + _der_enum(boot_state)
            + _tlv(0x04, b"\xbb" * 32),
        )
        tee_fields.append(_der_ctx(704, rot_seq))

    sw_fields = []
    if sw_user_auth_type is not None:
        sw_fields.append(_der_ctx(504, _der_int(sw_user_auth_type)))
    if app_id is not None:
        pkg_name, sig_digest = app_id
        pkg_info = _tlv(0x30, _tlv(0x04, pkg_name.encode("utf-8")) + _der_int(1))
        inner_seq = _tlv(0x30, _tlv(0x31, pkg_info) + _tlv(0x31, _tlv(0x04, sig_digest)))
        sw_fields.append(_der_ctx(709, _tlv(0x04, inner_seq)))

    sw_enforced = _tlv(0x30, b"".join(sw_fields))
    tee_enforced = _tlv(0x30, b"".join(tee_fields))

    key_desc = _tlv(
        0x30,
        b"".join(
            [
                _der_int(4),                   # attestationVersion = 4
                _der_enum(security_level),     # attestationSecurityLevel
                _der_int(4),                   # keymasterVersion = 4
                _der_enum(security_level),     # keymasterSecurityLevel
                _tlv(0x04, challenge),         # attestationChallenge
                _tlv(0x04, b""),               # uniqueId
                sw_enforced,
                tee_enforced,
            ]
        ),
    )
    return key_desc


def _make_attested_ec_keypair(
    attestation_challenge: bytes,
    security_level: int = 1,
    user_auth_type: int | None = 2,
    sw_user_auth_type: int | None = None,
    include_no_auth_required: bool = False,
    auth_timeout: int | None = None,
    include_all_applications: bool = False,
    origin: int = 0,
    root_of_trust: tuple[bool, int] | None = None,
    app_id: tuple[str, bytes] | None = None,
):
    leaf_priv = ec.generate_private_key(ec.SECP256R1())
    root_priv = ec.generate_private_key(ec.SECP256R1())

    now = datetime.now(timezone.utc)
    root_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Synthetic Google Root")])
    leaf_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Android Keystore Leaf")])

    root_cert = (
        x509.CertificateBuilder()
        .subject_name(root_name)
        .issuer_name(root_name)
        .public_key(root_priv.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(days=10))
        .not_valid_after(now + timedelta(days=365))
        .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
        .sign(root_priv, hashes.SHA256())
    )

    ext_bytes = _build_attestation_extension_der(
        challenge=attestation_challenge,
        security_level=security_level,
        user_auth_type=user_auth_type,
        sw_user_auth_type=sw_user_auth_type,
        include_no_auth_required=include_no_auth_required,
        auth_timeout=auth_timeout,
        include_all_applications=include_all_applications,
        origin=origin,
        root_of_trust=root_of_trust,
        app_id=app_id,
    )
    leaf_cert = (
        x509.CertificateBuilder()
        .subject_name(leaf_name)
        .issuer_name(root_name)
        .public_key(leaf_priv.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(days=1))
        .not_valid_after(now + timedelta(days=90))
        .add_extension(
            x509.UnrecognizedExtension(
                ObjectIdentifier(att_svc.ANDROID_KEY_ATTESTATION_OID), ext_bytes
            ),
            critical=False,
        )
        .sign(root_priv, hashes.SHA256())
    )

    spki_b64 = base64.b64encode(
        leaf_priv.public_key().public_bytes(
            serialization.Encoding.DER,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
    ).decode("ascii")
    chain_b64 = [
        base64.b64encode(leaf_cert.public_bytes(serialization.Encoding.DER)).decode("ascii"),
        base64.b64encode(root_cert.public_bytes(serialization.Encoding.DER)).decode("ascii"),
    ]
    root_spki_digest = hashlib.sha256(
        root_cert.public_key().public_bytes(
            serialization.Encoding.DER,
            serialization.PublicFormat.SubjectPublicKeyInfo,
        )
    ).hexdigest().lower()

    return leaf_priv, spki_b64, chain_b64, root_cert, root_spki_digest, leaf_cert


def _sign_payload(priv_key: ec.EllipticCurvePrivateKey, payload: str) -> str:
    sig = priv_key.sign(payload.encode("utf-8"), ec.ECDSA(hashes.SHA256()))
    return base64.b64encode(sig).decode("ascii")


def _reset_rate_limiters():
    for limiter in (
        rl.rate_limit_login.limiter,
        rl.rate_limit_otp.limiter,
        rl.rate_limit_pin.limiter,
        rl.rate_limit_reset.limiter,
        rl.biometric_challenge_limiter,
        rl.biometric_verify_limiter,
        rl.biometric_enroll_limiter,
        rl.reauth_limiter,
    ):
        limiter.reset()


@pytest.fixture(scope="module", autouse=True)
def isolated_biometric_db():
    global _ModuleSessionLocal, _module_engine
    prev_overrides = dict(app.dependency_overrides)
    tmp_dir = tempfile.TemporaryDirectory(prefix="twoofus_bio_test_")
    db_path = os.path.join(tmp_dir.name, "biometric_test.db")
    _module_engine = core_database.build_engine(f"sqlite:///{db_path}")
    core_database.Base.metadata.create_all(bind=_module_engine)
    core_migrations.run_versioned_migrations(_module_engine)
    _ModuleSessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=_module_engine)

    def _override_get_db():
        db = _ModuleSessionLocal()
        try:
            yield db
        finally:
            db.close()

    app.dependency_overrides[core_database.get_db] = _override_get_db
    try:
        yield
    finally:
        app.dependency_overrides.clear()
        app.dependency_overrides.update(prev_overrides)
        _module_engine.dispose()
        _ModuleSessionLocal = None
        _module_engine = None
        tmp_dir.cleanup()


@pytest.fixture(autouse=True)
def reset_limiters_and_attestation_defaults(monkeypatch):
    _reset_rate_limiters()
    rl.set_redis_client_override(None)
    # Keep default ANDROID_REQUIRE_ATTESTATION=False for generic flows unless explicitly enabled.
    core_config.settings.ANDROID_REQUIRE_ATTESTATION = False
    core_config.settings.ANDROID_ATTESTATION_STRICT_CRL = False
    core_config.settings.ANDROID_REQUIRE_VERIFIED_BOOT = False
    yield
    core_config.settings.__dict__.pop("_override_android_require_attestation", None)
    core_config.settings.__dict__.pop("_override_android_strict_crl", None)
    core_config.settings.__dict__.pop("_override_android_verified_boot", None)
    rl.set_redis_client_override(None)
    _reset_rate_limiters()


def _create_user(password: str = "StrongPass123!"):
    suffix = uuid.uuid4().hex[:8]
    uname = f"bio_{suffix}"
    email = f"bio_{suffix}@test.com"
    r = client.post("/register", json={"email": email, "username": uname, "password": password})
    assert r.status_code == 200, r.text
    uid = r.json()["user_id"]
    l = client.post("/login", json={"email": email, "password": password})
    assert l.status_code == 200, l.text
    return {
        "id": uid,
        "username": uname,
        "email": email,
        "password": password,
        "token": l.json()["access_token"],
    }


def _enroll_biometric_device(
    user_token: str,
    device_id: str | None = None,
    device_name: str = "Pixel 9 Pro",
    platform: str = "android",
    reauth_token: str | None = None,
    with_attested_chain: bool = False,
):
    dev_id = device_id or f"dev_{uuid.uuid4().hex[:12]}"
    headers = {"Authorization": f"Bearer {user_token}"}
    if reauth_token:
        headers["X-Reauth-Token"] = reauth_token

    c_res = client.post(
        "/auth/biometric/enroll/challenge",
        headers=headers,
        json={"device_id": dev_id, "device_name": device_name, "platform": platform},
    )
    assert c_res.status_code == 200, c_res.text
    c_data = c_res.json()

    att_challenge = base64.b64decode(c_data["attestation_challenge_b64"])
    priv, spki_b64, chain_b64, root_cert, root_digest, leaf_cert = _make_attested_ec_keypair(
        attestation_challenge=att_challenge,
        security_level=1,
    )
    sig_b64 = _sign_payload(priv, c_data["challenge_payload"])

    verify_payload = {
        "challenge_id": c_data["challenge_id"],
        "credential_id": c_data["credential_id"],
        "public_key_spki": spki_b64,
        "signature": sig_b64,
        "attestation_chain": chain_b64 if with_attested_chain else [],
    }
    if with_attested_chain:
        with (
            patch.object(att_svc, "_get_trusted_google_roots", return_value={root_digest}),
            patch.object(att_svc, "_get_revoked_serials", return_value={}),
        ):
            v_res = client.post(
                "/auth/biometric/enroll/verify",
                headers=headers,
                json=verify_payload,
            )
    else:
        v_res = client.post(
            "/auth/biometric/enroll/verify",
            headers=headers,
            json=verify_payload,
        )
    assert v_res.status_code == 200, v_res.text
    return {
        "device_id": dev_id,
        "credential_id": c_data["credential_id"],
        "private_key": priv,
        "spki_b64": spki_b64,
        "info": v_res.json(),
        "root_cert": root_cert,
        "root_digest": root_digest,
        "leaf_cert": leaf_cert,
    }


def _biometric_login(user_id: int, cred_id: str, priv_key: ec.EllipticCurvePrivateKey):
    ch = client.post(
        "/auth/biometric/challenge",
        json={"credential_id": cred_id, "user_id": user_id},
    )
    assert ch.status_code == 200, ch.text
    ch_data = ch.json()
    sig = _sign_payload(priv_key, ch_data["challenge_payload"])
    return client.post(
        "/auth/biometric/verify",
        json={
            "challenge_id": ch_data["challenge_id"],
            "credential_id": cred_id,
            "user_id": user_id,
            "signature": sig,
        },
    )


class TestBiometricAuthenticationSecurity:
    # 1. Enrollment + login after normal logout + JWT expiration
    def test_01_02_03_enrollment_and_login_after_logout_and_jwt_expiry(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])
        assert enrolled["info"]["is_active"] is True
        assert enrolled["info"]["attestation_status"] == "unverified"

        # Simulate logout / JWT expiration by dropping/expiring client token and using only cred_id + user_id
        verify_res = _biometric_login(user["id"], enrolled["credential_id"], enrolled["private_key"])
        assert verify_res.status_code == 200, verify_res.text
        body = verify_res.json()
        assert body["auth_method"] == "biometric"
        assert "access_token" in body

        claims = decode_access_token(body["access_token"])
        assert claims["amr"] == ["biometric"]
        assert claims["cred_id"] == enrolled["credential_id"]

        # New token must work on protected endpoints
        me_creds = client.get(
            "/auth/biometric/credentials",
            headers={"Authorization": f"Bearer {body['access_token']}"},
        )
        assert me_creds.status_code == 200
        assert len(me_creds.json()) == 1
        assert me_creds.json()[0]["last_used_at"] is not None

    # 4. Persistence across backend engine/session pool recycle ("restart")
    def test_04_login_persists_across_backend_restart(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        _module_engine.dispose()

        res = _biometric_login(user["id"], enrolled["credential_id"], enrolled["private_key"])
        assert res.status_code == 200
        assert "access_token" in res.json()

    # 5. Invalid signature rejection
    def test_05_invalid_signature_rejected(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        ).json()

        wrong_key = ec.generate_private_key(ec.SECP256R1())
        bad_sig = _sign_payload(wrong_key, ch["challenge_payload"])
        v = client.post(
            "/auth/biometric/verify",
            json={
                "challenge_id": ch["challenge_id"],
                "credential_id": enrolled["credential_id"],
                "user_id": user["id"],
                "signature": bad_sig,
            },
        )
        assert v.status_code == 401

        # Replaying same challenge with valid key afterwards also fails (challenge burned/consumed)
        good_sig = _sign_payload(enrolled["private_key"], ch["challenge_payload"])
        v2 = client.post(
            "/auth/biometric/verify",
            json={
                "challenge_id": ch["challenge_id"],
                "credential_id": enrolled["credential_id"],
                "user_id": user["id"],
                "signature": good_sig,
            },
        )
        assert v2.status_code == 401

    # 6. Expired challenge rejection (>60s)
    def test_06_expired_challenge_rejected(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        ).json()
        assert ch["expires_in_seconds"] <= 60

        db = _ModuleSessionLocal()
        try:
            row = (
                db.query(BiometricChallenge)
                .filter(BiometricChallenge.id == ch["challenge_id"])
                .first()
            )
            row.expires_at = datetime.now(timezone.utc) - timedelta(seconds=2)
            db.commit()
        finally:
            db.close()

        sig = _sign_payload(enrolled["private_key"], ch["challenge_payload"])
        v = client.post(
            "/auth/biometric/verify",
            json={
                "challenge_id": ch["challenge_id"],
                "credential_id": enrolled["credential_id"],
                "user_id": user["id"],
                "signature": sig,
            },
        )
        assert v.status_code == 401

    # 7 & 8. Challenge replay + concurrent replay rejection
    def test_07_08_challenge_replay_and_concurrent_replay_rejected(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        ).json()
        sig = _sign_payload(enrolled["private_key"], ch["challenge_payload"])
        payload = {
            "challenge_id": ch["challenge_id"],
            "credential_id": enrolled["credential_id"],
            "user_id": user["id"],
            "signature": sig,
        }

        def send_verify(_):
            return client.post("/auth/biometric/verify", json=payload).status_code

        with ThreadPoolExecutor(max_workers=6) as pool:
            codes = list(pool.map(send_verify, range(6)))

        assert codes.count(200) == 1
        assert codes.count(401) == 5

        # Sequential replay after success also fails
        replay = client.post("/auth/biometric/verify", json=payload)
        assert replay.status_code == 401

    # 9. Revoked credential rejection + active session invalidation
    def test_09_revoked_credential_rejected_and_invalidates_bound_session(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        bio_login = _biometric_login(user["id"], enrolled["credential_id"], enrolled["private_key"])
        assert bio_login.status_code == 200
        bio_token = bio_login.json()["access_token"]

        # Reauthenticate cleanly with password and revoke individual credential
        reauth = client.post(
            "/auth/reauthenticate",
            headers={"Authorization": f"Bearer {bio_token}"},
            json={"password": user["password"]},
        )
        assert reauth.status_code == 200
        reauth_tok = reauth.json()["reauth_token"]

        rev = client.delete(
            f"/auth/biometric/credentials/{enrolled['credential_id']}",
            headers={"Authorization": f"Bearer {bio_token}", "X-Reauth-Token": reauth_tok},
        )
        assert rev.status_code == 200
        assert rev.json()["revoked_count"] == 1

        # Prior biometric JWT bound to revoked cred_id must immediately fail on protected endpoints
        stale_check = client.get(
            "/auth/biometric/credentials",
            headers={"Authorization": f"Bearer {bio_token}"},
        )
        assert stale_check.status_code == 401

        # New challenge for revoked credential also fails uniformly
        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        )
        assert ch.status_code == 401

    # 10 & 24. Cross-account isolation & credential enumeration protection
    def test_10_cross_account_rejection_and_enumeration_protection(self):
        alice = _create_user()
        bob = _create_user()
        alice_enrolled = _enroll_biometric_device(alice["token"])

        # Bob attempts to request challenge or verify using Alice's credential_id
        ch_bob = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": alice_enrolled["credential_id"], "user_id": bob["id"]},
        )
        ch_missing_user = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": "nonexistent_cred_1234567890", "user_id": 99999999},
        )
        assert ch_bob.status_code == 401
        assert ch_missing_user.status_code == 401
        # Identical uniform error detail prevents user/credential enumeration
        assert ch_bob.json()["detail"] == ch_missing_user.json()["detail"]

        # Bob cannot revoke Alice's credential even with fresh password auth
        rev = client.delete(
            f"/auth/biometric/credentials/{alice_enrolled['credential_id']}",
            headers={"Authorization": f"Bearer {bob['token']}"},
        )
        assert rev.status_code == 404

        # Alice's credential remains intact
        alice_ok = _biometric_login(alice["id"], alice_enrolled["credential_id"], alice_enrolled["private_key"])
        assert alice_ok.status_code == 200

    # 11. Unauthorized enrollment & stale reauthentication enforcement
    def test_11_unauthorized_enrollment_and_reauth_enforcement(self):
        user = _create_user()
        # Unauthenticated rejected
        unauth = client.post(
            "/auth/biometric/enroll/challenge",
            json={"device_id": "dev1", "device_name": "Phone", "platform": "android"},
        )
        assert unauth.status_code == 401

        # Forge an old auth_time password token (> 5m old) -> 403 recent full auth required
        stale_pwd_token = create_access_token(
            {
                "sub": str(user["id"]),
                "amr": ["pwd"],
                "auth_time": int((datetime.now(timezone.utc) - timedelta(minutes=10)).timestamp()),
                "ver": 1,
            }
        )
        stale_res = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {stale_pwd_token}"},
            json={"device_id": "dev1", "device_name": "Phone", "platform": "android"},
        )
        assert stale_res.status_code == 403

        # Wrong password for /auth/reauthenticate -> 401
        bad_reauth = client.post(
            "/auth/reauthenticate",
            headers={"Authorization": f"Bearer {stale_pwd_token}"},
            json={"password": "WrongPassword999!"},
        )
        assert bad_reauth.status_code == 401

        # Biometric-only token also cannot enroll without reauth
        enrolled = _enroll_biometric_device(user["token"])
        bio_login = _biometric_login(user["id"], enrolled["credential_id"], enrolled["private_key"])
        bio_tok = bio_login.json()["access_token"]
        bio_enroll = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {bio_tok}"},
            json={"device_id": "dev2", "device_name": "Phone 2", "platform": "android"},
        )
        assert bio_enroll.status_code == 403

        # Google-only reauthentication path works cleanly when Google token verifies user email
        with patch("backend.app.routes.biometric_auth._verify_google_reauth", return_value=True):
            g_reauth = client.post(
                "/auth/reauthenticate",
                headers={"Authorization": f"Bearer {bio_tok}"},
                json={"google_id_token": "fake.google.jwt"},
            )
            assert g_reauth.status_code == 200
            reauth_tok = g_reauth.json()["reauth_token"]

        ok_enroll = _enroll_biometric_device(
            bio_tok,
            device_id="dev2_after_reauth",
            reauth_token=reauth_tok,
        )
        assert ok_enroll["info"]["is_active"] is True

    # 12. Password reset revokes all biometric credentials + bumps token_version
    def test_12_password_reset_revokes_all_biometric_credentials(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])
        bio_tok = _biometric_login(user["id"], enrolled["credential_id"], enrolled["private_key"]).json()["access_token"]

        otp_code = "654321"
        db = _ModuleSessionLocal()
        try:
            u = db.query(User).filter(User.id == user["id"]).first()
            u.reset_otp = otp_code
            u.reset_otp_expires_at = datetime.now(timezone.utc) + timedelta(minutes=10)
            db.commit()
        finally:
            db.close()

        reset_res = client.post(
            "/reset-password",
            json={
                "email_or_username": user["email"],
                "reset_code": otp_code,
                "new_password": "BrandNewPassword!99",
            },
        )
        assert reset_res.status_code == 200, reset_res.text

        # Biometric login must now fail (credential revoked)
        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        )
        assert ch.status_code == 401

        # Prior password/biometric JWTs must fail due to token_version bump
        assert (
            client.get("/auth/biometric/credentials", headers={"Authorization": f"Bearer {bio_tok}"}).status_code
            == 401
        )
        assert (
            client.get("/auth/biometric/credentials", headers={"Authorization": f"Bearer {user['token']}"}).status_code
            == 401
        )

    # 13, 14 & 26. Mandatory 2FA continuation, temp_token isolation, and claim preservation
    def test_13_14_26_mandatory_2fa_temp_token_isolation_and_claim_preservation(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        setup = client.post("/2fa/setup", headers={"Authorization": f"Bearer {user['token']}"}).json()
        secret = setup["secret"]
        backup_codes = setup["backup_codes"]
        en = client.post(
            "/2fa/enable",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={
                "method": "totp",
                "code": generate_totp_code(secret),
                "secret": secret,
                "backup_codes": backup_codes,
            },
        )
        assert en.status_code == 200

        # Biometric login must NOT bypass 2FA
        bio_step1 = _biometric_login(user["id"], enrolled["credential_id"], enrolled["private_key"])
        assert bio_step1.status_code == 200
        step1 = bio_step1.json()
        assert step1["requires_2fa"] is True
        assert "access_token" not in step1
        temp_token = step1["temp_token"]

        temp_claims = decode_access_token(temp_token)
        assert temp_claims["type"] == "2fa_pending"
        assert temp_claims["amr"] == ["biometric"]
        assert temp_claims["first_factor_method"] == "biometric"
        assert temp_claims["cred_id"] == enrolled["credential_id"]

        # Temp token MUST NOT access protected endpoints
        for endpoint in (
            f"/pair-status/{user['id']}",
            "/auth/biometric/credentials",
            "/2fa/status",
        ):
            r = client.get(endpoint, headers={"Authorization": f"Bearer {temp_token}"})
            assert r.status_code == 401, f"{endpoint} accepted 2fa_pending token!"

        # Complete 2FA
        totp = generate_totp_code(secret)
        step2 = client.post("/2fa/verify-login", json={"temp_token": temp_token, "code": totp})
        assert step2.status_code == 200, step2.text
        final_token = step2.json()["access_token"]
        final_claims = decode_access_token(final_token)
        assert final_claims["amr"] == ["biometric", "2fa"]
        assert final_claims["first_factor_method"] == "biometric"
        assert final_claims["cred_id"] == enrolled["credential_id"]
        assert final_claims["auth_time"] == temp_claims["auth_time"]

        # Even if user has fresh login, 2FA step-up token cannot be forged for biometric reauth
        assert (
            client.post(
                "/auth/biometric/enroll/challenge",
                headers={"Authorization": f"Bearer {final_token}"},
                json={"device_id": "devx", "device_name": "Phone X", "platform": "android"},
            ).status_code
            == 403
        )

    # 15 & 16. Multi-device enrollment & individual revocation leaves other devices active
    def test_15_16_multiple_devices_and_individual_revocation(self):
        user = _create_user()
        dev_a = _enroll_biometric_device(user["token"], device_id="dev_a", device_name="Pixel A")
        dev_b = _enroll_biometric_device(user["token"], device_id="dev_b", device_name="iPhone B", platform="ios")

        creds = client.get(
            "/auth/biometric/credentials",
            headers={"Authorization": f"Bearer {user['token']}"},
        ).json()
        assert len(creds) == 2

        rev = client.delete(
            f"/auth/biometric/credentials/{dev_a['credential_id']}",
            headers={"Authorization": f"Bearer {user['token']}"},
        )
        assert rev.status_code == 200

        # Device A fails, Device B still works!
        assert (
            client.post(
                "/auth/biometric/challenge",
                json={"credential_id": dev_a["credential_id"], "user_id": user["id"]},
            ).status_code
            == 401
        )
        assert (
            _biometric_login(user["id"], dev_b["credential_id"], dev_b["private_key"]).status_code
            == 200
        )

        # Revoke all clears remaining Device B too
        rev_all = client.delete(
            "/auth/biometric/credentials",
            headers={"Authorization": f"Bearer {user['token']}"},
        )
        assert rev_all.status_code == 200
        assert rev_all.json()["revoked_count"] == 1
        assert (
            client.post(
                "/auth/biometric/challenge",
                json={"credential_id": dev_b["credential_id"], "user_id": user["id"]},
            ).status_code
            == 401
        )

    # 17. Rate limiting
    def test_17_rate_limiting_enforced(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])
        statuses = []
        for _ in range(20):
            r = client.post(
                "/auth/biometric/challenge",
                json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
            )
            statuses.append(r.status_code)
        assert 429 in statuses

    # Enrollment Proof-of-Possession, replay & forged hardware claims
    def test_additional_enrollment_pop_replay_and_forged_hardware_claims(self, monkeypatch):
        user = _create_user()
        monkeypatch.setattr(core_config.settings, "ANDROID_REQUIRE_ATTESTATION", True)

        c_res = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_pop", "device_name": "Pixel Att", "platform": "android"},
        ).json()
        att_bytes = base64.b64decode(c_res["attestation_challenge_b64"])
        priv, spki_b64, chain_b64, _, root_digest, _ = _make_attested_ec_keypair(att_bytes, security_level=1)

        # Missing attestation chain on Android when ANDROID_REQUIRE_ATTESTATION=True -> rejected (even if client sends forged extra fields)
        forged_no_chain = client.post(
            "/auth/biometric/enroll/verify",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={
                "challenge_id": c_res["challenge_id"],
                "credential_id": c_res["credential_id"],
                "public_key_spki": spki_b64,
                "signature": _sign_payload(priv, c_res["challenge_payload"]),
                "attestation_chain": [],
                "is_hardware_backed": True,  # malicious extra claim ignored by server
            },
        )
        assert forged_no_chain.status_code in (400, 403)

        # Wrong PoP key signature -> 400/401
        c_res2 = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_pop2", "device_name": "Pixel Att", "platform": "android"},
        ).json()
        att2 = base64.b64decode(c_res2["attestation_challenge_b64"])
        priv2, spki2, chain2, _, rd2, _ = _make_attested_ec_keypair(att2, security_level=1)
        wrong_pop_priv = ec.generate_private_key(ec.SECP256R1())
        with (
            patch.object(att_svc, "_get_trusted_google_roots", return_value={rd2}),
            patch.object(att_svc, "_get_revoked_serials", return_value={}),
        ):
            bad_pop = client.post(
                "/auth/biometric/enroll/verify",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={
                    "challenge_id": c_res2["challenge_id"],
                    "credential_id": c_res2["credential_id"],
                    "public_key_spki": spki2,
                    "signature": _sign_payload(wrong_pop_priv, c_res2["challenge_payload"]),
                    "attestation_chain": chain2,
                },
            )
        assert bad_pop.status_code in (400, 401)

        # Fresh challenge with valid attestation + valid PoP succeeds once, replay fails
        c_res3 = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_pop3", "device_name": "Pixel Att", "platform": "android"},
        ).json()
        att3 = base64.b64decode(c_res3["attestation_challenge_b64"])
        priv3, spki3, chain3, _, rd3, _ = _make_attested_ec_keypair(att3, security_level=1)
        valid_body = {
            "challenge_id": c_res3["challenge_id"],
            "credential_id": c_res3["credential_id"],
            "public_key_spki": spki3,
            "signature": _sign_payload(priv3, c_res3["challenge_payload"]),
            "attestation_chain": chain3,
        }
        with (
            patch.object(att_svc, "_get_trusted_google_roots", return_value={rd3}),
            patch.object(att_svc, "_get_revoked_serials", return_value={}),
        ):
            ok = client.post(
                "/auth/biometric/enroll/verify",
                headers={"Authorization": f"Bearer {user['token']}"},
                json=valid_body,
            )
            assert ok.status_code == 200, ok.text
            assert ok.json()["attestation_status"] == "verified_tee"

            # Replay same enrollment challenge must fail
            replay = client.post(
                "/auth/biometric/enroll/verify",
                headers={"Authorization": f"Bearer {user['token']}"},
                json=valid_body,
            )
            assert replay.status_code in (400, 401, 409)

    # Invalid Android Key Attestation cases (software-only, untrusted root, wrong challenge, noAuthRequired, allApplications, CRL revoked)
    def test_additional_invalid_android_attestation_rejected(self, monkeypatch):
        user = _create_user()
        monkeypatch.setattr(core_config.settings, "ANDROID_REQUIRE_ATTESTATION", True)
        monkeypatch.setattr(core_config.settings, "ANDROID_ATTESTATION_STRICT_CRL", True)

        cases = [
            ("software_level", dict(security_level=0)),
            ("wrong_challenge", dict(security_level=1, wrong_challenge=True)),
            ("no_auth_required", dict(security_level=1, include_no_auth_required=True)),
            ("all_applications", dict(security_level=1, include_all_applications=True)),
            ("auth_timeout_non_per_op", dict(security_level=1, auth_timeout=30)),
            ("missing_biometric_strong", dict(security_level=1, user_auth_type=1)),  # device PIN/pattern bit 1 only
            ("untrusted_root", dict(security_level=1, untrusted_root=True)),
            ("revoked_crl", dict(security_level=1, revoked_crl=True)),
        ]

        for label, opts in cases:
            rl.biometric_enroll_limiter.reset()
            c_res = client.post(
                "/auth/biometric/enroll/challenge",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={"device_id": f"dev_{label}", "device_name": label, "platform": "android"},
            ).json()
            att_bytes = (
                b"wrong-challenge-bytes"
                if opts.get("wrong_challenge")
                else base64.b64decode(c_res["attestation_challenge_b64"])
            )
            priv, spki_b64, chain_b64, _, root_digest, leaf_cert = _make_attested_ec_keypair(
                attestation_challenge=att_bytes,
                security_level=opts.get("security_level", 1),
                user_auth_type=opts.get("user_auth_type", 2),
                include_no_auth_required=opts.get("include_no_auth_required", False),
                auth_timeout=opts.get("auth_timeout"),
                include_all_applications=opts.get("include_all_applications", False),
            )
            trusted_roots = {"0" * 64} if opts.get("untrusted_root") else {root_digest}
            crl_entries = (
                {format(leaf_cert.serial_number, "x"): {"status": "REVOKED"}}
                if opts.get("revoked_crl")
                else {}
            )
            with (
                patch.object(att_svc, "_get_trusted_google_roots", return_value=trusted_roots),
                patch.object(att_svc, "_get_revoked_serials", return_value=crl_entries),
            ):
                r = client.post(
                    "/auth/biometric/enroll/verify",
                    headers={"Authorization": f"Bearer {user['token']}"},
                    json={
                        "challenge_id": c_res["challenge_id"],
                        "credential_id": c_res["credential_id"],
                        "public_key_spki": spki_b64,
                        "signature": _sign_payload(priv, c_res["challenge_payload"]),
                        "attestation_chain": chain_b64,
                    },
                )
                assert r.status_code in (400, 403), f"Case {label} was not rejected: {r.status_code} {r.text}"

    # Malformed public keys (RSA, P-384, junk) and malformed signatures
    def test_additional_malformed_keys_and_signatures(self):
        user = _create_user()
        c_res = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_mal", "device_name": "Phone", "platform": "android"},
        ).json()

        rsa_spki = base64.b64encode(
            rsa.generate_private_key(65537, 2048)
            .public_key()
            .public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
        ).decode("ascii")
        p384_priv = ec.generate_private_key(ec.SECP384R1())
        p384_spki = base64.b64encode(
            p384_priv.public_key().public_bytes(
                serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
            )
        ).decode("ascii")

        for bad_spki in ["not_base64!!", rsa_spki, p384_spki, base64.b64encode(b"tiny").decode()]:
            c_loop = client.post(
                "/auth/biometric/enroll/challenge",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={"device_id": "dev_mal", "device_name": "Phone", "platform": "android"},
            ).json()
            r = client.post(
                "/auth/biometric/enroll/verify",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={
                    "challenge_id": c_loop["challenge_id"],
                    "credential_id": c_loop["credential_id"],
                    "public_key_spki": bad_spki,
                    "signature": base64.b64encode(b"bad").decode(),
                    "attestation_chain": [],
                },
            )
            assert r.status_code in (400, 422), f"Unexpected {r.status_code} for malformed key"

        # Malformed base64 signature during login
        enrolled = _enroll_biometric_device(user["token"])
        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        ).json()
        # Short malformed base64 signature rejected at validation layer (422),
        # and >=64 char malformed base64 rejected cleanly by verifier (401)
        bad_sig_short = client.post(
            "/auth/biometric/verify",
            json={
                "challenge_id": ch["challenge_id"],
                "credential_id": enrolled["credential_id"],
                "user_id": user["id"],
                "signature": "!!!not-valid-base64!!!",
            },
        )
        assert bad_sig_short.status_code == 422

        bad_sig_long = client.post(
            "/auth/biometric/verify",
            json={
                "challenge_id": ch["challenge_id"],
                "credential_id": enrolled["credential_id"],
                "user_id": user["id"],
                "signature": "!" * 72,
            },
        )
        assert bad_sig_long.status_code == 401

    # Cross-purpose challenge substitution
    def test_additional_cross_purpose_challenge_substitution(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        # Try feeding an enrollment challenge_id into /auth/biometric/verify
        enroll_ch = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_subst", "device_name": "Phone", "platform": "android"},
        ).json()
        sig = _sign_payload(enrolled["private_key"], enroll_ch["challenge_payload"])
        res = client.post(
            "/auth/biometric/verify",
            json={
                "challenge_id": enroll_ch["challenge_id"],
                "credential_id": enrolled["credential_id"],
                "user_id": user["id"],
                "signature": sig,
            },
        )
        assert res.status_code == 401

        # Payload tampering check (ensure canonical string enforces purpose)
        now = datetime.now(timezone.utc)
        p1 = build_canonical_challenge_payload(
            challenge_id="ch1",
            credential_id="cred1",
            user_id=user["id"],
            purpose="auth",
            nonce_b64="nonce1",
            expires_at=now,
        )
        p2 = build_canonical_challenge_payload(
            challenge_id="ch1",
            credential_id="cred1",
            user_id=user["id"],
            purpose="enroll",
            nonce_b64="nonce1",
            expires_at=now,
        )
        assert p1 != p2

    # Concurrent revocation + verify race
    def test_additional_concurrent_revocation_and_verify_race(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])
        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        ).json()
        sig = _sign_payload(enrolled["private_key"], ch["challenge_payload"])

        def do_verify():
            return client.post(
                "/auth/biometric/verify",
                json={
                    "challenge_id": ch["challenge_id"],
                    "credential_id": enrolled["credential_id"],
                    "user_id": user["id"],
                    "signature": sig,
                },
            )

        def do_revoke():
            return client.delete(
                f"/auth/biometric/credentials/{enrolled['credential_id']}",
                headers={"Authorization": f"Bearer {user['token']}"},
            )

        with ThreadPoolExecutor(max_workers=2) as pool:
            f_verify = pool.submit(do_verify)
            f_revoke = pool.submit(do_revoke)
            r_verify = f_verify.result()
            r_revoke = f_revoke.result()

        assert r_revoke.status_code == 200
        if r_verify.status_code == 200:
            # Even if verify committed just before revoke, its session MUST already be rejected post-revoke
            tok = r_verify.json()["access_token"]
            assert (
                client.get(
                    "/auth/biometric/credentials",
                    headers={"Authorization": f"Bearer {tok}"},
                ).status_code
                == 401
            )
        else:
            assert r_verify.status_code == 401

    # Expired challenge cleanup & account deletion cascade cleanup
    def test_additional_challenge_cleanup_and_account_delete_cascade(self):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        ch = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        ).json()

        db = _ModuleSessionLocal()
        try:
            row = (
                db.query(BiometricChallenge)
                .filter(BiometricChallenge.id == ch["challenge_id"])
                .first()
            )
            row.expires_at = datetime.now(timezone.utc) - timedelta(hours=2)
            db.commit()

            deleted = cleanup_expired_challenges(db)
            assert deleted >= 1
            assert (
                db.query(BiometricChallenge)
                .filter(BiometricChallenge.id == ch["challenge_id"])
                .first()
                is None
            )

            # Deleting user must cascade-remove BiometricCredential rows
            u = db.query(User).filter(User.id == user["id"]).first()
            db.delete(u)
            db.commit()
            assert (
                db.query(BiometricCredential)
                .filter(BiometricCredential.credential_id == enrolled["credential_id"])
                .first()
                is None
            )
        finally:
            db.close()

    # Production HTTPS enforcement
    def test_additional_production_https_enforcement(self, monkeypatch):
        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])

        class _OkRedis:
            def eval(self, *_args, **_kwargs):
                return [1, 0]

        rl.set_redis_client_override(_OkRedis())
        monkeypatch.setenv("ENV", "production")
        plain_http = client.post(
            "/auth/biometric/challenge",
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        )
        assert plain_http.status_code == 403
        assert "HTTPS is required" in plain_http.json()["detail"]

        proxied_https = client.post(
            "/auth/biometric/challenge",
            headers={"X-Forwarded-Proto": "https"},
            json={"credential_id": enrolled["credential_id"], "user_id": user["id"]},
        )
        assert proxied_https.status_code == 200

    # PostgreSQL SQL compilation & versioned migration idempotency checks
    def test_additional_postgres_dialect_and_migration_idempotency(self):
        # Running versioned migrations a second time must be safely idempotent
        second_run = core_migrations.run_versioned_migrations(_module_engine)
        assert second_run == []

        # Verify SQLAlchemy query emits row-level lock syntax under PostgreSQL dialect
        db = _ModuleSessionLocal()
        try:
            stmt = (
                db.query(BiometricChallenge)
                .filter(BiometricChallenge.id == "dummy")
                .with_for_update()
                .statement
            )
            pg_sql = str(stmt.compile(dialect=postgresql.dialect()))
            assert "FOR UPDATE" in pg_sql
        finally:
            db.close()

    # ── Hardening Section 1 & 2: Leaf Public Key Binding + Hardware-Only Checks ──
    def test_hardening_attestation_leaf_key_binding_and_hw_enforcement(self, monkeypatch):
        user = _create_user()
        core_config.settings.ANDROID_REQUIRE_ATTESTATION = True
        core_config.settings.ANDROID_ATTESTATION_STRICT_CRL = True
        core_config.settings.ANDROID_REQUIRE_VERIFIED_BOOT = True
        monkeypatch.setenv("ANDROID_EXPECTED_PACKAGE_NAMES", "com.twoofus.app")
        expected_digest = hashlib.sha256(b"prod-signing-cert").digest()
        monkeypatch.setenv("ANDROID_EXPECTED_SIGNING_DIGESTS", expected_digest.hex())

        # 1. Valid hardware attestation paired with UNRELATED software EC P-256 key MUST FAIL!
        c1 = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_swap", "device_name": "Pixel 9", "platform": "android"},
        ).json()
        att1 = base64.b64decode(c1["attestation_challenge_b64"])
        _, _, chain1, _, rd1, _ = _make_attested_ec_keypair(
            att1,
            security_level=2,
            root_of_trust=(True, 0),
            app_id=("com.twoofus.app", expected_digest),
        )
        sw_priv = ec.generate_private_key(ec.SECP256R1())
        sw_spki = base64.b64encode(
            sw_priv.public_key().public_bytes(
                serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo
            )
        ).decode("ascii")
        with (
            patch.object(att_svc, "_get_trusted_google_roots", return_value={rd1}),
            patch.object(att_svc, "_get_revoked_serials", return_value={}),
        ):
            r_mismatch = client.post(
                "/auth/biometric/enroll/verify",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={
                    "challenge_id": c1["challenge_id"],
                    "credential_id": c1["credential_id"],
                    "public_key_spki": sw_spki,  # different from leaf cert key!
                    "signature": _sign_payload(sw_priv, c1["challenge_payload"]),
                    "attestation_chain": chain1,
                },
            )
        assert r_mismatch.status_code == 400
        assert "does not match" in r_mismatch.json()["detail"]

        # 2. Reject software-enforced-only userAuthType, imported key origin, unlocked boot, wrong package
        hardening_fail_cases = [
            ("sw_only_user_auth", dict(user_auth_type=None, sw_user_auth_type=2, root_of_trust=(True, 0), app_id=("com.twoofus.app", expected_digest))),
            ("imported_origin", dict(origin=2, root_of_trust=(True, 0), app_id=("com.twoofus.app", expected_digest))),
            ("unlocked_bootloader", dict(root_of_trust=(False, 2), app_id=("com.twoofus.app", expected_digest))),
            ("missing_root_of_trust", dict(root_of_trust=None, app_id=("com.twoofus.app", expected_digest))),
            ("wrong_package_name", dict(root_of_trust=(True, 0), app_id=("com.evil.clone", expected_digest))),
            ("wrong_signing_digest", dict(root_of_trust=(True, 0), app_id=("com.twoofus.app", hashlib.sha256(b"evil-cert").digest()))),
        ]
        for label, opts in hardening_fail_cases:
            rl.biometric_enroll_limiter.reset()
            cx = client.post(
                "/auth/biometric/enroll/challenge",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={"device_id": f"dev_{label}", "device_name": label, "platform": "android"},
            ).json()
            attx = base64.b64decode(cx["attestation_challenge_b64"])
            px, spkix, chainx, _, rdx, _ = _make_attested_ec_keypair(attx, security_level=1, **opts)
            with (
                patch.object(att_svc, "_get_trusted_google_roots", return_value={rdx}),
                patch.object(att_svc, "_get_revoked_serials", return_value={}),
            ):
                rx = client.post(
                    "/auth/biometric/enroll/verify",
                    headers={"Authorization": f"Bearer {user['token']}"},
                    json={
                        "challenge_id": cx["challenge_id"],
                        "credential_id": cx["credential_id"],
                        "public_key_spki": spkix,
                        "signature": _sign_payload(px, cx["challenge_payload"]),
                        "attestation_chain": chainx,
                    },
                )
            assert rx.status_code == 400, f"Expected 400 for {label}, got {rx.status_code}: {rx.text}"

        # 3. Valid StrongBox + Verified Boot + Matching Package/Signer + Matching Leaf SPKI SUCCEEDS
        rl.biometric_enroll_limiter.reset()
        c_ok = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={"device_id": "dev_valid_sb", "device_name": "Pixel StrongBox", "platform": "android"},
        ).json()
        att_ok = base64.b64decode(c_ok["attestation_challenge_b64"])
        p_ok, spki_ok, chain_ok, _, rd_ok, _ = _make_attested_ec_keypair(
            att_ok,
            security_level=2,
            root_of_trust=(True, 0),
            app_id=("com.twoofus.app", expected_digest),
        )
        with (
            patch.object(att_svc, "_get_trusted_google_roots", return_value={rd_ok}),
            patch.object(att_svc, "_get_revoked_serials", return_value={}),
        ):
            r_ok = client.post(
                "/auth/biometric/enroll/verify",
                headers={"Authorization": f"Bearer {user['token']}"},
                json={
                    "challenge_id": c_ok["challenge_id"],
                    "credential_id": c_ok["credential_id"],
                    "public_key_spki": spki_ok,
                    "signature": _sign_payload(p_ok, c_ok["challenge_payload"]),
                    "attestation_chain": chain_ok,
                },
            )
        assert r_ok.status_code == 200, r_ok.text
        assert r_ok.json()["attestation_status"] == "verified_strongbox"

    # ── Hardening Section 3: Production Policy & Unverified Android Credential Blocking ──
    def test_hardening_production_policy_blocks_unverified_android_and_weak_config(self, monkeypatch):
        # Production config guard refuses weak settings
        core_config.settings.__dict__.pop("_override_android_require_attestation", None)
        core_config.settings.__dict__.pop("_override_android_strict_crl", None)
        core_config.settings.__dict__.pop("_override_android_verified_boot", None)
        monkeypatch.setattr(core_config.settings, "SECRET_KEY", "test-prod-secret-not-fallback-1234567890")
        monkeypatch.setenv("ENV", "production")
        monkeypatch.setenv("ANDROID_REQUIRE_ATTESTATION", "false")
        with pytest.raises(RuntimeError, match="ANDROID_REQUIRE_ATTESTATION"):
            core_config.validate_production_security_config()

        monkeypatch.delenv("ANDROID_REQUIRE_ATTESTATION", raising=False)
        monkeypatch.delenv("ANDROID_ATTESTATION_STRICT_CRL", raising=False)
        monkeypatch.delenv("ANDROID_REQUIRE_VERIFIED_BOOT", raising=False)
        # Unset env in production defaults to strict TRUE
        assert core_config.settings.ANDROID_REQUIRE_ATTESTATION is True
        assert core_config.settings.ANDROID_ATTESTATION_STRICT_CRL is True
        assert core_config.settings.ANDROID_REQUIRE_VERIFIED_BOOT is True
        assert core_config.settings.RATE_LIMIT_REQUIRE_REDIS is True

        # Missing expected package name / signing digest / Redis in production MUST fail startup
        with pytest.raises(RuntimeError, match="ANDROID_EXPECTED_PACKAGE_NAMES"):
            core_config.validate_production_security_config()
        monkeypatch.setenv("ANDROID_EXPECTED_PACKAGE_NAMES", "com.twoofus.app")
        with pytest.raises(RuntimeError, match="ANDROID_EXPECTED_SIGNING_DIGESTS"):
            core_config.validate_production_security_config()
        monkeypatch.setenv("ANDROID_EXPECTED_SIGNING_DIGESTS", "aa" * 32)
        with pytest.raises(RuntimeError, match="REDIS_URL"):
            core_config.validate_production_security_config()
        monkeypatch.setenv("REDIS_URL", "rediss://default:pass@example.test:6379")
        core_config.validate_production_security_config()
        monkeypatch.delenv("REDIS_URL", raising=False)

        # Switch back to dev for enrollment of an unverified credential, then enable strict policy
        monkeypatch.delenv("ENV", raising=False)
        core_config.settings.ANDROID_REQUIRE_ATTESTATION = False
        user = _create_user()
        legacy_unverified_android = _enroll_biometric_device(user["token"], platform="android")
        bio_session_res = _biometric_login(
            user["id"],
            legacy_unverified_android["credential_id"],
            legacy_unverified_android["private_key"],
        )
        assert bio_session_res.status_code == 200
        preexisting_bio_token = bio_session_res.json()["access_token"]

        # Also obtain a pending 2FA token before policy tightens
        setup = client.post("/2fa/setup", headers={"Authorization": f"Bearer {user['token']}"}).json()
        client.post(
            "/2fa/enable",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={
                "method": "totp",
                "code": generate_totp_code(setup["secret"]),
                "secret": setup["secret"],
                "backup_codes": setup["backup_codes"],
            },
        )
        pending_step = _biometric_login(
            user["id"],
            legacy_unverified_android["credential_id"],
            legacy_unverified_android["private_key"],
        ).json()
        pending_tok = pending_step["temp_token"]

        # Enable strict production Android attestation policy -> unverified Android credential MUST BE BLOCKED!
        core_config.settings.ANDROID_REQUIRE_ATTESTATION = True
        assert (
            client.post(
                "/auth/biometric/challenge",
                json={"credential_id": legacy_unverified_android["credential_id"], "user_id": user["id"]},
            ).status_code
            == 401
        )
        assert (
            client.get(
                "/auth/biometric/credentials",
                headers={"Authorization": f"Bearer {preexisting_bio_token}"},
            ).status_code
            == 401
        )
        assert (
            client.post(
                "/2fa/verify-login",
                json={"temp_token": pending_tok, "code": generate_totp_code(setup["secret"])},
            ).status_code
            == 401
        )

    # ── Hardening Section 4: Reauthentication Hardening & Session Binding ──
    def test_hardening_reauth_cannot_bypass_first_factor_or_cross_session(self):
        user = _create_user()
        setup = client.post("/2fa/setup", headers={"Authorization": f"Bearer {user['token']}"}).json()
        secret = setup["secret"]
        client.post(
            "/2fa/enable",
            headers={"Authorization": f"Bearer {user['token']}"},
            json={
                "method": "totp",
                "code": generate_totp_code(secret),
                "secret": secret,
                "backup_codes": setup["backup_codes"],
            },
        )

        # Log in cleanly via Session A and Session B using real 2FA backup codes
        l_a = client.post("/login", json={"email": user["email"], "password": user["password"]}).json()
        tok_a = client.post(
            "/2fa/verify-login",
            json={"temp_token": l_a["temp_token"], "code": setup["backup_codes"][0]},
        ).json()["access_token"]

        l_b = client.post("/login", json={"email": user["email"], "password": user["password"]}).json()
        tok_b = client.post(
            "/2fa/verify-login",
            json={"temp_token": l_b["temp_token"], "code": setup["backup_codes"][1]},
        ).json()["access_token"]

        # 1. TOTP alone WITHOUT password/Google MUST FAIL
        totp_only = client.post(
            "/auth/reauthenticate",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={"two_factor_code": generate_totp_code(secret)},
        )
        assert totp_only.status_code == 401

        # 2. Password without 2FA code when 2FA enabled MUST FAIL
        pwd_no_2fa = client.post(
            "/auth/reauthenticate",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={"password": user["password"]},
        )
        assert pwd_no_2fa.status_code == 401

        # 3. Google access_token without id_token MUST FAIL
        g_access_only = client.post(
            "/auth/reauthenticate",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={"google_access_token": "opaque_access_token"},
        )
        assert g_access_only.status_code == 401

        # 4. Complete password + 2FA reauth bound to Session A
        reauth_a = client.post(
            "/auth/reauthenticate",
            headers={"Authorization": f"Bearer {tok_a}"},
            json={"password": user["password"], "two_factor_code": setup["backup_codes"][2]},
        )
        assert reauth_a.status_code == 200
        reauth_token_a = reauth_a.json()["reauth_token"]

        # 5. reauth_token cannot access ordinary endpoints
        assert (
            client.get(
                "/auth/biometric/credentials",
                headers={"Authorization": f"Bearer {reauth_token_a}"},
            ).status_code
            == 401
        )
        assert (
            client.post(
                "/call/ticket",
                headers={"Authorization": f"Bearer {reauth_token_a}"},
            ).status_code
            == 401
        )

        # 6. Cross-session substitution: Session A's reauth_token REJECTED when presented with Session B's Bearer JWT!
        cross_sess = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {tok_b}", "X-Reauth-Token": reauth_token_a},
            json={"device_id": "dev_cross", "device_name": "Phone", "platform": "android"},
        )
        assert cross_sess.status_code == 403

        # Matching Session A succeeds
        same_sess = client.post(
            "/auth/biometric/enroll/challenge",
            headers={"Authorization": f"Bearer {tok_a}", "X-Reauth-Token": reauth_token_a},
            json={"device_id": "dev_same", "device_name": "Phone", "platform": "android"},
        )
        assert same_sess.status_code == 200

    # ── Hardening Section 7: Distributed Redis Rate Limiter & Fail-Closed ──
    def test_hardening_distributed_redis_rate_limiter_and_fail_closed(self, monkeypatch):
        from fastapi import HTTPException

        class _FakeRedis:
            def __init__(self):
                self.buckets = {}

            def eval(self, _script, _numkeys, key, window_start_ms, now_ms, max_req, _win_ms, member):
                entries = [m for m in self.buckets.get(key, []) if m[1] >= int(window_start_ms)]
                self.buckets[key] = entries
                if len(entries) >= int(max_req):
                    return [0, 5000]
                entries.append((member, int(now_ms)))
                return [1, 0]

            def scan_iter(self, match="*"):
                return list(self.buckets.keys())

            def delete(self, *keys):
                for k in keys:
                    self.buckets.pop(k, None)

        shared_redis = _FakeRedis()
        rl.set_redis_client_override(shared_redis)

        worker1_limiter = rl.SlidingWindowRateLimiter(max_requests=3, window_seconds=60, prefix="dist_test")
        worker2_limiter = rl.SlidingWindowRateLimiter(max_requests=3, window_seconds=60, prefix="dist_test")

        # Across 2 separate worker instances, shared Redis blocks the 4th attempt
        worker1_limiter.check_key("user:99")
        worker2_limiter.check_key("user:99")
        worker1_limiter.check_key("user:99")
        with pytest.raises(HTTPException) as exc_info:
            worker2_limiter.check_key("user:99")
        assert exc_info.value.status_code == 429

        # Simulate Redis outage under fail-closed production mode -> HTTP 503
        class _BrokenRedis:
            def eval(self, *args, **kwargs):
                raise ConnectionError("Redis unreachable")

        rl.set_redis_client_override(_BrokenRedis())
        monkeypatch.setenv("RATE_LIMIT_FAIL_CLOSED", "true")
        with pytest.raises(HTTPException) as exc503:
            worker1_limiter.check_key("user:100")
        assert exc503.value.status_code == 503

    # ── Hardening Section 8: WebSocket, Ticket & Legacy JWT Revocation ──
    def test_hardening_websocket_ticket_and_legacy_jwt_revocation(self):
        import asyncio
        from backend.app.services.signaling_manager import secure_call_manager
        from backend.app.main import get_user_from_token_str

        user = _create_user()
        enrolled = _enroll_biometric_device(user["token"])
        bio_tok = _biometric_login(
            user["id"], enrolled["credential_id"], enrolled["private_key"]
        ).json()["access_token"]

        # 1. Valid biometric JWT can obtain WebSocket ticket & pass authenticate_socket
        t_res = client.post("/call/ticket", headers={"Authorization": f"Bearer {bio_tok}"})
        assert t_res.status_code == 200
        ticket = t_res.json()["ticket"]
        assert asyncio.run(secure_call_manager.authenticate_socket(bio_tok)) == user["id"]

        # 2. Revoke biometric credential BEFORE ticket is redeemed -> ticket AND socket auth rejected!
        rev = client.delete(
            f"/auth/biometric/credentials/{enrolled['credential_id']}",
            headers={"Authorization": f"Bearer {user['token']}"},
        )
        assert rev.status_code == 200
        assert secure_call_manager.redeem_ticket(ticket) is None
        assert asyncio.run(secure_call_manager.authenticate_socket(bio_tok)) is None
        assert (
            client.post("/call/ticket", headers={"Authorization": f"Bearer {bio_tok}"}).status_code
            == 401
        )

        # 3. Legacy JWT compatibility: JWT without `ver` or `auth_time` works while token_version == 1
        legacy_jwt = create_access_token({"sub": str(user["id"]), "email": user["email"]})
        assert (
            client.get("/auth/biometric/credentials", headers={"Authorization": f"Bearer {legacy_jwt}"}).status_code
            == 200
        )
        assert asyncio.run(secure_call_manager.authenticate_socket(legacy_jwt)) == user["id"]
        # Legacy JWT without auth_time CANNOT satisfy require_recent_full_auth
        assert (
            client.post(
                "/auth/biometric/enroll/challenge",
                headers={"Authorization": f"Bearer {legacy_jwt}"},
                json={"device_id": "dev_leg", "device_name": "Phone", "platform": "android"},
            ).status_code
            == 403
        )

        # Password reset bumps token_version -> immediately invalidates BOTH legacy JWT and WebSocket auth!
        db = _ModuleSessionLocal()
        try:
            u = db.query(User).filter(User.id == user["id"]).first()
            u.reset_otp = "112233"
            u.reset_otp_expires_at = datetime.now(timezone.utc) + timedelta(minutes=10)
            db.commit()
        finally:
            db.close()

        assert (
            client.post(
                "/reset-password",
                json={
                    "email_or_username": user["email"],
                    "reset_code": "112233",
                    "new_password": "ResetLegacyCheck!99",
                },
            ).status_code
            == 200
        )
        assert (
            client.get("/auth/biometric/credentials", headers={"Authorization": f"Bearer {legacy_jwt}"}).status_code
            == 401
        )
        assert asyncio.run(secure_call_manager.authenticate_socket(legacy_jwt)) is None
        db = _ModuleSessionLocal()
        try:
            with pytest.raises(Exception):
                get_user_from_token_str(legacy_jwt, db)
        finally:
            db.close()

    # ── Final Integration: Reverse-Proxy Anti-Spoofing, Prod Fail-Closed Redis & Cross-Worker WS ──
    def test_integration_proxy_antispoofing_prod_redis_and_multiworker_ws(self, monkeypatch):
        from fastapi import HTTPException
        from backend.app.services.signaling_manager import SecureSignalingManager

        # 1. Production mode without Redis MUST fail closed (503) rather than falling back to memory
        monkeypatch.setenv("ENV", "production")
        rl.set_redis_client_override(None)
        with pytest.raises(HTTPException) as exc503:
            rl.biometric_challenge_limiter.check_key("prod_no_redis")
        assert exc503.value.status_code == 503
        monkeypatch.delenv("ENV", raising=False)

        # 2. Untrusted peer cannot spoof X-Forwarded-For; trusted Render proxy uses rightmost hop
        class _DummyReq:
            def __init__(self, peer: str, xff: str | None):
                self.client = type("Client", (), {"host": peer})()
                self.headers = {"x-forwarded-for": xff} if xff else {}

        assert rl.biometric_challenge_limiter._get_client_ip(
            _DummyReq("198.51.100.10", "1.2.3.4")
        ) == "198.51.100.10"

        monkeypatch.setenv("RENDER", "true")
        monkeypatch.setenv("TRUSTED_PROXY_HOPS", "1")
        assert rl.biometric_challenge_limiter._get_client_ip(
            _DummyReq("10.0.0.5", "spoofed.ip, 203.0.113.9")
        ) == "203.0.113.9"
        monkeypatch.delenv("RENDER", raising=False)
        monkeypatch.delenv("TRUSTED_PROXY_HOPS", raising=False)

        # 3. Root rotation only trusts explicitly pinned roots, never arbitrary downloads
        custom_root = "ab" * 32
        roots = att_svc._get_trusted_google_roots(configured_roots={custom_root})
        assert custom_root in roots
        assert len(roots) >= 3  # 2 official Google roots + explicit rotation root

        # 4. Cross-worker WebSocket ticket + Redis Pub/Sub revocation
        class _CrossWorkerFakeRedis:
            def __init__(self):
                self.kv = {}
                self.published = []

            def set(self, k, v, ex=None):
                self.kv[k] = v

            def eval(self, _script, _n, key):
                return self.kv.pop(key, None)

            def publish(self, channel, message):
                self.published.append((channel, message))

        shared_bus = _CrossWorkerFakeRedis()
        rl.set_redis_client_override(shared_bus)

        user = _create_user()
        worker_a = SecureSignalingManager()
        worker_b = SecureSignalingManager()

        ticket = worker_a.create_ticket(user["id"], claims={"ver": 1})
        # Worker B redeems single-use ticket created by Worker A
        redeemed = worker_b.redeem_ticket_claims(ticket)
        assert redeemed is not None and redeemed["user_id"] == user["id"]
        # Second redemption across either worker MUST fail
        assert worker_a.redeem_ticket_claims(ticket) is None
        assert worker_b.redeem_ticket_claims(ticket) is None

        # Revocation publishes across workers via Redis Pub/Sub
        worker_a.revoke_user_sessions_sync(user["id"], cred_id="cred_multi")
        assert len(shared_bus.published) == 1
        assert shared_bus.published[0][0] == "twoofus:ws_revocations"
