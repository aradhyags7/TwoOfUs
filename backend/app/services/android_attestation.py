import base64
import hashlib
import hmac
import os
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Dict, List, Optional, Set, Tuple

import httpx
from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

ANDROID_KEY_ATTESTATION_OID = "1.3.6.1.4.1.11129.2.1.17"

# Official Google Hardware Attestation Root CA SPKI SHA-256 digests
# Verified from https://android.googleapis.com/attestation/root
# (0: Legacy RSA-4096 Google Hardware Attestation Root,
#  1: Google LLC CN=Key Attestation CA1 EC P-384 RKP Root)
DEFAULT_GOOGLE_ROOT_SPKI_SHA256: Set[str] = {
    "feb2ea7551ee316ed4bb443c8293b884dbfdea40b603ee3e4f4a897e4580fbae",
    "3ee44512a1af2beb39c889490c60ea3f82e43f5d5a5532f5ab9419f676cd07ec",
}

GOOGLE_ATTESTATION_ROOT_URL = "https://android.googleapis.com/attestation/root"
GOOGLE_ATTESTATION_STATUS_URL = "https://android.googleapis.com/attestation/status"

# Android Keymaster constants
KM_PURPOSE_SIGN = 2
KM_ALGORITHM_EC = 3
KM_DIGEST_SHA_2_256 = 4
KM_EC_CURVE_P_256 = 1
KM_ORIGIN_GENERATED = 0
VERIFIED_BOOT_VERIFIED = 0

# User auth types (bitmask)
HW_AUTH_PASSWORD = 1
HW_AUTH_BIOMETRIC = 2

# Attestation SecurityLevel enum
SEC_LEVEL_SOFTWARE = 0
SEC_LEVEL_TRUSTED_ENVIRONMENT = 1
SEC_LEVEL_STRONGBOX = 2

_cache_lock = threading.Lock()
_cached_roots: Optional[Set[str]] = None
_cached_roots_expiry: float = 0.0
_cached_revoked_serials: Optional[Dict[str, str]] = None
_cached_status_expiry: float = 0.0


class AndroidAttestationError(ValueError):
    """Raised when Android Key Attestation validation fails."""


@dataclass
class AndroidAttestationResult:
    security_level: str  # "strongbox" | "tee"
    attestation_status: str  # "verified_strongbox" | "verified_tee"
    attestation_version: int
    keymaster_version: int


# ── Minimal ASN.1 DER TLV Parser ─────────────────────────────────────────────

def _read_length(data: bytes, offset: int) -> Tuple[int, int]:
    if offset >= len(data):
        raise AndroidAttestationError("Truncated DER length")
    first = data[offset]
    offset += 1
    if first < 0x80:
        return first, offset
    num_bytes = first & 0x7F
    if num_bytes == 0 or offset + num_bytes > len(data):
        raise AndroidAttestationError("Invalid DER indefinite or truncated length")
    length = int.from_bytes(data[offset:offset + num_bytes], "big")
    return length, offset + num_bytes


def _read_tlv(data: bytes, offset: int) -> Tuple[int, int, int, bytes, int]:
    """Reads a single ASN.1 DER TLV node: (tag_class, is_constructed, tag_number, value_bytes, next_offset)."""
    if offset >= len(data):
        raise AndroidAttestationError("Truncated DER tag")
    first = data[offset]
    offset += 1
    tag_class = (first & 0xC0) >> 6
    is_constructed = bool(first & 0x20)
    tag_num = first & 0x1F
    if tag_num == 0x1F:
        tag_num = 0
        while True:
            if offset >= len(data):
                raise AndroidAttestationError("Truncated high-tag-number DER tag")
            b = data[offset]
            offset += 1
            tag_num = (tag_num << 7) | (b & 0x7F)
            if not (b & 0x80):
                break
    length, offset = _read_length(data, offset)
    end = offset + length
    if end > len(data):
        raise AndroidAttestationError("Truncated DER value")
    return tag_class, is_constructed, tag_num, data[offset:end], end


