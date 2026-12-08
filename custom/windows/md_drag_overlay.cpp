// MyDesk: controlled side's drag-to-send panel (UU 被控时拖拽文件显示发送浮窗).
//
// While this PC is being controlled, an OLE drag started in any app brings
// up a small panel at the top right of the screen; files dropped on it go
// to a controller after a confirmation. Flutter ("mydesk/drag_overlay")
// supplies the eligible controllers and the strings, and sends the files
// (flutter/lib/mydesk/remote/drag_overlay.dart).
//
// Drag detection: a low-level mouse hook sees the button go down and the
// pointer travel past the drag threshold. DoDragDrop then gives the mouse
// capture of the source thread to a hidden OLE window, unlike a rubber-band
// selection or a window move, which capture with a visible window.
#include "md_drag_overlay.h"

#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <windows.h>
#include <dwmapi.h>
#include <ole2.h>
#include <shellapi.h>

#include <algorithm>
#include <map>
#include <memory>
#include <string>
#include <vector>

namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>

#pragma comment(lib, "gdiplus.lib")
#pragma comment(lib, "dwmapi.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "shell32.lib")

namespace md_drag_overlay {
namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

constexpr wchar_t kClassName[] = L"MyDeskDragOverlay";
constexpr UINT kDragBegin = WM_APP + 0x4D1;
constexpr UINT kDragEnd = WM_APP + 0x4D2;
constexpr UINT_PTR kHideTimer = 1;
constexpr int kAppIconId = 101;  // IDI_APP_ICON in runner/resource.h

enum class State { kHidden, kIdle, kReady, kConfirm, kSending };

struct Target {
  int64_t conn;
  std::wstring name;
};

std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_channel;
HWND g_hwnd = nullptr;
HHOOK g_hook = nullptr;
ULONG_PTR g_gdiplus = 0;
bool g_enabled = false;
std::vector<Target> g_targets;
std::map<std::string, std::wstring> g_strings;
State g_state = State::kHidden;
std::vector<std::wstring> g_paths;
size_t g_selected = 0;
bool g_failed = false;

// Mouse hook state (hook runs on this UI thread).
bool g_button = false;
bool g_signaled = false;
POINT g_down{};
DWORD g_down_thread = 0;

std::wstring Wide(const std::string& s) {
  if (s.empty()) return {};
  int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                              nullptr, 0);
  std::wstring out(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                      out.data(), n);
  return out;
}

std::string Utf8(const std::wstring& s) {
  if (s.empty()) return {};
  int n = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                              nullptr, 0, nullptr, nullptr);
  std::string out(n, '\0');
  WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()),
                      out.data(), n, nullptr, nullptr);
  return out;
}

std::wstring Text(const char* key) {
  auto it = g_strings.find(key);
  return it == g_strings.end() ? Wide(key) : it->second;
}

std::wstring Replace(std::wstring text, const wchar_t* token,
                     const std::wstring& value) {
  size_t at = text.find(token);
  if (at != std::wstring::npos) text.replace(at, wcslen(token), value);
  return text;
}

const EncodableValue* Field(const EncodableMap& map, const char* key) {
  auto it = map.find(EncodableValue(key));
  return it == map.end() ? nullptr : &it->second;
}

bool Confirming() {
  return g_state == State::kConfirm || g_state == State::kSending;
}

// ---------------------------------------------------------------- layout

float Scale() { return g_hwnd ? GetDpiForWindow(g_hwnd) / 96.0f : 1.0f; }

SIZE PanelSize() {
  return Confirming() ? SIZE{340, 206} : SIZE{300, 214};
}

Gdiplus::RectF CloseRect() {
  return Gdiplus::RectF(static_cast<float>(PanelSize().cx - 32), 12, 20, 20);
}
Gdiplus::RectF SendRect() {
  SIZE s = PanelSize();
  return Gdiplus::RectF(static_cast<float>(s.cx - 20 - 76),
                        static_cast<float>(s.cy - 16 - 28), 76, 28);
}
Gdiplus::RectF CancelRect() {
  Gdiplus::RectF send = SendRect();
  return Gdiplus::RectF(send.X - 10 - 76, send.Y, 76, 28);
}
Gdiplus::RectF DestinationRect() {
  return Gdiplus::RectF(20, 94, static_cast<float>(PanelSize().cx - 40), 20);
}

