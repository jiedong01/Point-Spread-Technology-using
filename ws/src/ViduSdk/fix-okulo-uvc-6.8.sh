#!/usr/bin/env bash
set -euo pipefail

echo "当前内核: $(uname -r)"
if [[ "$(uname -r)" != 6.8.*-generic ]]; then
  echo "这个脚本是给 6.8.x-generic 内核用的。你现在不是 6.8 generic，先停。"
  exit 1
fi

echo
echo "请确认：Okulo 相机、USB 摄像头都已经拔掉，Vidu Viewer 已关闭。"
read -r -p "确认后按回车继续..."

if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
  echo
  echo "警告：Secure Boot 是开启的。后面如果 modprobe 报 Required key not available，需要进 BIOS 关闭 Secure Boot。"
  echo
fi

sudo apt update
sudo apt install -y \
  git build-essential bc lsb-release \
  libusb-1.0-0-dev libssl-dev libelf-dev elfutils bison flex dwarves \
  "linux-headers-$(uname -r)"

CODENAME="$(lsb_release -cs)"
LINUX_BRANCH="$(uname -r)"
KERNEL_FULL_NUM="$(echo "$LINUX_BRANCH" | cut -d '-' -f 1,2)"
KROOT="$HOME/.Vidu/ubuntu-$CODENAME"

if [[ "$CODENAME" != "jammy" ]]; then
  echo "检测到系统代号是 $CODENAME，不是 jammy/Ubuntu 22.04。这个脚本先不继续。"
  exit 1
fi

mkdir -p "$KROOT"

if [[ ! -d "$KROOT/.git" ]]; then
  git -C "$KROOT" init
  git -C "$KROOT" remote add origin "https://git.launchpad.net/~ubuntu-kernel/ubuntu/+source/linux/+git/${CODENAME}"
fi

cd "$KROOT"

TAG="$(git ls-remote --tags origin | grep "${KERNEL_FULL_NUM}\." | grep -v '\^{}' | head -n 1 | awk -F/ '{print $NF}')"

if [[ -z "$TAG" ]]; then
  echo "找不到 Ubuntu 内核源码 tag：$KERNEL_FULL_NUM"
  exit 1
fi

echo "使用 Ubuntu 内核源码 tag: $TAG"

git fetch origin "tag" "$TAG" --no-tags --depth 1
git checkout -f "$TAG"
git reset --hard "$TAG"
git clean -fdx

python3 - <<'PY'
from pathlib import Path
import re

drv = Path("drivers/media/usb/uvc/uvc_driver.c")
s = drv.read_text()

entry = """
\t/* Okulo C1 depth camera */
\t{ .match_flags\t\t= USB_DEVICE_ID_MATCH_DEVICE
\t\t\t\t| USB_DEVICE_ID_MATCH_INT_INFO,
\t  .idVendor\t\t= 0x367a,
\t  .idProduct\t\t= 0xc101,
\t  .bInterfaceClass\t= USB_CLASS_VIDEO,
\t  .bInterfaceSubClass\t= 1,
\t  .bInterfaceProtocol\t= 0,
\t  .driver_info\t\t= UVC_INFO_META(V4L2_META_FMT_D4XX) },
"""

if "0x367a" not in s or "0xc101" not in s:
    markers = [
        "\n\t/* Generic USB Video Class */",
        "\n\t/* Intel D410/ASR depth camera */",
    ]
    for marker in markers:
        if marker in s:
            s = s.replace(marker, entry + marker, 1)
            break
    else:
        raise SystemExit("找不到 uvc_driver.c 插入位置")
    drv.write_text(s)

hdr = Path("drivers/media/usb/uvc/uvcvideo.h")
s = hdr.read_text()
s = re.sub(r"(?m)^#define\s+UVC_MAX_STATUS_SIZE\s+\d+", "#define UVC_MAX_STATUS_SIZE 32", s)
s = re.sub(r"(?m)^#define\s+UVC_URBS\s+\d+", "#define UVC_URBS 16", s)
hdr.write_text(s)

print("Okulo C1 UVC metadata patch 已写入源码")
PY

cp "/usr/src/linux-headers-$LINUX_BRANCH/.config" .
cp "/usr/src/linux-headers-$LINUX_BRANCH/Module.symvers" .

make olddefconfig modules_prepare

sed -i "s/\".*\"/\"$LINUX_BRANCH\"/g" ./include/generated/utsrelease.h
echo "$LINUX_BRANCH" > ./include/config/kernel.release

KBASE="$PWD"
JOBS="$(nproc)"
if [[ "$JOBS" -gt 1 ]]; then JOBS="$((JOBS - 1))"; fi

make -j"$JOBS" -C "$KBASE" M="$KBASE/drivers/media/usb/uvc" modules

# IMU 相关模块，能编就装，编不过不影响 UVC metadata 主问题
make -j"$JOBS" -C "$KBASE" M="$KBASE/drivers/iio/accel" modules || true
make -j"$JOBS" -C "$KBASE" M="$KBASE/drivers/iio/gyro" modules || true

DEST="/lib/modules/$LINUX_BRANCH/updates/okulo"
sudo mkdir -p "$DEST"

sudo install -m 644 "$KBASE/drivers/media/usb/uvc/uvcvideo.ko" "$DEST/uvcvideo.ko"

if [[ -f "$KBASE/drivers/iio/accel/hid-sensor-accel-3d.ko" ]]; then
  sudo install -m 644 "$KBASE/drivers/iio/accel/hid-sensor-accel-3d.ko" "$DEST/hid-sensor-accel-3d.ko"
fi

if [[ -f "$KBASE/drivers/iio/gyro/hid-sensor-gyro-3d.ko" ]]; then
  sudo install -m 644 "$KBASE/drivers/iio/gyro/hid-sensor-gyro-3d.ko" "$DEST/hid-sensor-gyro-3d.ko"
fi

sudo depmod -a "$LINUX_BRANCH"

echo
echo "尝试重新加载 uvcvideo..."
sudo modprobe -r uvcvideo 2>/dev/null || true
sudo modprobe uvcvideo

echo
echo "当前 uvcvideo 模块路径："
modinfo -n uvcvideo

echo
echo "完成。现在请重启，然后再插 Okulo C1。"