def _parse_sequence(data: bytes) -> List[Tuple[int, bool, int, bytes]]:
    pos = 0
    items: List[Tuple[int, bool, int, bytes]] = []
    while pos < len(data):
        tc, cons, tn, val, pos = _read_tlv(data, pos)
        items.append((tc, cons, tn, val))
    return items


def _decode_der_int(val: bytes) -> int:
    if not val:
        raise AndroidAttestationError("Empty DER integer")
    return int.from_bytes(val, "big", signed=True)


def _unwrap_single_element(data: bytes, expected_universal_tag: int) -> bytes:
    tc, _, tn, val, end = _read_tlv(data, 0)
    if tc != 0 or tn != expected_universal_tag or end != len(data):
        raise AndroidAttestationError(f"Expected universal tag {expected_universal_tag}, got class={tc} tag={tn}")
    return val


def _parse_int_set(inner_der: bytes) -> Set[int]:
    set_body = _unwrap_single_element(inner_der, 0x11)  # SET
    result: Set[int] = set()
    for tc, _, tn, val in _parse_sequence(set_body):
        if tc == 0 and tn == 0x02:  # INTEGER
            result.add(_decode_der_int(val))
    return result


def _parse_root_of_trust(seq_bytes: bytes) -> Dict[str, object]:
    """Parses Android Key Attestation RootOfTrust SEQUENCE (tag 704)."""
    body = _unwrap_single_element(seq_bytes, 0x10)
    fields = _parse_sequence(body)
    if len(fields) < 3:
        raise AndroidAttestationError("Invalid RootOfTrust sequence")

    tc1, _, tn1, val1 = fields[1]
    if tc1 != 0 or tn1 != 0x01 or len(val1) != 1:
        raise AndroidAttestationError("Invalid RootOfTrust deviceLocked field")
    device_locked = val1[0] != 0

    tc2, _, tn2, val2 = fields[2]
    if tc2 != 0 or tn2 != 0x0A:
        raise AndroidAttestationError("Invalid RootOfTrust verifiedBootState field")
    verified_boot_state = _decode_der_int(val2)

    return {
        "verified_boot_key": fields[0][3],
        "device_locked": device_locked,
        "verified_boot_state": verified_boot_state,
    }


def _parse_attestation_application_id(wrapped_bytes: bytes) -> Dict[str, object]:
    """Parses Android AttestationApplicationId (tag 709 in software_enforced)."""
    app_id_der = _unwrap_single_element(wrapped_bytes, 0x04)  # OCTET STRING
    seq_body = _unwrap_single_element(app_id_der, 0x10)
    top = _parse_sequence(seq_body)
    if len(top) < 2:
        raise AndroidAttestationError("Invalid AttestationApplicationId structure")

    packages: Set[str] = set()
    # top[0] is (tc=0, cons=True, tn=0x11 SET, value_bytes)
    if top[0][0] != 0 or top[0][2] != 0x11:
        raise AndroidAttestationError("Invalid package_infos SET in AttestationApplicationId")
    for tc, _, tn, pkg_seq in _parse_sequence(top[0][3]):
        if tc == 0 and tn == 0x10:
            pkg_fields = _parse_sequence(pkg_seq)
            if pkg_fields and pkg_fields[0][0] == 0 and pkg_fields[0][2] == 0x04:
                packages.add(pkg_fields[0][3].decode("utf-8", errors="replace"))

    if top[1][0] != 0 or top[1][2] != 0x11:
        raise AndroidAttestationError("Invalid signature_digests SET in AttestationApplicationId")
    sig_digests: Set[str] = set()
    for tc, _, tn, dig in _parse_sequence(top[1][3]):
        if tc == 0 and tn == 0x04:
            sig_digests.add(dig.hex().lower())

    return {"packages": packages, "signature_digests": sig_digests}


