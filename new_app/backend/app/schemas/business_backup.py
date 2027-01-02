"""Schemas for the complete business backup (.kposbackup) endpoints."""

from __future__ import annotations

from pydantic import Field

from app.schemas.common import StrictBaseModel


class BusinessBackupCreateRequest(StrictBaseModel):
    password: str = Field(
        min_length=1,
        max_length=1024,
        description="Password that encrypts the backup (never stored or logged)",
    )
    description: str = Field(
        default="",
        max_length=500,
        description="Optional operator note stored in the manifest",
    )


class BusinessBackupInfo(StrictBaseModel):
    id: int
    filename: str
    size: int = Field(ge=0)
    created_at: str
    kind: str
    description: str = ""
    app_version: str | None = None
    schema_revision: str | None = None
    backup_format_version: int = 1
    encrypted: bool = True
    sha256: str | None = None
    asset_count: int = 0
    business_name: str = ""
    counts: dict[str, int | None] = Field(default_factory=dict)


class BusinessBackupListResponse(StrictBaseModel):
    items: list[BusinessBackupInfo]
    count: int


class BusinessBackupInspectResponse(StrictBaseModel):
    filename: str
    size: int
    password_required: bool = False
    password_verified: bool = False
    valid: bool = False
    format_version: int | None = None
    app_version: str | None = None
    schema_revision: str | None = None
    current_schema_revision: str | None = None
    schema_compatible: bool | None = None
    migration_required: bool = False
    created_at: str | None = None
    source_timezone: str | None = None
    business_name: str = ""
    description: str = ""
    kind: str = "backup"
    asset_count: int = 0
    encrypted: bool = True
    counts: dict[str, int | None] = Field(default_factory=dict)
    warnings: list[str] = Field(default_factory=list)
    tables: dict[str, dict] | None = None
    excluded_data_tables: list[str] | None = None


class BusinessBackupRestoreResponse(StrictBaseModel):
    restored: bool = True
    backup_filename: str
    schema_revision: str | None = None
    migration_applied: bool = False
    safety_backup_id: int
    safety_backup_filename: str
    previous_database: str
    previous_assets_directory: str | None = None
    assets_restored: int = 0
    counts: dict[str, int | None] = Field(default_factory=dict)
    verification: dict[str, int] = Field(default_factory=dict)
