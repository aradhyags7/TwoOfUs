from typing import List, Optional
from pydantic import BaseModel, Field


class ReauthenticateRequest(BaseModel):
    password: Optional[str] = None
    google_id_token: Optional[str] = None
    google_access_token: Optional[str] = None
    two_factor_code: Optional[str] = None


class ReauthenticateResponse(BaseModel):
    reauth_token: str
    expires_in_seconds: int


class BiometricEnrollChallengeRequest(BaseModel):
    device_id: str = Field(..., min_length=4, max_length=128)
    device_name: str = Field(..., min_length=1, max_length=128)
    platform: str = Field(..., pattern="^(android|ios)$")


class BiometricChallengeResponse(BaseModel):
    challenge_id: str
    credential_id: str
    challenge_payload: str
    attestation_challenge_b64: str
    expires_in_seconds: int


class BiometricEnrollVerifyRequest(BaseModel):
    challenge_id: str = Field(..., min_length=8, max_length=128)
    credential_id: str = Field(..., min_length=8, max_length=64)
    public_key_spki: str = Field(..., min_length=64, max_length=512)
    signature: str = Field(..., min_length=64, max_length=256)
    attestation_chain: Optional[List[str]] = None


class BiometricAuthChallengeRequest(BaseModel):
    credential_id: str = Field(..., min_length=8, max_length=64)
    user_id: int


class BiometricAuthVerifyRequest(BaseModel):
    challenge_id: str = Field(..., min_length=8, max_length=128)
    credential_id: str = Field(..., min_length=8, max_length=64)
    user_id: int
    signature: str = Field(..., min_length=64, max_length=256)


class BiometricCredentialInfo(BaseModel):
    credential_id: str
    device_id: str
    device_name: str
    platform: str
    key_algorithm: str
    attestation_status: str
    attestation_security_level: Optional[str] = None
    status: str
    is_active: bool
    created_at: str
    last_used_at: Optional[str] = None
    revoked_at: Optional[str] = None
    revocation_reason: Optional[str] = None


class BiometricRevokeResponse(BaseModel):
    success: bool
    message: str
    revoked_count: int = 0
    invalidated_sessions: bool = True
