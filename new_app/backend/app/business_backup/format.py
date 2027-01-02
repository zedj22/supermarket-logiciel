"""The documented ``.kposbackup`` portable package format.

A ``.kposbackup`` file is:

1. the ASCII magic line ``KPOSBACKUP\\n``;
2. a 4-byte big-endian header length;
3. a canonical-JSON **plaintext manifest** (metadata only — no secrets);
4. the AES-256-GCM ciphertext of the inner archive, followed by its
   16-byte authentication tag.

The inner archive is a ZIP file containing:

* ``database.sql`` — a PostgreSQL plain-SQL dump produced by ``pg_dump``
  (consistent snapshot, schema + data + sequences + ``alembic_version``);
* ``data_manifest.json`` — schema revision, per-table row counts and
  deterministic fingerprints, asset checksums, excluded-data tables;
* ``assets/<relative-path>`` — business-owned files (when present).

Only the three known member shapes above are accepted when reading.
Absolute paths, ``..`` segments, drive letters, symbolic links and
unexpected members are refused (zip-slip protection).
"""

from __future__ import annotations

import json
import os
import stat
import tempfile
import zipfile
from dataclasses import dataclass
from pathlib import Path

from app.business_backup.crypto import (
    CORRUPT_ARCHIVE,
    UNSUPPORTED_FORMAT,
    decrypt_to_file,
    read_header,
    sha256_file,
    write_container,
)
from app.core.exceptions import ValidationError

INNER_DUMP_NAME = "database.sql"
INNER_MANIFEST_NAME = "data_manifest.json"
INNER_ASSETS_PREFIX = "assets/"

#: Backup payload format version (versioned separately from the app).
PAYLOAD_FORMAT_VERSION = 1
SUPPORTED_PAYLOAD_VERSIONS = frozenset({1})

#: Defensive per-member limits for asset entries (bytes).
MAX_SINGLE_ASSET_BYTES = 512 * 1024 * 1024
MAX_TOTAL_ASSETS_BYTES = 2 * 1024 * 1024 * 1024


@dataclass(frozen=True)
class OpenedBackup:
    """A successfully decrypted and verified backup package."""

    header: dict
    manifest: dict
    dump_path: Path
    assets: dict[str, Path]  # relative path -> extracted file in work dir

    @property
    def business_name(self) -> str:
        return str(self.header.get("business_name") or "")

    @property
    def schema_revision(self) -> str | None:
        value = self.manifest.get("schema_revision")
        return str(value) if value else None


def _safe_relative_path(raw: str) -> str:
    """Validate a member/asset path; return a normalised POSIX relpath."""
    if not isinstance(raw, str) or not raw.strip():
        raise ValidationError(
            "The backup contains an invalid asset path.", code=CORRUPT_ARCHIVE
        )
    value = raw.replace("\\", "/")
    if value.startswith("/") or value.startswith("~"):
        raise ValidationError(
            "The backup contains an absolute asset path.",
            details={"path": raw},
            code=CORRUPT_ARCHIVE,
        )
    if ":" in value.split("/")[0]:
        raise ValidationError(
            "The backup contains a drive-qualified asset path.",
            details={"path": raw},
            code=CORRUPT_ARCHIVE,
        )
    parts = [part for part in value.split("/") if part not in ("", ".")]
    if not parts or any(part == ".." for part in parts):
        raise ValidationError(
            "The backup contains an unsafe asset path.",
            details={"path": raw},
            code=CORRUPT_ARCHIVE,
        )
    return "/".join(parts)


