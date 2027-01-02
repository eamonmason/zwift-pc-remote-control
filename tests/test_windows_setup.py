"""Checks that windows/s.ps1 agrees with the files and settings around it."""

import re
from pathlib import Path

import pytest

from api.config import Settings

WINDOWS = Path(__file__).parent.parent / "windows"
SCRIPT = (WINDOWS / "s.ps1").read_text(encoding="utf-8")


def test_downloaded_files_are_in_the_served_folder():
    names = set(re.findall(r"\$base/([\w.-]+)", SCRIPT))
    # These two are personal or kept in another repository, so git ignores them here.
    ignored = {"keys.pub", "supervisor.py"}
    assert names == ignored | {"zwift-launcher-keys.ps1", "LaunchSauce.ps1"}
    gitignore = (WINDOWS.parent / ".gitignore").read_text().splitlines()
    assert {f"windows/{name}" for name in ignored} <= set(gitignore)
    for name in names - ignored:
        assert (WINDOWS / name).is_file()


@pytest.mark.parametrize(
    "field",
    ["zwift_scheduled_task", "sauce_scheduled_task", "zwift_launcher_keys_task"],
)
def test_registers_the_tasks_the_api_runs(field):
    name = Settings.model_fields[field].default
    assert f"Register-ScheduledTask -TaskName '{name}'" in SCRIPT


def test_sunshine_is_set_to_manual_start():
    assert "Set-Service SunshineService -StartupType Manual" in SCRIPT


def test_the_ci_runner_is_not_restarted_during_a_job():
    assert SCRIPT.index("Runner.Worker") < SCRIPT.index("systemctl restart pc-runner-supervisor")


@pytest.mark.parametrize("path", sorted(WINDOWS.glob("*.ps1")), ids=lambda p: p.name)
def test_scripts_are_ascii(path):
    # Windows PowerShell 5.1 misreads UTF-8 files that have no BOM.
    assert path.read_bytes().isascii()
