// ==WindhawkMod==
// @id              winguard-taskbar-net
// @name            WinGuard Monitor · Taskbar latency
// @name:zh-CN      WinGuard Monitor · 任务栏延迟
// @description     Display local WinGuard Google probe results on the primary taskbar and click to open the local dashboard.
// @description:zh-CN 在主任务栏显示 WinGuard 的 Google 延迟和连通状态，支持点击打开本机 Web 看板，仅在本机读取。
// @version         1.1.0
// @author          WinGuard Monitor
// @include         explorer.exe
// @architecture    x86-64
// @compilerOptions -lgdiplus -luser32 -lgdi32 -lcomctl32 -ladvapi32 -lshell32 -lruntimeobject -lole32 -loleaut32
// ==/WindhawkMod==

// ==WindhawkModReadme==
/*
启动 WinGuard Monitor 后，在任务栏显示 Google 延迟。绿点表示正常，黄点表示
高延迟，红点表示检测失败。没有新数据时自动隐藏。
默认左键点击即可在浏览器打开本机 Web 看板（查看 Token 占比与网络详情），可在设置中关闭恢复鼠标穿透，也可更改位置、间距和字号。
*/
// ==/WindhawkModReadme==

// ==WindhawkModSettings==
/*
- position: tray
  $name: 位置
  $options:
  - tray: 系统托盘左侧
  - left: 任务栏左端
- offset: 8
  $name: 距离边缘的间距（0–2000，按 100% 缩放计算）
- fontSize: 11
  $name: 字号（8–18 磅）
- clickToOpen: true
  $name: 点击打开本地 Web 看板
  $description: 开启后左键点击延迟即可打开 WinGuard 本机监控网页，关闭后恢复鼠标穿透。
- timeoutSeconds: 0
  $name: 超时隐藏（秒）
  $description: 0 使用监控脚本的过期时间，1–300 自定义从最后一次测速起算的有效期。
*/
// ==/WindhawkModSettings==

#include <windows.h>
#include <commctrl.h>
#include <roapi.h>
#include <shellapi.h>
#include <gdiplus.h>
#include <windhawk_utils.h>
#undef GetCurrentTime
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Data.Json.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <mutex>
#include <string>
#include <string_view>

