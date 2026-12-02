#!/usr/bin/env python3
"""Static regression checks for PageClock's native APK installer boundary."""

from pathlib import Path
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
ANDROID_NS = "{http://schemas.android.com/apk/res/android}"


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    raise SystemExit(1)


manifest_path = ROOT / "android/app/src/main/AndroidManifest.xml"
paths_path = ROOT / "android/app/src/main/res/xml/filepaths.xml"
activity_path = ROOT / "android/app/src/main/kotlin/com/example/pageclock/MainActivity.kt"
provider_path = ROOT / "android/app/src/main/kotlin/com/example/pageclock/PageClockFileProvider.kt"

manifest = ET.parse(manifest_path).getroot()
application = manifest.find("application")
if application is None:
    fail("Android application element is missing")

provider = next(
    (
        item
        for item in application.findall("provider")
        if item.get(ANDROID_NS + "authorities") == "${applicationId}.fileprovider"
    ),
    None,
)
if provider is None:
    fail("Dedicated PageClock FileProvider is not registered")
if provider.get(ANDROID_NS + "name") != ".PageClockFileProvider":
    fail("APK installer must use the dedicated PageClockFileProvider subclass")
if provider.get(ANDROID_NS + "exported") != "false":
    fail("APK FileProvider must remain non-exported")
if provider.get(ANDROID_NS + "grantUriPermissions") != "true":
    fail("APK FileProvider must grant temporary URI read permissions")

metadata = next(
    (
        item
        for item in provider.findall("meta-data")
        if item.get(ANDROID_NS + "name") == "android.support.FILE_PROVIDER_PATHS"
    ),
    None,
)
if metadata is None or metadata.get(ANDROID_NS + "resource") != "@xml/filepaths":
    fail("APK FileProvider path configuration is missing")

paths = ET.parse(paths_path).getroot()
path_kinds = {item.tag.rsplit("}", 1)[-1] for item in paths}
if "cache-path" not in path_kinds:
    fail("FileProvider must expose the private cache directory for verified APKs")

activity = activity_path.read_text(encoding="utf-8")
required_activity_markers = (
    "File(path).canonicalFile",
    "cacheDir.canonicalFile.path + File.separator",
    "apk.path.startsWith(cacheRoot)",
    "apk.isFile",
    "apk.canRead()",
    "if (!validCachedApk)",
    "apk.length() in 1L..(200L * 1024L * 1024L)",
    "apk.inputStream()",
    "FileProvider.getUriForFile",
    "Intent.ACTION_VIEW",
    "application/vnd.android.package-archive",
    "ClipData.newRawUri",
    "Intent.FLAG_GRANT_READ_URI_PERMISSION",
)
for marker in required_activity_markers:
    if marker not in activity:
        fail(f"Native installer is missing required guard or handoff: {marker}")

if activity.index("if (!validCachedApk)") > activity.index("apk.inputStream()"):
    fail("APK payload bytes are read before canonical private-cache validation")
if __import__("re").search(
    r"\\b(?:packageManager|context\\.packageManager)\\.resolveActivity\\s*\\(",
    activity,
):
    fail("Do not preflight the installer with resolveActivity; package visibility can hide it")

provider_source = provider_path.read_text(encoding="utf-8")
if "class PageClockFileProvider : FileProvider()" not in provider_source:
    fail("Dedicated provider must subclass AndroidX FileProvider")

print("PASS: private-cache path checks, non-exported FileProvider and installer URI handoff are enforced.")