def build_inner_archive(
    destination: Path,
    *,
    dump_path: Path,
    manifest: dict,
    assets: list[tuple[str, Path]],
) -> dict:
    """Build the inner ZIP; return the completed data manifest.

    ``assets`` is a list of ``(relative_posix_path, source_file)``.
    Checksums and sizes are computed here so the manifest always matches
    the exact bytes stored in the archive.
    """
    completed = dict(manifest)
    completed["payload_format_version"] = PAYLOAD_FORMAT_VERSION
    completed["database"] = {
        "member": INNER_DUMP_NAME,
        "size": dump_path.stat().st_size,
        "sha256": sha256_file(dump_path),
    }
    asset_entries: list[dict] = []
    total = 0
    seen: set[str] = set()
    for raw_rel, source in sorted(assets, key=lambda item: item[0]):
        rel = _safe_relative_path(raw_rel)
        if rel in seen:
            raise ValidationError(
                "The backup contains duplicate asset paths.",
                details={"path": rel},
                code=CORRUPT_ARCHIVE,
            )
        seen.add(rel)
        if not source.is_file() or source.is_symlink():
            raise ValidationError(
                "A business asset file is missing or not a regular file.",
                details={"path": rel},
                code=CORRUPT_ARCHIVE,
            )
        size = source.stat().st_size
        if size > MAX_SINGLE_ASSET_BYTES:
            raise ValidationError(
                "A business asset file is too large to back up.",
                details={"path": rel},
                code=CORRUPT_ARCHIVE,
            )
        total += size
        if total > MAX_TOTAL_ASSETS_BYTES:
            raise ValidationError(
                "The business assets are too large to back up.",
                code=CORRUPT_ARCHIVE,
            )
        asset_entries.append(
            {"path": rel, "size": size, "sha256": sha256_file(source)}
        )
    completed["assets"] = asset_entries
    completed["asset_count"] = len(asset_entries)

    destination.parent.mkdir(parents=True, exist_ok=True)
    temp = destination.with_suffix(destination.suffix + ".partial")
    try:
        with zipfile.ZipFile(
            temp, "w", compression=zipfile.ZIP_DEFLATED, allowZip64=True
        ) as archive:
            archive.write(dump_path, INNER_DUMP_NAME)
            archive.writestr(
                INNER_MANIFEST_NAME,
                json.dumps(completed, indent=2, sort_keys=True, default=str),
            )
            for entry, (_rel, source) in zip(
                asset_entries, sorted(assets, key=lambda item: item[0])
            ):
                archive.write(source, INNER_ASSETS_PREFIX + entry["path"])
        os.replace(temp, destination)
    finally:
        if temp.exists():
            temp.unlink(missing_ok=True)
    return completed


def write_backup_file(
    inner_archive: Path,
    destination: Path,
    *,
    password: str,
    header_manifest: dict,
) -> dict:
    """Encrypt an inner archive into one ``.kposbackup`` file."""
    return write_container(
        inner_archive,
        destination,
        password=password,
        manifest=header_manifest,
    )


def inspect_header(path: Path) -> dict:
    """Return the plaintext header without decrypting the payload."""
    header, _offset = read_header(path)
    return header


def _validate_manifest(manifest: object) -> dict:
    if not isinstance(manifest, dict):
        raise ValidationError(
            "The backup data manifest is malformed.", code=CORRUPT_ARCHIVE
        )
    version = manifest.get("payload_format_version")
    if version not in SUPPORTED_PAYLOAD_VERSIONS:
        raise ValidationError(
            "This backup payload version is not supported by this build.",
            details={"payload_format_version": version},
            code=UNSUPPORTED_FORMAT,
        )
    database = manifest.get("database")
    if (
        not isinstance(database, dict)
        or database.get("member") != INNER_DUMP_NAME
        or not isinstance(database.get("sha256"), str)
        or not isinstance(database.get("size"), int)
    ):
        raise ValidationError(
            "The backup data manifest has no valid database entry.",
            code=CORRUPT_ARCHIVE,
        )
    tables = manifest.get("tables")
    if not isinstance(tables, dict):
        raise ValidationError(
            "The backup data manifest has no table inventory.",
            code=CORRUPT_ARCHIVE,
        )
    assets = manifest.get("assets")
    if not isinstance(assets, list):
        raise ValidationError(
            "The backup data manifest has no asset inventory.",
            code=CORRUPT_ARCHIVE,
        )
    for entry in assets:
        if (
            not isinstance(entry, dict)
            or not isinstance(entry.get("path"), str)
            or not isinstance(entry.get("sha256"), str)
            or not isinstance(entry.get("size"), int)
        ):
            raise ValidationError(
                "The backup data manifest has a malformed asset entry.",
                code=CORRUPT_ARCHIVE,
            )
    return manifest


