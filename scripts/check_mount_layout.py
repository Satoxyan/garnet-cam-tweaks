#!/usr/bin/env python3
"""Small self-check for standard metamodule layout and APK path mapping."""
import pathlib
import re
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPTS = [ROOT / "module" / "customize.sh", ROOT / "module" / "service.sh"]

for path in SCRIPTS:
    text = path.read_text(encoding="utf-8")
    assert "patched_vendor/" not in text, f"legacy staging left in {path}"
    subprocess.run(["sh", "-n", str(path)], check=True)

customize = SCRIPTS[0].read_text(encoding="utf-8")
service = SCRIPTS[1].read_text(encoding="utf-8")
assert "mount -o bind" not in customize, "customize.sh must not bind-mount"
assert "$MODPATH/system/vendor" in customize
assert "vfs rule add" in service
assert service.index('HM=""') < service.index('.defer_vendor'), "HM detection must precede deferred staging"
assert 'activate_staged_path "/vendor/$REL" "$DST"' in service
assert 'activate_staged_path "$CAM_APK" "$APK_STAGE"' in service
# Vendor/APK files stay on standard layout; only deferred upgrade activation may bind-mount as fallback.
for line in service.splitlines():
    if "mount -o bind" in line:
        assert any(s in line for s in ("$CAM_APK", "$CAM_DIR/oat/arm64", '"$REAL" "$VIRTUAL"')), \
            f"unexpected bind mount: {line.strip()}"

CASES = [
    ("/system/priv-app/Cam/Cam.apk", "/mod/system/priv-app/Cam/Cam.apk"),
    ("/product/priv-app/Cam/Cam.apk", "/mod/system/product/priv-app/Cam/Cam.apk"),
    ("/system_ext/priv-app/Cam/Cam.apk", "/mod/system/system_ext/priv-app/Cam/Cam.apk"),
    ("/vendor/app/Cam/Cam.apk", "/mod/system/vendor/app/Cam/Cam.apk"),
]
for name, text in (("customize", customize), ("service", service)):
    match = re.search(r"apk_stage_path\(\) \{\n(.*?)\n\}", text, re.S)
    assert match, f"apk_stage_path missing in {name}"
    fn = "MODPATH=/mod\nMODDIR=/mod\napk_stage_path() {\n" + match.group(1) + "\n}\n"
    for src, expected in CASES:
        out = subprocess.check_output(["sh", "-c", fn + 'apk_stage_path "$1"', "sh", src], text=True).strip()
        assert out == expected, f"{name}: {src} -> {out!r}, expected {expected!r}"

# /data APK is only staged under module apk/ in customize (service injects via VFS)
match = re.search(r"apk_stage_path\(\) \{\n(.*?)\n\}", customize, re.S)
fn = "MODPATH=/mod\napk_stage_path() {\n" + match.group(1) + "\n}\n"
out = subprocess.check_output(
    ["sh", "-c", fn + 'apk_stage_path "$1"', "sh", "/data/app/~~x==/Cam/base.apk"], text=True
).strip()
assert out == "/mod/apk/camera_patched.apk", out
print("[OK] standard mount layout self-check passed")
