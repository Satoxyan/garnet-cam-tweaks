#!/system/bin/sh
MODDIR=${0%/*}
PATCHER="$MODDIR/bin/arm64/garnet_patcher"
LOG="$MODDIR/patch.log"

export PATH="/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:/product/bin:/system/bin:/vendor/bin:$PATH"

# Wait for full Android boot before touching any camera props, HAL files, or APK.
while [ "$(getprop sys.boot_completed)" != "1" ]; do
  sleep 2
done
sleep 3

echo "=== Garnet Cam Tweaks v3.1.2 post-boot ($(date 2>/dev/null || true)) ===" >> "$LOG"
chmod 0755 "$PATCHER" 2>/dev/null || true

RESETPROP="$(command -v resetprop 2>/dev/null || true)"
if [ -z "$RESETPROP" ] && [ -x /data/adb/magisk/magisk ]; then
  RESETPROP="/data/adb/magisk/magisk resetprop"
fi

file_stamp() {
  stat -c '%s:%Y' "$1" 2>/dev/null || ls -l "$1" 2>/dev/null
}
PATCHER_STAMP="$(file_stamp "$PATCHER")"

get_ctx() {
  ls -Z "$1" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i ~ /^u:object_r:/) {print $i; exit}}'
}

is_mounted() {
  grep -qs " $1 " /proc/mounts 2>/dev/null
}

NEED_RESTART=0
REBOOT_REQUIRED=0

HM=""
for p in /data/adb/modules/hybrid_mount/hybrid-mount /data/adb/modules/hybrid-mount/hybrid-mount; do
  if [ -x "$p" ]; then
    HM="$p"
    break
  fi
done

# Deferred files are staged after the metamodule scan already ran; activate them now
# via Hybrid Mount VFS (or a transient bind-mount fallback) so no second reboot is needed.
activate_staged_path() {
  local VIRTUAL="$1" REAL="$2"
  [ -f "$REAL" ] || return 1
  if [ -n "$HM" ] && "$HM" vfs rule add "$VIRTUAL" "$REAL" >> "$LOG" 2>&1; then
    echo "[VFS] $VIRTUAL -> $REAL" >> "$LOG"
    return 0
  fi
  if is_mounted "$VIRTUAL"; then
    echo "[MOUNT] $VIRTUAL already active" >> "$LOG"
    return 0
  fi
  if mount -o bind "$REAL" "$VIRTUAL" 2>/dev/null; then
    echo "[MOUNT] $VIRTUAL (upgrade fallback)" >> "$LOG"
    return 0
  fi
  echo "[ERR] failed to activate $VIRTUAL" >> "$LOG"
  return 1
}

# 1. Dynamic camera privapp & aux props (preserve ROM entries, enforce <= 91 chars PROP_VALUE_MAX)
ensure_cam_prop() {
  local PROP="$1" FALLBACK="$2" CUR NEW
  CUR="$(getprop "$PROP" 2>/dev/null)"
  case ",$CUR," in
    *,com.android.camera,*) return 0 ;;
  esac
  if [ -z "$CUR" ]; then
    NEW="$FALLBACK"
  else
    NEW="${CUR},com.android.camera"
    if [ "${#NEW}" -gt 91 ]; then
      NEW="$FALLBACK"
    fi
  fi
  if [ -n "$RESETPROP" ]; then
    $RESETPROP -n "$PROP" "$NEW" 2>/dev/null || $RESETPROP "$PROP" "$NEW" 2>/dev/null || setprop "$PROP" "$NEW" 2>/dev/null || true
  else
    setprop "$PROP" "$NEW" 2>/dev/null || true
  fi
  echo "[PROP] $PROP=$NEW" >> "$LOG"
  NEED_RESTART=1
}

if [ -d /my_product ] || [ -n "$(getprop ro.oplus.version.my_product 2>/dev/null)" ]; then
  PRIV_FALLBACK="com.android.camera,com.oplus.camera,com.oplus.engineercamera"
  AUX_FALLBACK="android,com.android.camera,com.oplus.camera,com.oplus.engineercamera"
else
  PRIV_FALLBACK="com.android.camera"
  AUX_FALLBACK="android,com.android.camera"
fi

ensure_cam_prop persist.vendor.camera.privapp.list "$PRIV_FALLBACK"
ensure_cam_prop persist.camera.privapp.list        "$PRIV_FALLBACK"
ensure_cam_prop vendor.camera.aux.packagelist      "$AUX_FALLBACK"

# 2. Legacy upgrade: stage vendor files from clean stock into standard metamodule tree.
if [ -f "$MODDIR/.defer_vendor" ]; then
  echo "[DEFER] Staging vendor files from clean stock into system/vendor" >> "$LOG"
  mkdir -p "$MODDIR/system/vendor/etc/camera" "$MODDIR/system/vendor/lib64/hw" "$MODDIR/system/vendor/lib64/camera" 2>/dev/null || true

  stage_vendor_file() {
    local MODE="$1" KIND="$2" REL="$3"
    local SRC="/vendor/$REL"
    local DST="$MODDIR/system/vendor/$REL"
    local TMP="${DST}.tmp" CTX RC
    [ -f "$SRC" ] || return 0
    if [ "$MODE" = "camx" ]; then
      "$PATCHER" patch-camx "$SRC" "$TMP" >> "$LOG" 2>&1
    elif [ "$MODE" = "tuned" ]; then
      "$PATCHER" patch-tuned "$KIND" "$SRC" "$TMP" >> "$LOG" 2>&1
    elif [ "$MODE" = "sensormod" ]; then
      "$PATCHER" patch-sensormod "$KIND" "$SRC" "$TMP" >> "$LOG" 2>&1
    elif [ "$MODE" = "mprof" ]; then
      "$PATCHER" patch-media-profiles "$SRC" "$TMP" >> "$LOG" 2>&1
    else
      "$PATCHER" patch-hal "$KIND" "$SRC" "$TMP" >> "$LOG" 2>&1
    fi
    RC=$?
    if [ "$RC" -eq 0 ] && [ -f "$TMP" ]; then
      mv -f "$TMP" "$DST"
      chmod 0644 "$DST" 2>/dev/null || true
      chown 0:0 "$DST" 2>/dev/null || true
      CTX="$(get_ctx "$SRC")"
      [ -n "$CTX" ] && chcon "$CTX" "$DST" 2>/dev/null || true
      echo "[STAGE] $DST (ctx=${CTX:-default})" >> "$LOG"
      if activate_staged_path "/vendor/$REL" "$DST"; then
        NEED_RESTART=1
      else
        REBOOT_REQUIRED=1
      fi
    else
      rm -f "$TMP" "$DST"
    fi
  }

  stage_vendor_file camx camx            etc/camera/camxoverridesettingsOfUltra.txt
  stage_vendor_file camx camx            etc/camera/camxoverridesettings.txt
  stage_vendor_file hal camera_qcom      lib64/hw/camera.qcom.so
  stage_vendor_file hal chi_override     lib64/hw/com.qti.chi.override.so
  stage_vendor_file hal mcreprocrt       lib64/com.qti.feature2.mcreprocrt.so
  stage_vendor_file hal feature2_generic lib64/com.qti.feature2.generic.so
  stage_vendor_file hal ov64b_drv        lib64/camera/com.qti.sensor.garnet_aac_ov64b40_wide_i.so
  stage_vendor_file hal imx355_drv       lib64/camera/com.qti.sensor.garnet_ofilm_imx355_ultra_ii.so
  stage_vendor_file hal imx355_drv       lib64/camera/com.qti.sensor.garnet_sunny_imx355_ultra_i.so
  stage_vendor_file sensormod ov64b      lib64/camera/com.qti.sensormodule.garnet_aac_ov64b40_wide_i.bin
  stage_vendor_file sensormod imx355     lib64/camera/com.qti.sensormodule.garnet_ofilm_imx355_ultra_ii.bin
  stage_vendor_file sensormod imx355     lib64/camera/com.qti.sensormodule.garnet_sunny_imx355_ultra_i.bin
  stage_vendor_file tuned wide           lib64/camera/com.qti.tuned.garnet_aac_ov64b40_wide_i.bin
  stage_vendor_file tuned ultra          lib64/camera/com.qti.tuned.garnet_ofilm_imx355_ultra_global_ii.bin
  stage_vendor_file mprof mprof          etc/media_profiles_parrot_v0.xml
  stage_vendor_file mprof mprof          etc/media_profiles_V1_0.xml

  for d in "$MODDIR/system/vendor/etc" "$MODDIR/system/vendor/etc/camera"; do
    [ -d "$d" ] && chcon u:object_r:vendor_configs_file:s0 "$d" 2>/dev/null || true
  done
  for d in "$MODDIR/system/vendor/lib64" "$MODDIR/system/vendor/lib64/hw" "$MODDIR/system/vendor/lib64/camera"; do
    [ -d "$d" ] && chcon u:object_r:vendor_file:s0 "$d" 2>/dev/null || true
  done

  rm -f "$MODDIR/.defer_vendor"
fi

if [ "$NEED_RESTART" = "1" ]; then
  echo "[RESTART] Restarting camera provider & cameraserver..." >> "$LOG"
  killall -9 \
    vendor.qti.camera.provider@2.7-service_64 \
    vendor.qti.camera.provider-service_64 \
    android.hardware.camera.provider@2.4-service_64 \
    cameraserver 2>/dev/null || true
  sleep 4
fi

# 3. Camera APK: standard system partition tree, Hybrid Mount VFS for /data/app, or APK-only bind fallback.
TRIES=0
while ! pm path android >/dev/null 2>&1 && [ "$TRIES" -lt 10 ]; do
  sleep 1
  TRIES=$((TRIES + 1))
done

APK_PATCH_CMD="patch-apk"
if [ ! -d /my_product ] && [ ! -d /mi_ext ] && [ ! -f /system_ext/lib64/libcsextimpl.so ] && \
   [ ! -d /system_ext/priv-app/MiuiSystemUI ] && [ ! -d /product/priv-app/MiuiSystemUI ] && \
   [ ! -d /system/priv-app/MiuiSystemUI ]; then
  APK_PATCH_CMD="patch-apk-aosp"
fi

CAM_APK="$(pm path com.android.camera 2>/dev/null | head -n 1 | sed 's/^package://')"

apk_stage_path() {
  case "$1" in
    /system/*)     printf '%s/system/%s\n' "$MODDIR" "${1#/system/}" ;;
    /vendor/*)     printf '%s/system/vendor/%s\n' "$MODDIR" "${1#/vendor/}" ;;
    /product/*)    printf '%s/system/product/%s\n' "$MODDIR" "${1#/product/}" ;;
    /system_ext/*) printf '%s/system/system_ext/%s\n' "$MODDIR" "${1#/system_ext/}" ;;
    /odm/*)        printf '%s/system/odm/%s\n' "$MODDIR" "${1#/odm/}" ;;
  esac
}

stage_apk_file() {
  local SRC="$1" DST="$2" TMP="${2}.tmp" CTX
  mkdir -p "$(dirname "$DST")" 2>/dev/null || true
  if "$PATCHER" "$APK_PATCH_CMD" "$SRC" "$TMP" >> "$LOG" 2>&1 && [ -f "$TMP" ]; then
    mv -f "$TMP" "$DST"
    chmod 0644 "$DST" 2>/dev/null || true
    chown 0:0 "$DST" 2>/dev/null || true
    CTX="$(get_ctx "$SRC")"
    if [ -n "$CTX" ]; then
      chcon "$CTX" "$DST" 2>/dev/null || true
    else
      case "$SRC" in
        /data/*) chcon u:object_r:apk_data_file:s0 "$DST" 2>/dev/null || true ;;
        *)       chcon u:object_r:system_file:s0   "$DST" 2>/dev/null || true ;;
      esac
    fi
    return 0
  fi
  rm -f "$TMP" "$DST"
  return 1
}

if [ -f "$MODDIR/.defer_apk" ] && [ -n "$CAM_APK" ] && [ -f "$CAM_APK" ]; then
  APK_STAGE="$(apk_stage_path "$CAM_APK")"
  if [ -n "$APK_STAGE" ] && stage_apk_file "$CAM_APK" "$APK_STAGE"; then
    echo "[STAGE] $APK_STAGE" >> "$LOG"
    if activate_staged_path "$CAM_APK" "$APK_STAGE"; then
      CAM_DIR="$(dirname "$CAM_APK")"
      if [ -n "$HM" ] && [ -d "$CAM_DIR/oat/arm64" ]; then
        "$HM" vfs rule add --opaque "$CAM_DIR/oat/arm64" >> "$LOG" 2>&1 || true
      fi
      rm -f /data/dalvik-cache/arm64/*MiuiCamera* /data/dalvik-cache/arm64/*com.android.camera* 2>/dev/null || true
      rm -rf /data/misc/profiles/cur/0/com.android.camera /data/misc/profiles/ref/com.android.camera 2>/dev/null || true
      am force-stop com.android.camera 2>/dev/null || true
    else
      REBOOT_REQUIRED=1
    fi
  fi
  rm -f "$MODDIR/.defer_apk"
fi

case "$CAM_APK" in
  /data/*)
    if [ -f "$CAM_APK" ]; then
      CAM_DIR="$(dirname "$CAM_APK")"
      mkdir -p "$MODDIR/apk"
      CUR_STAMP="$(file_stamp "$CAM_APK"):$APK_PATCH_CMD:$PATCHER_STAMP"
      OLD_STAMP="$(cat "$MODDIR/apk/.src_stamp" 2>/dev/null || true)"

      if [ ! -f "$MODDIR/apk/camera_patched.apk" ] || [ "$CUR_STAMP" != "$OLD_STAMP" ]; then
        if stage_apk_file "$CAM_APK" "$MODDIR/apk/camera_patched.apk"; then
          printf '%s\n' "$CUR_STAMP" > "$MODDIR/apk/.src_stamp"
        else
          rm -f "$MODDIR/apk/.src_stamp"
        fi
      fi

      if [ -f "$MODDIR/apk/camera_patched.apk" ]; then
        APK_CTX="$(get_ctx "$CAM_APK")"
        if [ -n "$APK_CTX" ]; then
          chcon "$APK_CTX" "$MODDIR/apk/camera_patched.apk" 2>/dev/null || true
        else
          chcon u:object_r:apk_data_file:s0 "$MODDIR/apk/camera_patched.apk" 2>/dev/null || true
        fi
        VFS_OK=0
        if [ -n "$HM" ]; then
          if "$HM" vfs rule add "$CAM_APK" "$MODDIR/apk/camera_patched.apk" >> "$LOG" 2>&1; then
            VFS_OK=1
            echo "[VFS] $CAM_APK" >> "$LOG"
            if [ -d "$CAM_DIR/oat/arm64" ]; then
              if "$HM" vfs rule add --opaque "$CAM_DIR/oat/arm64" >> "$LOG" 2>&1; then
                echo "[VFS] opaque $CAM_DIR/oat/arm64" >> "$LOG"
              else
                echo "[ERR] VFS opaque failed for $CAM_DIR/oat/arm64" >> "$LOG"
              fi
            fi
          else
            echo "[ERR] Hybrid Mount VFS rule add failed for $CAM_APK" >> "$LOG"
          fi
        fi

        if [ "$VFS_OK" != "1" ]; then
          echo "[FALLBACK] Hybrid Mount VFS unavailable; using post-boot APK/OAT bind fallback" >> "$LOG"
          mkdir -p "$MODDIR/apk/empty_oat"
          chmod 0755 "$MODDIR/apk/empty_oat"
          if [ -d "$CAM_DIR/oat/arm64" ]; then
            OAT_CTX="$(get_ctx "$CAM_DIR/oat/arm64")"
            [ -n "$OAT_CTX" ] && chcon -R "$OAT_CTX" "$MODDIR/apk/empty_oat" 2>/dev/null || true
            umount -l "$CAM_DIR/oat/arm64" 2>/dev/null || true
            mount -o bind "$MODDIR/apk/empty_oat" "$CAM_DIR/oat/arm64" 2>/dev/null || true
          fi
          if is_mounted "$CAM_APK"; then
            echo "[MOUNT] $CAM_APK already mounted" >> "$LOG"
          elif mount -o bind "$MODDIR/apk/camera_patched.apk" "$CAM_APK" 2>/dev/null; then
            echo "[MOUNT] $CAM_APK (fallback non-VFS)" >> "$LOG"
          else
            echo "[ERR] bind-mount failed for $CAM_APK" >> "$LOG"
          fi
        fi

        rm -f /data/dalvik-cache/arm64/*MiuiCamera* /data/dalvik-cache/arm64/*com.android.camera* 2>/dev/null || true
        rm -rf /data/misc/profiles/cur/0/com.android.camera /data/misc/profiles/ref/com.android.camera 2>/dev/null || true
        am force-stop com.android.camera 2>/dev/null || true
      fi
    fi
    ;;
esac

# 4. Launch Hardware Gyroflow 200Hz Sidecar Logger (0% CPU idle via inotify)
GYROLOG="$MODDIR/bin/arm64/garnet_gyrolog"
if [ -x "$GYROLOG" ] || [ -f "$GYROLOG" ]; then
  chmod 0755 "$GYROLOG" 2>/dev/null || true
  "$GYROLOG" >/dev/null 2>&1 &
  echo "[GYROLOG] started pid=$!" >> "$LOG"
fi

# 5. Launch Dual-LED Torch Root Daemon (0% CPU idle, 127.0.0.1:27419)
TORCHD="$MODDIR/bin/arm64/garnet_torchd"
if [ -x "$TORCHD" ] || [ -f "$TORCHD" ]; then
  chmod 0755 "$TORCHD" 2>/dev/null || true
  "$TORCHD" >/dev/null 2>&1 &
  echo "[TORCHD] started pid=$!" >> "$LOG"
fi

# 5b. Add the system-mounted Garnet Torch tile once after module upgrade
TORCH_APK="$MODDIR/app/GarnetTorchTile.apk"
TORCH_TILE="com.garnet.torchtile/.TorchTileService"
if [ -f "$TORCH_APK" ]; then
  TORCH_STAMP="$(file_stamp "$TORCH_APK")"
  OLD_TORCH_STAMP="$(cat "$MODDIR/app/.tile_stamp" 2>/dev/null || true)"
  if [ "$TORCH_STAMP" != "$OLD_TORCH_STAMP" ]; then
    QS_TILES="$(settings get secure sysui_qs_tiles 2>/dev/null || true)"
    case "$QS_TILES" in
      *com.garnet.torchtile*)
        printf '%s\n' "$TORCH_STAMP" > "$MODDIR/app/.tile_stamp"
        echo "[TORCH_TILE] already present" >> "$LOG"
        ;;
      *)
        if pm path com.garnet.torchtile >/dev/null 2>&1 && \
           cmd statusbar add-tile "$TORCH_TILE" >> "$LOG" 2>&1; then
          printf '%s\n' "$TORCH_STAMP" > "$MODDIR/app/.tile_stamp"
          echo "[TORCH_TILE] added $TORCH_TILE" >> "$LOG"
        else
          echo "[ERR] failed to add $TORCH_TILE" >> "$LOG"
        fi
        ;;
    esac
  fi
fi

if [ "$REBOOT_REQUIRED" = "1" ]; then
  echo "[REBOOT] Patched files staged in standard module layout; reboot required to apply" >> "$LOG"
fi

# Trim patch.log if it grows beyond ~256 lines
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG" 2>/dev/null || echo 0)" -gt 256 ]; then
  tail -n 200 "$LOG" > "${LOG}.tmp" && mv -f "${LOG}.tmp" "$LOG"
fi
