"""Unit tests for the post-sync external library scan hook.

No Docker or network access is required: the Immich client is replaced with a
fake that records library/scan calls.
"""

import pytest

import immich_backup
from immich_backup import (
    _resolve_admin_api_key,
    _should_scan_libraries,
    cmd_sync,
    trigger_library_scan,
)

pytestmark = pytest.mark.unit


@pytest.fixture(autouse=True)
def _logger(monkeypatch):
    """cmd_sync/trigger_library_scan call get_logger, which requires setup_logging."""
    import logging

    monkeypatch.setattr(
        immich_backup, "get_logger", lambda name="immich_backup": logging.getLogger(name)
    )


# ---------------------------------------------------------------------------
# Fakes
# ---------------------------------------------------------------------------

class FakeConfig:
    def __init__(self, data):
        self._data = data

    def get(self, key, default=None):
        value = self._data
        for part in key.split("."):
            if isinstance(value, dict) and part in value:
                value = value[part]
            else:
                return default
        return value


class FakeAPI:
    def __init__(self, libraries=None, list_error=None, scan_error_ids=None):
        self.libraries = (
            libraries
            if libraries is not None
            else [{"id": "lib-1", "name": "Main"}]
        )
        self.list_error = list_error
        self.scan_error_ids = set(scan_error_ids or [])
        self.list_calls = 0
        self.scan_calls = []
        self.archive_calls = []
        self.assets = []

    # Sync-flow surface -----------------------------------------------------
    def ping(self):
        return True

    def get_my_user(self):
        return {"id": "user-1"}

    def get_user(self, user_id):
        return {"id": user_id, "name": "Tester"}

    def get_all_unarchived_assets(self, owner_id=None):
        return list(self.assets)

    def archive_assets(self, asset_ids):
        self.archive_calls.extend(asset_ids)
        return True

    # Library surface -------------------------------------------------------
    def list_libraries(self):
        self.list_calls += 1
        if self.list_error:
            raise self.list_error
        return self.libraries

    def scan_library(
        self, library_id, refresh_modified_files=False, refresh_all_files=False
    ):
        self.scan_calls.append(
            (library_id, refresh_modified_files, refresh_all_files)
        )
        if library_id in self.scan_error_ids:
            raise RuntimeError(f"scan failed for {library_id}")
        return True


def _install_api(monkeypatch, fake):
    monkeypatch.setattr(immich_backup, "ImmichAPI", lambda **kwargs: fake)


# ---------------------------------------------------------------------------
# Key resolution
# ---------------------------------------------------------------------------

@pytest.mark.parametrize(
    "config_data,keys,expected",
    [
        ({"immich": {"admin_api_key": "admin-key"}}, ["user-key"], "admin-key"),
        ({"immich": {}}, ["user-key", "other-key"], "user-key"),
        ({"immich": {}}, [], None),
    ],
)
def test_resolve_admin_api_key(config_data, keys, expected):
    assert _resolve_admin_api_key(FakeConfig(config_data), keys) == expected


# ---------------------------------------------------------------------------
# Gating
# ---------------------------------------------------------------------------

@pytest.mark.parametrize(
    "dry_run,cli_enabled,config_enabled,new_files,archived,expected",
    [
        (False, True, True, 1, 0, True),    # copied a file
        (False, True, True, 0, 1, True),    # archived a duplicate / failed copy
        (False, True, True, 0, 0, False),   # nothing changed
        (True, True, True, 1, 1, False),    # dry run
        (False, False, True, 1, 1, False),  # --no-scan
        (False, True, False, 1, 1, False),  # config disabled
    ],
)
def test_should_scan_libraries(
    dry_run, cli_enabled, config_enabled, new_files, archived, expected
):
    config = FakeConfig({"sync": {"scan_library_after_sync": config_enabled}})
    stats = {"new_files": new_files, "archived": archived}
    assert (
        _should_scan_libraries(
            config, dry_run=dry_run, cli_enabled=cli_enabled, stats=stats
        )
        is expected
    )


# ---------------------------------------------------------------------------
# trigger_library_scan
# ---------------------------------------------------------------------------

def test_trigger_scans_all_libraries_incrementally(monkeypatch):
    fake = FakeAPI(
        libraries=[{"id": "a", "name": "A"}, {"id": "b", "name": "B"}]
    )
    _install_api(monkeypatch, fake)
    config = FakeConfig({"immich": {"admin_api_key": "admin-key"}})

    assert trigger_library_scan(config, ["user-key"]) is True
    assert fake.scan_calls == [
        ("a", False, False),
        ("b", False, False),
    ]


