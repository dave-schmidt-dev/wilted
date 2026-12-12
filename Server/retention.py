"""Fail-closed retention rules for prepared revision media."""

from __future__ import annotations


def may_release_ready_media(*, explicitly_retired: bool,
                            ready_reference_count: int,
                            active_reference_count: int) -> bool:
    """Permit release only after explicit retirement and removal of all users.

    Task 2.2 has no ready-media expiry policy or playback reference ledger, so
    callers must pass zero active references only when that fact is trusted.
    """
    if type(explicitly_retired) is not bool:
        raise ValueError("invalid_retention_state")
    if (type(ready_reference_count) is not int or ready_reference_count < 0
            or type(active_reference_count) is not int or active_reference_count < 0):
        raise ValueError("invalid_retention_references")
    return explicitly_retired and ready_reference_count == 0 and active_reference_count == 0