def _parse_authorization_list(seq_der: bytes) -> Dict[int, object]:
    """Parses an Android AuthorizationList SEQUENCE into tag_number -> decoded value."""
    parsed: Dict[int, object] = {}
    for tc, cons, tn, val in _parse_sequence(seq_der):
        if tc != 2:  # Context-specific
            continue
        if tn in (1, 5):  # purpose, digest -> SET OF INTEGER
            parsed[tn] = _parse_int_set(val)
        elif tn in (2, 3, 10, 504, 505, 701):  # algorithm, keySize, ecCurve, userAuthType, authTimeout, origin
            int_bytes = _unwrap_single_element(val, 0x02)
            parsed[tn] = _decode_der_int(int_bytes)
        elif tn in (503, 509, 600):  # noAuthRequired, unlockedDeviceRequired, allApplications -> NULL
            _unwrap_single_element(val, 0x05)
            parsed[tn] = True
        elif tn == 704:
            parsed[tn] = _parse_root_of_trust(val)
        elif tn == 709:
            parsed[tn] = _parse_attestation_application_id(val)
        else:
            parsed[tn] = val
    return parsed


def parse_key_description_extension(ext_bytes: bytes) -> Dict[str, object]:
    """Parses Android KeyDescription ASN.1 extension (OID 1.3.6.1.4.1.11129.2.1.17)."""
    seq_val = _unwrap_single_element(ext_bytes, 0x10)  # SEQUENCE
    fields = _parse_sequence(seq_val)
    if len(fields) < 8:
        raise AndroidAttestationError("Invalid KeyDescription sequence length")

    def expect_univ(idx: int, tag: int) -> bytes:
        tc, _, tn, val = fields[idx]
        if tc != 0 or tn != tag:
            raise AndroidAttestationError(f"Unexpected tag at index {idx}: class={tc} tag={tn}")
        return val

    att_version = _decode_der_int(expect_univ(0, 0x02))
    att_sec_level = _decode_der_int(expect_univ(1, 0x0A))  # ENUMERATED
    km_version = _decode_der_int(expect_univ(2, 0x02))
    km_sec_level = _decode_der_int(expect_univ(3, 0x0A))  # ENUMERATED
    att_challenge = expect_univ(4, 0x04)  # OCTET STRING
    _unique_id = expect_univ(5, 0x04)
    sw_enforced = _parse_authorization_list(expect_univ(6, 0x10))
    tee_enforced = _parse_authorization_list(expect_univ(7, 0x10))

    return {
        "attestation_version": att_version,
        "attestation_security_level": att_sec_level,
        "keymaster_version": km_version,
        "keymaster_security_level": km_sec_level,
        "attestation_challenge": att_challenge,
        "software_enforced": sw_enforced,
        "tee_enforced": tee_enforced,
    }


def _spki_sha256_hex(cert: x509.Certificate) -> str:
    spki_der = cert.public_key().public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo)
    return hashlib.sha256(spki_der).hexdigest()


def _verify_cert_signature(child: x509.Certificate, issuer: x509.Certificate) -> None:
    pub = issuer.public_key()
    sig = child.signature
    tbs = child.tbs_certificate_bytes
    hash_alg = child.signature_hash_algorithm
    if hash_alg is None:
        raise AndroidAttestationError("Unsupported certificate signature algorithm")
    try:
        if isinstance(pub, rsa.RSAPublicKey):
            if isinstance(child.signature_algorithm_parameters, padding.PSS):
                pub.verify(sig, tbs, child.signature_algorithm_parameters, hash_alg)
            else:
                pub.verify(sig, tbs, padding.PKCS1v15(), hash_alg)
        elif isinstance(pub, ec.EllipticCurvePublicKey):
            pub.verify(sig, tbs, ec.ECDSA(hash_alg))
        else:
            raise AndroidAttestationError("Unsupported issuer public key type")
    except InvalidSignature as exc:
        raise AndroidAttestationError("Attestation certificate chain signature invalid") from exc


