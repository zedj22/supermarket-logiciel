"""Unit tests for ``installer/verify_migration_chain.py`` (Phase C gates)."""

from __future__ import annotations

import importlib.util
from pathlib import Path

import pytest

from app.core.config import BACKEND_ROOT

INSTALLER_DIR = Path(BACKEND_ROOT).parents[1] / "installer"
SCRIPT = INSTALLER_DIR / "verify_migration_chain.py"
REAL_VERSIONS = Path(BACKEND_ROOT) / "migrations" / "versions"


def _load_module():
    spec = importlib.util.spec_from_file_location("verify_migration_chain", SCRIPT)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


vmc = _load_module()


def _migration(
    path: Path, revision: str, down: str | None, slug: str = "x"
) -> Path:
    down_value = "None" if down is None else f'"{down}"'
    path.write_text(
        '"""%s"""\n\n'
        f'revision: str = "{revision}"\n'
        f"down_revision: str | None = {down_value}\n"
        "branch_labels = None\n"
        "depends_on = None\n\n"
        "def upgrade() -> None:\n    pass\n\n"
        "def downgrade() -> None:\n    pass\n"
        % slug,
        encoding="utf-8",
    )
    return path


def _chain(tmp_path: Path) -> Path:
    versions = tmp_path / "versions"
    versions.mkdir()
    _migration(versions / "a_0001_initial.py", "aaaa0001", None)
    _migration(versions / "b_0044_previous.py", "bbbb0044", "aaaa0001")
    _migration(
        versions / "2026_12_11_1100_f3c9a1d7e5b2_0045_purchase_returns.py",
        "f3c9a1d7e5b2",
        "bbbb0044",
    )
    return versions


class TestRealRepositoryChain:
    def test_real_migrations_pass(self):
        problems = vmc.verify(REAL_VERSIONS)
        assert problems == []

    def test_real_head_is_0045(self):
        downs, files, problems = vmc.load_chain(REAL_VERSIONS)
        assert problems == []
        children = {p for parents in downs.values() for p in parents}
        heads = [r for r in downs if r not in children]
        assert heads == ["f3c9a1d7e5b2"]
        assert "0045_purchase_returns" in files["f3c9a1d7e5b2"].name


class TestStagedChainChecks:
    def test_valid_synthetic_chain(self, tmp_path):
        versions = _chain(tmp_path)
        assert vmc.verify(versions, "f3c9a1d7e5b2", "0045_purchase_returns") == []

    def test_missing_directory(self, tmp_path):
        problems = vmc.verify(tmp_path / "nope")
        assert problems and "missing" in problems[0]

    def test_empty_directory(self, tmp_path):
        versions = tmp_path / "versions"
        versions.mkdir()
        problems = vmc.verify(versions)
        assert problems and "no migration files" in problems[0]

    def test_missing_expected_head_file(self, tmp_path):
        versions = tmp_path / "versions"
        versions.mkdir()
        _migration(versions / "a_0001_initial.py", "aaaa0001", None)
        problems = vmc.verify(versions)
        assert any("expected Alembic head f3c9a1d7e5b2" in p for p in problems)

    def test_wrong_head_is_rejected(self, tmp_path):
        versions = _chain(tmp_path)
        problems = vmc.verify(versions, expected_head="9999deadbeef")
        assert any("expected Alembic head 9999deadbeef" in p for p in problems)

    def test_multiple_heads_are_rejected(self, tmp_path):
        versions = _chain(tmp_path)
        _migration(versions / "c_0046_extra.py", "cccc0046", "bbbb0044")
        problems = vmc.verify(versions)
        assert any("expected exactly one Alembic head, found 2" in p for p in problems)

    def test_missing_parent_is_rejected(self, tmp_path):
        versions = _chain(tmp_path)
        (versions / "b_0044_previous.py").unlink()
        problems = vmc.verify(versions)
        assert any("not staged" in p for p in problems)

    def test_orphan_root_is_rejected_as_a_second_head(self, tmp_path):
        # A file that starts its own chain is a second head: it must fail.
        versions = _chain(tmp_path)
        _migration(versions / "z_orphan.py", "zzzz9999", None)
        problems = vmc.verify(versions)
        assert any("expected exactly one Alembic head, found 2" in p for p in problems)

    def test_cycle_is_rejected(self, tmp_path):
        versions = tmp_path / "versions"
        versions.mkdir()
        _migration(versions / "x.py", "xxxx1111", "yyyy2222")
        _migration(versions / "y.py", "yyyy2222", "xxxx1111")
        problems = vmc.verify(versions)
        assert any("expected exactly one Alembic head, found 0" in p for p in problems)

    def test_duplicate_revision_is_rejected(self, tmp_path):
        versions = _chain(tmp_path)
        _migration(versions / "dup.py", "bbbb0044", "aaaa0001")
        problems = vmc.verify(versions)
        assert any("duplicate revision bbbb0044" in p for p in problems)

    def test_file_without_revision_is_rejected(self, tmp_path):
        versions = _chain(tmp_path)
        (versions / "broken.py").write_text("x = 1\n", encoding="utf-8")
        problems = vmc.verify(versions)
        assert any("no revision id found" in p for p in problems)

    def test_file_without_down_revision_is_rejected(self, tmp_path):
        versions = _chain(tmp_path)
        (versions / "broken.py").write_text(
            'revision = "dddd0001"\n', encoding="utf-8"
        )
        problems = vmc.verify(versions)
        assert any("no down_revision found" in p for p in problems)


class TestCli:
    def test_cli_ok(self, tmp_path, capsys):
        versions = _chain(tmp_path)
        code = vmc.main(
            [
                "--versions-dir",
                str(versions),
                "--expected-head",
                "f3c9a1d7e5b2",
                "--expected-slug",
                "0045_purchase_returns",
            ]
        )
        assert code == 0
        assert "MIGRATION_CHAIN_OK" in capsys.readouterr().out

    def test_cli_fails_closed(self, tmp_path, capsys):
        versions = _chain(tmp_path)
        code = vmc.main(["--versions-dir", str(versions), "--expected-head", "nope"])
        captured = capsys.readouterr().out
        assert code == 1
        assert "MIGRATION_CHAIN_FAILED" in captured
        assert "expected Alembic head nope" in captured
