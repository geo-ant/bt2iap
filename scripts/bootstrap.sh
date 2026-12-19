#!/usr/bin/env bash
# =============================================================================
# bt2iap bootstrap.sh
# -----------------------------------------------------------------------------
# Purpose:
#   Setup on a Raspberry Pi Zero W/WH or Zero 2 W for the bt2iap project.
#   Installs apt dependencies, fetches and builds oandrew/ipod-gadget
#   (kernel modules) plus oandrew/ipod (Go client), applies /boot patches,
#   and installs the ipod-gadget systemd unit.
#
# Usage:
#   sudo /opt/bt2iap/scripts/bootstrap.sh
#
# Safe to re-run: vendor checkouts are updated and modules/client rebuilt.
# Services are enabled for the next boot; boot/config changes need a reboot.
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

## === Helpers ===

log() { printf '[%s] %s\n' "$(date +%Y-%m-%dT%H:%M:%S)" "$*" >&2; }

require_root() {
  if [[ $EUID -ne 0 ]]; then
    log "ERROR: must run as root (try: sudo $0)"
    exit 1
  fi
}

# Locate the boot configuration directory.
# Bookworm (current Pi OS) uses /boot/firmware/{config,cmdline}.txt;
# pre-Bookworm uses /boot/{config,cmdline}.txt. Fail loudly if neither
# exists so bootstrap does not silently skip the overlay/cmdline patch.
detect_boot_dir() {
  if [[ -f /boot/firmware/config.txt ]]; then
    printf '/boot/firmware'
  elif [[ -f /boot/config.txt ]]; then
    printf '/boot'
  else
    log "ERROR: cannot locate boot config (neither /boot/firmware/config.txt nor /boot/config.txt exists)"
    exit 1
  fi
}

## === Constants ===

BT2IAP_ROOT="/opt/bt2iap"
VENDOR_DIR="${BT2IAP_ROOT}/vendor"
IPOD_GADGET_DIR="${VENDOR_DIR}/ipod-gadget"
IPOD_CLIENT_DIR="${VENDOR_DIR}/ipod"
IPOD_GADGET_REPO="https://github.com/oandrew/ipod-gadget"
IPOD_CLIENT_REPO="https://github.com/oandrew/ipod"

BOOT_DIR="$(detect_boot_dir)"
BOOT_CONFIG="${BOOT_DIR}/config.txt"
BOOT_CMDLINE="${BOOT_DIR}/cmdline.txt"
BOOT_CONFIG_PATCH="${BT2IAP_ROOT}/boot/config.txt.patch"

SYSTEMD_UNIT_SRC="${BT2IAP_ROOT}/systemd/ipod-gadget.service"
SYSTEMD_UNIT_DST="/etc/systemd/system/ipod-gadget.service"

SENTINEL_BEGIN="# --- begin bt2iap ---"
SENTINEL_END="# --- end bt2iap ---"

REQUIRED_KOS=(
  "${IPOD_GADGET_DIR}/gadget/g_ipod_audio.ko"
  "${IPOD_GADGET_DIR}/gadget/g_ipod_hid.ko"
  "${IPOD_GADGET_DIR}/gadget/g_ipod_gadget.ko"
)

IPOD_CLIENT_BIN="${IPOD_CLIENT_DIR}/ipod"

## === Entry ===

require_root

## === apt dependencies ===

log "apt update"
apt update

log "apt install build deps"
apt install -y \
  build-essential \
  golang \
  bluez \
  bluez-tools \
  bluez-alsa-utils \
  alsa-utils \
  kmod \
  ca-certificates \
  git

## === Headers for the running kernel ===
# Bookworm uses versioned linux-headers packages, not the old
# raspberrypi-kernel-headers bundle. Never redirect build to another kernel.
KERNEL_RELEASE="$(uname -r)"
KERNEL_BUILD="/lib/modules/${KERNEL_RELEASE}/build"
HEADERS_PACKAGE="linux-headers-${KERNEL_RELEASE}"

if apt-cache show "${HEADERS_PACKAGE}" >/dev/null 2>&1; then
  apt install -y "${HEADERS_PACKAGE}"
