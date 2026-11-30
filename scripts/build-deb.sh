#!/bin/bash
# 打 deb 包（在 deepin 25 或 CI 的 deepin chroot 里运行）：
#   VERSION=1.2.0 scripts/build-deb.sh [输出目录，默认 dist/]
#
# 产出两个包（make 的 phone / l540 两部分，分包清单见 packaging/phone-unlock.rootfs）：
#   phone-unlock-deepin_<版本>_<架构>.deb   通用“手机解锁”：服务、控制中心插件、配对命令。arm64 / amd64 都出
#   kirin9006c-deepin25_<版本>_arm64.deb    华为擎云 L540 专属补丁（Mali / treeland / NetworkManager 垫片、
#                                           锁屏图标、补丁自检）。只出 arm64，依赖上面的解锁包
# 厂商 blob（libmali、指纹 / 蓝牙库等）不随包分发：装完 L540 包后照 README 跑 scripts/fetch-uos-blobs.sh。
#
# 环境：
#   BUILD            phone | l540 | all（默认 all；非 arm64 时 all 只出 phone，l540 会报错）
#   VERSION / ARCH   显式指定版本与架构（CI 用）；默认取 git 标签 / 提交时间，dpkg --print-architecture
#   DCC_LIB_DIR      已解包的 dde-control-center 目录（CI 里没有安装控制中心时给链接器指路）
#   FORCE_MALI_STUB=1 强制用桩链接 libmali-compat（调试用；正常环境有厂商 blob 就用真的）
#   PHONE_PKG        通用解锁包的包名（默认 phone-unlock-deepin）
#
# 说明：没有厂商 libmali.so.0 时，用两符号的桩满足 libmali-compat 的链接（产物的
# NEEDED/未定义符号与真实构建一致，那两个符号运行时由 LD_PRELOAD 的厂商库提供）。
set -euo pipefail

HERE=$(cd "$(dirname "$0")/.."; pwd)
OUT=${1:-$HERE/dist}
PHONE_PKG=${PHONE_PKG:-phone-unlock-deepin}
L540_PKG=kirin9006c-deepin25
ARCH=${ARCH:-$(dpkg --print-architecture)}
BUILD=${BUILD:-all}

case "$BUILD" in
    all|phone|l540) ;;
    *) echo "BUILD 只能是 phone / l540 / all（收到：$BUILD）" >&2; exit 2 ;;
esac
BUILD_PHONE=0; BUILD_L540=0
if [ "$BUILD" = all ] || [ "$BUILD" = phone ]; then BUILD_PHONE=1; fi
if [ "$BUILD" = all ] || [ "$BUILD" = l540 ]; then
    if [ "$ARCH" = arm64 ]; then
        BUILD_L540=1
    elif [ "$BUILD" = l540 ]; then
        echo "L540 补丁包只支持 arm64（当前架构：$ARCH）" >&2; exit 2
    fi
fi