namespace {
constexpr int kDefaultWebPort = 25776;

struct Settings {
    bool left = false;
    bool clickToOpen = true;
    int gap = 8, points = 11, timeout = 0;
};

struct Frame {
    int ms = -1;
    int webPort = kDefaultWebPort;
    bool slow = false, visible = false, light = false;
    Settings settings;
};

HANDLE stopEvent, worker;
UINT refreshMessage;
std::atomic<bool> settingsDirty{true};
std::atomic<int> activeOpens{0};
std::mutex frameLock;
Frame latest;

Settings LoadSettings() {
    Settings s;
    PCWSTR position = Wh_GetStringSetting(L"position");
    s.left = position && wcscmp(position, L"left") == 0;
    Wh_FreeStringSetting(position);
    s.clickToOpen = Wh_GetIntSetting(L"clickToOpen") != 0;
    s.gap = std::clamp(Wh_GetIntSetting(L"offset"), 0, 2000);
    s.points = std::clamp(Wh_GetIntSetting(L"fontSize"), 8, 18);
    s.timeout = std::clamp(Wh_GetIntSetting(L"timeoutSeconds"), 0, 300);
    return s;
}

// Only the worker opens the file. Sharing delete lets File.Replace publish
// while we still have a handle to the previous complete snapshot.
bool ReadStatus(PCWSTR path, Frame& frame) {
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE |
                              FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                              FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    char bytes[4097];
    DWORD count = 0;
    bool read = GetFileType(file) == FILE_TYPE_DISK &&
                ReadFile(file, bytes, sizeof(bytes), &count, nullptr);
    CloseHandle(file);
    if (!read || !count || count == sizeof(bytes)) return false;

    try {
        using namespace std::chrono;
        using winrt::Windows::Data::Json::JsonObject;
        using winrt::Windows::Data::Json::JsonValueType;
        auto json = JsonObject::Parse(winrt::to_hstring(std::string_view(bytes, count)));
        if (json.GetNamedNumber(L"version") != 1) return false;
        double updated = json.GetNamedNumber(L"updatedAtMs");
        double expires = json.GetNamedNumber(L"expiresAtMs");
        double now = duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
        if (!(updated > 0 && updated <= now && expires > updated)) return false;
        if (frame.settings.timeout) expires = updated + 1000 * frame.settings.timeout;
        if (now >= expires) return false;
        bool ok = json.GetNamedBoolean(L"ok");
        double ms = json.GetNamedNumber(L"ms");
        if (ok ? !(ms >= 0 && ms <= 999999 && std::floor(ms) == ms) : ms != -1) return false;
        int port = kDefaultWebPort;
        if (json.HasKey(L"webPort")) {
            auto portVal = json.GetNamedValue(L"webPort");
            if (portVal.ValueType() == JsonValueType::Number) {
                double p = portVal.GetNumber();
                if (p >= 1 && p <= 65535 && std::floor(p) == p) port = static_cast<int>(p);
            }
        }
        frame.ms = static_cast<int>(ms);
        frame.slow = json.GetNamedBoolean(L"highLatency");
        frame.webPort = port;
        return true;
    } catch (...) {
        return false;
    }
}

void AddRoundRectPath(Gdiplus::GraphicsPath& path, float x, float y, float w, float h, float r) {
    float d = std::min({r * 2.f, w, h});
    if (d <= 0.f) {
        path.AddRectangle(Gdiplus::RectF(x, y, w, h));
        return;
    }
    path.AddArc(x, y, d, d, 180.f, 90.f);
    path.AddArc(x + w - d, y, d, d, 270.f, 90.f);
    path.AddArc(x + w - d, y + h - d, d, d, 0.f, 90.f);
    path.AddArc(x, y + h - d, d, d, 90.f, 90.f);
    path.CloseFigure();
}

// Transparent PARGB child, in the same taskbar material as ZenDesktop.
bool Paint(HWND panel, const Frame& f, int width, int height, int dpi, bool hovered) {
    BITMAPINFO info{};
    auto& header = info.bmiHeader;
    header.biSize = sizeof(header);
    header.biWidth = width;
    header.biHeight = -height;
    header.biPlanes = 1;
    header.biBitCount = 32;
    HDC dc = CreateCompatibleDC(nullptr);
    if (!dc) return false;
    void* pixels = nullptr;
    HBITMAP dib = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &pixels, nullptr, 0);
    if (!dib) {
        DeleteDC(dc);
        return false;
    }
    auto previous = SelectObject(dc, dib);
    {
        using namespace Gdiplus;
        Bitmap bitmap(width, height, width * 4, PixelFormat32bppPARGB, static_cast<BYTE*>(pixels));
        Graphics g(&bitmap);
        // Alpha=1 keeps layered hit-testing responsive across the whole pill when clickable.
        g.Clear(f.settings.clickToOpen ? Color(1, 0, 0, 0) : Color(0, 0, 0, 0));
        g.SetSmoothingMode(SmoothingModeAntiAlias);
        g.SetTextRenderingHint(TextRenderingHintAntiAlias);
        const float scale = dpi / 96.f;
        if (hovered && f.settings.clickToOpen) {
            float padX = 1.f * scale;
            float padY = std::min(4.f * scale, height * 0.14f);
            float rw = std::max(0.f, width - padX * 2.f);
            float rh = std::max(0.f, height - padY * 2.f);
            GraphicsPath bg;
            AddRoundRectPath(bg, padX, padY, rw, rh, 5.f * scale);
            SolidBrush hoverFill(f.light ? Color(20, 0, 0, 0) : Color(28, 255, 255, 255));
            g.FillPath(&hoverFill, &bg);
        }
        float em = std::min(f.settings.points * dpi / 72.f, height * 0.72f);
        Font font(L"Microsoft YaHei UI", em, FontStyleRegular, UnitPixel);
        SolidBrush ink(Color(f.light ? 0xFF1A1A1A : 0xFFFFFFFF));
        SolidBrush dot(Color(f.ms < 0 ? 0xFFFF636E : f.slow ? 0xFFFFBE4F : 0xFF48E1A6));
        float leftPad = 8.f * scale;
        float diameter = 7.f * scale;
        g.FillEllipse(&dot, leftPad, (height - diameter) / 2.f, diameter, diameter);
        wchar_t label[24] = L"离线";
        if (f.ms >= 0) swprintf_s(label, L"%d ms", f.ms);
        StringFormat format;
        format.SetLineAlignment(StringAlignmentCenter);
        format.SetFormatFlags(StringFormatFlagsNoWrap);
        float textLeft = leftPad + 11.f * scale;
        g.DrawString(label, -1, &font, RectF(textLeft, 0, std::max(0.f, width - textLeft - 4.f * scale),
                     static_cast<float>(height)), &format, &ink);
    }
    POINT zero{};
    SIZE size{width, height};
    BLENDFUNCTION alpha{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
    bool ok = UpdateLayeredWindow(panel, nullptr, nullptr, &size, dc, &zero, 0, &alpha, ULW_ALPHA);
    SelectObject(dc, previous);
    DeleteObject(dib);
    DeleteDC(dc);
    return ok;
}

DWORD WINAPI OpenDashboardThread(void* ctx) {
    int port = static_cast<int>(reinterpret_cast<std::uintptr_t>(ctx));
    if (port < 1 || port > 65535) port = kDefaultWebPort;
    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
    wchar_t url[64];
    swprintf_s(url, L"http://127.0.0.1:%d/", port);
    ShellExecuteW(nullptr, L"open", url, nullptr, nullptr, SW_SHOWNORMAL);
    if (SUCCEEDED(hr)) CoUninitialize();
    activeOpens.fetch_sub(1, std::memory_order_release);
    return 0;
}

// These handles and all UI operations belong to the taskbar thread.
HWND panel;
Frame uiFrame{};
bool panelHovered = false;
ULONGLONG lastOpenTick = 0;

struct Surface {
    int width, height, dpi, points, ms;
    bool light, slow, hovered, clickToOpen;
    bool operator==(const Surface&) const = default;
};
Surface painted{};

bool Layout(HWND tray, const Frame& f);

void LaunchDashboard(int port) {
    ULONGLONG now = GetTickCount64();
    if (now - lastOpenTick < 400) return;
    lastOpenTick = now;
    activeOpens.fetch_add(1, std::memory_order_acq_rel);
    HANDLE h = CreateThread(nullptr, 0, OpenDashboardThread,
                            reinterpret_cast<void*>(static_cast<std::uintptr_t>(port)), 0, nullptr);
    if (h) {
        CloseHandle(h);
    } else {
        activeOpens.fetch_sub(1, std::memory_order_release);
    }
}

LRESULT CALLBACK PanelProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp, UINT_PTR, DWORD_PTR) {
    switch (msg) {
    case WM_NCHITTEST:
        return uiFrame.settings.clickToOpen ? HTCLIENT : HTTRANSPARENT;
    case WM_SETCURSOR:
        if (uiFrame.settings.clickToOpen && LOWORD(lp) == HTCLIENT) {
            SetCursor(LoadCursor(nullptr, IDC_HAND));
            return TRUE;
        }
        break;
    case WM_MOUSEMOVE:
        if (uiFrame.settings.clickToOpen && !panelHovered) {
            panelHovered = true;
            TRACKMOUSEEVENT tme{sizeof(tme), TME_LEAVE, hwnd, 0};
            TrackMouseEvent(&tme);
            HWND parent = GetParent(hwnd);
            if (parent && uiFrame.visible) Layout(parent, uiFrame);
        }
        return 0;
    case WM_MOUSELEAVE:
        if (panelHovered) {
            panelHovered = false;
            HWND parent = GetParent(hwnd);
            if (parent && uiFrame.visible) Layout(parent, uiFrame);
        }
        return 0;
    case WM_LBUTTONUP:
        if (uiFrame.settings.clickToOpen) {
            POINT pt{static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp))};
            RECT rc{};
            if (GetClientRect(hwnd, &rc) && PtInRect(&rc, pt)) {
                LaunchDashboard(uiFrame.webPort);
            }
            return 0;
        }
        break;
    case WM_NCDESTROY:
        panelHovered = false;
        RemoveWindowSubclass(hwnd, PanelProc, 0);
        break;
    }
    return DefSubclassProc(hwnd, msg, wp, lp);
}

