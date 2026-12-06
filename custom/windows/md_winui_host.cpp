#include "md_winui_host.h"

#include <knownfolders.h>
#include <shlobj.h>

#include <cstring>
#include <string_view>

namespace {

using GetDpiForWindowFn = UINT(WINAPI*)(HWND);

UINT QueryWindowDpi(HWND hwnd) {
  HMODULE user32 = GetModuleHandleW(L"user32.dll");
  if (user32) {
    auto fn = reinterpret_cast<GetDpiForWindowFn>(
        GetProcAddress(user32, "GetDpiForWindow"));
    if (fn) {
      UINT dpi = fn(hwnd);
      if (dpi > 0) {
        return dpi;
      }
    }
  }
  HDC dc = GetDC(hwnd);
  if (dc) {
    int dpi = GetDeviceCaps(dc, LOGPIXELSX);
    ReleaseDC(hwnd, dc);
    if (dpi > 0) {
      return static_cast<UINT>(dpi);
    }
  }
  return 96;
}

std::string_view TrimAscii(std::string_view text) {
  while (!text.empty() &&
         (text.front() == ' ' || text.front() == '\t' ||
          text.front() == '\r' || text.front() == '\n')) {
    text.remove_prefix(1);
  }
  while (!text.empty() &&
         (text.back() == ' ' || text.back() == '\t' ||
          text.back() == '\r' || text.back() == '\n')) {
    text.remove_suffix(1);
  }
  return text;
}

std::string_view StripMatchingQuotes(std::string_view text) {
  if (text.size() >= 2) {
    char first = text.front();
    char last = text.back();
    if ((first == '\'' && last == '\'') || (first == '"' && last == '"')) {
      return text.substr(1, text.size() - 2);
    }
  }
  return text;
}

bool ReadSmallFileUtf8(const std::wstring& path, std::string* out) {
  if (!out) {
    return false;
  }
  HANDLE file = CreateFileW(path.c_str(), GENERIC_READ,
                            FILE_SHARE_READ | FILE_SHARE_WRITE |
                                FILE_SHARE_DELETE,
                            nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL,
                            nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    return false;
  }

  LARGE_INTEGER size{};
  constexpr LONGLONG kMaxConfigBytes = 1024 * 1024;
  if (!GetFileSizeEx(file, &size) || size.QuadPart <= 0 ||
      size.QuadPart > kMaxConfigBytes) {
    CloseHandle(file);
    return false;
  }

  std::string buffer(static_cast<size_t>(size.QuadPart), '\0');
  DWORD total_read = 0;
  DWORD target = static_cast<DWORD>(size.QuadPart);
  while (total_read < target) {
    DWORD chunk = 0;
    if (!ReadFile(file, buffer.data() + total_read, target - total_read, &chunk,
                  nullptr) ||
        chunk == 0) {
      break;
    }
    total_read += chunk;
  }
  CloseHandle(file);
  buffer.resize(total_read);
  *out = std::move(buffer);
  return !out->empty();
}

std::wstring GetExecutableDirectory() {
  std::wstring path(MAX_PATH, L'\0');
  for (;;) {
    DWORD len = GetModuleFileNameW(nullptr, path.data(),
                                   static_cast<DWORD>(path.size()));
    if (len == 0) {
      return {};
    }
    if (len < path.size()) {
      path.resize(len);
      break;
    }
    if (path.size() >= 32768) {
      return {};
    }
    path.resize(path.size() * 2);
  }
  size_t slash = path.find_last_of(L"\\/");
  if (slash == std::wstring::npos) {
    return {};
  }
  return path.substr(0, slash + 1);
}

}  // namespace

MdWinuiHost::~MdWinuiHost() {
  Shutdown();
}