else
  case "${KERNEL_RELEASE}" in
    *-rpi-v6) KERNEL_FLAVOUR=rpi-v6 ;;
    *-rpi-v7) KERNEL_FLAVOUR=rpi-v7 ;;
    *-rpi-v7l) KERNEL_FLAVOUR=rpi-v7l ;;
    *-rpi-v8) KERNEL_FLAVOUR=rpi-v8 ;;
    *-rpi-2712) KERNEL_FLAVOUR=rpi-2712 ;;
    *) KERNEL_FLAVOUR="" ;;
  esac
  if [[ -n "${KERNEL_FLAVOUR}" ]]; then
    log "Exact headers unavailable; installing the current ${KERNEL_FLAVOUR} image and headers"
    apt install -y "linux-image-${KERNEL_FLAVOUR}" "linux-headers-${KERNEL_FLAVOUR}"
  elif [[ "${KERNEL_RELEASE}" == *+ ]]; then
    # Legacy Raspberry Pi OS (pre-Bookworm).
    apt install -y raspberrypi-kernel-headers
  else
    log "ERROR: no headers package for ${KERNEL_RELEASE}; install matching headers before retrying."
    exit 1
  fi
fi

headers_error() {
  log "ERROR: ${KERNEL_BUILD} is not usable for running kernel ${KERNEL_RELEASE}."
  log "If apt installed a newer kernel and headers, run: sudo reboot"
  log "After reconnecting, run: sudo /opt/bt2iap/scripts/bootstrap.sh"
  log "If this persists, install headers for uname -r; do not symlink another kernel's headers."
  exit 1
}

[[ -d "${KERNEL_BUILD}" && -r "${KERNEL_BUILD}/Makefile" &&
   -r "${KERNEL_BUILD}/include/generated/autoconf.h" &&
   -s "${KERNEL_BUILD}/Module.symvers" ]] || headers_error
# Distro headers may omit the packaging variables used by "make kernelrelease".
# UTS_RELEASE is the compiled release that kbuild embeds in module vermagic.
grep -Fxq "#define UTS_RELEASE \"${KERNEL_RELEASE}\"" \
  "${KERNEL_BUILD}/include/generated/utsrelease.h" || headers_error
log "Headers verified for ${KERNEL_RELEASE}"

## === vendor directory ===

log "ensure ${VENDOR_DIR}"
install -d -m 0755 "${VENDOR_DIR}"

## === ipod-gadget: clone or pull ===

if [[ -d "${IPOD_GADGET_DIR}/.git" ]]; then
  log "ipod-gadget: git pull (existing checkout)"
  git -C "${IPOD_GADGET_DIR}" pull --ff-only
else
  log "ipod-gadget: cloning"
  git clone "${IPOD_GADGET_REPO}" "${IPOD_GADGET_DIR}"
fi

## === ipod-gadget: rebuild for the running kernel, even when .ko files exist ===
# Upstream uses M=$(PWD). A subshell cd (not just make -C) sets PWD for
# both clean and build. Clean prevents stale objects surviving a kernel update.
log "ipod-gadget: building for ${KERNEL_RELEASE}"
(
  cd "${IPOD_GADGET_DIR}/gadget"
  make -j1 KERNEL_PATH="${KERNEL_BUILD}" clean
  make -j1 KERNEL_PATH="${KERNEL_BUILD}"
)
for ko in "${REQUIRED_KOS[@]}"; do
  [[ -s "${ko}" ]] || { log "ERROR: build did not produce ${ko}"; exit 1; }
  vermagic=$(modinfo -F vermagic "${ko}")
  [[ "${vermagic%% *}" == "${KERNEL_RELEASE}" ]] || {
    log "ERROR: ${ko} has wrong kernel vermagic: ${vermagic}"
    exit 1
  }
done

## === ipod (Go client): clone or pull ===

if [[ -d "${IPOD_CLIENT_DIR}/.git" ]]; then
  log "ipod client: git pull (existing checkout)"
  git -C "${IPOD_CLIENT_DIR}" pull --ff-only
else
  log "ipod client: cloning"
  git clone "${IPOD_CLIENT_REPO}" "${IPOD_CLIENT_DIR}"
fi

## === ipod (Go client): build for this Pi ===
# Raspbian armhf supports ARMv6; Go otherwise defaults to ARMv7. A static
# pure-Go build avoids a foreign libc and -p 1 bounds memory on the 512 MB Pi.
log "ipod client: go build"
(
  cd "${IPOD_CLIENT_DIR}"
  case "$(dpkg --print-architecture)" in
    armhf|armel) export GOOS=linux GOARCH=arm GOARM=6 ;;
    arm64) export GOOS=linux GOARCH=arm64 ;;
    *) log "ERROR: expected Raspberry Pi OS armhf or arm64"; exit 1 ;;
  esac
  CGO_ENABLED=0 GOMAXPROCS=1 go build -p 1 -o ./ipod ./cmd/ipod
)

## === /boot/config.txt patch ===

