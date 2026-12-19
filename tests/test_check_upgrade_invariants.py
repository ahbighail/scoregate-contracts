import importlib.util
import sys
from pathlib import Path

import pytest


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "spec" / "check_upgrade_invariants.py"


def _load_module():
    spec = importlib.util.spec_from_file_location(
        "check_upgrade_invariants", SCRIPT_PATH
    )
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="module")
def upgrade_module():
    return _load_module()


def test_unmutated_failure_prints_trace_from_init(
    upgrade_module, monkeypatch, capsys
):
    real_mutate = upgrade_module.mutate_admin_set

    def broken_mutate(state, signer, *, clear):
        # Deliberately omit clearing even when clear=True to simulate a bug
        # in the unmutated model.
        return real_mutate(state, signer, clear=False)

    monkeypatch.setattr(upgrade_module, "mutate_admin_set", broken_mutate)

    rc = upgrade_module.main()
    captured = capsys.readouterr().out

    assert rc == 1
    assert "=== Unmutated model (MutateAdminSet clears approvals) ===" in captured
    assert "counterexample trace:" in captured

    unmutated_section = captured.split(
        "=== Mutated model (clearing removed from MutateAdminSet) ==="
    )[0]
    init_idx = unmutated_section.index("Init(-):")
    add_idx = unmutated_section.index("AddUpgradeApproval(")
    mutate_idx = unmutated_section.index("MutateAdminSet(")
    assert init_idx < add_idx < mutate_idx
