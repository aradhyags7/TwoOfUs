from dotenv import load_dotenv
import os

# Load variables from .env
load_dotenv()

_FALLBACK_SECRET = "twoofus_super_secret_key_2026"


class Settings:
    SECRET_KEY = os.getenv("SECRET_KEY", _FALLBACK_SECRET)

    ALGORITHM = os.getenv(
        "ALGORITHM",
        "HS256"
    )

    try:
        ACCESS_TOKEN_EXPIRE_MINUTES = int(os.getenv("ACCESS_TOKEN_EXPIRE_MINUTES", "60") or "60")
    except (ValueError, TypeError):
        ACCESS_TOKEN_EXPIRE_MINUTES = 60

    # WebRTC STUN/TURN Configuration
    TURN_SECRET = os.getenv("TURN_SECRET", "")
    TURN_HOST = os.getenv("TURN_HOST", "")
    TURN_PORT = os.getenv("TURN_PORT", "3478")
    TURN_TLS_PORT = os.getenv("TURN_TLS_PORT", "5349")
    TURN_USERNAME = os.getenv("TURN_USERNAME", "")
    TURN_PASSWORD = os.getenv("TURN_PASSWORD", "")
    TURN_URLS = os.getenv("TURN_URLS", "")

    MEDIA_DIR = os.getenv("MEDIA_DIR", "media")
    MAX_IMAGE_SIZE_BYTES = 25 * 1024 * 1024  # 25 MB
    MAX_VIDEO_SIZE_BYTES = 100 * 1024 * 1024 # 100 MB
    MAX_FILE_SIZE_BYTES = 50 * 1024 * 1024   # 50 MB

    # SMTP Email Configuration
    SMTP_HOST = os.getenv("SMTP_HOST", "")
    SMTP_PORT = int(os.getenv("SMTP_PORT", "587"))
    SMTP_USER = os.getenv("SMTP_USER", "")
    SMTP_PASSWORD = os.getenv("SMTP_PASSWORD", "")
    SMTP_FROM_EMAIL = os.getenv("SMTP_FROM_EMAIL", "")
    SMTP_USE_TLS = os.getenv("SMTP_USE_TLS", "true").lower() in ("true", "1", "yes")
    SMTP_USE_SSL = os.getenv("SMTP_USE_SSL", "false").lower() in ("true", "1", "yes")

    # Cloud HTTP Email APIs (Works on Render, Heroku, AWS where outbound SMTP ports 25/465/587 are blocked)
    RESEND_API_KEY = os.getenv("RESEND_API_KEY", "")
    BREVO_API_KEY = os.getenv("BREVO_API_KEY", "")
    SENDGRID_API_KEY = os.getenv("SENDGRID_API_KEY", "")

    @staticmethod
    def _env_bool(name: str, default: bool) -> bool:
        raw = os.getenv(name)
        if raw is None or raw.strip() == "":
            return default
        return raw.strip().lower() in ("true", "1", "yes")

    @staticmethod
    def is_production() -> bool:
        return (
            os.getenv("ENV", "").strip().lower() == "production"
            or os.getenv("RENDER", "").strip().lower() == "true"
        )

    @staticmethod
    def is_render() -> bool:
        return os.getenv("RENDER", "").strip().lower() == "true"

    @property
    def ENVIRONMENT(self) -> str:
        return "production" if self.is_production() else os.getenv("ENV", "development").strip().lower()

    @property
    def REDIS_URL(self) -> str:
        return os.getenv("REDIS_URL", "").strip()

    @property
    def RATE_LIMIT_FAIL_CLOSED(self) -> bool:
        return self._env_bool("RATE_LIMIT_FAIL_CLOSED", self.is_production())

    @property
    def RATE_LIMIT_REQUIRE_REDIS(self) -> bool:
        return self._env_bool("RATE_LIMIT_REQUIRE_REDIS", self.is_production())

    @property
    def TRUSTED_PROXY_IPS(self) -> list[str]:
        raw = os.getenv("TRUSTED_PROXY_IPS", "")
        return [x.strip() for x in raw.split(",") if x.strip()]

    @property
    def TRUSTED_PROXY_HOPS(self) -> int:
        raw = os.getenv("TRUSTED_PROXY_HOPS", "").strip()
        if raw.isdigit():
            return int(raw)
        return 1 if self.is_render() else 0

    @property
    def ANDROID_REQUIRE_ATTESTATION(self) -> bool:
        override = self.__dict__.get("_override_android_require_attestation")
        if override is not None:
            return bool(override)
        return self._env_bool("ANDROID_REQUIRE_ATTESTATION", self.is_production())

    @ANDROID_REQUIRE_ATTESTATION.setter
    def ANDROID_REQUIRE_ATTESTATION(self, value: bool) -> None:
        self.__dict__["_override_android_require_attestation"] = bool(value)

    @property
    def ANDROID_ATTESTATION_STRICT_CRL(self) -> bool:
        override = self.__dict__.get("_override_android_strict_crl")
        if override is not None:
            return bool(override)
        return self._env_bool("ANDROID_ATTESTATION_STRICT_CRL", self.is_production())

    @ANDROID_ATTESTATION_STRICT_CRL.setter
    def ANDROID_ATTESTATION_STRICT_CRL(self, value: bool) -> None:
        self.__dict__["_override_android_strict_crl"] = bool(value)

    @property
    def ANDROID_REQUIRE_VERIFIED_BOOT(self) -> bool:
        override = self.__dict__.get("_override_android_verified_boot")
        if override is not None:
            return bool(override)
        return self._env_bool("ANDROID_REQUIRE_VERIFIED_BOOT", self.is_production())

    @ANDROID_REQUIRE_VERIFIED_BOOT.setter
    def ANDROID_REQUIRE_VERIFIED_BOOT(self, value: bool) -> None:
        self.__dict__["_override_android_verified_boot"] = bool(value)

    @property
    def ANDROID_EXPECTED_PACKAGE_NAMES(self) -> set[str]:
        raw = os.getenv("ANDROID_EXPECTED_PACKAGE_NAMES", "")
        return {x.strip() for x in raw.split(",") if x.strip()}

    @property
    def ANDROID_EXPECTED_SIGNING_DIGESTS(self) -> set[str]:
        raw = os.getenv("ANDROID_EXPECTED_SIGNING_DIGESTS", "")
        return {x.strip().lower().replace(":", "") for x in raw.split(",") if x.strip()}

    @property
    def ANDROID_ATTESTATION_TRUSTED_ROOTS(self) -> set[str]:
        raw = os.getenv("ANDROID_ATTESTATION_TRUSTED_ROOTS", "")
        return {x.strip().lower().replace(":", "") for x in raw.split(",") if x.strip()}


