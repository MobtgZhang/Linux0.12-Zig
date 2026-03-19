#!/usr/bin/env bash
# Linux0.12-Zig：一键构建 Release / Debug（带日志），并可选用 QEMU+OVMF 运行。
# 默认 UEFI 引导为纯 Zig（src/boot/uefi_main.zig → uefi_boot.zig），见 README。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

usage() {
    cat <<'EOF'
用法: ./run.sh <命令> [额外 zig build 参数...]

  build-release     ReleaseFast（默认关闭引导详细日志，可用 -Dboot-log=true）
  build-debug       Debug（默认开启 UEFI + init 早期日志）
  release           同 build-release
  debug             同 build-debug
  clean             说明：Zig 0.15.x 的 uninstall 可能 panic，本命令仅提示清理方式
  qemu              不编译，直接运行当前 zig-out 中的 BOOTX64.efi
  run-release       build-release 再 qemu
  run-debug         build-debug 再 qemu
  help              显示本说明

示例:
  ./run.sh build-release
  ./run.sh build-release -- -Dboot-log=true
  ./run.sh run-debug

环境变量（传给 tools/run_uefi_qemu.sh）:
  OVMF_CODE   默认 /usr/share/OVMF/OVMF_CODE_4M.fd
  OVMF_VARS   默认 /usr/share/OVMF/OVMF_VARS_4M.fd
EOF
}

run_qemu() {
    exec bash "$ROOT/tools/run_uefi_qemu.sh"
}

case "${1:-help}" in
    help|-h|--help)
        usage
        ;;
    build-release|release)
        shift || true
        zig build -Doptimize=ReleaseFast "$@"
        echo "产物: $ROOT/zig-out/bin/BOOTX64.efi"
        ;;
    build-debug|debug)
        shift || true
        zig build -Doptimize=Debug "$@"
        echo "产物: $ROOT/zig-out/bin/BOOTX64.efi (含 PDB，boot_log 默认开启)"
        ;;
    clean)
        echo "提示：当前 Zig 版本的 \`zig build uninstall\` 可能触发 std 未实现而 panic。"
        echo "如需清理构建产物，请在确认后手动删除: $ROOT/zig-out 与/或 $ROOT/.zig-cache"
        ;;
    qemu)
        run_qemu
        ;;
    run-release)
        shift || true
        zig build -Doptimize=ReleaseFast "$@"
        run_qemu
        ;;
    run-debug)
        shift || true
        zig build -Doptimize=Debug "$@"
        run_qemu
        ;;
    *)
        echo "未知命令: ${1:-}" >&2
        usage >&2
        exit 1
        ;;
esac
