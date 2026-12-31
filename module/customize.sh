SKIPUNZIP=0

[ "$ARCH" = "arm64" ] || abort "! Unsupported architecture: $ARCH (arm64 required)"

DEV="$(getprop ro.product.device)"
VDEV="$(getprop ro.product.vendor.device)"
PDEV="$(getprop ro.build.product)"
if [ "$DEV" != "garnet" ] && [ "$VDEV" != "garnet" ] && [ "$PDEV" != "garnet" ]; then
  abort "! Unsupported device: $DEV (garnet required)"
fi

PATCHER="$MODPATH/bin/arm64/garnet_patcher"
[ -f "$PATCHER" ] || abort "! Missing patcher binary"
chmod 0755 "$PATCHER"
[ -f "$MODPATH/bin/arm64/garnet_gyrolog" ] && chmod 0755 "$MODPATH/bin/arm64/garnet_gyrolog"

# Detect upgrade from legacy overlay/bind-mount versions before clearing staging.
LEGACY_OVERLAY=0
if [ -d /data/adb/modules/garnet_oos16_uw_fix/system/vendor ]; then
  LEGACY_OVERLAY=1
fi
if grep -qs '/vendor/lib64/hw/camera.qcom.so' /proc/mounts 2>/dev/null; then
  LEGACY_OVERLAY=1
fi

# Standard metamodule layout: patched vendor files live in $MODPATH/system/vendor/ and
# are mounted at boot by the root manager / metamodule (OverlayFS, MagicMount or VFS).
rm -rf "$MODPATH/system" "$MODPATH/vendor" "$MODPATH/patched_vendor" "$MODPATH/system.prop" "$MODPATH/apk" 2>/dev/null || true
rm -f "$MODPATH/.defer_vendor" "$MODPATH/.defer_apk" 2>/dev/null || true
mkdir -p "$MODPATH/apk"

# Stage the torch tile as a system app so PackageManager scans it at boot
# instead of relying on runtime pm install (blocked by HyperOS user restriction).
mkdir -p "$MODPATH/system/app/GarnetTorchTile"
cp -f "$MODPATH/app/GarnetTorchTile.apk" "$MODPATH/system/app/GarnetTorchTile/GarnetTorchTile.apk"

LOG="$MODPATH/patch.log"
: > "$LOG"
echo "=== Garnet Cam Tweaks v3.1.2 install ($(date 2>/dev/null || true)) ===" >> "$LOG"
echo "ROM: $(getprop ro.build.fingerprint)" >> "$LOG"

file_stamp() {
  stat -c '%s:%Y' "$1" 2>/dev/null || ls -l "$1" 2>/dev/null
}
PATCHER_STAMP="$(file_stamp "$PATCHER")"

get_ctx() {
  ls -Z "$1" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^u:object_r:/) {print $i; exit}}'
}

if [ "$LEGACY_OVERLAY" = "1" ]; then
  : > "$MODPATH/.defer_vendor"
  ui_print "- Upgrading from previous version: vendor files will be staged after reboot"
  echo "[DEFER] Legacy overlay/bind-mount active; service.sh will stage system/vendor from clean stock" >> "$LOG"