void Place() {
  if (!g_hwnd) return;
  POINT cursor;
  GetCursorPos(&cursor);
  MONITORINFO info{sizeof(info)};
  GetMonitorInfoW(MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST), &info);
  // Move onto the monitor first so GetDpiForWindow reports its DPI.
  SetWindowPos(g_hwnd, HWND_TOPMOST, info.rcWork.right - 1, info.rcWork.top, 1, 1,
               SWP_NOACTIVATE);
  float scale = Scale();
  SIZE size = PanelSize();
  int w = static_cast<int>(size.cx * scale);
  int h = static_cast<int>(size.cy * scale);
  int margin = static_cast<int>(16 * scale);
  SetWindowPos(g_hwnd, HWND_TOPMOST, info.rcWork.right - w - margin,
               info.rcWork.top + margin, w, h, SWP_NOACTIVATE);
}

void Hide() {
  if (!g_hwnd) return;
  KillTimer(g_hwnd, kHideTimer);
  g_state = State::kHidden;
  g_failed = false;
  ShowWindow(g_hwnd, SW_HIDE);
}

void SetState(State state) {
  bool resize = Confirming() != (state == State::kConfirm || state == State::kSending);
  g_state = state;
  if (resize) Place();
  InvalidateRect(g_hwnd, nullptr, FALSE);
}

void ShowIdle() {
  if (!g_hwnd || g_targets.empty()) return;
  g_paths.clear();
  g_failed = false;
  g_state = State::kIdle;
  Place();
  ShowWindow(g_hwnd, SW_SHOWNOACTIVATE);
  InvalidateRect(g_hwnd, nullptr, FALSE);
}

// ---------------------------------------------------------------- painting

const Gdiplus::Color kBlue(255, 0x5B, 0x91, 0xFD);
const Gdiplus::Color kInk(255, 0x1F, 0x23, 0x29);
const Gdiplus::Color kGrey(255, 0x86, 0x90, 0x9C);
const Gdiplus::Color kLine(255, 0xC9, 0xCD, 0xD4);

void RoundRect(Gdiplus::GraphicsPath* path, Gdiplus::RectF r, float radius) {
  float d = radius * 2;
  path->AddArc(r.X, r.Y, d, d, 180, 90);
  path->AddArc(r.GetRight() - d, r.Y, d, d, 270, 90);
  path->AddArc(r.GetRight() - d, r.GetBottom() - d, d, d, 0, 90);
  path->AddArc(r.X, r.GetBottom() - d, d, d, 90, 90);
  path->CloseFigure();
}

void DrawLabel(Gdiplus::Graphics& g, const std::wstring& text, Gdiplus::RectF r,
              float size, int style, Gdiplus::Color color,
              Gdiplus::StringAlignment align = Gdiplus::StringAlignmentNear) {
  Gdiplus::FontFamily family(L"Microsoft YaHei UI");
  Gdiplus::Font font(&family, size, style, Gdiplus::UnitPixel);
  Gdiplus::SolidBrush brush(color);
  Gdiplus::StringFormat format;
  format.SetAlignment(align);
  format.SetLineAlignment(Gdiplus::StringAlignmentCenter);
  format.SetTrimming(Gdiplus::StringTrimmingEllipsisPath);
  format.SetFormatFlags(Gdiplus::StringFormatFlagsNoWrap);
  g.DrawString(text.c_str(), -1, &font, r, &format, &brush);
}

void DrawClose(Gdiplus::Graphics& g) {
  Gdiplus::RectF r = CloseRect();
  Gdiplus::Pen pen(kGrey, 1.4f);
  float c = 5;
  g.DrawLine(&pen, r.X + c, r.Y + c, r.GetRight() - c, r.GetBottom() - c);
  g.DrawLine(&pen, r.GetRight() - c, r.Y + c, r.X + c, r.GetBottom() - c);
}

// A screen with an arrow leaving it, in a 48 x 48 box.
void DrawScreenIcon(Gdiplus::Graphics& g, float x, float y, bool filled,
                    Gdiplus::Color tint) {
  Gdiplus::Pen pen(tint, 2.5f);
  pen.SetStartCap(Gdiplus::LineCapRound);
  pen.SetEndCap(Gdiplus::LineCapRound);
  pen.SetLineJoin(Gdiplus::LineJoinRound);
  Gdiplus::GraphicsPath screen;
  RoundRect(&screen, Gdiplus::RectF(x + 6, y + 16, 36, 24), 4);
  if (filled) {
    Gdiplus::SolidBrush fill(Gdiplus::Color(46, tint.GetR(), tint.GetG(), tint.GetB()));
    g.FillPath(&fill, &screen);
  }
  g.DrawPath(&pen, &screen);
  g.DrawLine(&pen, x + 17, y + 44.5f, x + 31, y + 44.5f);
  g.DrawLine(&pen, x + 24, y + 30, x + 24, y + 5);
  Gdiplus::PointF head[] = {{x + 17, y + 12}, {x + 24, y + 5}, {x + 31, y + 12}};
  g.DrawLines(&pen, head, 3);
}

