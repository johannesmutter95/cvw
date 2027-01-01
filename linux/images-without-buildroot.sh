#!/bin/bash
###########################################
## Build the Linux images and test vectors for "wsim buildroot buildroot" without running buildroot
##
## Buildroot downloads its sources from kernel.org, busybox.net, gnu.org and others.  Where only
## GitHub is reachable (a CI runner or a cloud workspace behind a proxy) this script builds the same
## three pieces by hand: the kernel with board/wally/linux.config, a BusyBox root file system laid out
## from buildroot's skeleton with board/wally/busybox.config and rootfs_overlay, and OpenSBI.
## It then dumps QEMU's memory into $RISCV/linux-testvectors as "make dumptvs" does.
##
## Differences from the buildroot image: BusyBox 1.36.1 (GitHub's mirror has no 1.37.0 tag) without
## buildroot's patches, the C library of the prebuilt toolchain, no coremark/dhrystone/whetstone/ncurses.
##
## Needs: riscv64-unknown-linux-gnu-gcc (e.g. riscv-collab/riscv-gnu-toolchain release
## riscv64-glibc-ubuntu-24.04-gcc.tar.xz), riscv64-unknown-elf-gdb and -nm, qemu-system-riscv64, dtc,
## fakeroot, cpio, flex, bison, bc, libssl-dev, libelf-dev, and $WALLY and $RISCV set.
##
## Usage: images-without-buildroot.sh [work directory, default $RISCV/linux-build]
##
## SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
################################################################################################
set -e
: "${WALLY:?set WALLY}" "${RISCV:?set RISCV}"

LINUX_VERSION=6.19.14       # buildroot 2026.02.x "latest kernel"
BUSYBOX_TAG=1_36_1
OPENSBI_VERSION=1.8.1       # as in configs/wally_defconfig
BUILDROOT_VERSION=$(sed -n 's/^BUILDROOT_VERSION *:= *//p' "$WALLY"/linux/Makefile)

WORK=${1:-$RISCV/linux-build}
BOARD=$WALLY/linux/br2-external-tree/board/wally
IMAGES=$RISCV/buildroot/output/images
TESTVECTORS=$RISCV/linux-testvectors
ROOTFS=$WORK/rootfs
JOBS=-j$(nproc)
export ARCH=riscv CROSS_COMPILE=riscv64-unknown-linux-gnu-
SYSROOT=$(${CROSS_COMPILE}gcc -print-sysroot)
# Wally's extensions that QEMU's plain rv64 leaves off and the device tree announces to the kernel
QEMU_CPU=rv64,zicond=true,zfa=true,zfh=true,zcb=true,zbc=true,zkn=true,zkt=true,sstc=true,svadu=true,svnapot=true,svinval=true,svpbmt=true

mkdir -p "$WORK" "$IMAGES"/disassembly "$TESTVECTORS"
cd "$WORK"

fetch() { # <directory> <GitHub owner/repository> <tag>
    [ -d "$1" ] && return
    mkdir "$1"
    curl -sSL "https://codeload.github.com/$2/tar.gz/refs/tags/$3" | tar -xz --strip-components=1 -C "$1"
}
fetch linux gregkh/linux v$LINUX_VERSION
fetch busybox mirror/busybox $BUSYBOX_TAG
fetch opensbi riscv-software-src/opensbi v$OPENSBI_VERSION
[ -d buildroot ] || git clone -q --depth 1 -b "$BUILDROOT_VERSION" https://github.com/buildroot/buildroot buildroot

# BusyBox
cp "$BOARD"/busybox.config busybox/.config
(yes "" || true) | make -C busybox oldconfig > /dev/null
make -C busybox $JOBS > busybox.log 2>&1
cp busybox/busybox_unstripped "$IMAGES"/busybox

# Root file system: buildroot's skeleton, BusyBox, the C library, Wally's overlay
rm -rf "$ROOTFS"; mkdir -p "$ROOTFS"
cp -a buildroot/system/skeleton/. buildroot/package/skeleton-init-sysv/skeleton/. "$ROOTFS"/
mkdir -p "$ROOTFS"/usr/bin "$ROOTFS"/usr/sbin "$ROOTFS"/usr/lib "$ROOTFS"/etc/init.d
for d in bin sbin lib; do [ -e "$ROOTFS"/$d ] || ln -s usr/$d "$ROOTFS"/$d; done
ln -sf lib "$ROOTFS"/lib64; ln -sf lib "$ROOTFS"/usr/lib64
make -C busybox CONFIG_PREFIX="$ROOTFS" install >> busybox.log 2>&1
install -m 755 buildroot/package/initscripts/init.d/rcS buildroot/package/initscripts/init.d/rcK "$ROOTFS"/etc/init.d/
cp -L "$SYSROOT"/lib/ld-linux-riscv64-lp64d.so.1 "$SYSROOT"/lib/libc.so.6 "$SYSROOT"/lib/libm.so.6 \
      "$SYSROOT"/lib/libresolv.so.2 "$ROOTFS"/usr/lib/