bool MdWinuiHost::IsDisabledInLocalToml(const std::string& content) {
  std::string_view remaining(content);
  if (remaining.size() >= 3 &&
      static_cast<unsigned char>(remaining[0]) == 0xEF &&
      static_cast<unsigned char>(remaining[1]) == 0xBB &&
      static_cast<unsigned char>(remaining[2]) == 0xBF) {
    remaining.remove_prefix(3);
  }

  bool in_options = false;
  while (!remaining.empty()) {
    size_t nl = remaining.find('\n');
    std::string_view line =
        (nl == std::string_view::npos) ? remaining : remaining.substr(0, nl);
    if (nl == std::string_view::npos) {
      remaining = {};
    } else {
      remaining.remove_prefix(nl + 1);
    }

    line = TrimAscii(line);
    if (line.empty() || line.front() == '#') {
      continue;
    }

    if (line.front() == '[') {
      size_t close = line.find(']');
      if (close != std::string_view::npos) {
        std::string_view section = TrimAscii(line.substr(1, close - 1));
        in_options = (section == "options");
      }
      continue;
    }

    if (!in_options) {
      continue;
    }

    size_t eq = line.find('=');
    if (eq == std::string_view::npos) {
      continue;
    }

    std::string_view key = StripMatchingQuotes(TrimAscii(line.substr(0, eq)));
    if (key != "md-native-shell") {
      continue;
    }

    std::string_view value = TrimAscii(line.substr(eq + 1));
    if (!value.empty() && (value.front() == '\'' || value.front() == '"')) {
      char quote = value.front();
      size_t end_quote = value.find(quote, 1);
      if (end_quote != std::string_view::npos) {
        value = value.substr(1, end_quote - 1);
      }
    } else {
      size_t comment = value.find('#');
      if (comment != std::string_view::npos) {
        value = TrimAscii(value.substr(0, comment));
      }
    }
    return value == "N";
  }

  return false;
}

bool MdWinuiHost::IsDisabledByLocalConfig(const wchar_t* app_name) {
  if (!app_name || !*app_name) {
    return false;
  }
  PWSTR appdata = nullptr;
  HRESULT hr =
      SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr, &appdata);
  if (FAILED(hr) || !appdata) {
    return false;
  }

  std::wstring config_path(appdata);
  CoTaskMemFree(appdata);

  config_path += L"\\";
  config_path += app_name;
  config_path += L"\\config\\";
  config_path += app_name;
  config_path += L"_local.toml";

  std::string content;
  if (!ReadSmallFileUtf8(config_path, &content)) {
    return false;
  }
  return IsDisabledInLocalToml(content);
}

bool MdWinuiHost::Attach(HWND host_hwnd, const wchar_t* app_name) {
  Shutdown();

  if (!host_hwnd || !IsWindow(host_hwnd)) {
    return false;
  }
  if (IsDisabledByLocalConfig(app_name)) {
    OutputDebugStringA("mydesk: md-native-shell=N, skipping md_winui.dll.\n");
    return false;
  }

  std::wstring dir = GetExecutableDirectory();
  if (dir.empty()) {
    return false;
  }
  std::wstring dll_path = dir + L"md_winui.dll";

  module_ = LoadLibraryExW(dll_path.c_str(), nullptr,
                           LOAD_WITH_ALTERED_SEARCH_PATH);
  if (!module_) {
    OutputDebugStringA("mydesk: md_winui.dll not loaded; using Flutter UI.\n");
    return false;
  }

  init_fn_ =
      reinterpret_cast<md_winui_init_fn>(GetProcAddress(module_, "md_winui_init"));
  attach_fn_ = reinterpret_cast<md_winui_attach_fn>(
      GetProcAddress(module_, "md_winui_attach"));
  layout_fn_ = reinterpret_cast<md_winui_layout_fn>(
      GetProcAddress(module_, "md_winui_layout"));
  set_event_callback_fn_ = reinterpret_cast<md_winui_set_event_callback_fn>(
      GetProcAddress(module_, "md_winui_set_event_callback"));
  call_fn_ =
      reinterpret_cast<md_winui_call_fn>(GetProcAddress(module_, "md_winui_call"));
  free_fn_ =
      reinterpret_cast<md_winui_free_fn>(GetProcAddress(module_, "md_winui_free"));
  pretranslate_fn_ = reinterpret_cast<md_winui_pretranslate_fn>(
      GetProcAddress(module_, "md_winui_pretranslate"));
  shutdown_fn_ = reinterpret_cast<md_winui_shutdown_fn>(
      GetProcAddress(module_, "md_winui_shutdown"));

  if (!init_fn_ || !attach_fn_ || !layout_fn_ || !set_event_callback_fn_ ||
      !call_fn_ || !free_fn_ || !pretranslate_fn_ || !shutdown_fn_) {
    OutputDebugStringA("mydesk: md_winui.dll missing required exports.\n");
    Shutdown();
    return false;
  }

  if (init_fn_() == 0) {
    OutputDebugStringA("mydesk: md_winui_init() failed; using Flutter UI.\n");
    Shutdown();
    return false;
  }

  set_event_callback_fn_(&MdWinuiHost::OnWinuiEvent, this);
  island_hwnd_ = attach_fn_(host_hwnd);
  if (!island_hwnd_) {
    OutputDebugStringA("mydesk: md_winui_attach() failed; using Flutter UI.\n");
    Shutdown();
    return false;
  }

  host_hwnd_ = host_hwnd;
  return true;
}