else
  mkdir -p "$MODPATH/system/vendor/etc/camera"
  mkdir -p "$MODPATH/system/vendor/lib64/hw"
  mkdir -p "$MODPATH/system/vendor/lib64/camera"
  ui_print "- Patching camera HAL into standard metamodule layout..."

  for CAMX_REL in etc/camera/camxoverridesettingsOfUltra.txt etc/camera/camxoverridesettings.txt; do
    CAMX_SRC="/vendor/$CAMX_REL"
    [ -f "$CAMX_SRC" ] || continue
    CAMX_DST="$MODPATH/system/vendor/$CAMX_REL"
    if "$PATCHER" patch-camx "$CAMX_SRC" "$CAMX_DST" >> "$LOG" 2>&1; then
      CTX="$(get_ctx "$CAMX_SRC")"
      [ -n "$CTX" ] && chcon "$CTX" "$CAMX_DST" 2>/dev/null || true
      ui_print "  [OK] $(basename "$CAMX_SRC")"
    else
      rm -f "$CAMX_DST"
      ui_print "  [SKIP] $(basename "$CAMX_SRC") (kept stock)"
    fi
  done

  patch_vendor_file() {
    local MODE="$1" KIND="$2" SRC="$3" DST="$4" RC=0 CTX
    [ -f "$SRC" ] || return 0
    if [ "$MODE" = "tuned" ]; then
      "$PATCHER" patch-tuned "$KIND" "$SRC" "$DST" >> "$LOG" 2>&1
    elif [ "$MODE" = "sensormod" ]; then
      "$PATCHER" patch-sensormod "$KIND" "$SRC" "$DST" >> "$LOG" 2>&1
    elif [ "$MODE" = "mprof" ]; then
      "$PATCHER" patch-media-profiles "$SRC" "$DST" >> "$LOG" 2>&1
    else
      "$PATCHER" patch-hal "$KIND" "$SRC" "$DST" >> "$LOG" 2>&1
    fi
    RC=$?
    if [ "$RC" -eq 0 ] && [ -f "$DST" ]; then
      CTX="$(get_ctx "$SRC")"
      [ -n "$CTX" ] && chcon "$CTX" "$DST" 2>/dev/null || true
      ui_print "  [OK] $KIND"
    else
      rm -f "$DST"
      ui_print "  [SKIP] $KIND (kept stock; see patch.log)"
    fi
  }

  patch_vendor_file hal       camera_qcom      /vendor/lib64/hw/camera.qcom.so                                        "$MODPATH/system/vendor/lib64/hw/camera.qcom.so"
  patch_vendor_file hal       chi_override     /vendor/lib64/hw/com.qti.chi.override.so                               "$MODPATH/system/vendor/lib64/hw/com.qti.chi.override.so"
  patch_vendor_file hal       mcreprocrt       /vendor/lib64/com.qti.feature2.mcreprocrt.so                           "$MODPATH/system/vendor/lib64/com.qti.feature2.mcreprocrt.so"
  patch_vendor_file hal       feature2_generic /vendor/lib64/com.qti.feature2.generic.so                              "$MODPATH/system/vendor/lib64/com.qti.feature2.generic.so"
  patch_vendor_file hal       ov64b_drv        /vendor/lib64/camera/com.qti.sensor.garnet_aac_ov64b40_wide_i.so       "$MODPATH/system/vendor/lib64/camera/com.qti.sensor.garnet_aac_ov64b40_wide_i.so"
  patch_vendor_file hal       imx355_drv       /vendor/lib64/camera/com.qti.sensor.garnet_ofilm_imx355_ultra_ii.so    "$MODPATH/system/vendor/lib64/camera/com.qti.sensor.garnet_ofilm_imx355_ultra_ii.so"
  patch_vendor_file hal       imx355_drv       /vendor/lib64/camera/com.qti.sensor.garnet_sunny_imx355_ultra_i.so     "$MODPATH/system/vendor/lib64/camera/com.qti.sensor.garnet_sunny_imx355_ultra_i.so"
  patch_vendor_file sensormod ov64b            /vendor/lib64/camera/com.qti.sensormodule.garnet_aac_ov64b40_wide_i.bin "$MODPATH/system/vendor/lib64/camera/com.qti.sensormodule.garnet_aac_ov64b40_wide_i.bin"
  patch_vendor_file sensormod imx355           /vendor/lib64/camera/com.qti.sensormodule.garnet_ofilm_imx355_ultra_ii.bin "$MODPATH/system/vendor/lib64/camera/com.qti.sensormodule.garnet_ofilm_imx355_ultra_ii.bin"
  patch_vendor_file sensormod imx355           /vendor/lib64/camera/com.qti.sensormodule.garnet_sunny_imx355_ultra_i.bin "$MODPATH/system/vendor/lib64/camera/com.qti.sensormodule.garnet_sunny_imx355_ultra_i.bin"
  patch_vendor_file tuned     wide             /vendor/lib64/camera/com.qti.tuned.garnet_aac_ov64b40_wide_i.bin       "$MODPATH/system/vendor/lib64/camera/com.qti.tuned.garnet_aac_ov64b40_wide_i.bin"
  patch_vendor_file tuned     ultra            /vendor/lib64/camera/com.qti.tuned.garnet_ofilm_imx355_ultra_global_ii.bin "$MODPATH/system/vendor/lib64/camera/com.qti.tuned.garnet_ofilm_imx355_ultra_global_ii.bin"
  patch_vendor_file mprof     media_profiles   /vendor/etc/media_profiles_parrot_v0.xml                                "$MODPATH/system/vendor/etc/media_profiles_parrot_v0.xml"
  patch_vendor_file mprof     media_profiles   /vendor/etc/media_profiles_V1_0.xml                                     "$MODPATH/system/vendor/etc/media_profiles_V1_0.xml"
fi

APK_PATCH_CMD="patch-apk"
if [ ! -d /my_product ] && [ ! -d /mi_ext ] && [ ! -f /system_ext/lib64/libcsextimpl.so ] && \
   [ ! -d /system_ext/priv-app/MiuiSystemUI ] && [ ! -d /product/priv-app/MiuiSystemUI ] && \
   [ ! -d /system/priv-app/MiuiSystemUI ]; then
  APK_PATCH_CMD="patch-apk-aosp"