${CROSS_COMPILE}strip "$ROOTFS"/usr/lib/*.so* "$ROOTFS"/usr/bin/busybox
echo WallyHostname > "$ROOTFS"/etc/hostname
echo "Greetings! This RISC-V Linux image was built for Wally on Buildroot!" > "$ROOTFS"/etc/issue
sed -i 's,@PATH@,"/bin:/sbin:/usr/bin:/usr/sbin",' "$ROOTFS"/etc/profile
cp -a "$BOARD"/rootfs_overlay/. "$ROOTFS"/
install -m 755 buildroot/fs/cpio/init "$ROOTFS"/init
find "$ROOTFS" -name .empty -delete
fakeroot sh -c "cd '$ROOTFS' && chown -R 0:0 . && chmod 4755 usr/bin/busybox && mknod -m 622 dev/console c 5 1 \
    && find . | LC_ALL=C sort | cpio --quiet -o -H newc > '$IMAGES/rootfs.cpio'"

# Kernel, with the root file system built in (CONFIG_INITRAMFS_SOURCE)
sed "s|\${BR_BINARIES_DIR}|$IMAGES|" "$BOARD"/linux.config > linux/.config
make -C linux olddefconfig > /dev/null
make -C linux $JOBS Image vmlinux > linux.log 2>&1
cp linux/arch/riscv/boot/Image linux/vmlinux "$IMAGES"/

# OpenSBI
make -C opensbi $JOBS PLATFORM=generic > opensbi.log 2>&1
cp opensbi/build/platform/generic/firmware/fw_jump.bin opensbi/build/platform/generic/firmware/fw_jump.elf "$IMAGES"/

# Device trees and the label maps the testbench reads
make -C "$WALLY"/linux devicetrees
cp "$WALLY"/linux/devicetree/build/*.dtb "$IMAGES"/
"$WALLY"/bin/extractFunctionRadix.sh "$IMAGES"/vmlinux "$IMAGES"/disassembly/vmlinux.objdump
"$WALLY"/bin/extractFunctionRadix.sh "$IMAGES"/busybox "$IMAGES"/disassembly/busybox.objdump
"$WALLY"/bin/extractFunctionRadix.sh "$IMAGES"/fw_jump.elf "$IMAGES"/disassembly/fw_jump.objdump

# Test vectors: QEMU loads the images, gdb dumps boot ROM and RAM before the first instruction
PORT=1235
qemu-system-riscv64 -M virt -m 256M -nographic -bios "$IMAGES"/fw_jump.bin -kernel "$IMAGES"/Image \
    -dtb "$IMAGES"/wally-virt.dtb -cpu $QEMU_CPU -gdb tcp::$PORT -S < /dev/null > /dev/null 2>&1 &
sleep 2
riscv64-unknown-elf-gdb -batch \
    -ex "target remote :$PORT" \
    -ex "maintenance packet Qqemu.PhyMemMode:1" \
    -ex "dump binary memory $TESTVECTORS/bootmemGDB.bin 0x1000 0x1fff" \
    -ex "dump binary memory $TESTVECTORS/ramGDB.bin 0x80000000 0x8fffffff" \
    -ex "kill"
for f in bootmem ram; do
    truncate -s %8 "$TESTVECTORS"/${f}GDB.bin
    objcopy --reverse-bytes=8 -F binary "$TESTVECTORS"/${f}GDB.bin "$TESTVECTORS"/$f.bin
done
ls -l "$IMAGES" "$TESTVECTORS"
echo "Done. Check on QEMU with:  qemu-system-riscv64 -M virt -m 256M -nographic -bios $IMAGES/fw_jump.bin -kernel $IMAGES/Image -dtb $IMAGES/wally-virt.dtb -cpu $QEMU_CPU"
echo "Boot in simulation with:   wsim buildroot buildroot --sim verilator --args +INSTR_LIMIT=600000000"
