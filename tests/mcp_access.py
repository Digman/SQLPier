"""Versioned connection snapshots for the local permissions RPC."""


def access_target(profile):
    return dict(id=profile["id"], revision=profile["revision"], viewRevision=profile["viewRevision"],
                accessRevision=profile["accessRevision"], expectedScope=profile["mcpScope"])


def current_target(rpc, pid):
    return access_target(next(p for p in rpc("list") if p["id"] == pid))


def set_scope(rpc, pid, scope, **confirmation):
    """Apply a change and return the old snapshot for stale-request tests."""
    target = current_target(rpc, pid)
    receipt = rpc("permissions", scope=scope, targets=[target], **confirmation)
    assert receipt == [dict(id=pid, mcp=scope != "off", mcpScope=scope,
                            accessRevision=target["accessRevision"] + 1)]
    return target
