"""Sign a verified DMG and publishable Sparkle feed, without consulting the login keychain."""
import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import os
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from package_release import ROOT, check_app, mounted_image, release_name, tag_suffix
from sparkle import BUNDLE_ID, verify_update_settings

SIGN_UPDATE = ROOT / "target/update-build/artifacts" / ROOT.name.lower() / "Sparkle/bin/sign_update"
RELEASES = "https://github.com/Digman/SQLPier/releases"
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)
S = "{" + NS + "}"


def signed(private_key, *args):
    # sign_update can print invalid key material on failure. Never forward its diagnostics.
    result = subprocess.run([SIGN_UPDATE, "-f", "-", *args], input=private_key, capture_output=True)
    if result.returncode:
        raise ValueError("Sparkle signing or verification failed. Check the signing key and previous feed.")
    return result.stdout.decode().strip()


def previous_stable(previous, build, version, beta):
    """Read only a verified feed. A beta must not hide the current stable release."""
    channel = ET.parse(previous).find("channel")
    if channel is None or channel.findtext(S + "bundleIdentifier") != BUNDLE_ID or channel.find("item") is None:
        raise ValueError("Missing SQLPier updates in the previous feed")
    target = tuple(map(int, version.split(".")))
    stable = None
    for item in channel.iterfind("item"):
        if int(item.findtext(S + "version", "0")) >= build:
            raise ValueError("Increment package.metadata.sqlpier.build before publishing")
        old = item.findtext(S + "shortVersionString", "").split("-")[0]
        if tuple(map(int, old.split("."))) > target:
            raise ValueError("Release version would go backwards")
        if item.find(S + "channel") is None:
            if beta and version == old:
                raise ValueError("A beta must target a newer version than the stable release")
            stable = item
    return stable


def generate(info, image, tag, previous, notes, private_key):
    verify_update_settings(info)
    public = info["SUPublicEDKey"]
    version, build = info["CFBundleShortVersionString"], int(info["CFBundleVersion"])
    suffix = tag_suffix(version, tag)
    if build < 1 or image.name != release_name(version, suffix) + ".dmg" or not (size := image.stat().st_size):
        raise ValueError("The DMG must match the app and tag")
    stable = None
    if previous:
        signed(private_key, "--verify", previous)
        stable = previous_stable(previous, build, version, bool(suffix))

    signature = signed(private_key, "-p", image)
    subprocess.run(["xcrun", "swift", ROOT / "scripts/verify_update.swift", public, signature, image], check=True)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "SQLPier"
    ET.SubElement(channel, S + "bundleIdentifier").text = BUNDLE_ID
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"SQLPier {tag[1:]}"
    ET.SubElement(item, "link").text = f"{RELEASES}/tag/{tag}"
    ET.SubElement(item, "pubDate").text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, S + "version").text = str(build)
    ET.SubElement(item, S + "shortVersionString").text = tag[1:]
    ET.SubElement(item, S + "minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    if notes:
        ET.SubElement(item, "description", {S + "format": "plain-text"}).text = notes
    ET.SubElement(item, "enclosure", {
        "url": f"{RELEASES}/download/{tag}/{image.name}", "type": "application/octet-stream",
        "length": str(size), S + "edSignature": signature,
    })
    if suffix:
        ET.SubElement(item, S + "channel").text = "beta"
        if stable is not None:
            channel.append(stable)

    with tempfile.TemporaryDirectory(dir=image.parent) as temp:
        feed = Path(temp) / "appcast.xml"
        ET.indent(rss)
        ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
        signed(private_key, feed)
        signed(private_key, "--verify", feed)
        os.link(feed, image.parent / feed.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("tag")
    parser.add_argument("--previous", type=Path)
    parser.add_argument("--notes", type=Path)
    args = parser.parse_args()
    private = os.environ.pop("SQLPIER_SPARKLE_PRIVATE_KEY", "").strip()
    if not private:
        parser.error("Configure the SPARKLE_PRIVATE_KEY release secret")
    try:
        with mounted_image(args.image) as mount:
            info = check_app(mount / "SQLPier.app")
            generate(info, args.image, args.tag, args.previous,
                     args.notes.read_text(encoding="utf-8").strip() if args.notes else "", private.encode())
    except (ValueError, OSError, ET.ParseError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
