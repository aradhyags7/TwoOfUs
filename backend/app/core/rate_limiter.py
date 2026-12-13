import ipaddress
import logging
import os
import secrets
import threading
import time
from collections import defaultdict, deque
from typing import Any, Callable, Iterable, Optional
from fastapi import HTTPException, Request

try:
    import redis
except ImportError:  # pragma: no cover
    redis = None  # type: ignore[assignment]

from .config import settings

RATE_LIMIT_ENABLED = os.getenv("RATE_LIMIT_ENABLED", "true").lower() in ("true", "1", "yes")
logger = logging.getLogger("twoofus.security.ratelimit")

# Atomic sliding-window Lua script executed on Redis server:
# KEYS[1] = sorted-set key
# ARGV[1] = window_start_ms
# ARGV[2] = now_ms
# ARGV[3] = max_requests
# ARGV[4] = window_ms (TTL)
# ARGV[5] = unique member id
_REDIS_SLIDING_WINDOW_LUA = """
local key = KEYS[1]
local window_start = tonumber(ARGV[1])
local now_ms = tonumber(ARGV[2])
local max_req = tonumber(ARGV[3])
local window_ms = tonumber(ARGV[4])
local member = ARGV[5]

redis.call('ZREMRANGEBYSCORE', key, '-inf', window_start)
local count = redis.call('ZCARD', key)
if count >= max_req then
  local oldest = redis.call('ZRANGE', key, 0, 0, 'WITHSCORES')
  local oldest_score = now_ms
  if #oldest >= 2 then
    oldest_score = tonumber(oldest[2])
  end
  local retry_ms = (oldest_score + window_ms) - now_ms
  return {0, retry_ms}
end

redis.call('ZADD', key, now_ms, member)
redis.call('PEXPIRE', key, window_ms + 1000)
return {1, 0}
"""

_redis_lock = threading.Lock()
_redis_client_cache: Optional[Any] = None
_redis_url_cached: Optional[str] = None
_redis_test_override: Optional[Any] = None


def set_redis_client_override(client: Optional[Any]) -> None:
    """Allows tests to inject a shared fake or isolated Redis client cleanly."""
    global _redis_test_override
    with _redis_lock:
        _redis_test_override = client


def get_shared_redis_client() -> Optional[Any]:
    global _redis_client_cache, _redis_url_cached
    with _redis_lock:
        if _redis_test_override is not None:
            return _redis_test_override
        url = settings.REDIS_URL
        if not url or redis is None:
            return None
        if _redis_client_cache is None or _redis_url_cached != url:
            _redis_client_cache = redis.Redis.from_url(
                url,
                decode_responses=True,
                socket_timeout=1.5,
                socket_connect_timeout=1.5,
            )
            _redis_url_cached = url
        return _redis_client_cache


