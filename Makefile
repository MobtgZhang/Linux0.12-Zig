.DEFAULT_GOAL := all
.DELETE_ON_ERROR:

ZIG ?= $(if $(wildcard .zig-toolchain/zig),./.zig-toolchain/zig,zig)
QEMU ?= qemu-system-x86_64
BUILD_TYPE ?= release
OVMF_CODE ?= /usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS ?= /usr/share/OVMF/OVMF_VARS_4M.fd
QEMU_FLAGS ?=
QEMU_MEMORY ?= 128M
PYTHON ?= python3
REFERENCE_DIR ?= ../Linux0.12
BOOT_LOG ?=
ROOT_IMAGE ?=
ROOT_DISK ?=
DATA_DISK ?=
SWAP_DISK ?=
export ZIG BOOT_LOG ROOT_IMAGE ROOT_DISK DATA_DISK SWAP_DISK

ifneq ($(and $(ROOT_IMAGE),$(ROOT_DISK)),)
$(error ROOT_IMAGE 和 ROOT_DISK 只能设置一个)
endif

ifeq ($(BUILD_TYPE),release)
optimize := ReleaseFast
else ifeq ($(BUILD_TYPE),debug)
optimize := Debug
else
$(error BUILD_TYPE 必须为 release 或 debug)
endif

output := zig-out/$(BUILD_TYPE)
efi := $(output)/bin/BOOTX64.efi
esp := $(output)/esp.img
sources := $(shell find src -type f)
empty :=
space := $(empty) $(empty)
root_prerequisite = $(subst $(space),\$(space),$(ROOT_IMAGE))
ata_controller := -device isa-ide,id=minixata,iobase=0x1e8,iobase2=0x3ee,irq=10
root_drive := -drive if=none,id=rootdisk,format=raw,file="$$ROOT_DISK" -device ide-hd,bus=minixata.0,unit=0,drive=rootdisk
data_drive := -drive if=none,id=datadisk,format=raw,file="$$DATA_DISK" -device ide-hd,bus=minixata.0,unit=1,drive=datadisk
swap_drive := -device isa-ide,id=swapata,iobase=0x168,iobase2=0x36e,irq=11 -drive if=none,id=swapdisk,format=raw,file="$$SWAP_DISK" -device ide-hd,bus=swapata.0,unit=0,drive=swapdisk

.PHONY: all build image release debug run run-release run-debug start qemu-uefi qemu-uefi-debug test test-qemu test-qemu-reference clean help FORCE

all: image
build: $(efi)
image: $(esp)

release debug:
	+$(MAKE) BUILD_TYPE=$@ all

run-release run-debug:
	+$(MAKE) BUILD_TYPE=$(@:run-%=%) run

$(output):
	mkdir -p "$@"

$(output)/.build-config: FORCE | $(output)
	@set -eu; version=$$("$$ZIG" version); printf '%s\n' "$$ZIG" "$$version" "$$BOOT_LOG" > "$@.tmp"
	@if cmp -s "$@.tmp" "$@"; then rm -f "$@.tmp"; else mv "$@.tmp" "$@"; fi

$(efi): build.zig build.zig.zon Makefile $(sources) $(output)/.build-config
	"$$ZIG" build --prefix "$(output)" -Doptimize=$(optimize) $(if $(BOOT_LOG),-Dboot-log=$(BOOT_LOG))

$(output)/.root-image: FORCE | $(output)
	@printf '%s\n' "$$ROOT_IMAGE" > "$@.tmp"
	@if cmp -s "$@.tmp" "$@"; then rm -f "$@.tmp"; else mv "$@.tmp" "$@"; fi

$(esp): $(efi) $(root_prerequisite) $(output)/.root-image Makefile
	@set -eu; \
	trap 'rm -f "$@.tmp"' 0; \
	mformat -C -i "$@.tmp" -T 131072 -F -v LINUX012 ::; \
	mmd -i "$@.tmp" ::/EFI ::/EFI/BOOT; \
	mcopy -i "$@.tmp" "$(efi)" ::/EFI/BOOT/BOOTX64.EFI; \
	if [ -n "$$ROOT_IMAGE" ]; then mcopy -i "$@.tmp" "$$ROOT_IMAGE" ::/ROOT.IMG; fi; \
	mv "$@.tmp" "$@"

start qemu-uefi: run

qemu-uefi-debug: override QEMU_FLAGS += -d guest_errors
qemu-uefi-debug: run

run: $(esp)
	@test -r "$(OVMF_CODE)" && test -r "$(OVMF_VARS)" || \
		{ printf '%s\n' '未找到 x86-64 OVMF 固件，请设置 OVMF_CODE 和 OVMF_VARS。' >&2; exit 1; }
	@test -z "$$ROOT_DISK" || test -f "$$ROOT_DISK"
	@test -z "$$DATA_DISK" || test -f "$$DATA_DISK"
	@test -z "$$SWAP_DISK" || test -f "$$SWAP_DISK"
	$(QEMU) -machine q35 -cpu qemu64 -m "$(QEMU_MEMORY)" -rtc base=utc \
		-drive if=pflash,unit=0,format=raw,readonly=on,file="$(OVMF_CODE)" \
		-drive if=pflash,unit=1,format=raw,snapshot=on,file="$(OVMF_VARS)" \
		-drive if=virtio,format=raw,readonly=on,file="$(esp)" \
		$(if $(strip $(ROOT_DISK) $(DATA_DISK)),$(ata_controller)) $(if $(ROOT_DISK),$(root_drive)) $(if $(DATA_DISK),$(data_drive)) \
		$(if $(SWAP_DISK),$(swap_drive)) \
		-display none -serial mon:stdio -nic none $(QEMU_FLAGS)

test:
	"$$ZIG" test src/root.zig

test-qemu:
	+$(PYTHON) tools/test_qemu.py "$(MAKE)"

test-qemu-reference:
	+$(PYTHON) tools/test_qemu.py --reference "$(REFERENCE_DIR)" "$(MAKE)"

clean:
	rm -rf zig-out .zig-cache

help:
	@printf '%s\n' \
		'make / make release / make debug  构建 EFI 程序和 ESP 镜像' \
		'make build                         仅构建 EFI 程序' \
		'make run / make run-debug         构建并启动 QEMU' \
		'make run ROOT_IMAGE=...           使用 Minix V1 根盘镜像' \
		'make run ROOT_DISK=...            使用可持久化的 Minix V1 根盘' \
		'make run DATA_DISK=...            接入可挂载的 Minix V1 数据盘' \
		'make run SWAP_DISK=...            接入 Linux 0.12 SWAP-SPACE 交换盘' \
		'make test                          运行文件系统、页帧和地址空间测试' \
		'make test-qemu                     在 QEMU 中验证内置 Zig 用户态' \
		'make test-qemu-reference           加测 C 根盘、i386 ABI、ATA 和换页' \
		'make clean                         清理本地构建产物' \
		'Ctrl+A 后按 x                     退出 QEMU'

FORCE:
