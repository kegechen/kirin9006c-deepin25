/*
 * treeland 的 LD_PRELOAD 垫片（华为擎云 L540 / hisi-drm，没有可用的 GPU 用户态驱动，全程 llvmpipe）。
 * 1) hisi-drm 的 renderD128 只是显示控制器，Mesa 没有对应驱动；wlroots 默认在 render 节点上建 GBM，
 *    回退到 kms_swrast 后要建 dumb buffer，而内核不允许在 render 节点上建 dumb buffer（EACCES），swapchain 分配全部失败。
 *    让 libdrm 报告"没有 render 节点"，wlroots 的 reopen_drm_node() 就会改用 primary 节点 card0（并用 DRM master 认证）。
 * 2) kms_swrast 导出 dumb buffer 的 dmabuf 时不带 DRM_RDWR，llvmpipe 以读写方式 mmap 导入时 EACCES
 *    （"dmabuf import failed to mmap"），treeland 随后段错误。导出时补上 DRM_RDWR。
 * 3) treeland 0.11（waylib 0.11）在屏幕 / 输出布局变化时走
 *      ShellHandler::updateXWaylandDesktopProperties -> WXWayland::setDesktopProperties -> supportedAtoms -> libxcb 的 GetProperty 请求
 *    setDesktopProperties 只判断了 xcbScreen() 非空，而 XWayland 还没连上或已断开时，xcb 连接指针是 NULL、
 *    屏幕指针却还留着，libxcb 的 GetProperty 请求拿 NULL 连接直接 SIGSEGV（x0 = 0，崩在 xcb_send_request_with_fds64 的 ldr w7,[x0]）。
 *    2026-11-29 21:04、21:09 连崩两次，栈完全一样。treeland 一崩，所有 Qt 客户端靠 QT_WAYLAND_RECONNECT 重连，
 *    dde-shell 渲染线程死锁在厂商 libmali 里（任务栏、开始菜单无响应）、托盘加载进程空转（见 hisi-shell-watchdog）。
 *    这里在 setDesktopProperties 入口判断 xcbConnection() 为 NULL 就直接返回（这个函数只是给 X11 窗口设桌面属性，
 *    连接没建好时本来就做不了任何事），其余情况原样转给真函数。
 *    关闭：给 treeland 加 Environment=TL_XCBGUARD_DISABLE=1。
 * 编译：gcc -O2 -shared -fPIC -o libtl-norender.so tl-norender.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

char *drmGetRenderDeviceNameFromFd(int fd)
{
    (void) fd;
    return NULL;
}

int drmPrimeHandleToFD(int fd, uint32_t handle, uint32_t flags, int *prime_fd)
{
    static int (*real)(int, uint32_t, uint32_t, int *);
    int r;

    if (!real)
        real = (int (*)(int, uint32_t, uint32_t, int *)) dlsym(RTLD_NEXT, "drmPrimeHandleToFD");
    r = real(fd, handle, flags | O_RDWR, prime_fd); /* DRM_RDWR == O_RDWR */
    if (r != 0)
        r = real(fd, handle, flags, prime_fd);
    return r;
}

/* ---- 3) WXWayland::setDesktopProperties 在 xcb 连接为 NULL 时直接返回 ---- */
typedef uintptr_t (*set_desktop_props_fn)(void *self, unsigned width, const void *size, unsigned screen,
                                          const void *names, const void *points, const void *rects, _Bool flag);
typedef void *(*xcb_connection_fn)(const void *self);

#define SET_DESKTOP_PROPS \
    "_ZN6Waylib6Server9WXWayland20setDesktopPropertiesEjRK5QSizejRK5QListI7QStringERKS5_I6QPointERKS5_I5QRectEb"
#define XCB_CONNECTION "_ZNK6Waylib6Server9WXWayland13xcbConnectionEv"

/* 函数名必须和 libwaylibserver 导出的 C++ 符号一致；返回值类型符号里没有，按 uintptr_t 原样透传（void 函数也无妨） */
uintptr_t _ZN6Waylib6Server9WXWayland20setDesktopPropertiesEjRK5QSizejRK5QListI7QStringERKS5_I6QPointERKS5_I5QRectEb(
    void *self, unsigned width, const void *size, unsigned screen, const void *names, const void *points,
    const void *rects, _Bool flag)
{
    static set_desktop_props_fn real;
    static xcb_connection_fn    conn;
    static int                  skipped;

    if (!real) {
        real = (set_desktop_props_fn) dlsym(RTLD_NEXT, SET_DESKTOP_PROPS);
        conn = (xcb_connection_fn) dlsym(RTLD_NEXT, XCB_CONNECTION);
    }
    if (!real)
        return 0;
    if (self && conn && !getenv("TL_XCBGUARD_DISABLE") && !conn(self)) {
        if (skipped++ < 3) { /* 只记前几次，避免屏幕反复变化时刷屏 */
            static const char msg[] = "tl-norender: XWayland 的 xcb 连接为空，跳过 WXWayland::setDesktopProperties\n";
            (void) !write(2, msg, sizeof msg - 1);
        }
        return 0;
    }
    return real(self, width, size, screen, names, points, rects, flag);
}