void DrawButton(Gdiplus::Graphics& g, Gdiplus::RectF r, const std::wstring& text,
                bool primary, bool enabled) {
  Gdiplus::GraphicsPath path;
  RoundRect(&path, r, 6);
  Gdiplus::Color fill = primary ? (enabled ? kBlue : Gdiplus::Color(140, 0x5B, 0x91, 0xFD))
                                : Gdiplus::Color(255, 255, 255, 255);
  Gdiplus::SolidBrush brush(fill);
  g.FillPath(&brush, &path);
  if (!primary) {
    Gdiplus::Pen pen(kLine, 1);
    g.DrawPath(&pen, &path);
  }
  DrawLabel(g, text, r, 13, Gdiplus::FontStyleRegular,
           primary ? Gdiplus::Color(255, 255, 255, 255) : kInk,
           Gdiplus::StringAlignmentCenter);
}

std::wstring Summary() {
  if (g_paths.empty()) return Text("file");
  auto name = [](const std::wstring& path) {
    size_t at = path.find_last_of(L"\\/");
    return at == std::wstring::npos ? path : path.substr(at + 1);
  };
  if (g_paths.size() == 1) return name(g_paths[0]);
  return Replace(Replace(Text("summary"), L"{0}", name(g_paths[0])), L"{1}",
                 std::to_wstring(g_paths.size()));
}

void Paint(HDC hdc) {
  RECT client;
  GetClientRect(g_hwnd, &client);
  Gdiplus::Bitmap buffer(client.right, client.bottom, PixelFormat32bppARGB);
  Gdiplus::Graphics g(&buffer);
  g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
  g.SetTextRenderingHint(Gdiplus::TextRenderingHintClearTypeGridFit);
  g.Clear(Gdiplus::Color(255, 255, 255, 255));
  float scale = Scale();
  g.ScaleTransform(scale, scale);
  SIZE size = PanelSize();

  if (!Confirming()) {
    HICON icon = static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr),
                                               MAKEINTRESOURCEW(kAppIconId), IMAGE_ICON,
                                               static_cast<int>(18 * scale),
                                               static_cast<int>(18 * scale), 0));
    if (icon) {
      HDC dc = g.GetHDC();
      DrawIconEx(dc, static_cast<int>(16 * scale), static_cast<int>(13 * scale), icon,
                 static_cast<int>(18 * scale), static_cast<int>(18 * scale), 0, nullptr,
                 DI_NORMAL);
      g.ReleaseHDC(dc);
      DestroyIcon(icon);
    }
    DrawLabel(g, Text("app"), Gdiplus::RectF(40, 13, 200, 18), 13,
             Gdiplus::FontStyleBold, kInk);
    DrawClose(g);
    bool ready = g_state == State::kReady;
    Gdiplus::GraphicsPath zone;
    RoundRect(&zone, Gdiplus::RectF(12, 44, static_cast<float>(size.cx - 24),
                                    static_cast<float>(size.cy - 56)), 8);
    if (ready) {
      Gdiplus::SolidBrush fill(Gdiplus::Color(20, 0x5B, 0x91, 0xFD));
      g.FillPath(&fill, &zone);
    }
    Gdiplus::Pen dash(ready ? kBlue : kLine, 1);
    Gdiplus::REAL pattern[] = {4, 3};
    dash.SetDashPattern(pattern, 2);
    g.DrawPath(&dash, &zone);
    DrawScreenIcon(g, (size.cx - 48) / 2.0f, 66, ready, ready ? kBlue : kGrey);
    DrawLabel(g, Text(ready ? "ready" : "compact"),
             Gdiplus::RectF(16, 124, static_cast<float>(size.cx - 32), 22), 13,
             Gdiplus::FontStyleBold, ready ? kBlue : kInk, Gdiplus::StringAlignmentCenter);
    DrawLabel(g, Text("hint"),
             Gdiplus::RectF(16, 148, static_cast<float>(size.cx - 32), 18), 11,
             Gdiplus::FontStyleRegular, kGrey, Gdiplus::StringAlignmentCenter);
  } else {
    DrawLabel(g, Text("sendTo"), Gdiplus::RectF(20, 12, 240, 28), 14,
             Gdiplus::FontStyleBold, kInk);
    DrawClose(g);
    if (!g_paths.empty()) {
      SHFILEINFOW info{};
      if (SHGetFileInfoW(g_paths[0].c_str(), 0, &info, sizeof(info),
                         SHGFI_ICON | SHGFI_LARGEICON) && info.hIcon) {
        HDC dc = g.GetHDC();
        DrawIconEx(dc, static_cast<int>(20 * scale), static_cast<int>(48 * scale),
                   info.hIcon, static_cast<int>(32 * scale), static_cast<int>(32 * scale),
                   0, nullptr, DI_NORMAL);
        g.ReleaseHDC(dc);
        DestroyIcon(info.hIcon);
      }
    }
    DrawLabel(g, Summary(), Gdiplus::RectF(62, 48, static_cast<float>(size.cx - 82), 32),
             13, Gdiplus::FontStyleBold, kInk);
    std::wstring destination = Replace(
        Text("destination"), L"{0}",
        g_selected < g_targets.size() ? g_targets[g_selected].name : L"");
    if (g_targets.size() > 1) destination += L"  ▾";
    DrawLabel(g, destination, DestinationRect(), 12, Gdiplus::FontStyleRegular,
             g_targets.size() > 1 ? kBlue : kGrey);
    DrawLabel(g, Text("path"),
             Gdiplus::RectF(20, 116, static_cast<float>(size.cx - 40), 20), 12,
             Gdiplus::FontStyleRegular, kGrey);
    if (g_failed && g_state == State::kConfirm) {
      DrawLabel(g, Text("failed"), Gdiplus::RectF(20, SendRect().Y, CancelRect().X - 28, 28),
               12, Gdiplus::FontStyleRegular, Gdiplus::Color(255, 0xF5, 0x3F, 0x3F));
    }
    DrawButton(g, CancelRect(), Text("cancel"), false, true);
    DrawButton(g, SendRect(), Text(g_state == State::kSending ? "sending" : "send"), true,
               g_state == State::kConfirm);
  }
  Gdiplus::Graphics screen(hdc);
  screen.DrawImage(&buffer, 0, 0);
}