settings = Settings()


def validate_production_security_config() -> None:
    """Fail fast in production if mandatory security settings are missing or weakened."""
    if not settings.is_production():
        return
    if settings.SECRET_KEY == _FALLBACK_SECRET:
        raise RuntimeError(
            "[SECURITY] SECRET_KEY is set to the insecure fallback value. "
            "Set a strong, random SECRET_KEY in your production environment before starting the server."
        )
    if not settings.ANDROID_REQUIRE_ATTESTATION:
        raise RuntimeError(
            "[SECURITY] ANDROID_REQUIRE_ATTESTATION cannot be disabled in production."
        )
    if not settings.ANDROID_ATTESTATION_STRICT_CRL:
        raise RuntimeError(
            "[SECURITY] ANDROID_ATTESTATION_STRICT_CRL cannot be disabled in production."
        )
    if not settings.ANDROID_EXPECTED_PACKAGE_NAMES:
        raise RuntimeError(
            "[SECURITY] ANDROID_EXPECTED_PACKAGE_NAMES is required in production."
        )
    if not settings.ANDROID_EXPECTED_SIGNING_DIGESTS:
        raise RuntimeError(
            "[SECURITY] ANDROID_EXPECTED_SIGNING_DIGESTS is required in production."
        )
    if settings.RATE_LIMIT_REQUIRE_REDIS and not settings.REDIS_URL:
        raise RuntimeError(
            "[SECURITY] REDIS_URL is required when RATE_LIMIT_REQUIRE_REDIS=true in production."
        )


validate_production_security_config()