bool Layout(HWND tray, const Frame& f) {
    uiFrame = f;
    RECT area{};
    if (!GetClientRect(tray, &area) || area.bottom <= 0 ||
        area.bottom > 1024 || area.bottom >= area.right) return false;
    int dpi = GetDpiForWindow(tray);
    if (dpi <= 0) return false;
    auto px = [dpi](int v) { return MulDiv(v, dpi, 96); };
    int digits = f.ms >= 10000 ? 6 : 4;
    int width = px(30 + (digits + 3) * f.settings.points);
    int gap = px(f.settings.gap);
    int x = gap;
    if (!f.settings.left) {
        RECT icons{};
        HWND notify = FindWindowExW(tray, nullptr, L"TrayNotifyWnd", nullptr);
        int anchor = area.right - px(260);
        if (notify && GetWindowRect(notify, &icons)) {
            MapWindowPoints(nullptr, tray, reinterpret_cast<POINT*>(&icons), 2);
            if (icons.left > 0 && icons.right <= area.right && icons.right - icons.left > px(40))
                anchor = icons.left;
        }
        x = anchor - gap - width;
    }
    // Avoid the music panel, including when ZenDesktop follows left-aligned icons.
    HWND zen = FindWindowExW(tray, nullptr, L"ZenTaskbarLyricsWnd", nullptr);
    if (zen && !IsWindowVisible(zen)) zen = nullptr;
    RECT lyrics{};
    if (zen && GetWindowRect(zen, &lyrics)) {
        MapWindowPoints(nullptr, tray, reinterpret_cast<POINT*>(&lyrics), 2);
        if (x < lyrics.right && x + width > lyrics.left)
            x = f.settings.left ? lyrics.right + gap : lyrics.left - gap - width;
    }
    if (x < 0 || x + width > area.right) return false;
    DWORD wantEx = WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_NOPARENTNOTIFY |
                   (f.settings.clickToOpen ? 0 : WS_EX_TRANSPARENT);
    if (!panel) {
        panel = CreateWindowExW(wantEx, L"STATIC", L"", WS_CHILD | WS_CLIPSIBLINGS | SS_NOTIFY,
                                x, 0, 1, 1, tray, nullptr, GetModuleHandleW(nullptr), nullptr);
        if (!panel) return false;
        SetWindowSubclass(panel, PanelProc, 0, 0);
        painted = {};
        panelHovered = false;
    } else {
        LONG_PTR curEx = GetWindowLongPtrW(panel, GWL_EXSTYLE);
        bool curTrans = (curEx & WS_EX_TRANSPARENT) != 0;
        bool wantTrans = !f.settings.clickToOpen;
        if (curTrans != wantTrans) {
            LONG_PTR nextEx = wantTrans ? (curEx | WS_EX_TRANSPARENT) : (curEx & ~WS_EX_TRANSPARENT);
            SetWindowLongPtrW(panel, GWL_EXSTYLE, nextEx);
            SetWindowPos(panel, nullptr, 0, 0, 0, 0,
                         SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
            if (wantTrans) panelHovered = false;
        }
    }
    bool showHover = panelHovered && f.settings.clickToOpen;
    Surface next{width, area.bottom, dpi, f.settings.points, f.ms, f.light, f.slow,
                 showHover, f.settings.clickToOpen};
    if (next != painted) {
        if (!Paint(panel, f, width, area.bottom, dpi, showHover)) return false;
        painted = next;
    }
    // Keep the lyrics panel first in z-order so the two mods never compete.
    RECT current{};
    if (IsWindowVisible(panel) && GetWindow(panel, GW_HWNDPREV) == zen &&
        GetWindowRect(panel, &current)) {
        MapWindowPoints(nullptr, tray, reinterpret_cast<POINT*>(&current), 2);
        if (current.left == x && current.top == 0) return true;
    }
    return SetWindowPos(panel, zen ? zen : HWND_TOP, x, 0, 0, 0,
                        SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

LRESULT CALLBACK TrayProc(HWND tray, UINT msg, WPARAM wp, LPARAM lp, DWORD_PTR) {
    if (msg == refreshMessage) {
        Frame frame;
        {
            std::lock_guard lock(frameLock);
            frame = latest;
        }
        if (wp) {
            panelHovered = false;
            if (panel) DestroyWindow(panel);
            panel = nullptr;
        } else if ((!frame.visible || !Layout(tray, frame)) && panel &&
                   (GetWindowLongW(panel, GWL_STYLE) & WS_VISIBLE)) {
            panelHovered = false;
            ShowWindow(panel, SW_HIDE);
        }
        return 0;
    }
    if (msg == WM_NCDESTROY) {
        panelHovered = false;
        panel = nullptr;
    }
    return DefSubclassProc(tray, msg, wp, lp);
}

HWND FindTaskbar() {
    HWND tray = nullptr;
    while ((tray = FindWindowExW(nullptr, tray, L"Shell_TrayWnd", nullptr))) {
        DWORD pid = 0;
        GetWindowThreadProcessId(tray, &pid);
        if (pid == GetCurrentProcessId()) return tray;
    }
    return nullptr;
}

void Detach(HWND tray) {
    if (!tray || !IsWindow(tray)) return;
    SendMessageW(tray, refreshMessage, 1, 0);
    WindhawkUtils::RemoveWindowSubclassFromAnyThread(tray, TrayProc);
}

DWORD WINAPI Watch(void*) {
    wchar_t path[1024];
    DWORD length = ExpandEnvironmentStringsW(
        L"%LOCALAPPDATA%\\WinGuardMonitor\\taskbar_status.json", path, ARRAYSIZE(path));
    if (!length || length > ARRAYSIZE(path) || FAILED(RoInitialize(RO_INIT_MULTITHREADED))) return 1;
    Gdiplus::GdiplusStartupInput input;
    ULONG_PTR token;
    if (Gdiplus::GdiplusStartup(&token, &input, nullptr) != Gdiplus::Ok) {
        RoUninitialize();
        return 1;
    }
    HWND attached = nullptr;
    Frame frame;
    do {
        if (settingsDirty.exchange(false)) frame.settings = LoadSettings();
        HWND tray = FindTaskbar();
        if (tray != attached) {
            Detach(attached);
            attached = nullptr;
            if (tray && WindhawkUtils::SetWindowSubclassFromAnyThread(tray, TrayProc, 0)) {
                attached = tray;
                Wh_Log(L"Attached to Shell_TrayWnd");
            }
        }
        if (attached) {
            frame.visible = ReadStatus(path, frame);
            DWORD light = 0, bytes = sizeof(light);
            RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                         L"SystemUsesLightTheme", RRF_RT_REG_DWORD, nullptr, &light, &bytes);
            frame.light = light != 0;
            {
                std::lock_guard lock(frameLock);
                latest = frame;
            }
            SendMessageW(attached, refreshMessage, 0, 0);
        }
    } while (WaitForSingleObject(stopEvent, 1000) == WAIT_TIMEOUT);
    Detach(attached);
    Gdiplus::GdiplusShutdown(token);
    RoUninitialize();
    return 0;
}
} // namespace

BOOL Wh_ModInit() {
    refreshMessage = RegisterWindowMessageW(L"WinGuardMonitor.Refresh." WH_MOD_ID);
    if (!refreshMessage) return FALSE;
    stopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!stopEvent) return FALSE;
    worker = CreateThread(nullptr, 0, Watch, nullptr, 0, nullptr);
    if (!worker) CloseHandle(stopEvent);
    return worker != nullptr;
}

void Wh_ModSettingsChanged() {
    settingsDirty = true;
}

void Wh_ModUninit() {
    SetEvent(stopEvent);
    WaitForSingleObject(worker, INFINITE);
    for (int i = 0; i < 40 && activeOpens.load(std::memory_order_acquire) > 0; ++i) {
        Sleep(50);
    }
    CloseHandle(worker);
    CloseHandle(stopEvent);
}