def _get_trusted_google_roots(
    configured_roots: Optional[Set[str]] = None,
) -> Set[str]:
    """
    Returns pinned Google Hardware Attestation Root SPKI SHA-256 digests combined
    with explicitly configured rotation roots (ANDROID_ATTESTATION_TRUSTED_ROOTS).
    Never dynamically trusts unpinned remote root certificates.
    """
    return set(DEFAULT_GOOGLE_ROOT_SPKI_SHA256) | set(configured_roots or set())


def _get_revoked_serials(
    allow_network: bool = True,
    force_online: bool = False,
) -> Optional[Dict[str, str]]:
    global _cached_revoked_serials, _cached_status_expiry
    now = time.time()
    with _cache_lock:
        if _cached_revoked_serials is not None and now < _cached_status_expiry:
            return _cached_revoked_serials

    online_allowed = allow_network and (
        force_online
        or os.getenv("ANDROID_ATTESTATION_FETCH_ONLINE", "false").lower() in ("true", "1", "yes")
    )
    if not online_allowed:
        return None

    try:
        resp = httpx.get(GOOGLE_ATTESTATION_STATUS_URL, timeout=5.0)
        if resp.status_code == 200:
            entries = resp.json().get("entries", {})
            if isinstance(entries, dict):
                normalized = {
                    str(k).lower().lstrip("0") or "0": str(v.get("status", "REVOKED"))
                    for k, v in entries.items()
                    if isinstance(v, dict)
                }
                with _cache_lock:
                    _cached_revoked_serials = normalized
                    _cached_status_expiry = now + 1800.0
                return normalized
    except Exception:
        pass
    return None