// ---------------------------------------------------------------- actions

void Send() {
  if (g_state != State::kConfirm || g_selected >= g_targets.size() || !g_channel) return;
  EncodableList paths;
  for (const auto& path : g_paths) paths.emplace_back(Utf8(path));
  EncodableMap args{{EncodableValue("conn"), EncodableValue(g_targets[g_selected].conn)},
                    {EncodableValue("paths"), EncodableValue(paths)}};
  g_failed = false;
  SetState(State::kSending);
  auto finish = [](bool ok) {
    if (g_state != State::kSending) return;
    if (ok) {
      Hide();
    } else {
      g_failed = true;
      SetState(State::kConfirm);
    }
  };
  g_channel->InvokeMethod(
      "send", std::make_unique<EncodableValue>(args),
      std::make_unique<flutter::MethodResultFunctions<EncodableValue>>(
          [finish](const EncodableValue* reply) {
            const bool* ok = reply ? std::get_if<bool>(reply) : nullptr;
            finish(ok && *ok);
          },
          [finish](const std::string&, const std::string&, const EncodableValue*) {
            finish(false);
          },
          [finish]() { finish(false); }));
}

void ChooseTarget() {
  HMENU menu = CreatePopupMenu();
  for (size_t i = 0; i < g_targets.size(); ++i) {
    AppendMenuW(menu, MF_STRING | (i == g_selected ? MF_CHECKED : 0),
                static_cast<UINT_PTR>(i + 1), g_targets[i].name.c_str());
  }
  POINT pt;
  GetCursorPos(&pt);
  int chosen = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY, pt.x, pt.y, 0,
                              g_hwnd, nullptr);
  DestroyMenu(menu);
  if (chosen > 0) {
    g_selected = static_cast<size_t>(chosen - 1);
    InvalidateRect(g_hwnd, nullptr, FALSE);
  }
}