void MdWinuiHost::Layout(int x, int y, int width, int height) {
  if (!IsAttached() || !layout_fn_) {
    return;
  }
  layout_fn_(x, y, width, height);
}

bool MdWinuiHost::PreTranslateMessage(MSG* msg) const {
  if (!IsAttached() || !pretranslate_fn_ || !msg) {
    return false;
  }
  return pretranslate_fn_(msg) != 0;
}

void MdWinuiHost::Shutdown() {
  take_focus_handler_ = nullptr;

  if (set_event_callback_fn_) {
    set_event_callback_fn_(nullptr, nullptr);
  }
  if (shutdown_fn_) {
    shutdown_fn_();
  }
  if (module_) {
    FreeLibrary(module_);
    module_ = nullptr;
  }

  host_hwnd_ = nullptr;
  island_hwnd_ = nullptr;
  init_fn_ = nullptr;
  attach_fn_ = nullptr;
  layout_fn_ = nullptr;
  set_event_callback_fn_ = nullptr;
  call_fn_ = nullptr;
  free_fn_ = nullptr;
  pretranslate_fn_ = nullptr;
  shutdown_fn_ = nullptr;
}

int MdWinuiHost::SidebarPixelWidth(HWND host_hwnd, int client_width) const {
  if (!IsAttached() || client_width <= 0) {
    return 0;
  }
  UINT dpi = QueryWindowDpi(host_hwnd ? host_hwnd : host_hwnd_);
  int width = MulDiv(kSidebarLogicalWidth, static_cast<int>(dpi), 96);
  if (width < 0) {
    return 0;
  }
  if (width > client_width) {
    return client_width;
  }
  return width;
}

bool MdWinuiHost::IsFocusInIsland() const {
  if (!island_hwnd_) {
    return false;
  }
  HWND focused = GetFocus();
  if (!focused) {
    return false;
  }
  return focused == island_hwnd_ || IsChild(island_hwnd_, focused) != FALSE;
}

bool MdWinuiHost::IsScreenPointInIsland(POINT screen_pt) const {
  if (!island_hwnd_) {
    return false;
  }
  RECT rect{};
  if (!GetWindowRect(island_hwnd_, &rect)) {
    return false;
  }
  return PtInRect(&rect, screen_pt) != FALSE;
}

void MdWinuiHost::SetTakeFocusHandler(std::function<void()> handler) {
  take_focus_handler_ = std::move(handler);
}

// static
void MdWinuiHost::OnWinuiEvent(const char* event_name,
                               const char* /*json_payload*/,
                               void* ctx) {
  auto* self = static_cast<MdWinuiHost*>(ctx);
  if (!self || !event_name) {
    return;
  }
  if (std::strcmp(event_name, "takeFocus") == 0 && self->take_focus_handler_) {
    self->take_focus_handler_();
  }
}
