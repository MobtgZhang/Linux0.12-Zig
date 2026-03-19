#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Zig 默认安装名为 BOOTX64.efi；大写 .EFI 常为旧脚本残留，优先用小写
if [[ -f "$ROOT/zig-out/bin/BOOTX64.efi" ]]; then
  EFI_BIN="$ROOT/zig-out/bin/BOOTX64.efi"
elif [[ -f "$ROOT/zig-out/bin/BOOTX64.EFI" ]]; then
  EFI_BIN="$ROOT/zig-out/bin/BOOTX64.EFI"
else
  echo "请先执行: cd $ROOT && zig build" >&2
  exit 1
fi

WORKDIR="${TMPDIR:-/tmp}/linux012-zig-esp-$$"
OVMF_CODE="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
OVMF_VARS_SRC="${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cp "$OVMF_VARS_SRC" "$WORKDIR/OVMF_VARS.fd"

DISK="$WORKDIR/esp.img"
truncate -s 64M "$DISK"
mkfs.fat -F 32 -n ESP "$DISK" >/dev/null
mmd -i "$DISK" ::/EFI
mmd -i "$DISK" ::/EFI/BOOT
mcopy -i "$DISK" "$EFI_BIN" ::/EFI/BOOT/BOOTX64.EFI

exec qemu-system-x86_64 \
  -machine q35,accel=kvm:tcg \
  -cpu qemu64 \
  -m 128M \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$WORKDIR/OVMF_VARS.fd" \
  -drive if=virtio,format=raw,file="$DISK" \
  -serial stdio \
  -net none
