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
# Torch tile ships as a system app (no runtime pm install) and is added to QS once.
assert 'mkdir -p "$MODPATH/system/app/GarnetTorchTile"' in customize
assert 'cp -f "$MODPATH/app/GarnetTorchTile.apk" "$MODPATH/system/app/GarnetTorchTile/GarnetTorchTile.apk"' in customize
assert 'set_perm_recursive "$MODPATH/system/app/GarnetTorchTile" 0 0 0755 0644 u:object_r:system_file:s0' in customize
assert "pm install" not in service
assert 'cmd statusbar add-tile "$TORCH_TILE"' in service
assert 'TORCH_TILE="com.garnet.torchtile/.TorchTileService"' in service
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

# Torch tile auto-add block: adds once, respects existing tile, and retries if pm path fails.
tile_block = re.search(
    r"# 5b\. Add the system-mounted Garnet Torch tile once after module upgrade\n(.*?)\n\nif \[ \"\$REBOOT_REQUIRED\"",
    service, re.S)
assert tile_block, "torch tile block missing"

def run_tile_case(tiles, pm_ok=True):
    tmp = pathlib.Path(subprocess.check_output(["mktemp", "-d"], text=True).strip())
    (tmp / "app").mkdir()
    (tmp / "app" / "GarnetTorchTile.apk").write_bytes(b"apk")
    script = f"""
MODDIR="{tmp}"
LOG="{tmp}/patch.log"
MOCK_TILES="{tiles}"
file_stamp() {{ stat -c '%s:%Y' "$1" 2>/dev/null || ls -l "$1"; }}
settings() {{ printf '%s\\n' "$MOCK_TILES"; }}
pm() {{ return {0 if pm_ok else 1}; }}
cmd() {{ printf '%s\\n' "$*" >> "{tmp}/calls"; return 0; }}
{tile_block.group(1)}
"""
    subprocess.run(["sh", "-c", script], check=True)
    calls = (tmp / "calls").read_text() if (tmp / "calls").exists() else ""
    stamp = (tmp / "app" / ".tile_stamp").exists()
    return tmp, calls, stamp

tmp, calls, stamp = run_tile_case("wifi,flashlight")
assert "statusbar add-tile com.garnet.torchtile/.TorchTileService" in calls and stamp
calls_file = tmp / "calls"
calls_file.unlink()
subprocess.run(["sh", "-c", f"""
MODDIR="{tmp}"
LOG="{tmp}/patch.log"
MOCK_TILES="wifi,flashlight"
file_stamp() {{ stat -c '%s:%Y' "$1" 2>/dev/null || ls -l "$1"; }}
settings() {{ printf '%s\\n' "$MOCK_TILES"; }}
pm() {{ return 0; }}
cmd() {{ printf '%s\\n' "$*" >> "{tmp}/calls"; return 0; }}
{tile_block.group(1)}
"""], check=True)
assert not (tmp / "calls").exists(), "tile should not be re-added every boot"
_, calls, stamp = run_tile_case("wifi,custom(com.garnet.torchtile/.TorchTileService)")
assert "add-tile" not in calls and stamp, "existing tile should be detected"
_, calls, stamp = run_tile_case("wifi", pm_ok=False)
assert "add-tile" not in calls and not stamp, "failed package check must retry next boot"
print("[OK] standard mount layout self-check passed")