def open_backup_file(
    path: Path,
    password: str,
    work_dir: Path,
) -> OpenedBackup:
    """Decrypt, authenticate and verify a ``.kposbackup`` file.

    ``work_dir`` must be a private temporary directory owned by the caller;
    the decrypted inner ZIP, the dump and extracted assets are placed
    there.  Nothing is ever written to the destination data directories
    by this function.
    """
    if not path.is_file():
        raise ValidationError(
            "The backup file does not exist.", code=CORRUPT_ARCHIVE
        )
    header = read_header(path)[0]
    if header.get("backup_type") != "kpos_full_business_backup":
        raise ValidationError(
            "This file is not a KlickPOS business backup.",
            code=UNSUPPORTED_FORMAT,
        )
    inner_zip = work_dir / "inner.zip"
    decrypt_to_file(path, password, inner_zip)

    extract_dir = work_dir / "extracted"
    extract_dir.mkdir(parents=True, exist_ok=True)
    dump_path = work_dir / INNER_DUMP_NAME
    assets: dict[str, Path] = {}

    try:
        with zipfile.ZipFile(inner_zip) as archive:
            infos = archive.infolist()
            names: list[str] = []
            for info in infos:
                name = _safe_relative_path(info.filename)
                if info.is_dir():
                    continue
                # Reject symbolic links (POSIX mode bits in external_attr).
                unix_mode = (info.external_attr >> 16) & 0xFFFF
                if unix_mode and stat.S_ISLNK(unix_mode):
                    raise ValidationError(
                        "The backup contains a symbolic link, which is "
                        "not allowed.",
                        details={"path": name},
                        code=CORRUPT_ARCHIVE,
                    )
                if info.flag_bits & 0x1:
                    raise ValidationError(
                        "The backup contains an encrypted archive entry.",
                        code=CORRUPT_ARCHIVE,
                    )
                if name in names:
                    raise ValidationError(
                        "The backup contains duplicate archive entries.",
                        details={"path": name},
                        code=CORRUPT_ARCHIVE,
                    )
                names.append(name)

            if INNER_MANIFEST_NAME not in names:
                raise ValidationError(
                    "The backup has no data manifest.", code=CORRUPT_ARCHIVE
                )
            try:
                manifest = _validate_manifest(
                    json.loads(
                        archive.read(INNER_MANIFEST_NAME).decode("utf-8")
                    )
                )
            except (ValueError, UnicodeDecodeError, KeyError) as exc:
                raise ValidationError(
                    "The backup data manifest cannot be read.",
                    code=CORRUPT_ARCHIVE,
                ) from exc

            allowed = {INNER_MANIFEST_NAME, INNER_DUMP_NAME}
            expected_assets = {
                INNER_ASSETS_PREFIX + _safe_relative_path(entry["path"])
                for entry in manifest["assets"]
            }
            for entry in manifest["assets"]:
                _safe_relative_path(entry["path"])
            allowed.update(expected_assets)

            unexpected = sorted(set(names) - allowed)
            if unexpected:
                raise ValidationError(
                    "The backup contains unexpected files.",
                    details={"members": unexpected[:20]},
                    code=CORRUPT_ARCHIVE,
                )
            missing = sorted(allowed - set(names))
            if missing:
                raise ValidationError(
                    "The backup is incomplete: required files are missing.",
                    details={"missing": missing[:20]},
                    code=CORRUPT_ARCHIVE,
                )

            if INNER_DUMP_NAME not in names:
                raise ValidationError(
                    "The backup has no database dump.",
                    code=CORRUPT_ARCHIVE,
                )
            db_entry = manifest["database"]
            if archive.getinfo(INNER_DUMP_NAME).file_size != db_entry["size"]:
                raise ValidationError(
                    "The database dump size does not match the manifest.",
                    code=CORRUPT_ARCHIVE,
                )
            with archive.open(INNER_DUMP_NAME) as source, dump_path.open(
                "wb"
            ) as out:
                while True:
                    chunk = source.read(1024 * 1024)
                    if not chunk:
                        break
                    out.write(chunk)
            if sha256_file(dump_path) != db_entry["sha256"]:
                raise ValidationError(
                    "The database dump checksum does not match the "
                    "manifest.",
                    code=CORRUPT_ARCHIVE,
                )

            staging_assets = extract_dir / "assets"
            staging_assets.mkdir(parents=True, exist_ok=True)
            for entry in manifest["assets"]:
                rel = _safe_relative_path(entry["path"])
                member = INNER_ASSETS_PREFIX + rel
                target = staging_assets / Path(*rel.split("/"))
                resolved = target.resolve()
                if staging_assets.resolve() not in resolved.parents:
                    raise ValidationError(
                        "The backup contains an unsafe asset path.",
                        details={"path": rel},
                        code=CORRUPT_ARCHIVE,
                    )
                if archive.getinfo(member).file_size != entry["size"]:
                    raise ValidationError(
                        "A business asset size does not match the manifest.",
                        details={"path": rel},
                        code=CORRUPT_ARCHIVE,
                    )
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(member) as source, target.open(
                    "wb"
                ) as out:
                    while True:
                        chunk = source.read(1024 * 1024)
                        if not chunk:
                            break
                        out.write(chunk)
                if sha256_file(target) != entry["sha256"]:
                    raise ValidationError(
                        "A business asset checksum does not match the "
                        "manifest.",
                        details={"path": rel},
                        code=CORRUPT_ARCHIVE,
                    )
                assets[rel] = target
    except zipfile.BadZipFile as exc:
        raise ValidationError(
            "The backup archive is damaged.", code=CORRUPT_ARCHIVE
        ) from exc

    return OpenedBackup(
        header=header,
        manifest=manifest,
        dump_path=dump_path,
        assets=assets,
    )


def new_work_dir() -> Path:
    """Private temporary working directory for one operation."""
    return Path(tempfile.mkdtemp(prefix="kposbackup_"))