void Click(int x, int y) {
  float scale = Scale();
  Gdiplus::PointF pt(x / scale, y / scale);
  if (CloseRect().Contains(pt)) {
    Hide();
  } else if (Confirming()) {
    if (CancelRect().Contains(pt)) {
      Hide();
    } else if (SendRect().Contains(pt)) {
      Send();
    } else if (g_targets.size() > 1 && g_state == State::kConfirm &&
               DestinationRect().Contains(pt)) {
      ChooseTarget();
    }
  }
}

// ---------------------------------------------------------------- dropping

bool HasFiles(IDataObject* data) {
  FORMATETC format{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
  return data && data->QueryGetData(&format) == S_OK;
}

class DropTarget : public IDropTarget {
 public:
  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** out) override {
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *out = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++refs_; }
  ULONG STDMETHODCALLTYPE Release() override { return --refs_; }  // static lifetime

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data, DWORD, POINTL,
                                      DWORD* effect) override {
    accepts_ = (g_state == State::kIdle || g_state == State::kReady) &&
               !g_targets.empty() && HasFiles(data);
    if (accepts_) SetState(State::kReady);
    *effect = accepts_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragOver(DWORD, POINTL, DWORD* effect) override {
    *effect = accepts_ && g_state == State::kReady ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (g_state == State::kReady) SetState(State::kIdle);
    accepts_ = false;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data, DWORD, POINTL,
                                 DWORD* effect) override {
    *effect = DROPEFFECT_NONE;
    if (!accepts_ || g_state != State::kReady) return S_OK;
    accepts_ = false;
    FORMATETC format{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM medium{};
    if (FAILED(data->GetData(&format, &medium))) return S_OK;
    std::vector<std::wstring> paths;
    if (auto drop = static_cast<HDROP>(GlobalLock(medium.hGlobal))) {
      UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; ++i) {
        UINT length = DragQueryFileW(drop, i, nullptr, 0);
        std::wstring path(length, L'\0');
        DragQueryFileW(drop, i, path.data(), length + 1);
        if (!path.empty()) paths.push_back(path);
      }
      GlobalUnlock(medium.hGlobal);
    }
    ReleaseStgMedium(&medium);
    if (paths.empty()) {
      SetState(State::kIdle);
      return S_OK;
    }
    g_paths = std::move(paths);
    g_selected = 0;
    g_failed = false;
    KillTimer(g_hwnd, kHideTimer);
    SetState(State::kConfirm);
    *effect = DROPEFFECT_COPY;
    return S_OK;
  }

 private:
  ULONG refs_ = 1;
  bool accepts_ = false;
};

DropTarget g_drop_target;

// ---------------------------------------------------------------- watching

LRESULT CALLBACK MouseHook(int code, WPARAM wparam, LPARAM lparam) {
  if (code == HC_ACTION && g_hwnd) {
    const auto* mouse = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
    switch (wparam) {
      case WM_LBUTTONDOWN: {
        g_button = true;
        g_signaled = false;
        g_down = mouse->pt;
        HWND under = WindowFromPoint(mouse->pt);
        DWORD pid = 0;
        g_down_thread = under ? GetWindowThreadProcessId(under, &pid) : 0;
        if (pid == GetCurrentProcessId()) g_down_thread = 0;
        break;
      }
      case WM_MOUSEMOVE:
        if (g_button && !g_signaled && g_down_thread &&
            (abs(mouse->pt.x - g_down.x) > GetSystemMetrics(SM_CXDRAG) ||
             abs(mouse->pt.y - g_down.y) > GetSystemMetrics(SM_CYDRAG))) {
          GUITHREADINFO info{sizeof(info)};
          if (GetGUIThreadInfo(g_down_thread, &info) && info.hwndCapture &&
              !IsWindowVisible(info.hwndCapture)) {
            g_signaled = true;
            PostMessageW(g_hwnd, kDragBegin, 0, 0);
          }
        }
        break;
      case WM_LBUTTONUP:
        if (g_button) {
          g_button = false;
          PostMessageW(g_hwnd, kDragEnd, 0, 0);
        }
        break;
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

void Watch(bool on) {
  if (on && !g_hook) {
    g_hook = SetWindowsHookExW(WH_MOUSE_LL, MouseHook, GetModuleHandleW(nullptr), 0);
  } else if (!on && g_hook) {
    UnhookWindowsHookEx(g_hook);
    g_hook = nullptr;
    g_button = false;
  }
}

LRESULT CALLBACK WndProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  switch (message) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      HDC hdc = BeginPaint(hwnd, &ps);
      Paint(hdc);
      EndPaint(hwnd, &ps);
      return 0;
    }
    case WM_LBUTTONUP:
      Click(static_cast<short>(LOWORD(lparam)), static_cast<short>(HIWORD(lparam)));
      return 0;
    case WM_DPICHANGED:
      if (g_state != State::kHidden) Place();
      return 0;
    case kDragBegin:
      if (g_enabled && g_state == State::kHidden) ShowIdle();
      return 0;
    case kDragEnd:
      // The drop, if any, lands just after the button is released.
      if (g_state == State::kIdle || g_state == State::kReady) {
        SetTimer(hwnd, kHideTimer, 300, nullptr);
      }
      return 0;
    case WM_TIMER:
      if (wparam == kHideTimer) {
        KillTimer(hwnd, kHideTimer);
        if (g_state == State::kIdle || g_state == State::kReady) Hide();
        return 0;
      }
      break;
  }
  return DefWindowProcW(hwnd, message, wparam, lparam);
}

