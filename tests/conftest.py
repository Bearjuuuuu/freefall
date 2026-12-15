"""Keep local-only's process-wide switch from leaking between tests."""
import pytest


@pytest.fixture(autouse=True)
def _local_only_disarmed():
    from freefall.local_only import arm

    arm(False)
    yield
    arm(False)