fi

apk_stage_path() {
  case "$1" in
    /system/*)     printf '%s/system/%s\n' "$MODPATH" "${1#/system/}" ;;
    /vendor/*)     printf '%s/system/vendor/%s\n' "$MODPATH" "${1#/vendor/}" ;;
    /product/*)    printf '%s/system/product/%s\n' "$MODPATH" "${1#/product/}" ;;
    /system_ext/*) printf '%s/system/system_ext/%s\n' "$MODPATH" "${1#/system_ext/}" ;;
    /odm/*)        printf '%s/system/odm/%s\n' "$MODPATH" "${1#/odm/}" ;;
    /data/*)       printf '%s/apk/camera_patched.apk\n' "$MODPATH" ;;
  esac
}

CAM_APK="$(pm path com.android.camera 2>/dev/null | head -n 1 | sed 's/^package://')"
DEFER_APK=0
if [ -n "$CAM_APK" ] && [ -f "$CAM_APK" ]; then
  if grep -qs " $CAM_APK " /proc/mounts 2>/dev/null; then
    DEFER_APK=1
    ui_print "- Camera APK currently bind-mounted: will stage after reboot"
    echo "[DEFER] Camera APK currently bind-mounted; service.sh will patch after reboot" >> "$LOG"
  else
    ui_print "- Checking MIUI/Leica Camera APK ($APK_PATCH_CMD)..."
    APK_STAGE="$(apk_stage_path "$CAM_APK")"
    if [ -n "$APK_STAGE" ]; then
      mkdir -p "$(dirname "$APK_STAGE")" 2>/dev/null || true
      if "$PATCHER" "$APK_PATCH_CMD" "$CAM_APK" "${APK_STAGE}.tmp" >> "$LOG" 2>&1 && [ -f "${APK_STAGE}.tmp" ]; then
        mv -f "${APK_STAGE}.tmp" "$APK_STAGE"
        CTX="$(get_ctx "$CAM_APK")"
        if [ -n "$CTX" ]; then
          chcon "$CTX" "$APK_STAGE" 2>/dev/null || true
        else
          case "$CAM_APK" in
            /data/*) chcon u:object_r:apk_data_file:s0 "$APK_STAGE" 2>/dev/null || true ;;
            *)       chcon u:object_r:system_file:s0   "$APK_STAGE" 2>/dev/null || true ;;
          esac
        fi
        case "$CAM_APK" in
          /data/*) printf '%s:%s:%s\n' "$(file_stamp "$CAM_APK")" "$APK_PATCH_CMD" "$PATCHER_STAMP" > "$MODPATH/apk/.src_stamp" ;;
        esac
        ui_print "  [OK] MIUI/Leica Camera APK patched"
      else
        rm -f "${APK_STAGE}.tmp" "$APK_STAGE" "$MODPATH/apk/.src_stamp"
        ui_print "  [SKIP] Camera APK not matched (HAL-only mode; kept stock APK)"
      fi
    else
      ui_print "  [SKIP] Camera APK path not supported (kept stock APK)"
    fi
  fi
else
  ui_print "- MIUI/Leica Camera not found (HAL-only mode)"
fi

if [ "$DEFER_APK" = "1" ]; then
  case "$CAM_APK" in
    /data/*) ;; # service.sh injects via Hybrid Mount VFS or APK-only bind fallback after reboot
    *) : > "$MODPATH/.defer_apk" ;;
  esac
fi

ui_print "- Setting permissions..."
set_perm_recursive "$MODPATH" 0 0 0755 0644
if [ -d "$MODPATH/system/app/GarnetTorchTile" ]; then
  set_perm_recursive "$MODPATH/system/app/GarnetTorchTile" 0 0 0755 0644 u:object_r:system_file:s0
fi
set_perm "$MODPATH/bin/arm64/garnet_patcher" 0 0 0755
[ -f "$MODPATH/bin/arm64/garnet_gyrolog" ] && set_perm "$MODPATH/bin/arm64/garnet_gyrolog" 0 0 0755
[ -f "$MODPATH/bin/arm64/garnet_torchd" ] && set_perm "$MODPATH/bin/arm64/garnet_torchd" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
if [ -d "$MODPATH/system/vendor/etc" ]; then
  set_perm_recursive "$MODPATH/system/vendor/etc" 0 0 0755 0644 u:object_r:vendor_configs_file:s0
fi
if [ -d "$MODPATH/system/vendor/lib64" ]; then
  set_perm_recursive "$MODPATH/system/vendor/lib64" 0 0 0755 0644 u:object_r:vendor_file:s0
fi

ui_print "- Done! Files staged in standard metamodule layout."
ui_print "- Reboot to apply."
