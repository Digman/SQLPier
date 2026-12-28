"""Distribution settings shared by the bundle and update feed checks."""
import base64
import hashlib
import os

FEED_URL = "https://digman.github.io/SQLPier/appcast.xml"
BUNDLE_ID = "app.sqlpier.desktop"
FRAMEWORK = "Contents/Frameworks/Sparkle.framework"
# Sparkle 2.11.1's SwiftPM binary. Pin the unmodified framework including link targets.
FRAMEWORK_SHA256 = "039b8e9246decdb47af956b24d636c654315760b7a1bde1b86203d216ec337b3"


def update_settings(public_key):
    if not isinstance(public_key, str) or len(base64.b64decode(public_key, validate=True)) != 32:
        raise ValueError("Expected a base64-encoded Sparkle Ed25519 public key")
    return {
        "SUFeedURL": FEED_URL,
        "SUPublicEDKey": public_key,
        "SURequireSignedFeed": True,
        "SURequireFeedBundleIdentifier": True,
        "SUVerifyUpdateBeforeExtraction": True,
        "SUEnableAutomaticChecks": True,
        "SUAllowsAutomaticUpdates": False,
        "SUEnableSystemProfiling": False,
    }


def verify_update_settings(info, *, local=False):
    """Publishing accepts distribution bundles only. A local build must opt in at verification."""
    if (info["CFBundleIdentifier"] != BUNDLE_ID or info.get("SQLPierLocalBuild", False) is not local
            or {k: v for k, v in info.items() if k.startswith("SU")} != update_settings(info.get("SUPublicEDKey"))):
        raise ValueError("Unexpected update settings or signing mode")


def framework_digest(framework):
    digest = hashlib.sha256()
    for path in sorted(framework.rglob("*")):
        name = path.relative_to(framework).as_posix()
        if path.is_symlink():
            content = "link:" + os.readlink(path)
        elif path.is_dir():
            content = "dir"
        elif path.is_file():
            content = hashlib.sha256(path.read_bytes()).hexdigest()
        else:
            raise ValueError("Unexpected file in Sparkle.framework")
        digest.update(f"{name}\0{content}\n".encode())
    return digest.hexdigest()
