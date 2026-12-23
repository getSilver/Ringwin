"""OwnerSession authentication core for the control plane.

Pure standard library: scrypt passphrase hashing, RFC 6238 TOTP with a ±1
step window and consumed-step replay protection, single-active limited
sessions, and login rate limiting. All time comes from an injectable clock so
acceptance tests can fast-forward expiry without sleeping.

Storage layout under one runtime directory:
  passphrase.json  {salt, n, r, p, hash} hex fields (scrypt)
  totp.secret      base32 secret (created on first initialization)
  session.json     {token_hash, expires_at} of the single active session
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import os
import secrets
import struct
import threading
import time

SCRYPT_N = 2 ** 14
SCRYPT_R = 8
SCRYPT_P = 1
TOTP_STEP = 30
TOTP_DIGITS = 6
TOTP_WINDOW_STEPS = 1
SESSION_TTL_SECONDS = 900
RATE_LIMIT_MAX_FAILURES = 5
RATE_LIMIT_COOLDOWN_SECONDS = 60


def _write_private_atomic(path: str, contents: str, *, create_only: bool = False) -> None:
    """Durably publish a complete owner-authentication file with mode 0600."""
    directory = os.path.dirname(os.path.abspath(path))
    temporary = os.path.join(
        directory, f".{os.path.basename(path)}.{secrets.token_hex(8)}.tmp")
    descriptor = None
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        if hasattr(os, "fchmod"):
            os.fchmod(descriptor, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            descriptor = None
            handle.write(contents)
            handle.flush()
            os.fsync(handle.fileno())
        if create_only:
            try:
                os.link(temporary, path)
            except FileExistsError as error:
                raise PermissionError(f"{os.path.basename(path)} already initialized") from error
            os.unlink(temporary)
        else:
            os.replace(temporary, path)
        os.chmod(path, 0o600)
        if os.name == "posix":
            directory_fd = os.open(directory, os.O_RDONLY)
            try:
                os.fsync(directory_fd)
            finally:
                os.close(directory_fd)
    finally:
        if descriptor is not None:
            os.close(descriptor)
        if os.path.exists(temporary):
            os.unlink(temporary)


def default_clock() -> int:
    return int(time.time())


class PassphraseStore:
    def __init__(self, directory: str):
        self.path = os.path.join(directory, "passphrase.json")

    def exists(self) -> bool:
        return os.path.exists(self.path)

    def set(self, passphrase: str) -> None:
        if self.exists():
            raise PermissionError("passphrase already initialized")
        self._write(passphrase, create_only=True)

    def replace(self, passphrase: str) -> None:
        self._write(passphrase, create_only=False)

    def _write(self, passphrase: str, *, create_only: bool) -> None:
        if len(passphrase) < 12:
            raise ValueError("passphrase must be at least 12 characters")
        salt = secrets.token_bytes(16)
        digest = hashlib.scrypt(passphrase.encode(), salt=salt,
                                n=SCRYPT_N, r=SCRYPT_R, p=SCRYPT_P, dklen=64)
        payload = {
            "salt": salt.hex(),
            "n": SCRYPT_N, "r": SCRYPT_R, "p": SCRYPT_P,
            "hash": digest.hex(),
        }
        _write_private_atomic(self.path, json.dumps(payload), create_only=create_only)

    def verify(self, passphrase: str, clock=default_clock) -> bool:
        if not self.exists():
            return False
        with open(self.path) as handle:
            payload = json.load(handle)
        digest = hashlib.scrypt(passphrase.encode(),
                                salt=bytes.fromhex(payload["salt"]),
                                n=payload["n"], r=payload["r"],
                                p=payload["p"], dklen=64)
        return hmac.compare_digest(digest.hex(), payload["hash"])


def generate_totp_secret() -> str:
    """160-bit random secret, base32 for manual entry or QR rendering."""
    return base64.b32encode(secrets.token_bytes(20)).decode("ascii").rstrip("=")


class TotpStore:
    def __init__(self, directory: str):
        self.path = os.path.join(directory, "totp.secret")
        self.consumed_path = os.path.join(directory, "totp.consumed")
        self._verify_lock = threading.Lock()

    def initialize(self) -> str:
        if os.path.exists(self.path):
            raise PermissionError("totp already initialized")
        secret = generate_totp_secret()
        self._write_secret(secret)
        return secret

    def _write_secret(self, secret: str) -> None:
        _write_private_atomic(self.path, secret, create_only=True)

    def read_secret(self) -> str:
        with open(self.path) as handle:
            return handle.read().strip()

    def enroll(self, secret: str, code: str, clock=default_clock) -> bool:
        with self._verify_lock:
            if os.path.exists(self.path):
                raise FileExistsError("totp already initialized")
            now = clock()
            counter = self._matching_counter(secret, code, now, set())
            if counter is None:
                return False
            self._write_consumed({counter}, now)
            self._write_secret(secret)
            return True

    def verify(self, code: str, clock=default_clock) -> bool:
        with self._verify_lock:
            if not os.path.exists(self.path) or not code.isdigit():
                return False
            now = clock()
            consumed = self._read_consumed(now)
            counter = self._matching_counter(self.read_secret(), code, now, consumed)
            if counter is None:
                return False
            consumed.add(counter)
            self._write_consumed(consumed, now)
            return True

    @staticmethod
    def _matching_counter(secret: str, code: str, now: int, consumed: set[int]) -> int | None:
        code = code.zfill(TOTP_DIGITS)
        for offset in range(-TOTP_WINDOW_STEPS, TOTP_WINDOW_STEPS + 1):
            counter = now // TOTP_STEP + offset
            if counter not in consumed and hmac.compare_digest(hotp(secret, counter).zfill(TOTP_DIGITS), code):
                return counter
        return None

    def _read_consumed(self, now: int) -> set[int]:
        if not os.path.exists(self.consumed_path):
            return set()
        with open(self.consumed_path) as handle:
            return {int(line) for line in handle.read().split() if line}

    def _write_consumed(self, counters: set[int], now: int) -> None:
        cutoff = (now // TOTP_STEP) - 10 * 60
        kept = sorted(counter for counter in counters
                      if counter >= cutoff - TOTP_WINDOW_STEPS)
        _write_private_atomic(
            self.consumed_path, "\n".join(str(counter) for counter in kept))


def hotp(base32_secret: str, counter: int) -> str:
    """RFC 4226 HOTP over SHA-1; matches authenticator app defaults."""
    key = base64.b32decode(base32_secret + "=" * ((-len(base32_secret)) % 8))
    message = struct.pack(">Q", counter)
    digest = hmac.new(key, message, hashlib.sha1).digest()
    offset = digest[-1] & 0xF
    truncated = (struct.unpack(">I", digest[offset:offset + 4])[0]
                 & 0x7FFFFFFF)
    return str(truncated % (10 ** TOTP_DIGITS))


class SessionManager:
    """Single active OwnerSession; new logins revoke the previous token."""

    def __init__(self, directory: str, ttl_seconds: int = SESSION_TTL_SECONDS):
        self.path = os.path.join(directory, "session.json")
        self.ttl_seconds = ttl_seconds
        self._lock = threading.RLock()

    def issue(self, clock=default_clock) -> str:
        with self._lock:
            token = secrets.token_urlsafe(32)
            payload = {"token_hash": hashlib.sha256(token.encode()).hexdigest(),
                       "expires_at": clock() + self.ttl_seconds}
            _write_private_atomic(self.path, json.dumps(payload))
            return token

    def validate(self, token: str, clock=default_clock) -> bool:
        with self._lock:
            if not token or not os.path.exists(self.path):
                return False
            with open(self.path) as handle:
                payload = json.load(handle)
            if clock() >= payload["expires_at"]:
                return False
            return hmac.compare_digest(
                hashlib.sha256(token.encode()).hexdigest(), payload["token_hash"])

    def renew(self, token: str, clock=default_clock) -> bool:
        with self._lock:
            if not self.validate(token, clock):
                return False
            with open(self.path) as handle:
                payload = json.load(handle)
            payload["expires_at"] = clock() + self.ttl_seconds
            _write_private_atomic(self.path, json.dumps(payload))
            return True

    def revoke(self) -> None:
        with self._lock:
            if os.path.exists(self.path):
                os.remove(self.path)


class RateLimiter:
    """Locks an identity out after repeated consecutive failures."""

    def __init__(self, max_failures: int = RATE_LIMIT_MAX_FAILURES,
                 cooldown_seconds: int = RATE_LIMIT_COOLDOWN_SECONDS):
        self.max_failures = max_failures
        self.cooldown_seconds = cooldown_seconds
        self._failures: dict[str, int] = {}
        self._locked_until: dict[str, int] = {}

    def check(self, identity: str, clock=default_clock) -> bool:
        until = self._locked_until.get(identity)
        if until is not None and clock() < until:
            return False
        return True

    def record_failure(self, identity: str, clock=default_clock) -> None:
        count = self._failures.get(identity, 0) + 1
        self._failures[identity] = count
        if count >= self.max_failures:
            self._locked_until[identity] = clock() + self.cooldown_seconds
            self._failures[identity] = 0

    def record_success(self, identity: str) -> None:
        self._failures.pop(identity, None)
        self._locked_until.pop(identity, None)


def totp_at(secret: str, unix_time: int) -> str:
    """Test helper: the valid TOTP at an explicit unix time."""
    return hotp(secret, unix_time // TOTP_STEP)