if [[ -f "${BOOT_CONFIG_PATCH}" ]]; then
  if grep -qF "${SENTINEL_BEGIN}" "${BOOT_CONFIG}" 2>/dev/null; then
    log "${BOOT_CONFIG}: bt2iap block already present, skip"
  else
    log "${BOOT_CONFIG}: appending bt2iap block"
    {
      printf '\n%s\n' "${SENTINEL_BEGIN}"
      cat "${BOOT_CONFIG_PATCH}"
      printf '%s\n' "${SENTINEL_END}"
    } >> "${BOOT_CONFIG}"
  fi
else
  log "WARN: ${BOOT_CONFIG_PATCH} not found, skipping config.txt patch"
fi

## === /boot/cmdline.txt patch ===

if [[ -f "${BOOT_CMDLINE}" ]]; then
  if grep -qE '(^|[[:space:]])modules-load=([^[:space:]]*,)?dwc2' "${BOOT_CMDLINE}"; then
    log "${BOOT_CMDLINE}: modules-load=dwc2 already present, skip"
  else
    log "${BOOT_CMDLINE}: inserting modules-load=dwc2 after rootwait"
    # Preserve original as backup; insert once after the first 'rootwait '.
    cp -a "${BOOT_CMDLINE}" "${BOOT_CMDLINE}.bt2iap.bak"
    sed -i 's/\brootwait\b/rootwait modules-load=dwc2/' "${BOOT_CMDLINE}"
    # Verify the patch landed — e.g. if the file has no 'rootwait' token the
    # sed above is a silent no-op and the module would never load at boot.
    if ! grep -q 'modules-load=dwc2' "${BOOT_CMDLINE}"; then
      log "ERROR: cmdline.txt patch did not apply — manual intervention required"
      exit 1
    fi
  fi
else
  log "WARN: ${BOOT_CMDLINE} not found, skipping cmdline.txt patch"
fi

## === systemd unit (T1 gadget loader) ===

if [[ -f "${SYSTEMD_UNIT_SRC}" ]]; then
  log "installing ${SYSTEMD_UNIT_DST}"
  install -m 0644 "${SYSTEMD_UNIT_SRC}" "${SYSTEMD_UNIT_DST}"
else
  log "WARN: ${SYSTEMD_UNIT_SRC} not found, skipping systemd install"
fi

## === /etc/default/bt2iap (optional PRODUCT_ID persistence) ===
# Only install the example if a live config is not already in place; we must
# not overwrite operator-tuned /etc/default/bt2iap on re-runs.

BT2IAP_DEFAULTS_SRC="${BT2IAP_ROOT}/etc/default/bt2iap.example"
BT2IAP_DEFAULTS_DST="/etc/default/bt2iap"
if [[ -f "${BT2IAP_DEFAULTS_SRC}" ]]; then
  if [[ -f "${BT2IAP_DEFAULTS_DST}" ]]; then
    log "${BT2IAP_DEFAULTS_DST}: already present, skip (preserves operator PRODUCT_ID)"
  else
    log "installing ${BT2IAP_DEFAULTS_DST}"
    install -D -m 0644 "${BT2IAP_DEFAULTS_SRC}" "${BT2IAP_DEFAULTS_DST}"
  fi
else
  log "WARN: ${BT2IAP_DEFAULTS_SRC} not found, skipping /etc/default/bt2iap"
fi

## === modules-load.d (boot-time kernel module hint) ===
# snd-aloop must be available before audio-bridge.service runs; libcomposite
# must be present before the ipod-gadget modules insmod. Listing both here
# avoids a race between service-manager startup and module availability.

MODULES_LOAD_SRC="${BT2IAP_ROOT}/modules-load.d/bt2iap.conf"
MODULES_LOAD_DST="/etc/modules-load.d/bt2iap.conf"
if [[ -f "${MODULES_LOAD_SRC}" ]]; then
  log "installing ${MODULES_LOAD_DST}"
  install -D -m 0644 "${MODULES_LOAD_SRC}" "${MODULES_LOAD_DST}"
else
  log "WARN: ${MODULES_LOAD_SRC} not found, skipping modules-load.d"
fi

## === T2 artifacts install ===
# Idempotent: all operations are install(1) with mode bits, sentinel-guarded
# appends, and short-circuits when files already exist. Missing source files
# emit WARN and skip — bootstrap.sh never aborts the whole run for a missing
# T2 file because T1 on its own is still useful as a standalone gadget boot.

