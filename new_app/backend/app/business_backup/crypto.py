"""Password-based authenticated encryption for ``.kposbackup`` files.

Design decisions (documented in docs/quality/backup_restore_architecture_audit.md):

* **AES-256-GCM** (AEAD) from the established ``cryptography`` library.
  The implementation never writes custom cryptography.
* **Scrypt** password-based key derivation with a unique random 16-byte
  salt per backup.  Parameters are stored in the plaintext header so a
  future build can read old files; bounds are validated on read so a
  crafted header cannot request unbounded memory.
* A unique random 12-byte nonce per backup.
* The header JSON is authenticated as Additional Authenticated Data
  (AAD), so changing any manifest field breaks verification.
* Passwords and derived keys are never logged, never written to disk and
  never put in a manifest.
* Streaming file-to-file encryption/decryption keeps memory bounded for
  large databases.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
from pathlib import Path

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.scrypt import Scrypt

from app.core.exceptions import ValidationError

#: Container magic — first line of every ``.kposbackup`` file.
MAGIC = b"KPOSBACKUP\n"
#: Container format version this build writes and reads.
CONTAINER_VERSION = 1
#: Supported versions.  A newer version is refused, never reinterpreted.
SUPPORTED_CONTAINER_VERSIONS = frozenset({1})

ENCRYPTION_ALGORITHM = "AES-256-GCM"
KDF_NAME = "scrypt"

#: Scrypt cost parameters for NEW backups (interactive desktop target).
#: n=2^15, r=8, p=1 -> 32 MiB memory, well under a second on a modern PC.
DEFAULT_SCRYPT_N = 2**15
DEFAULT_SCRYPT_R = 8
DEFAULT_SCRYPT_P = 1
KEY_BYTES = 32
SALT_BYTES = 16
NONCE_BYTES = 12
TAG_BYTES = 16

#: Bounds accepted from a file header (crafted headers must fail closed).
MAX_SCRYPT_N = 2**20
MAX_SCRYPT_R = 32
MAX_SCRYPT_P = 16

MIN_PASSWORD_LENGTH = 8
MAX_PASSWORD_LENGTH = 1024

_CHUNK = 1024 * 1024

#: Stable error codes (HTTP 422 through ValidationError).
WRONG_PASSWORD = "BACKUP_PASSWORD_INVALID"
CORRUPT_ARCHIVE = "BACKUP_ARCHIVE_CORRUPT"
UNSUPPORTED_FORMAT = "BACKUP_FORMAT_UNSUPPORTED"
WEAK_PASSWORD = "BACKUP_PASSWORD_TOO_WEAK"


def validate_password(password: str) -> str:
    """Check the new-backup password policy (used on creation only)."""
    if not isinstance(password, str):
        raise ValidationError(
            "The backup password is required.", code=WEAK_PASSWORD
        )
    if len(password) < MIN_PASSWORD_LENGTH:
        raise ValidationError(
            f"The backup password must be at least {MIN_PASSWORD_LENGTH} "
            "characters.",
            details={"min_length": MIN_PASSWORD_LENGTH},
            code=WEAK_PASSWORD,
        )
    if len(password) > MAX_PASSWORD_LENGTH:
        raise ValidationError(
            "The backup password is too long.", code=WEAK_PASSWORD
        )
    return password


def _derive_key(
    password: str, salt: bytes, n: int, r: int, p: int
) -> bytes:
    kdf = Scrypt(salt=salt, length=KEY_BYTES, n=n, r=r, p=p)
    return kdf.derive(password.encode("utf-8"))


def _canonical_header(header: dict) -> bytes:
    return json.dumps(
        header, sort_keys=True, separators=(",", ":"), ensure_ascii=False
    ).encode("utf-8")


def _header_aad(header: dict) -> bytes:
    return MAGIC + _canonical_header(header)


def sha256_file(path: Path) -> str:
    """Streaming SHA-256 of a file."""
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(_CHUNK), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_container(
    plain_archive: Path,
    destination: Path,
    *,
    password: str,
    manifest: dict,
) -> dict:
    """Encrypt ``plain_archive`` into ``destination`` and return its header.

    ``manifest`` holds the plaintext metadata fields (no secrets).  The
    function adds format/encryption/KDF/checksum fields and authenticates
    the whole header as AAD.
    """
    salt = os.urandom(SALT_BYTES)
    nonce = os.urandom(NONCE_BYTES)
    n, r, p = DEFAULT_SCRYPT_N, DEFAULT_SCRYPT_R, DEFAULT_SCRYPT_P
    key = _derive_key(password, salt, n, r, p)

    payload_sha = sha256_file(plain_archive)
    payload_size = plain_archive.stat().st_size

    header = dict(manifest)
    header.update(
        {
            "format_version": CONTAINER_VERSION,
            "encrypted": True,
            "encryption": ENCRYPTION_ALGORITHM,
            "kdf": {
                "name": KDF_NAME,
                "salt": salt.hex(),
                "n": n,
                "r": r,
                "p": p,
                "key_bytes": KEY_BYTES,
            },
            "nonce": nonce.hex(),
            "payload_sha256": payload_sha,
            "payload_size": payload_size,
            "checksum_algorithm": "SHA-256",
        }
    )
    header_bytes = _canonical_header(header)
    if len(header_bytes) > 64 * 1024:
        raise ValidationError(
            "The backup manifest is too large.", code=CORRUPT_ARCHIVE
        )

    destination.parent.mkdir(parents=True, exist_ok=True)
    temp = destination.with_suffix(destination.suffix + ".partial")
    cipher = Cipher(algorithms.AES(key), modes.GCM(nonce))
    encryptor = cipher.encryptor()
    encryptor.authenticate_additional_data(_header_aad(header))

    try:
        with plain_archive.open("rb") as source, temp.open("wb") as out:
            out.write(MAGIC)
            out.write(len(header_bytes).to_bytes(4, "big"))
            out.write(header_bytes)
            for chunk in iter(lambda: source.read(_CHUNK), b""):
                out.write(encryptor.update(chunk))
            out.write(encryptor.finalize())
            out.write(encryptor.tag)
        os.replace(temp, destination)
    finally:
        if temp.exists():
            temp.unlink(missing_ok=True)
    return header


def read_header(path: Path) -> tuple[dict, int]:
    """Read and validate the plaintext header; return ``(header, offset)``."""
    try:
        size = path.stat().st_size
    except OSError as exc:
        raise ValidationError(
            "The backup file cannot be read.", code=CORRUPT_ARCHIVE
        ) from exc
    if size < len(MAGIC) + 4 + 2 + TAG_BYTES:
        raise ValidationError(
            "The backup file is too small to be valid.", code=CORRUPT_ARCHIVE
        )
    with path.open("rb") as handle:
        if handle.read(len(MAGIC)) != MAGIC:
            raise ValidationError(
                "This file is not a KlickPOS backup file.",
                code=CORRUPT_ARCHIVE,
            )
        raw_len = handle.read(4)
        if len(raw_len) != 4:
            raise ValidationError(
                "The backup header is truncated.", code=CORRUPT_ARCHIVE
            )
        header_len = int.from_bytes(raw_len, "big")
        if header_len <= 0 or header_len > 64 * 1024:
            raise ValidationError(
                "The backup header length is invalid.", code=CORRUPT_ARCHIVE
            )
        raw = handle.read(header_len)
        if len(raw) != header_len:
            raise ValidationError(
                "The backup header is truncated.", code=CORRUPT_ARCHIVE
            )
        if handle.read(1) == b"":
            raise ValidationError(
                "The backup file has no encrypted payload.",
                code=CORRUPT_ARCHIVE,
            )
        offset = len(MAGIC) + 4 + header_len
    try:
        header = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError) as exc:
        raise ValidationError(
            "The backup header is not valid JSON.", code=CORRUPT_ARCHIVE
        ) from exc
    if not isinstance(header, dict):
        raise ValidationError(
            "The backup header is malformed.", code=CORRUPT_ARCHIVE
        )
    version = header.get("format_version")
    if version not in SUPPORTED_CONTAINER_VERSIONS:
        raise ValidationError(
            "This backup was created by a newer or unsupported format "
            "version and cannot be read by this build.",
            details={"format_version": version},
            code=UNSUPPORTED_FORMAT,
        )
    if header.get("encryption") != ENCRYPTION_ALGORITHM:
        raise ValidationError(
            "The backup uses an unsupported encryption method.",
            code=UNSUPPORTED_FORMAT,
        )
    kdf = header.get("kdf")
    if not isinstance(kdf, dict) or kdf.get("name") != KDF_NAME:
        raise ValidationError(
            "The backup uses an unsupported key derivation method.",
            code=UNSUPPORTED_FORMAT,
        )
    return header, offset


def _parse_kdf(header: dict) -> tuple[bytes, int, int, int]:
    kdf = header["kdf"]
    try:
        salt = bytes.fromhex(str(kdf["salt"]))
        n = int(kdf["n"])
        r = int(kdf["r"])
        p = int(kdf["p"])
        key_bytes = int(kdf["key_bytes"])
    except (KeyError, TypeError, ValueError) as exc:
        raise ValidationError(
            "The backup key derivation parameters are malformed.",
            code=CORRUPT_ARCHIVE,
        ) from exc
    if len(salt) < 8 or len(salt) > 64:
        raise ValidationError(
            "The backup salt is invalid.", code=CORRUPT_ARCHIVE
        )
    if (
        n < 1024
        or n > MAX_SCRYPT_N
        or (n & (n - 1)) != 0
        or r < 1
        or r > MAX_SCRYPT_R
        or p < 1
        or p > MAX_SCRYPT_P
        or key_bytes != KEY_BYTES
    ):
        raise ValidationError(
            "The backup key derivation parameters are out of range.",
            code=CORRUPT_ARCHIVE,
        )
    return salt, n, r, p


def decrypt_to_file(path: Path, password: str, destination: Path) -> dict:
    """Decrypt ``path`` to ``destination``; return its verified header.

    Wrong password, modified header, modified ciphertext or modified tag
    all raise the same authenticated-decryption failure, and the partial
    output file is removed.
    """
    header, offset = read_header(path)
    salt, n, r, p = _parse_kdf(header)
    try:
        nonce = bytes.fromhex(str(header["nonce"]))
    except (KeyError, TypeError, ValueError) as exc:
        raise ValidationError(
            "The backup nonce is malformed.", code=CORRUPT_ARCHIVE
        ) from exc
    if len(nonce) != NONCE_BYTES:
        raise ValidationError(
            "The backup nonce is invalid.", code=CORRUPT_ARCHIVE
        )
    payload_sha = header.get("payload_sha256")
    if not isinstance(payload_sha, str) or len(payload_sha) != 64:
        raise ValidationError(
            "The backup checksum is missing.", code=CORRUPT_ARCHIVE
        )

    key = _derive_key(password, salt, n, r, p)
    destination.parent.mkdir(parents=True, exist_ok=True)
    temp = destination.with_suffix(destination.suffix + ".partial")
    try:
        with path.open("rb") as source:
            source.seek(offset)
            total_size = path.stat().st_size
            body_len = total_size - offset
            if body_len <= TAG_BYTES:
                raise ValidationError(
                    "The encrypted payload is truncated.",
                    code=CORRUPT_ARCHIVE,
                )
            ciphertext_len = body_len - TAG_BYTES
            source.seek(total_size - TAG_BYTES)
            tag = source.read(TAG_BYTES)
            source.seek(offset)
            cipher = Cipher(algorithms.AES(key), modes.GCM(nonce, tag))
            decryptor = cipher.decryptor()
            decryptor.authenticate_additional_data(_header_aad(header))
            digest = hashlib.sha256()
            remaining = ciphertext_len
            with temp.open("wb") as out:
                while remaining > 0:
                    chunk = source.read(min(_CHUNK, remaining))
                    if not chunk:
                        raise ValidationError(
                            "The encrypted payload is truncated.",
                            code=CORRUPT_ARCHIVE,
                        )
                    remaining -= len(chunk)
                    plain = decryptor.update(chunk)
                    digest.update(plain)
                    out.write(plain)
                out.write(decryptor.finalize())
        if not hmac.compare_digest(digest.hexdigest(), payload_sha):
            raise ValidationError(
                "The backup payload checksum does not match its manifest.",
                code=CORRUPT_ARCHIVE,
            )
        os.replace(temp, destination)
    except InvalidTag as exc:
        if temp.exists():
            temp.unlink(missing_ok=True)
        raise ValidationError(
            "The backup password is wrong, or the backup file was "
            "modified and is corrupted.",
            code=WRONG_PASSWORD,
        ) from exc
    except ValidationError:
        if temp.exists():
            temp.unlink(missing_ok=True)
        raise
    except OSError as exc:
        if temp.exists():
            temp.unlink(missing_ok=True)
        raise ValidationError(
            "The backup file could not be decrypted.", code=CORRUPT_ARCHIVE
        ) from exc
    return header