if [ -z "${VERSION:-}" ]; then
    # 打了 v* 标签的提交 = 正式版；其余 = 0.0.0~git<提交时间 UTC>.<短 sha>（时间在前才能按构建先后比较版本）
    if T=$(cd "$HERE" && git describe --tags --exact-match 2>/dev/null) && [[ "$T" == v* ]]; then
        VERSION=${T#v}
    else
        CT=$(cd "$HERE" && TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d%H%M%S)
        SHA=$(cd "$HERE" && git rev-parse --short HEAD)
        VERSION="0.0.0~git$CT.$SHA"
    fi
fi

WORK=$(mktemp -d /tmp/hisi-deb.XXXXXX)
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# 控制中心的链接库：环境里已装（deepin 25）就直接用；CI 传 DCC_LIB_DIR 指向解包目录
if [ -n "${DCC_LIB_DIR:-}" ] && ! ls /usr/lib/*/libdde-control-center.so >/dev/null 2>&1; then
    export LIBRARY_PATH="$DCC_LIB_DIR/usr/lib/$(gcc -dumpmachine)${LIBRARY_PATH:+:$LIBRARY_PATH}"
fi

# ---- 1) 编译并安装到各自的 staging 目录 -------------------------------------
if [ "$BUILD_PHONE" = 1 ]; then
    PHONE_STAGE=$WORK/phone
    make -C "$HERE" -j"$(nproc)" phone
    make -C "$HERE" install-phone DESTDIR="$PHONE_STAGE"
fi

if [ "$BUILD_L540" = 1 ]; then
    L540_STAGE=$WORK/l540
    # 厂商 libmali 缺席（CI / 干净机器）时造链接桩，放到 gitignore 的 build/ 里，不会进包
    if [ ! -e /usr/local/lib/hisi-mali/libmali.so.0 ] || [ "${FORCE_MALI_STUB:-0}" = 1 ]; then
        MALI_LINK_DIR=$HERE/build/mali-stub
        mkdir -p "$MALI_LINK_DIR"
        cat > "$MALI_LINK_DIR/stub.c" <<'EOF'
/* 构建桩：只为让 libmali-compat.so 链接出与真实构建相同的符号引用。
   运行时这两个符号由 LD_PRELOAD 的厂商 libmali.so.0（全局作用域）提供。 */
void *eglGetProcAddress(const char *name) { (void)name; return 0; }
int gbm_bo_get_fd(void *bo) { (void)bo; return -1; }
EOF
        gcc -O2 -shared -fPIC -Wl,-soname,libmali.so.0 \
            -o "$MALI_LINK_DIR/libmali.so.0" "$MALI_LINK_DIR/stub.c"
    else
        MALI_LINK_DIR=/usr/local/lib/hisi-mali
    fi
    make -C "$HERE" -j"$(nproc)" MALI_LINK_DIR="$MALI_LINK_DIR" l540
    make -C "$HERE" install-l540 DESTDIR="$L540_STAGE" NOHINT=1 MALI_LINK_DIR="$MALI_LINK_DIR"

    # deb 不切显示管理器（保持系统现状；要 ddm 照 README 手工执行那一步）
    rm -f "$L540_STAGE/etc/X11/default-display-manager"
    rmdir "$L540_STAGE/etc/X11" 2>/dev/null || true
fi

# ---- 2) 通用：conffiles / md5sums / 打包 -------------------------------------
# /etc 下的文件都是配置：升级时保留用户修改（dpkg 交互确认）
write_conffiles() {  # $1=staging  其余参数=额外的 conffile（绝对路径）
    local stage=$1; shift
    : > "$stage/DEBIAN/conffiles"
    [ -d "$stage/etc" ] && { find "$stage/etc" -type f | sed "s|^$stage||" | sort >> "$stage/DEBIAN/conffiles"; }
    local f
    for f in "$@"; do echo "$f" >> "$stage/DEBIAN/conffiles"; done
    [ -s "$stage/DEBIAN/conffiles" ] || rm -f "$stage/DEBIAN/conffiles"
}

# md5sums（debsums 用）
write_md5sums() {  # $1=staging
    (
        cd "$1"
        find . -type f ! -path './DEBIAN/*' -print0 | sort -z \
            | xargs -0 --no-run-if-empty md5sum | sed 's|\./||' > DEBIAN/md5sums
    )
}

pack() {  # $1=staging $2=包名
    mkdir -p "$OUT"
    dpkg-deb --root-owner-group --build "$1" "$OUT/${2}_${VERSION}_${ARCH}.deb"
    echo "完成：$OUT/${2}_${VERSION}_${ARCH}.deb"
}

# ---- 3) 通用手机解锁包 -----------------------------------------------------
build_phone_pkg() {
    local S=$PHONE_STAGE
    mkdir -p "$S/DEBIAN"

    cat > "$S/DEBIAN/control" <<EOF
Package: $PHONE_PKG
Version: $VERSION
Architecture: $ARCH
Maintainer: $PHONE_PKG <noreply@github.com>
Section: utils
Priority: optional
Installed-Size: $(du -sk "$S" | cut -f1)
Depends: libglib2.0-0, libssl3, libqt6core6, libqt6gui6, libqt6dbus6, dde-control-center (>= 6.1)
Recommends: bluez, qrencode, grim, polkitd
Description: unlock the deepin 25 (treeland) lock screen with a paired phone
 用配对的安卓手机指纹解锁 deepin 25（treeland）锁屏：hisi-bio-unlock（验签、配对、
 驱动 deepin-authenticate 与 logind 解锁）、hisi-phone-link（Wi-Fi / 蓝牙 LE 收发）、
 控制中心“账户 → 登录方式 → 手机解锁”插件。不依赖具体机型；arm64 / amd64 均可。
 手机端装同一 release 里的 phone-unlock-*.apk；配对：sudo hisi-phone pair。
EOF

    write_conffiles "$S"

    cat > "$S/DEBIAN/postinst" <<'EOS'
#!/bin/sh
# 尽量幂等、绝不失败：任何一步失败都不阻断安装（|| true）
set -e

if [ "$1" = configure ]; then
    systemd-sysusers >/dev/null 2>&1 || true          # 建 hisi-phone 运行用户（hisi-phone-link 用）
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reload dbus >/dev/null 2>&1 || true     # 让 org.hisi.BioUnlock1 的策略生效

    # 只 enable 不 start（避免在安装事务里突然拉起蓝牙广播 / 网络监听）；正在跑的服务换成新版本
    systemctl enable hisi-bio-unlock.service hisi-phone-link.service >/dev/null 2>&1 || true
    systemctl try-restart hisi-bio-unlock.service hisi-phone-link.service >/dev/null 2>&1 || true

    cat <<'EOT'
手机解锁已安装。接下来：
  - 控制中心重开一次才加载“手机解锁”插件（账户 → 登录方式）
  - 配对：sudo hisi-phone pair ；手机端装同一 release 里的 phone-unlock-*.apk
EOT
    # 全新安装时服务只 enable 未 start（升级则 try-restart 已在跑，不会打印这条）
    systemctl is-active --quiet hisi-bio-unlock.service || \
        echo "  - 服务已 enable 未启动：sudo systemctl start hisi-bio-unlock hisi-phone-link（或重启系统）"
fi
exit 0
EOS

    cat > "$S/DEBIAN/prerm" <<'EOS'
#!/bin/sh
# 卸载时停服务（升级走 upgrade 分支，不打断正在运行的解锁服务）
set -e
if [ "$1" = remove ] && [ -d /run/systemd/system ]; then
    systemctl disable --now hisi-bio-unlock.service hisi-phone-link.service >/dev/null 2>&1 || true
fi
exit 0
EOS

    cat > "$S/DEBIAN/postrm" <<'EOS'
#!/bin/sh
set -e
if [ "$1" = purge ]; then
    # 配对数据（手机公钥等）：用户明确 purge 才删
    rm -rf /var/lib/hisi-bio
fi
systemctl daemon-reload >/dev/null 2>&1 || true
exit 0
EOS
    chmod 755 "$S/DEBIAN/postinst" "$S/DEBIAN/prerm" "$S/DEBIAN/postrm"

    write_md5sums "$S"
    pack "$S" "$PHONE_PKG"
}

# ---- 4) L540 补丁包 --------------------------------------------------------
build_l540_pkg() {
    local S=$L540_STAGE
    mkdir -p "$S/DEBIAN"

    cat > "$S/DEBIAN/control" <<EOF
Package: $L540_PKG
Version: $VERSION
Architecture: $ARCH
Maintainer: $L540_PKG <noreply@github.com>
Section: misc
Priority: optional
Installed-Size: $(du -sk "$S" | cut -f1)
Depends: $PHONE_PKG (= $VERSION), libqt6core6, libqt6dbus6, libqt6qml6, libwayland-client0, libwayland-server0, libdrm2, python3
Recommends: qml6-module-qtquick-shapes
Description: deepin 25 patches for Huawei Qingyun L540 (Kirin 9006C)
 麒麟 9006C（华为擎云 L540）deepin 25 补丁集：GPU / Wi-Fi / 蓝牙 / 音频垫片、
 锁屏指纹 / 人脸图标、补丁自检。手机解锁本体在依赖的 $PHONE_PKG 包里。
 厂商闭源组件（libmali、指纹 / 蓝牙库）不随本包分发，装完后按仓库 README 运行
 scripts/fetch-uos-blobs.sh 复制；deb 不改默认显示管理器与 /sbin/init。
EOF

    write_conffiles "$S" /usr/local/lib/hisi-patch/files.list

    cat > "$S/DEBIAN/postinst" <<'EOS'
#!/bin/sh
# 尽量幂等、绝不失败：任何一步失败都不阻断安装（|| true）
set -e

if [ "$1" = configure ]; then
    systemctl daemon-reload >/dev/null 2>&1 || true

    # 控制中心“生物认证”入口补丁（幂等；插件版本不认识时自动跳过）
    [ -x /usr/local/sbin/hisi-dcc-bio-entry ] && /usr/local/sbin/hisi-dcc-bio-entry || true

    # 只 enable 不 start；正在跑的服务换成新版本
    systemctl enable hisi-ddm-watchdog.service hisi-patch-check.service hisi-patch-check.timer \
        >/dev/null 2>&1 || true
    # 用户级看门狗：任务栏 / 托盘卡死时抓栈并重启 dde-shell（对所有用户生效；已登录的会话下次登录起效，或手动 systemctl --user start）
    systemctl --global enable hisi-shell-watchdog.service >/dev/null 2>&1 || true
    systemctl try-restart hisi-patch-check.service >/dev/null 2>&1 || true

    if [ ! -e /usr/local/lib/hisi-mali/libmali.so.0 ]; then
        echo "!! 缺少厂商 libmali.so.0：GPU 加速、treeland 预加载不可用。" >&2
        echo "!! 请先挂载 UOS 根分区并运行 scripts/fetch-uos-blobs.sh（见仓库 README）。" >&2
    fi
    cat <<'EOT'
L540 补丁已安装。剩余步骤（详见仓库 README“安装”一节）：
  - 锁屏界面要 sudo systemctl restart treeland 才换上新 libtl-lockbio（会回到锁屏）
  - 建议重建补丁基线：sudo hisi-patch-check snapshot
EOT
    # 全新安装时服务只 enable 未 start（升级则已在跑，不会打印这条）
    systemctl is-active --quiet hisi-ddm-watchdog.service || \
        echo "  - 服务已 enable 未启动：sudo systemctl start hisi-ddm-watchdog hisi-patch-check.timer（或重启系统）"
fi
exit 0
EOS

    # /usr/share/deepin-authentication/{allowlist,app-type-list} 属于 deepin-authenticate 包，
    # 我们要改它（把 ddm/treeland 加进生物认证调用方白名单），必须先 dpkg-divert 接管路径，
    # 否则 dpkg 拒绝覆盖别人的文件。deepin-authenticate 以后升级会把新版本写到 diverted 名下。
    cat > "$S/DEBIAN/preinst" <<'EOS'
#!/bin/sh
set -e
DIVERTED=/usr/share/deepin-authentication
for f in allowlist app-type-list; do
    if ! dpkg-divert --list "$DIVERTED/$f" 2>/dev/null | grep -q .; then
        dpkg-divert --package kirin9006c-deepin25 --add --rename \
            --divert "$DIVERTED/$f.hisi-orig" "$DIVERTED/$f"
    fi
done
exit 0
EOS

    # 清单与 postinst 的 enable 对齐：remove 会删掉这些单元的二进制，漏停会留下
    # 跑着旧进程的 watchdog 和指向已删文件的 patch-check.timer（升级走 upgrade 分支，不打断）
    cat > "$S/DEBIAN/prerm" <<'EOS'
#!/bin/sh
set -e
if [ "$1" = remove ] && [ -d /run/systemd/system ]; then
    systemctl disable --now hisi-ddm-watchdog.service hisi-patch-check.service hisi-patch-check.timer \
        >/dev/null 2>&1 || true
    systemctl --global disable hisi-shell-watchdog.service >/dev/null 2>&1 || true
fi
exit 0
EOS

    cat > "$S/DEBIAN/postrm" <<'EOS'
#!/bin/sh
set -e
if [ "$1" = remove ] || [ "$1" = purge ]; then
    # 还原控制中心“生物认证”入口补丁（幂等）
    [ -x /usr/local/sbin/hisi-dcc-bio-entry ] && /usr/local/sbin/hisi-dcc-bio-entry --undo || true
    # 归还 preinst 里 dpkg-divert 接管的 deepin-authentication 白名单文件：
    # 此时本包的文件已被 dpkg 删除，--rename 把 .hisi-orig 改回原路径
    for f in /usr/share/deepin-authentication/allowlist /usr/share/deepin-authentication/app-type-list; do
        dpkg-divert --package kirin9006c-deepin25 --remove --rename \
            --divert "$f.hisi-orig" "$f" >/dev/null 2>&1 || true
    done
fi
if [ "$1" = purge ]; then
    # 补丁基线与备份：用户明确 purge 才删
    rm -rf /var/backups/hisi-patch
    rm -rf /usr/local/lib/hisi-patch/golden /usr/local/lib/hisi-patch/meta
fi
systemctl daemon-reload >/dev/null 2>&1 || true
exit 0
EOS
    chmod 755 "$S/DEBIAN/postinst" "$S/DEBIAN/preinst" "$S/DEBIAN/prerm" "$S/DEBIAN/postrm"

    write_md5sums "$S"
    pack "$S" "$L540_PKG"
}

[ "$BUILD_PHONE" = 1 ] && build_phone_pkg
[ "$BUILD_L540" = 1 ] && build_l540_pkg
exit 0