class SlidingWindowRateLimiter:
    """
    Thread-safe & multi-worker distributed sliding window rate limiter.

    When REDIS_URL (or an injected Redis client) is configured, enforces atomic
    cluster-wide limits via Redis sorted sets + Lua. Otherwise falls back to
    process-local memory in non-production environments.
    """

    def __init__(self, max_requests: int, window_seconds: int, prefix: str = ""):
        self.max_requests = max_requests
        self.window_seconds = window_seconds
        self.prefix = prefix
        self._history: dict[str, deque[float]] = defaultdict(deque)
        self._lock = threading.Lock()

    def _is_trusted_proxy_peer(self, peer_ip: str) -> bool:
        if settings.TRUSTED_PROXY_HOPS <= 0 and not settings.TRUSTED_PROXY_IPS:
            return False
        if not settings.TRUSTED_PROXY_IPS:
            # Explicit proxy hop mode (e.g. RENDER=true edge proxy with TRUSTED_PROXY_HOPS=1)
            return settings.TRUSTED_PROXY_HOPS > 0
        try:
            addr = ipaddress.ip_address(peer_ip)
        except ValueError:
            return False
        for item in settings.TRUSTED_PROXY_IPS:
            try:
                if "/" in item:
                    if addr in ipaddress.ip_network(item, strict=False):
                        return True
                elif addr == ipaddress.ip_address(item):
                    return True
            except ValueError:
                continue
        return False

    def _get_client_ip(self, request: Request) -> str:
        peer_ip = request.client.host if (request.client and request.client.host) else "unknown"
        if not self._is_trusted_proxy_peer(peer_ip):
            return peer_ip

        forwarded = request.headers.get("x-forwarded-for")
        if forwarded:
            parts = [p.strip() for p in forwarded.split(",") if p.strip()]
            hops = max(1, settings.TRUSTED_PROXY_HOPS)
            if parts:
                idx = max(0, len(parts) - hops)
                candidate = parts[idx]
                try:
                    ipaddress.ip_address(candidate)
                    return candidate
                except ValueError:
                    return peer_ip
        return peer_ip

    def _check_key_memory(self, full_key: str) -> None:
        now = time.time()
        window_start = now - self.window_seconds

        with self._lock:
            queue = self._history[full_key]
            while queue and queue[0] < window_start:
                queue.popleft()

            if len(queue) >= self.max_requests:
                oldest = queue[0]
                retry_after = max(1, int(oldest + self.window_seconds - now))
                raise HTTPException(
                    status_code=429,
                    detail=f"Too many requests. Please wait {retry_after} seconds before trying again.",
                    headers={"Retry-After": str(retry_after)},
                )

            queue.append(now)

    def _check_key_redis(self, client: Any, full_key: str) -> None:
        now_ms = int(time.time() * 1000)
        window_ms = int(self.window_seconds * 1000)
        window_start_ms = now_ms - window_ms
        member = f"{now_ms}:{secrets.token_hex(6)}"
        redis_key = f"twoofus:rl:{full_key}"

        res = client.eval(
            _REDIS_SLIDING_WINDOW_LUA,
            1,
            redis_key,
            window_start_ms,
            now_ms,
            self.max_requests,
            window_ms,
            member,
        )
        allowed = int(res[0]) == 1
        if not allowed:
            retry_ms = int(res[1]) if len(res) > 1 else 1000
            retry_after = max(1, (retry_ms + 999) // 1000)
            raise HTTPException(
                status_code=429,
                detail=f"Too many requests. Please wait {retry_after} seconds before trying again.",
                headers={"Retry-After": str(retry_after)},
            )

    def check_key(self, raw_key: str) -> None:
        if not RATE_LIMIT_ENABLED:
            return

        full_key = f"{self.prefix}:{raw_key}"
        client = get_shared_redis_client()
        if client is None and (settings.is_production() or settings.RATE_LIMIT_REQUIRE_REDIS):
            logger.error("[RATE_LIMIT] Shared Redis client unavailable in production/strict mode for %s", full_key)
            raise HTTPException(
                status_code=503,
                detail="Distributed rate limiting backend unavailable.",
            )
        if client is not None:
            try:
                self._check_key_redis(client, full_key)
                return
            except HTTPException:
                raise
            except Exception as exc:
                logger.error("[RATE_LIMIT] Redis failure on key %s: %s", full_key, exc)
                if settings.RATE_LIMIT_FAIL_CLOSED or settings.is_production():
                    raise HTTPException(
                        status_code=503,
                        detail="Rate limiting service temporarily unavailable. Please try again shortly.",
                    ) from exc

        self._check_key_memory(full_key)

    def check_dimensions(self, request: Request, extra_dimensions: Iterable[tuple[str, str]]) -> None:
        """Enforce limits across IP and additional dimensions (e.g. credential_id, user_id, email)."""
        if not RATE_LIMIT_ENABLED:
            return
        ip = self._get_client_ip(request)
        self.check_key(f"ip:{ip}")
        for dim_name, dim_val in extra_dimensions:
            if dim_val:
                self.check_key(f"{dim_name}:{dim_val}")

    def check(self, request: Request) -> None:
        if not RATE_LIMIT_ENABLED:
            return
        self.check_key(f"ip:{self._get_client_ip(request)}")

    def reset(self) -> None:
        """Clear recorded timestamps in local memory and Redis test namespace."""
        with self._lock:
            self._history.clear()
        client = get_shared_redis_client()
        if client is not None:
            try:
                keys = list(client.scan_iter(match=f"twoofus:rl:{self.prefix}:*"))
                if keys:
                    client.delete(*keys)
            except Exception:
                pass


def create_rate_limiter(max_requests: int, window_seconds: int, prefix: str = "") -> Callable[[Request], None]:
    """Factory creating a FastAPI dependency that enforces a rate limit."""
    limiter = SlidingWindowRateLimiter(max_requests=max_requests, window_seconds=window_seconds, prefix=prefix)

    def dependency(request: Request) -> None:
        limiter.check(request)

    dependency.limiter = limiter  # type: ignore[attr-defined]
    return dependency


# Global rate limiter dependencies for sensitive routes
rate_limit_login = create_rate_limiter(max_requests=60, window_seconds=60, prefix="login")
rate_limit_otp = create_rate_limiter(max_requests=60, window_seconds=60, prefix="otp")
rate_limit_pin = create_rate_limiter(max_requests=60, window_seconds=60, prefix="pin")
rate_limit_reset = create_rate_limiter(max_requests=30, window_seconds=60, prefix="reset")

# Multi-dimensional limiters for biometric authentication, enrollment & reauthentication
biometric_challenge_limiter = SlidingWindowRateLimiter(
    max_requests=15, window_seconds=60, prefix="bio_chal"
)
biometric_verify_limiter = SlidingWindowRateLimiter(
    max_requests=10, window_seconds=60, prefix="bio_verify"
)
biometric_enroll_limiter = SlidingWindowRateLimiter(
    max_requests=10, window_seconds=300, prefix="bio_enroll"
)
reauth_limiter = SlidingWindowRateLimiter(
    max_requests=10, window_seconds=300, prefix="reauth"
)
