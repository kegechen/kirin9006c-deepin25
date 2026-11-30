# 在目标机器（deepin 25）上编译和安装。产物分两部分，可单独构建 / 安装：
#   phone  通用“手机解锁”：hisi-bio-unlock、hisi-phone-link、控制中心插件 phoneunlock.so + 服务 / D-Bus / polkit。
#          不依赖具体机型，arm64 / amd64 都能用。   make phone / sudo make install-phone
#   l540   华为擎云 L540（麒麟 9006C）专属补丁：Mali / treeland / NetworkManager 垫片、锁屏图标、补丁自检等，只在 arm64。
#          make l540  / sudo make install-l540        （make / make install 两部分都做）
#   依赖：gcc g++ make pkg-config libglib2.0-dev libssl-dev qt6-base-dev qt6-base-dev-tools
#         （phone：Qt6Core/Gui/DBus + 系统自带的 libdde-control-center.so）
#         l540 另需 libwayland-dev libdrm-dev libegl-dev libglvnd-core-dev qt6-declarative-dev（libtl-lockbio：moc、rcc、Qt6Qml）
#   顺序（l540）：sudo scripts/fetch-uos-blobs.sh <UOS 根分区>   # 先放好厂商 libmali（libmali-compat 链接时要用）
#         make
#         sudo make install
#   演练：make install DESTDIR=/tmp/stage
#   分包清单：packaging/phone-unlock.rootfs 列出归“手机解锁”的 rootfs 文件，其余都归 l540。
CC      ?= gcc
CFLAGS  ?= -O2 -Wall
CXX     ?= g++
CXXFLAGS ?= -O2 -Wall
QT_LIBEXEC ?= /usr/lib/qt6/libexec
DESTDIR ?=
MALI_DIR = /usr/local/lib/hisi-mali
# 链接 libmali-compat 用的 libmali.so.0 目录，默认同 MALI_DIR（厂商 blob）。
# 打 deb（scripts/build-deb.sh）在没有厂商 blob 的环境里会把它指向一个两符号的桩：
# 产物的 NEEDED/符号表与真实构建一致，运行时符号仍由 LD_PRELOAD 的厂商 libmali.so.0 提供。
MALI_LINK_DIR ?= $(MALI_DIR)
MULTIARCH ?= $(shell $(CC) -dumpmachine)
# 控制中心（dde-control-center 6.1）插件：v1.0 格式 = <名字>.so + <名字>.qml（入口）+ <名字>Main.qml（页面）
DCC_DIR  = /usr/lib/$(MULTIARCH)/dde-control-center/plugins_v1.0/phoneunlock
# 装了 dde-control-center-dev 就用官方 dccfactory.h，否则用 compat/ 里二进制一致的声明
DCC_INC  = $(firstword $(wildcard /usr/include/dde-control-center) src/dcc-phoneunlock/compat)
DCC_QML  = $(wildcard src/dcc-phoneunlock/*.qml)
B        = build

L540_LIBS = $(B)/libEGL_hisi_mali.so.0 $(B)/libmali-compat.so $(B)/libtl-malibuf.so \
            $(B)/libtl-norender.so $(B)/libnm-station-fix.so $(B)/libtl-lockbio.so
PHONE_BINS = $(B)/hisi-bio-unlock $(B)/hisi-phone-link $(B)/phoneunlock.so
BIO_SRC = src/hisi-bio-unlock.c src/hisi-bio-phone.c src/hisi-bio-phonectl.c

# rootfs 文件分包：清单里的归“手机解锁”，其余归 l540（清单只写路径行，# 开头的是注释）
PHONE_ROOTFS := $(shell grep -E '^[a-z]' packaging/phone-unlock.rootfs)
ALL_ROOTFS   := $(shell cd rootfs && find . -type f | sed 's|^\./||' | sort)
L540_ROOTFS  := $(filter-out $(PHONE_ROOTFS),$(ALL_ROOTFS))

all: l540 phone
l540: $(L540_LIBS)
phone: $(PHONE_BINS)

$(B):
	mkdir -p $@

$(B)/libEGL_hisi_mali.so.0: src/hisi-mali-egl.c | $(B)
	$(CC) $(CFLAGS) -shared -fPIC -fvisibility=hidden -o $@ $< \
		-Wl,-soname,libEGL_hisi_mali.so.0 -lwayland-client -ldl -lpthread

$(B)/libmali-compat.so: src/mali-compat.c | $(B)
	@test -e $(MALI_LINK_DIR)/libmali.so.0 || { echo "缺少 $(MALI_LINK_DIR)/libmali.so.0：先运行 sudo scripts/fetch-uos-blobs.sh"; exit 1; }
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -L$(MALI_LINK_DIR) -l:libmali.so.0 -lwayland-client -ldl

$(B)/libtl-malibuf.so: src/tl-malibuf.c | $(B)
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< $$(pkg-config --cflags --libs libdrm wayland-server) -ldl

$(B)/libtl-norender.so: src/tl-norender.c | $(B)
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -ldl

$(B)/libnm-station-fix.so: src/nm-station-fix.c | $(B)
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -ldl

# 锁屏指纹 / 人脸 + 手机解锁的验签、配对（root）；手机的 Wi-Fi / 蓝牙收发另由低权限的 hisi-phone-link 做
$(B)/hisi-bio-unlock: $(BIO_SRC) src/hisi-bio.h | $(B)
	$(CC) $(CFLAGS) -o $@ $(BIO_SRC) $$(pkg-config --cflags --libs gio-2.0 gio-unix-2.0 libcrypto)

$(B)/hisi-phone-link: src/hisi-phone-link.c | $(B)
	$(CC) $(CFLAGS) -o $@ $< $$(pkg-config --cflags --libs gio-2.0 gio-unix-2.0)

# 锁屏界面的指纹 / 人脸入口：QML 经 rcc --binary 编好后 .incbin 进 .so
$(B)/lockbio.rcc: src/lockbio/lockbio.qrc src/lockbio/qmldir src/lockbio/UserInputHisi.qml src/lockbio/SessionListHisi.qml | $(B)
	$(QT_LIBEXEC)/rcc --binary -o $@ $<

$(B)/tl-lockbio.moc: src/tl-lockbio.cpp | $(B)
	$(QT_LIBEXEC)/moc -o $@ $<

$(B)/libtl-lockbio.so: src/tl-lockbio.cpp $(B)/tl-lockbio.moc $(B)/lockbio.rcc
	$(CXX) $(CXXFLAGS) -std=c++17 -shared -fPIC -fvisibility=hidden -o $@ $< -I$(B) \
		-DHISI_LOCKBIO_RCC='"$(abspath $(B)/lockbio.rcc)"' \
		-DHISI_MULTIARCH='"$(MULTIARCH)"' $$(pkg-config --cflags --libs Qt6Core Qt6DBus Qt6Qml)

# 控制中心“账户 → 登录方式 → 手机解锁”：经 org.hisi.BioUnlock1.User 找 hisi-bio-unlock（配对要过 polkit）
$(B)/phoneunlock.moc: src/dcc-phoneunlock/phoneunlock.cpp | $(B)
	$(QT_LIBEXEC)/moc -I$(DCC_INC) -o $@ $<

$(B)/phoneunlock.so: src/dcc-phoneunlock/phoneunlock.cpp $(B)/phoneunlock.moc
	$(CXX) $(CXXFLAGS) -std=c++17 -shared -fPIC -o $@ $< -I$(B) -I$(DCC_INC) \
		$$(pkg-config --cflags --libs Qt6Core Qt6Gui Qt6DBus) -ldde-control-center

# 正在被 treeland / NetworkManager 映射的 .so 不能原地覆盖：先装成临时名，再 rename 替换
define put_so
	install -m 755 $(1) $(DESTDIR)$(2)/.$(notdir $(1)).new
	mv -f $(DESTDIR)$(2)/.$(notdir $(1)).new $(DESTDIR)$(2)/$(notdir $(1))
endef

# 把 rootfs/ 下的一组文件按原路径装到 DESTDIR：sbin 和两个 apt 钩子是 755，其余 644；
# egl-deny 是用户可改的名单，已存在就不覆盖
define put_rootfs
	@for f in $(1); do \
		case $$f in usr/local/sbin/*|usr/local/lib/hisi-patch/apt-pre-hook|usr/local/lib/hisi-patch/wait-dpkg-idle) m=755 ;; *) m=644 ;; esac; \
		if [ "$$f" = etc/hisi-mali/egl-deny ] && [ -e "$(DESTDIR)/$$f" ]; then continue; fi; \
		install -D -m $$m "rootfs/$$f" "$(DESTDIR)/$$f" || exit 1; \
	done
endef

# 通用“手机解锁”：服务、D-Bus / polkit / sysusers、配对命令、控制中心插件
install-phone: phone
	install -d $(DESTDIR)/usr/local/lib/hisi-bio
	$(call put_so,$(B)/hisi-bio-unlock,/usr/local/lib/hisi-bio)
	$(call put_so,$(B)/hisi-phone-link,/usr/local/lib/hisi-bio)
	install -m 644 $(BIO_SRC) src/hisi-bio.h src/hisi-phone-link.c $(DESTDIR)/usr/local/lib/hisi-bio/
	install -d $(DESTDIR)$(DCC_DIR)
	$(call put_so,$(B)/phoneunlock.so,$(DCC_DIR))
	install -m 644 $(DCC_QML) $(DESTDIR)$(DCC_DIR)/
	$(call put_rootfs,$(PHONE_ROOTFS))

# 华为擎云 L540 专属补丁：GPU / treeland / NetworkManager 垫片、锁屏图标、补丁自检等
install-l540: l540
	install -d $(DESTDIR)$(MALI_DIR) $(DESTDIR)/usr/local/lib/hisi-treeland $(DESTDIR)/usr/local/lib/hisi-nmfix
	$(call put_so,$(B)/libEGL_hisi_mali.so.0,$(MALI_DIR))
	$(call put_so,$(B)/libmali-compat.so,$(MALI_DIR))
	$(call put_so,$(B)/libtl-malibuf.so,$(MALI_DIR))
	$(call put_so,$(B)/libtl-norender.so,/usr/local/lib/hisi-treeland)
	$(call put_so,$(B)/libtl-lockbio.so,/usr/local/lib/hisi-treeland)
	$(call put_so,$(B)/libnm-station-fix.so,/usr/local/lib/hisi-nmfix)
	install -m 644 src/hisi-mali-egl.c src/mali-compat.c src/tl-malibuf.c $(DESTDIR)$(MALI_DIR)/
	install -m 644 src/tl-norender.c src/tl-lockbio.cpp src/lockbio/UserInputHisi.qml src/lockbio/SessionListHisi.qml src/lockbio/qmldir src/lockbio/lockbio.qrc $(DESTDIR)/usr/local/lib/hisi-treeland/
	install -m 644 src/nm-station-fix.c $(DESTDIR)/usr/local/lib/hisi-nmfix/
	$(call put_rootfs,$(L540_ROOTFS))

install: install-phone install-l540
	@[ -n "$(NOHINT)" ] || { echo; \
	  echo "已安装。接下来（见 README“安装”一节）："; \
	  echo "  sudo systemctl daemon-reload"; \
	  echo "  sudo systemctl enable --now hisi-ddm-watchdog.service hisi-patch-check.timer"; \
	  echo "  sudo systemctl enable hisi-patch-check.service"; \
	  echo "  sudo systemctl enable --now hisi-strip-selinux-xattr.service   # 在 UOS 下装的系统才需要，玲珑应用要靠它"; \
	  echo "  sudo systemctl reload dbus                            # 让 org.hisi.BioUnlock1 的策略生效（锁屏指纹 / 人脸图标）"; \
	  echo "  sudo systemctl enable --now hisi-bio-unlock.service   # 锁屏指纹 / 人脸（已在运行就 restart）"; \
	  echo "  systemctl --user restart org.deepin.dde.control-center.service   # 加载新的“手机解锁”插件"; \
	  echo "  sudo systemd-sysusers && sudo systemctl reload dbus   # 建 hisi-phone 用户并让它的 D-Bus 规则生效"; \
	  echo "  sudo systemctl enable --now hisi-phone-link.service   # 手机指纹解锁（Wi-Fi / 蓝牙）；配对：sudo hisi-phone pair"; \
	  echo "  sudo hisi-dcc-bio-entry                               # 控制中心放出“生物认证”录入入口"; \
	  echo "  sudo systemctl restart NetworkManager wpa_supplicant treeland   # treeland 重启会回到锁屏"; \
	  echo "  sudo hisi-patch-check snapshot"; }

clean:
	rm -rf $(B)

# 只删本仓库装的文件，不动厂商 blob、用户信息、壁纸补丁和已生成的基线
uninstall:
	rm -f $(DESTDIR)$(MALI_DIR)/libEGL_hisi_mali.so.0 $(DESTDIR)$(MALI_DIR)/libmali-compat.so \
		$(DESTDIR)$(MALI_DIR)/libtl-malibuf.so $(DESTDIR)/usr/local/lib/hisi-treeland/libtl-norender.so \
		$(DESTDIR)/usr/local/lib/hisi-treeland/libtl-lockbio.so \
		$(DESTDIR)/usr/local/lib/hisi-nmfix/libnm-station-fix.so $(DESTDIR)/usr/local/lib/hisi-bio/hisi-bio-unlock \
		$(DESTDIR)/usr/local/lib/hisi-bio/hisi-phone-link \
		$(DESTDIR)$(DCC_DIR)/phoneunlock.so $(addprefix $(DESTDIR)$(DCC_DIR)/,$(notdir $(DCC_QML)))
	-rmdir $(DESTDIR)$(DCC_DIR)
	cd rootfs && for f in $(ALL_ROOTFS); do rm -f "$(DESTDIR)/$$f"; done
	@echo "已移除补丁文件；/usr/local/lib/hisi-mali 里的厂商 blob 和基线未动，确认后再重启服务。"

.PHONY: all l540 phone install install-phone install-l540 clean uninstall