def test_trigger_continues_after_one_library_fails(monkeypatch):
    fake = FakeAPI(
        libraries=[{"id": "a", "name": "A"}, {"id": "b", "name": "B"}],
        scan_error_ids={"a"},
    )
    _install_api(monkeypatch, fake)
    config = FakeConfig({"immich": {"admin_api_key": "admin-key"}})

    assert trigger_library_scan(config, ["user-key"]) is False
    # The second library must still be attempted.
    assert [call[0] for call in fake.scan_calls] == ["a", "b"]


def test_trigger_returns_false_when_listing_fails(monkeypatch):
    fake = FakeAPI(list_error=RuntimeError("403 Forbidden"))
    _install_api(monkeypatch, fake)
    config = FakeConfig({"immich": {"admin_api_key": "not-admin"}})

    assert trigger_library_scan(config, ["not-admin"]) is False
    assert fake.scan_calls == []


def test_trigger_without_api_key_does_nothing(monkeypatch):
    fake = FakeAPI()
    _install_api(monkeypatch, fake)

    assert trigger_library_scan(FakeConfig({"immich": {}}), []) is False
    assert fake.list_calls == 0
    assert fake.scan_calls == []


def test_trigger_with_no_libraries_is_success(monkeypatch):
    fake = FakeAPI(libraries=[])
    _install_api(monkeypatch, fake)

    assert trigger_library_scan(FakeConfig({"immich": {}}), ["k1"]) is True
    assert fake.scan_calls == []


# ---------------------------------------------------------------------------
# cmd_sync integration (fakes + real hasher/organizer on temp dirs)
# ---------------------------------------------------------------------------

def _sync_setup(monkeypatch, tmp_path, config_enabled=True):
    upload = tmp_path / "upload"
    upload.mkdir()
    nas = tmp_path / "nas"
    nas.mkdir()
    source = upload / "photo.jpg"
    source.write_bytes(b"\xff\xd8\xff\xe0not-a-real-jpeg")

    fake = FakeAPI(libraries=[{"id": "lib-1", "name": "Main"}])
    fake.assets = [
        {
            "id": "asset-1",
            "originalPath": "/uploads/photo.jpg",
            "ownerId": "user-1",
            "libraryId": None,
            "fileCreatedAt": "2024-03-15T12:00:00Z",
        }
    ]
    _install_api(monkeypatch, fake)

    config = FakeConfig(
        {
            "immich": {
                "api_url": "http://immich.test",
                "api_keys": ["user-key"],
                "docker_path_mappings": {"/uploads": str(upload)},
            },
            "external_library": {"base_dir": str(nas)},
            "sync": {"scan_library_after_sync": config_enabled},
        }
    )
    return config, fake, tmp_path / "state.json", nas


def test_cmd_sync_triggers_scan_after_copy(monkeypatch, tmp_path):
    config, fake, state_file, nas = _sync_setup(monkeypatch, tmp_path)

    assert cmd_sync(config, state_file=state_file) is True
    assert fake.archive_calls == ["asset-1"]
    assert list(nas.rglob("*.jpg")), "file was not copied to the NAS"
    assert fake.scan_calls == [("lib-1", False, False)]


def test_cmd_sync_no_scan_flag(monkeypatch, tmp_path):
    config, fake, state_file, _ = _sync_setup(monkeypatch, tmp_path)

    assert cmd_sync(config, state_file=state_file, scan_library=False) is True
    assert fake.archive_calls == ["asset-1"]
    assert fake.scan_calls == []


def test_cmd_sync_scan_disabled_by_config(monkeypatch, tmp_path):
    config, fake, state_file, _ = _sync_setup(
        monkeypatch, tmp_path, config_enabled=False
    )

    assert cmd_sync(config, state_file=state_file) is True
    assert fake.scan_calls == []


def test_cmd_sync_dry_run_does_not_scan(monkeypatch, tmp_path):
    config, fake, state_file, _ = _sync_setup(monkeypatch, tmp_path)

    assert cmd_sync(config, dry_run=True, state_file=state_file) is True
    assert fake.archive_calls == []
    assert fake.scan_calls == []


def test_cmd_sync_scan_failure_is_non_fatal(monkeypatch, tmp_path):
    config, fake, state_file, _ = _sync_setup(monkeypatch, tmp_path)
    fake.list_error = RuntimeError("403 Forbidden")

    # The scan listing fails, but the sync itself must still succeed.
    assert cmd_sync(config, state_file=state_file) is True
    assert fake.archive_calls == ["asset-1"]