bool EnsureWindow() {
  if (g_hwnd) return true;
  Gdiplus::GdiplusStartupInput input;
  if (!g_gdiplus && Gdiplus::GdiplusStartup(&g_gdiplus, &input, nullptr) != Gdiplus::Ok) {
    return false;
  }
  HINSTANCE instance = GetModuleHandleW(nullptr);
  WNDCLASSEXW wc{sizeof(wc)};
  wc.style = CS_DROPSHADOW;
  wc.lpfnWndProc = WndProc;
  wc.hInstance = instance;
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.lpszClassName = kClassName;
  RegisterClassExW(&wc);
  g_hwnd = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, kClassName,
                           L"", WS_POPUP, 0, 0, 300, 214, nullptr, nullptr, instance,
                           nullptr);
  if (!g_hwnd) return false;
  DWORD corner = 2;  // DWMWCP_ROUND (Windows 11; ignored before)
  DwmSetWindowAttribute(g_hwnd, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, &corner,
                        sizeof(corner));
  OleInitialize(nullptr);
  RegisterDragDrop(g_hwnd, &g_drop_target);
  return true;
}

void Configure(const EncodableMap& args) {
  if (const auto* strings = Field(args, "strings")) {
    if (const auto* map = std::get_if<EncodableMap>(strings)) {
      for (const auto& [key, value] : *map) {
        const auto* k = std::get_if<std::string>(&key);
        const auto* v = std::get_if<std::string>(&value);
        if (k && v) g_strings[*k] = Wide(*v);
      }
    }
  }
  g_targets.clear();
  if (const auto* targets = Field(args, "targets")) {
    if (const auto* list = std::get_if<EncodableList>(targets)) {
      for (const auto& item : *list) {
        const auto* map = std::get_if<EncodableMap>(&item);
        if (!map) continue;
        const auto* conn = Field(*map, "conn");
        const auto* name = Field(*map, "name");
        if (!conn) continue;
        int64_t id = 0;
        if (const auto* i32 = std::get_if<int32_t>(conn)) {
          id = *i32;
        } else if (const auto* i64 = std::get_if<int64_t>(conn)) {
          id = *i64;
        } else {
          continue;
        }
        const auto* text = name ? std::get_if<std::string>(name) : nullptr;
        g_targets.push_back({id, text ? Wide(*text) : std::wstring()});
      }
    }
  }
  const auto* enabled = Field(args, "enabled");
  g_enabled = enabled && std::get_if<bool>(enabled) && *std::get_if<bool>(enabled) &&
              !g_targets.empty() && EnsureWindow();
  Watch(g_enabled);
  if (!g_enabled) {
    Hide();
  } else {
    if (g_selected >= g_targets.size()) g_selected = 0;
    if (g_state != State::kHidden) InvalidateRect(g_hwnd, nullptr, FALSE);
  }
}

}  // namespace

void Attach(flutter::BinaryMessenger* messenger) {
  if (g_channel || !messenger) return;
  g_channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "mydesk/drag_overlay", &flutter::StandardMethodCodec::GetInstance());
  g_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        if (call.method_name() != "configure") {
          result->NotImplemented();
          return;
        }
        const auto* args = call.arguments()
                               ? std::get_if<EncodableMap>(call.arguments())
                               : nullptr;
        if (args) Configure(*args);
        result->Success(EncodableValue(true));
      });
}

}  // namespace md_drag_overlay