def verify_android_attestation_chain(
    attestation_chain_b64: List[str],
    expected_public_key_spki_der: bytes,
    expected_challenge: bytes,
    *,
    trusted_root_spki_sha256: Optional[Set[str]] = None,
    revoked_serials: Optional[Dict[str, str]] = None,
    now: Optional[datetime] = None,
    strict_crl: bool = False,
    require_verified_boot: bool = False,
    expected_package_names: Optional[Set[str]] = None,
    expected_signing_digests: Optional[Set[str]] = None,
    configured_trusted_roots: Optional[Set[str]] = None,
) -> AndroidAttestationResult:
    """
    Strictly verifies an Android Key Attestation X.509 certificate chain:
    - Certificate chain length >= 2, validity windows, BasicConstraints CA check, and cryptographic signatures.
    - Root certificate SPKI pinned to trusted Google Hardware Attestation Root CAs.
    - Certificate serial numbers checked against revocation list.
    - Leaf public key matches submitted ECDSA P-256 public key SPKI.
    - Android Key Attestation extension (1.3.6.1.4.1.11129.2.1.17):
      - Challenge matches expected server challenge exactly.
      - Attestation & Keymaster security levels are TrustedEnvironment (1) or StrongBox (2).
      - Key properties: EC (3), keySize 256, P-256 if set, purpose includes SIGN (2), SHA-256 digest (4).
      - noAuthRequired absent, allApplications absent, biometric userAuthType required without password fallback,
        and no positive authTimeout (per-operation biometric authorization).
    """
    if not attestation_chain_b64 or len(attestation_chain_b64) < 2:
        raise AndroidAttestationError("Attestation chain must contain at least leaf and root certificates")

    check_time = now or datetime.now(timezone.utc)
    certs: List[x509.Certificate] = []
    for cert_b64 in attestation_chain_b64:
        try:
            der = base64.b64decode(cert_b64, validate=True)
            cert = x509.load_der_x509_certificate(der)
        except Exception as exc:
            raise AndroidAttestationError("Malformed certificate in attestation chain") from exc

        if check_time < cert.not_valid_before_utc or check_time > cert.not_valid_after_utc:
            raise AndroidAttestationError("Certificate in attestation chain is expired or not yet valid")
        certs.append(cert)

    # 1. Verify leaf public key is ECDSA P-256 and matches submitted SPKI canonically
    leaf_pub = certs[0].public_key()
    if not isinstance(leaf_pub, ec.EllipticCurvePublicKey) or not isinstance(leaf_pub.curve, ec.SECP256R1):
        raise AndroidAttestationError("Leaf attestation certificate public key is not ECDSA P-256")
    leaf_spki = leaf_pub.public_bytes(Encoding.DER, PublicFormat.SubjectPublicKeyInfo)
    if not hmac.compare_digest(leaf_spki, expected_public_key_spki_der):
        raise AndroidAttestationError("Leaf attestation certificate public key does not match submitted public key")

    # 2. Verify certificate chain signatures and CA basic constraints
    for i in range(len(certs) - 1):
        child = certs[i]
        issuer = certs[i + 1]
        if child.issuer != issuer.subject:
            raise AndroidAttestationError("Certificate issuer/subject mismatch in attestation chain")
        try:
            bc = issuer.extensions.get_extension_for_class(x509.BasicConstraints).value
            if not bc.ca:
                raise AndroidAttestationError("Issuer certificate is not marked as a CA")
        except x509.ExtensionNotFound as exc:
            raise AndroidAttestationError("Issuer certificate missing BasicConstraints CA extension") from exc
        _verify_cert_signature(child, issuer)

    # 3. Verify root is self-signed and pinned to Google Hardware Attestation Root
    root = certs[-1]
    if root.issuer != root.subject:
        raise AndroidAttestationError("Root certificate is not self-signed")
    _verify_cert_signature(root, root)

    allowed_roots = (
        trusted_root_spki_sha256
        if trusted_root_spki_sha256 is not None
        else _get_trusted_google_roots(configured_roots=configured_trusted_roots)
    )
    if _spki_sha256_hex(root) not in allowed_roots:
        raise AndroidAttestationError("Attestation chain does not terminate at a trusted Google Hardware Attestation Root CA")

    # 4. Revocation check
    crl = (
        revoked_serials
        if revoked_serials is not None
        else _get_revoked_serials(force_online=strict_crl)
    )
    if crl is None and strict_crl:
        raise AndroidAttestationError("Unable to verify Android attestation revocation status")
    if crl is not None:
        for cert in certs:
            raw_hex = format(cert.serial_number, "x").lower()
            stripped_hex = raw_hex.lstrip("0") or "0"
            for candidate in (raw_hex, stripped_hex):
                if candidate in crl:
                    raise AndroidAttestationError(f"Attestation certificate serial {stripped_hex} is {crl[candidate]}")

    # 5. Parse and validate Android Key Attestation extension on leaf cert
    try:
        ext = certs[0].extensions.get_extension_for_oid(x509.ObjectIdentifier(ANDROID_KEY_ATTESTATION_OID))
    except x509.ExtensionNotFound as exc:
        raise AndroidAttestationError("Leaf certificate missing Android Key Attestation extension") from exc

    raw_ext = getattr(ext.value, "value", None)
    if not isinstance(raw_ext, (bytes, bytearray)):
        raise AndroidAttestationError("Unable to read raw Android Key Attestation extension bytes")

    desc = parse_key_description_extension(bytes(raw_ext))
    att_level = int(desc["attestation_security_level"])  # type: ignore[arg-type]
    km_level = int(desc["keymaster_security_level"])  # type: ignore[arg-type]

    if att_level not in (SEC_LEVEL_TRUSTED_ENVIRONMENT, SEC_LEVEL_STRONGBOX) or km_level not in (
        SEC_LEVEL_TRUSTED_ENVIRONMENT,
        SEC_LEVEL_STRONGBOX,
    ):
        raise AndroidAttestationError("Key attestation reports software-level security; hardware backing required")

    att_challenge = desc["attestation_challenge"]
    if not isinstance(att_challenge, (bytes, bytearray)) or not hmac.compare_digest(bytes(att_challenge), expected_challenge):
        raise AndroidAttestationError("Attestation challenge mismatch")

    sw: Dict[int, object] = desc["software_enforced"]  # type: ignore[assignment]
    tee: Dict[int, object] = desc["tee_enforced"]  # type: ignore[assignment]

    if sw.get(503) or tee.get(503):
        raise AndroidAttestationError("Key has noAuthRequired set; biometric enforcement required")
    if sw.get(600) or tee.get(600):
        raise AndroidAttestationError("Key permits allApplications access")

    if tee.get(2) != KM_ALGORITHM_EC or tee.get(3) != 256:
        raise AndroidAttestationError("Attested key is not an ECDSA 256-bit key in hardware")
    if 10 in tee and tee.get(10) != KM_EC_CURVE_P_256:
        raise AndroidAttestationError("Attested key does not use P-256 curve")

    purposes = tee.get(1)
    if not isinstance(purposes, set) or KM_PURPOSE_SIGN not in purposes:
        raise AndroidAttestationError("Attested key does not enforce SIGN purpose in hardware")

    digests = tee.get(5)
    if not isinstance(digests, set) or KM_DIGEST_SHA_2_256 not in digests:
        raise AndroidAttestationError("Attested key does not include SHA-256 digest")

    # Hardware-enforced userAuthType ONLY (never accept software-enforced fallback)
    user_auth_type = tee.get(504)
    if not isinstance(user_auth_type, int) or (user_auth_type & HW_AUTH_BIOMETRIC) == 0 or (user_auth_type & HW_AUTH_PASSWORD) != 0:
        raise AndroidAttestationError("Hardware-enforced list does not enforce biometric-only authentication")

    auth_timeout_tee = tee.get(505)
    auth_timeout_sw = sw.get(505)
    if (isinstance(auth_timeout_tee, int) and auth_timeout_tee > 0) or (
        isinstance(auth_timeout_sw, int) and auth_timeout_sw > 0
    ):
        raise AndroidAttestationError("Attested key permits cached authTimeout; per-operation authentication required")

    if 701 in tee and tee.get(701) != KM_ORIGIN_GENERATED:
        raise AndroidAttestationError("Attested key origin is not generated inside hardware")

    rot = tee.get(704)
    if rot is not None:
        if not isinstance(rot, dict) or not rot.get("device_locked") or rot.get("verified_boot_state") != VERIFIED_BOOT_VERIFIED:
            raise AndroidAttestationError("Device bootloader is unlocked or verified boot state is not Verified")
    elif require_verified_boot:
        raise AndroidAttestationError("Hardware-enforced RootOfTrust / verified boot information is required by policy")

    if expected_package_names or expected_signing_digests:
        app_id_info = sw.get(709)
        if not isinstance(app_id_info, dict):
            raise AndroidAttestationError("AttestationApplicationId missing from certificate extension")
        if expected_package_names:
            pkgs = app_id_info.get("packages") or set()
            if not (set(pkgs) & set(expected_package_names)):  # type: ignore[arg-type]
                raise AndroidAttestationError("Attested application package name does not match policy")
        if expected_signing_digests:
            digs = app_id_info.get("signature_digests") or set()
            if not (set(digs) & set(expected_signing_digests)):  # type: ignore[arg-type]
                raise AndroidAttestationError("Attested application signing certificate digest does not match policy")

    effective_level = min(att_level, km_level)
    if effective_level == SEC_LEVEL_STRONGBOX:
        level_str = "strongbox"
        status_str = "verified_strongbox"
    else:
        level_str = "tee"
        status_str = "verified_tee"

    return AndroidAttestationResult(
        security_level=level_str,
        attestation_status=status_str,
        attestation_version=int(desc["attestation_version"]),  # type: ignore[arg-type]
        keymaster_version=int(desc["keymaster_version"]),  # type: ignore[arg-type]
    )