## --- BlueZ main.conf patch (sentinel-guarded append) ---
BLUEZ_CONF="/etc/bluetooth/main.conf"
BLUEZ_BLOCK_SRC="${BT2IAP_ROOT}/bluetooth/main.conf.patch.block"
if [[ -f "${BLUEZ_BLOCK_SRC}" ]]; then
  if [[ -f "${BLUEZ_CONF}" ]]; then
    if grep -qF "${SENTINEL_BEGIN}" "${BLUEZ_CONF}" 2>/dev/null; then
      log "${BLUEZ_CONF}: bt2iap block already present, skip"
    else
      log "${BLUEZ_CONF}: appending bt2iap block"
      cat "${BLUEZ_BLOCK_SRC}" >> "${BLUEZ_CONF}"
    fi
  else
    log "WARN: ${BLUEZ_CONF} not found (bluez not installed?), skipping"
  fi
else
  log "WARN: ${BLUEZ_BLOCK_SRC} not found, skipping BlueZ patch"
fi

## --- BlueALSA drop-in override ---
BLUEALSA_OVERRIDE_SRC="${BT2IAP_ROOT}/systemd/bluealsa.service.d/override.conf"
BLUEALSA_OVERRIDE_DST="/etc/systemd/system/bluealsa.service.d/override.conf"
if [[ -f "${BLUEALSA_OVERRIDE_SRC}" ]]; then
  log "installing ${BLUEALSA_OVERRIDE_DST}"
  install -D -m 0644 "${BLUEALSA_OVERRIDE_SRC}" "${BLUEALSA_OVERRIDE_DST}"
else
  log "WARN: ${BLUEALSA_OVERRIDE_SRC} not found, skipping bluealsa override"
fi

## --- ALSA routing config ---
ASOUND_SRC="${BT2IAP_ROOT}/alsa/asound.conf"
ASOUND_DST="/etc/asound.conf"
if [[ -f "${ASOUND_SRC}" ]]; then
  log "installing ${ASOUND_DST}"
  install -D -m 0644 "${ASOUND_SRC}" "${ASOUND_DST}"
else
  log "WARN: ${ASOUND_SRC} not found, skipping asound.conf"
fi

## --- T2 scripts into /opt/bt2iap/scripts (installed here for consistency) ---
for script_name in audio-bridge.sh verify-audio.sh collect-diagnostics.sh; do
  src="${BT2IAP_ROOT}/scripts/${script_name}"
  dst="${BT2IAP_ROOT}/scripts/${script_name}"
  if [[ -f "${src}" ]]; then
    if [[ "${src}" != "${dst}" ]]; then
      log "installing ${dst}"
      install -m 0755 "${src}" "${dst}"
    else
      # Source == destination (repo lives at /opt/bt2iap); just ensure mode.
      chmod 0755 "${dst}"
    fi
  fi
done

## --- pair-agent.sh into /opt/bt2iap/bluetooth ---
PAIR_AGENT_SRC="${BT2IAP_ROOT}/bluetooth/pair-agent.sh"
PAIR_AGENT_DST="${BT2IAP_ROOT}/bluetooth/pair-agent.sh"
if [[ -f "${PAIR_AGENT_SRC}" ]]; then
  chmod 0755 "${PAIR_AGENT_DST}"
fi

## --- T2 systemd units ---
for unit_name in audio-bridge.service pair-agent.service audio-loopback.service ipod-session.service; do
  src="${BT2IAP_ROOT}/systemd/${unit_name}"
  dst="/etc/systemd/system/${unit_name}"
  if [[ -f "${src}" ]]; then
    log "installing ${dst}"
    install -m 0644 "${src}" "${dst}"
  else
    log "WARN: ${src} not found, skipping ${unit_name}"
  fi
done

## === systemd reload + enable ===

log "systemctl daemon-reload"
systemctl daemon-reload

# The distro also ships an audio player. Our audio-bridge owns playback.
systemctl disable --now bluealsa-aplay.service

# Enable the complete chain for boot. Starting before the dwc2 reboot can
# fail, and enable --now would leave previously active services on old config.
ENABLE_UNITS=(bluetooth.service bluealsa.service pair-agent.service
  ipod-gadget.service ipod-session.service audio-bridge.service audio-loopback.service)
log "systemctl enable ${ENABLE_UNITS[*]}"
systemctl enable "${ENABLE_UNITS[@]}"

## === Summary ===

log "----------------------------------------"
log "bootstrap complete."
log "  ipod-gadget:    ${IPOD_GADGET_DIR}"
log "  ipod client:    ${IPOD_CLIENT_BIN}"
log "  boot config:    ${BOOT_CONFIG}"
log "  boot cmdline:   ${BOOT_CMDLINE}"
log "  systemd unit:   ${SYSTEMD_UNIT_DST}"
log ""
log "REBOOT REQUIRED for dwc2 overlay and modules-load to take effect."
log "  sudo reboot"
