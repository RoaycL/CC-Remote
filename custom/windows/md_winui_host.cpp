#include "md_winui_host.h"

#include "md_windows_version.h"
#include "../native_core/ffi.h"

#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <flutter_messenger.h>
#include <flutter_plugin_registrar.h>
#include <flutter_windows.h>

#include <commctrl.h>
#include <knownfolders.h>
#include <shlobj.h>

#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <memory>
#include <optional>
#include <unordered_map>
#include <utility>

#pragma comment(lib, "comctl32.lib")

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

void AppendJsonEscaped(std::string_view input, std::string* out) {
  out->push_back('"');
  for (unsigned char c : input) {
    switch (c) {
      case '"':
        *out += "\\\"";
        break;
      case '\\':
        *out += "\\\\";
        break;
      case '\b':
        *out += "\\b";
        break;
      case '\f':
        *out += "\\f";
        break;
      case '\n':
        *out += "\\n";
        break;
      case '\r':
        *out += "\\r";
        break;
      case '\t':
        *out += "\\t";
        break;
      default:
        if (c < 0x20) {
          char hex[7];
          std::snprintf(hex, sizeof(hex), "\\u%04x", c);
          *out += hex;
        } else {
          out->push_back(static_cast<char>(c));
        }
        break;
    }
  }
  out->push_back('"');
}

void AppendEncodableJson(const flutter::EncodableValue& value,
                         std::string* out) {
  if (value.IsNull()) {
    *out += "null";
    return;
  }
  if (const auto* b = std::get_if<bool>(&value)) {
    *out += (*b ? "true" : "false");
    return;
  }
  if (const auto* i32 = std::get_if<int32_t>(&value)) {
    *out += std::to_string(*i32);
    return;
  }
  if (const auto* i64 = std::get_if<int64_t>(&value)) {
    *out += std::to_string(*i64);
    return;
  }
  if (const auto* d = std::get_if<double>(&value)) {
    if (!std::isfinite(*d)) {
      *out += "null";
      return;
    }
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%.17g", *d);
    for (char* p = buf; *p != '\0'; ++p) {
      if (*p == ',') {
        *p = '.';
      }
    }
    *out += buf;
    return;
  }
  if (const auto* s = std::get_if<std::string>(&value)) {
    AppendJsonEscaped(*s, out);
    return;
  }
  if (const auto* bytes = std::get_if<std::vector<uint8_t>>(&value)) {
    out->push_back('"');
    *out += MdWinuiHost::Base64Encode(bytes->data(), bytes->size());
    out->push_back('"');
    return;
  }
  if (const auto* i32s = std::get_if<std::vector<int32_t>>(&value)) {
    out->push_back('[');
    for (size_t i = 0; i < i32s->size(); ++i) {
      if (i > 0) out->push_back(',');
      *out += std::to_string((*i32s)[i]);
    }
    out->push_back(']');
    return;
  }
  if (const auto* i64s = std::get_if<std::vector<int64_t>>(&value)) {
    out->push_back('[');
    for (size_t i = 0; i < i64s->size(); ++i) {
      if (i > 0) out->push_back(',');
      *out += std::to_string((*i64s)[i]);
    }
    out->push_back(']');
    return;
  }
  if (const auto* list = std::get_if<flutter::EncodableList>(&value)) {
    out->push_back('[');
    for (size_t i = 0; i < list->size(); ++i) {
      if (i > 0) out->push_back(',');
      AppendEncodableJson((*list)[i], out);
    }
    out->push_back(']');
    return;
  }
  if (const auto* map = std::get_if<flutter::EncodableMap>(&value)) {
    out->push_back('{');
    bool first = true;
    for (const auto& kv : *map) {
      const auto* key = std::get_if<std::string>(&kv.first);
      if (!key) {
        continue;
      }
      if (!first) out->push_back(',');
      first = false;
      AppendJsonEscaped(*key, out);
      out->push_back(':');
      AppendEncodableJson(kv.second, out);
    }
    out->push_back('}');
    return;
  }
  *out += "null";
}

void AppendUtf8CodePoint(uint32_t cp, std::string* out) {
  if (cp <= 0x7F) {
    out->push_back(static_cast<char>(cp));
  } else if (cp <= 0x7FF) {
    out->push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp <= 0xFFFF) {
    out->push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp <= 0x10FFFF) {
    out->push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  }
}

class EncodableJsonParser {
 public:
  explicit EncodableJsonParser(std::string_view src) : src_(src) {}

  bool Parse(flutter::EncodableValue* out) {
    SkipWs();
    if (!ParseValue(out, 0)) {
      return false;
    }
    SkipWs();
    return pos_ == src_.size();
  }

 private:
  static constexpr int kMaxDepth = 32;

  void SkipWs() {
    while (pos_ < src_.size()) {
      char c = src_[pos_];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        ++pos_;
      } else {
        break;
      }
    }
  }

  bool Consume(std::string_view lit) {
    if (src_.substr(pos_, lit.size()) == lit) {
      pos_ += lit.size();
      return true;
    }
    return false;
  }

  bool ParseHex4(uint16_t* out) {
    if (pos_ + 4 > src_.size()) {
      return false;
    }
    uint16_t val = 0;
    for (int i = 0; i < 4; ++i) {
      char c = src_[pos_ + i];
      uint16_t d = 0;
      if (c >= '0' && c <= '9') {
        d = static_cast<uint16_t>(c - '0');
      } else if (c >= 'a' && c <= 'f') {
        d = static_cast<uint16_t>(10 + (c - 'a'));
      } else if (c >= 'A' && c <= 'F') {
        d = static_cast<uint16_t>(10 + (c - 'A'));
      } else {
        return false;
      }
      val = static_cast<uint16_t>((val << 4) | d);
    }
    pos_ += 4;
    *out = val;
    return true;
  }

  bool ParseString(std::string* out) {
    if (pos_ >= src_.size() || src_[pos_] != '"') {
      return false;
    }
    ++pos_;
    out->clear();
    while (pos_ < src_.size()) {
      char c = src_[pos_++];
      if (c == '"') {
        return true;
      }
      if (static_cast<unsigned char>(c) < 0x20) {
        return false;
      }
      if (c != '\\') {
        out->push_back(c);
        continue;
      }
      if (pos_ >= src_.size()) {
        return false;
      }
      char esc = src_[pos_++];
      switch (esc) {
        case '"':
          out->push_back('"');
          break;
        case '\\':
          out->push_back('\\');
          break;
        case '/':
          out->push_back('/');
          break;
        case 'b':
          out->push_back('\b');
          break;
        case 'f':
          out->push_back('\f');
          break;
        case 'n':
          out->push_back('\n');
          break;
        case 'r':
          out->push_back('\r');
          break;
        case 't':
          out->push_back('\t');
          break;
        case 'u': {
          uint16_t u1 = 0;
          if (!ParseHex4(&u1)) return false;
          uint32_t cp = u1;
          if (u1 >= 0xD800 && u1 <= 0xDBFF) {
            if (pos_ + 2 <= src_.size() && src_[pos_] == '\\' &&
                src_[pos_ + 1] == 'u') {
              pos_ += 2;
              uint16_t u2 = 0;
              if (!ParseHex4(&u2) || u2 < 0xDC00 || u2 > 0xDFFF) return false;
              cp = 0x10000u +
                   ((static_cast<uint32_t>(u1 - 0xD800) << 10) |
                    static_cast<uint32_t>(u2 - 0xDC00));
            } else {
              return false;
            }
          }
          AppendUtf8CodePoint(cp, out);
          break;
        }
        default:
          return false;
      }
    }
    return false;
  }

  bool ParseNumber(flutter::EncodableValue* out) {
    size_t start = pos_;
    if (pos_ < src_.size() && src_[pos_] == '-') ++pos_;
    if (pos_ >= src_.size()) return false;
    if (src_[pos_] == '0') {
      ++pos_;
    } else if (src_[pos_] >= '1' && src_[pos_] <= '9') {
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    } else {
      return false;
    }

    bool is_float = false;
    if (pos_ < src_.size() && src_[pos_] == '.') {
      is_float = true;
      ++pos_;
      if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
        return false;
      }
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    }
    if (pos_ < src_.size() && (src_[pos_] == 'e' || src_[pos_] == 'E')) {
      is_float = true;
      ++pos_;
      if (pos_ < src_.size() && (src_[pos_] == '+' || src_[pos_] == '-')) {
        ++pos_;
      }
      if (pos_ >= src_.size() || src_[pos_] < '0' || src_[pos_] > '9') {
        return false;
      }
      while (pos_ < src_.size() && src_[pos_] >= '0' && src_[pos_] <= '9') {
        ++pos_;
      }
    }

    std::string token(src_.substr(start, pos_ - start));
    char* end = nullptr;
    if (!is_float) {
      long long iv = std::strtoll(token.c_str(), &end, 10);
      if (end && *end == '\0') {
        if (iv >= std::numeric_limits<int32_t>::min() &&
            iv <= std::numeric_limits<int32_t>::max()) {
          *out = flutter::EncodableValue(static_cast<int32_t>(iv));
        } else {
          *out = flutter::EncodableValue(static_cast<int64_t>(iv));
        }
        return true;
      }
    }
    double dv = std::strtod(token.c_str(), &end);
    if (!end || *end != '\0' || !std::isfinite(dv)) {
      return false;
    }
    *out = flutter::EncodableValue(dv);
    return true;
  }

  bool ParseValue(flutter::EncodableValue* out, int depth) {
    if (depth > kMaxDepth || pos_ >= src_.size()) {
      return false;
    }
    char c = src_[pos_];
    if (c == '"') {
      std::string s;
      if (!ParseString(&s)) return false;
      *out = flutter::EncodableValue(std::move(s));
      return true;
    }
    if (c == '{') {
      ++pos_;
      flutter::EncodableMap map;
      SkipWs();
      if (pos_ < src_.size() && src_[pos_] == '}') {
        ++pos_;
        *out = flutter::EncodableValue(std::move(map));
        return true;
      }
      while (true) {
        SkipWs();
        std::string key;
        if (!ParseString(&key)) return false;
        SkipWs();
        if (pos_ >= src_.size() || src_[pos_] != ':') return false;
        ++pos_;
        SkipWs();
        flutter::EncodableValue val;
        if (!ParseValue(&val, depth + 1)) return false;
        map.emplace(flutter::EncodableValue(std::move(key)), std::move(val));
        SkipWs();
        if (pos_ >= src_.size()) return false;
        if (src_[pos_] == '}') {
          ++pos_;
          *out = flutter::EncodableValue(std::move(map));
          return true;
        }
        if (src_[pos_] != ',') return false;
        ++pos_;
      }
    }
    if (c == '[') {
      ++pos_;
      flutter::EncodableList list;
      SkipWs();
      if (pos_ < src_.size() && src_[pos_] == ']') {
        ++pos_;
        *out = flutter::EncodableValue(std::move(list));
        return true;
      }
      while (true) {
        SkipWs();
        flutter::EncodableValue elem;
        if (!ParseValue(&elem, depth + 1)) return false;
        list.push_back(std::move(elem));
        SkipWs();
        if (pos_ >= src_.size()) return false;
        if (src_[pos_] == ']') {
          ++pos_;
          *out = flutter::EncodableValue(std::move(list));
          return true;
        }
        if (src_[pos_] != ',') return false;
        ++pos_;
      }
    }
    if (c == 't' && Consume("true")) {
      *out = flutter::EncodableValue(true);
      return true;
    }
    if (c == 'f' && Consume("false")) {
      *out = flutter::EncodableValue(false);
      return true;
    }
    if (c == 'n' && Consume("null")) {
      *out = flutter::EncodableValue();
      return true;
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
      return ParseNumber(out);
    }
    return false;
  }

  std::string_view src_;
  size_t pos_ = 0;
};

bool IsHwndOrChild(HWND ancestor, HWND target) {
  if (!ancestor || !target) {
    return false;
  }
  return target == ancestor || IsChild(ancestor, target) != FALSE;
}

bool IsPointInHwnd(HWND hwnd, POINT screen_pt) {
  if (!hwnd || !IsWindowVisible(hwnd)) {
    return false;
  }
  RECT rect{};
  if (!GetWindowRect(hwnd, &rect)) {
    return false;
  }
  return PtInRect(&rect, screen_pt) != FALSE;
}

bool IsOkReply(const std::string& reply) {
  return reply == "true" || reply.find("\"ok\":true") != std::string::npos;
}

int64_t HwndToInt64(HWND hwnd) {
  return static_cast<int64_t>(reinterpret_cast<uintptr_t>(hwnd));
}

std::string MakeOwnerHwndJson(HWND owner_hwnd) {
  return std::string("{\"ownerHwnd\":") +
         std::to_string(HwndToInt64(owner_hwnd)) + "}";
}

HWND ExtractOwnerHwndFromJson(const char* json_payload) {
  if (!json_payload) {
    return nullptr;
  }
  std::string_view sv(json_payload);
  constexpr std::string_view kKey = "\"ownerHwnd\":";
  size_t pos = sv.find(kKey);
  if (pos == std::string_view::npos) {
    return nullptr;
  }
  pos += kKey.size();
  while (pos < sv.size() &&
         (sv[pos] == ' ' || sv[pos] == '\t' || sv[pos] == '\r' ||
          sv[pos] == '\n')) {
    ++pos;
  }
  if (pos >= sv.size()) {
    return nullptr;
  }
  char* end = nullptr;
  long long val = std::strtoll(json_payload + pos, &end, 10);
  if (!end || end == json_payload + pos || val == 0) {
    return nullptr;
  }
  return reinterpret_cast<HWND>(static_cast<uintptr_t>(val));
}

struct SessionPendingEvent {
  std::string name;
  std::string payload;
};

struct SessionWindowState;

struct FileTransferAttachment {
  std::string session_id;
  std::weak_ptr<SessionWindowState> session;
  std::string last_layout;
};

struct SessionWindowState {
  HWND owner_hwnd = nullptr;
  HWND view_hwnd = nullptr;
  HWND chrome_hwnd = nullptr;
  HWND file_transfer_hwnd = nullptr;
  FlutterDesktopPluginRegistrarRef registrar = nullptr;
  flutter::BinaryMessenger* messenger = nullptr;
  std::unique_ptr<flutter::MethodChannel<>> channel;
  std::unique_ptr<flutter::MethodChannel<>> chrome_channel;
  std::unique_ptr<flutter::MethodChannel<>> file_transfer_channel;
  std::unique_ptr<flutter::MethodChannel<>> terminal_channel;
  bool terminal_attached = false;
  std::shared_ptr<FileTransferAttachment> file_transfer;
  int64_t next_request_id = 1;
  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>
      pending_alert_results;
  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>
      pending_menu_results;
  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>
      pending_chrome_menu_results;
  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>
      pending_chrome_panel_results;
  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>
      pending_ft_overwrite_results;
  std::mutex events_mutex;
  std::vector<SessionPendingEvent> pending_events;
  double chrome_logical_height = 40.0;
  double ft_titlebar_logical_height = 40.0;
  bool remote_chrome_attached = false;
  std::string last_chrome_layout;
  bool remote_chrome_panels_enabled = false;
  bool file_transfer_attached = false;
  bool ft_showing_flutter = false;
  bool ft_conflict_open = false;
  bool ft_max_nc_pressed = false;
  bool ft_tracking_nc_leave = false;
  bool in_ft_layout = false;
  bool chrome_fullscreen = false;
  bool chrome_max_nc_pressed = false;
  bool chrome_tracking_nc_leave = false;
  bool in_chrome_layout = false;
  bool destroyed = false;
  bool delegate_registered = false;
};

// Process-wide md_winui.dll runtime shared by the main window and every
// desktop_multi_window session window. Loaded at most once per process.
struct WinuiRuntime {
  HMODULE module = nullptr;
  bool load_attempted = false;
  bool initialized = false;
  bool shutting_down = false;
  int64_t next_panel_request_id = 1;

  md_winui_init_fn init_fn = nullptr;
  md_winui_attach_fn attach_fn = nullptr;
  md_winui_topbar_hwnd_fn topbar_hwnd_fn = nullptr;
  md_winui_page_hwnd_fn page_hwnd_fn = nullptr;
  md_winui_layout_fn layout_fn = nullptr;
  md_winui_layout_shell_fn layout_shell_fn = nullptr;
  md_winui_layout_page_fn layout_page_fn = nullptr;
  md_winui_set_event_callback_fn set_event_callback_fn = nullptr;
  md_winui_call_fn call_fn = nullptr;
  md_winui_free_fn free_fn = nullptr;
  md_winui_pretranslate_fn pretranslate_fn = nullptr;
  md_winui_shutdown_fn shutdown_fn = nullptr;

  std::mutex dispatch_mutex;
  MdWinuiHost* main_host = nullptr;
  HWND main_hwnd = nullptr;
  std::unique_ptr<flutter::MethodChannel<>> main_file_transfer_channel;
  std::unordered_map<HWND, std::shared_ptr<SessionWindowState>> sessions;
  std::unordered_map<FlutterDesktopPluginRegistrarRef, HWND> registrar_to_hwnd;
};

WinuiRuntime& Runtime() {
  static auto* rt = new WinuiRuntime();
  return *rt;
}

bool RuntimeCall(const char* method,
                 const std::string& json_args,
                 std::string* json_reply_out = nullptr) {
  auto& rt = Runtime();
  if (!rt.initialized || !rt.call_fn || !rt.free_fn || !method) {
    return false;
  }
  auto free_reply = rt.free_fn;
  char* raw = rt.call_fn(method, json_args.c_str());
  if (!raw) {
    return false;
  }
  if (json_reply_out) {
    *json_reply_out = raw;
  }
  free_reply(raw);
  return true;
}

void ResetRuntimeFunctions(WinuiRuntime& rt) {
  rt.init_fn = nullptr;
  rt.attach_fn = nullptr;
  rt.topbar_hwnd_fn = nullptr;
  rt.page_hwnd_fn = nullptr;
  rt.layout_fn = nullptr;
  rt.layout_shell_fn = nullptr;
  rt.layout_page_fn = nullptr;
  rt.set_event_callback_fn = nullptr;
  rt.call_fn = nullptr;
  rt.free_fn = nullptr;
  rt.pretranslate_fn = nullptr;
  rt.shutdown_fn = nullptr;
}

constexpr ULONGLONG kNativeAttachBudgetMs = 3000;
constexpr ULONGLONG kMainWindowAttachBudgetMs = 10000;

// Why the native UI fell back to Flutter, for support: appended to
// %APPDATA%\<app>\log\md_winui.log (rotated at 512 KB). States and timings
// only; never paths with user names, ids or other personal data.
std::wstring& HostLogAppName() {
  static std::wstring name = L"CC-Remote";
  return name;
}

void HostLog(const char* format, ...) {
  char message[512];
  va_list args;
  va_start(args, format);
  std::vsnprintf(message, sizeof(message), format, args);
  va_end(args);
  OutputDebugStringA("mydesk: ");
  OutputDebugStringA(message);
  OutputDebugStringA("\n");

  PWSTR appdata = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr,
                                  &appdata)) ||
      !appdata) {
    if (appdata) CoTaskMemFree(appdata);
    return;
  }
  std::wstring dir(appdata);
  CoTaskMemFree(appdata);
  dir += L"\\";
  dir += HostLogAppName();
  dir += L"\\log";
  SHCreateDirectoryExW(nullptr, dir.c_str(), nullptr);
  const std::wstring path = dir + L"\\md_winui.log";
  WIN32_FILE_ATTRIBUTE_DATA file{};
  if (GetFileAttributesExW(path.c_str(), GetFileExInfoStandard, &file) &&
      (file.nFileSizeHigh || file.nFileSizeLow > 512 * 1024)) {
    MoveFileExW(path.c_str(), (path + L".old").c_str(),
                MOVEFILE_REPLACE_EXISTING);
  }
  HANDLE handle = CreateFileW(path.c_str(), FILE_APPEND_DATA,
                              FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                              OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (handle == INVALID_HANDLE_VALUE) return;
  SYSTEMTIME now{};
  GetLocalTime(&now);
  char line[640];
  const int length = std::snprintf(
      line, sizeof(line),
      "%04u-%02u-%02u %02u:%02u:%02u.%03u pid=%lu build=%lu %s\r\n",
      now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond,
      now.wMilliseconds, GetCurrentProcessId(), MdWindowsBuild(), message);
  if (length > 0) {
    const int max_length = static_cast<int>(sizeof(line)) - 1;
    DWORD written = 0;
    WriteFile(handle, line,
              static_cast<DWORD>(length < max_length ? length : max_length),
              &written, nullptr);
  }
  CloseHandle(handle);
}

bool CanUseWinuiDesktop() {
  DWORD session = 0;
  USEROBJECTFLAGS flags{};
  DWORD needed = 0;
  return MdWindowsBuild() >= 17763 &&
         ProcessIdToSessionId(GetCurrentProcessId(), &session) && session != 0 &&
         GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS,
                                   &flags, sizeof(flags), &needed) &&
         (flags.dwFlags & WSF_VISIBLE) != 0;
}

bool IsCompatibleWinui(const WinuiRuntime& rt) {
  auto raw = std::unique_ptr<char, md_winui_free_fn>(
      rt.call_fn("ping", "{}"), rt.free_fn);
  flutter::EncodableValue parsed;
  const auto* map = raw && MdWinuiHost::JsonToEncodable(raw.get(), &parsed)
                        ? std::get_if<flutter::EncodableMap>(&parsed)
                        : nullptr;
  if (!map) return false;
  auto abi = map->find(flutter::EncodableValue("abi"));
  auto ok = map->find(flutter::EncodableValue("ok"));
  const auto* version =
      abi == map->end() ? nullptr : std::get_if<std::string>(&abi->second);
  const auto* ready = ok == map->end() ? nullptr : std::get_if<bool>(&ok->second);
  return ready && *ready && version && *version == MD_WINUI_ABI;
}

bool EnsureRuntimeLoaded(const wchar_t* app_name,
                         md_winui_event_cb event_cb,
                         std::optional<ULONGLONG> attach_started = std::nullopt,
                         const char* required_export = nullptr) {
  auto& rt = Runtime();
  if (rt.shutting_down) {
    return false;
  }
  if (rt.initialized) {
    return true;
  }
  if (rt.load_attempted) {
    return false;
  }
  rt.load_attempted = true;
  if (app_name && *app_name) HostLogAppName() = app_name;

  if (MdWinuiHost::IsDisabledByLocalConfig(app_name)) {
    HostLog("md-native-shell=N, skipping md_winui.dll");
    return false;
  }

  if (!CanUseWinuiDesktop()) {
    DWORD session = 0;
    ProcessIdToSessionId(GetCurrentProcessId(), &session);
    HostLog("WinUI unavailable here (needs build >= 17763, session %lu, "
            "visible window station); using Flutter UI",
            session);
    return false;
  }

  std::wstring dir = GetExecutableDirectory();
  if (dir.empty()) {
    HostLog("executable directory unknown; using Flutter UI");
    return false;
  }
  std::wstring dll_path = dir + L"md_winui.dll";

  for (const wchar_t* name : {L"Microsoft.UI.Xaml.dll",
                              L"Microsoft.UI.Windowing.Core.dll",
                              L"Microsoft.WindowsAppRuntime.dll"}) {
    WIN32_FILE_ATTRIBUTE_DATA file{};
    if (!GetFileAttributesExW((dir + name).c_str(), GetFileExInfoStandard,
                              &file) ||
        (file.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) ||
        (!file.nFileSizeHigh && !file.nFileSizeLow)) {
      HostLog("incomplete WinUI payload (%ls missing or empty, error %lu); "
              "using Flutter UI",
              name, GetLastError());
      return false;
    }
  }

  const ULONGLONG started = attach_started.value_or(GetTickCount64());
  const ULONGLONG budget =
      attach_started ? kMainWindowAttachBudgetMs : kNativeAttachBudgetMs;
  if (attach_started && GetTickCount64() - started >= budget) {
    HostLog("attach budget used up before loading md_winui.dll");
    return false;
  }
  // The process only searches System32 and added folders for DLLs (see
  // set_safe_load_dll: LOAD_LIBRARY_SEARCH_SYSTEM32 | USER_DIRS), so the
  // Windows App SDK's on-demand loads from the install folder fail on some
  // builds (26300): CoreMessagingXP.dll for DispatcherQueue (E_INVALIDARG),
  // then MRM.dll for ms-appx resources (XamlControlsResources "Cannot locate
  // resource"). Add the install folder (Program Files, admin-only) to the
  // search path once, and still preload CoreMessagingXP.dll.
  static bool dir_added = false;
  if (!dir_added) {
    std::wstring folder = dir;
    while (folder.size() > 3 && (folder.back() == L'\\' || folder.back() == L'/')) {
      folder.pop_back();
    }
    if (AddDllDirectory(folder.c_str())) {
      dir_added = true;
    } else {
      HostLog("install folder not added to the DLL search path (error %lu)",
              GetLastError());
    }
  }
  {
    const std::wstring messaging = dir + L"CoreMessagingXP.dll";
    if (!LoadLibraryExW(messaging.c_str(), nullptr,
                        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR |
                            LOAD_LIBRARY_SEARCH_SYSTEM32)) {
      HostLog("CoreMessagingXP.dll not preloaded (error %lu)", GetLastError());
    }
  }
  rt.module = LoadLibraryExW(dll_path.c_str(), nullptr,
                             LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR |
                                 LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!rt.module) {
    HostLog("md_winui.dll not loaded (error %lu); using Flutter UI",
            GetLastError());
    return false;
  }

  if (required_export && !GetProcAddress(rt.module, required_export)) {
    HostLog("WinUI drag overlay export unavailable; using the legacy overlay");
    FreeLibrary(rt.module);
    rt.module = nullptr;
    rt.load_attempted = false;
    return false;
  }

  rt.init_fn = reinterpret_cast<md_winui_init_fn>(
      GetProcAddress(rt.module, "md_winui_init"));
  rt.attach_fn = reinterpret_cast<md_winui_attach_fn>(
      GetProcAddress(rt.module, "md_winui_attach"));
  rt.topbar_hwnd_fn = reinterpret_cast<md_winui_topbar_hwnd_fn>(
      GetProcAddress(rt.module, "md_winui_topbar_hwnd"));
  rt.page_hwnd_fn = reinterpret_cast<md_winui_page_hwnd_fn>(
      GetProcAddress(rt.module, "md_winui_page_hwnd"));
  rt.layout_fn = reinterpret_cast<md_winui_layout_fn>(
      GetProcAddress(rt.module, "md_winui_layout"));
  rt.layout_shell_fn = reinterpret_cast<md_winui_layout_shell_fn>(
      GetProcAddress(rt.module, "md_winui_layout_shell"));
  rt.layout_page_fn = reinterpret_cast<md_winui_layout_page_fn>(
      GetProcAddress(rt.module, "md_winui_layout_page"));
  rt.set_event_callback_fn = reinterpret_cast<md_winui_set_event_callback_fn>(
      GetProcAddress(rt.module, "md_winui_set_event_callback"));
  rt.call_fn = reinterpret_cast<md_winui_call_fn>(
      GetProcAddress(rt.module, "md_winui_call"));
  rt.free_fn = reinterpret_cast<md_winui_free_fn>(
      GetProcAddress(rt.module, "md_winui_free"));
  rt.pretranslate_fn = reinterpret_cast<md_winui_pretranslate_fn>(
      GetProcAddress(rt.module, "md_winui_pretranslate"));
  rt.shutdown_fn = reinterpret_cast<md_winui_shutdown_fn>(
      GetProcAddress(rt.module, "md_winui_shutdown"));

  const bool exports_ok =
      rt.init_fn && rt.attach_fn && rt.topbar_hwnd_fn && rt.page_hwnd_fn &&
      rt.layout_fn && rt.layout_shell_fn && rt.layout_page_fn &&
      rt.set_event_callback_fn && rt.call_fn && rt.free_fn &&
      rt.pretranslate_fn && rt.shutdown_fn;
  const bool early_budget_ok =
      !attach_started || GetTickCount64() - started < budget;
  const bool abi_ok = exports_ok && early_budget_ok && IsCompatibleWinui(rt);
  if (!abi_ok || GetTickCount64() - started >= budget) {
    HostLog("md_winui.dll handshake failed (exports %d, abi %d, %llu ms); "
            "using Flutter UI",
            exports_ok ? 1 : 0, abi_ok ? 1 : 0,
            static_cast<unsigned long long>(GetTickCount64() - started));
    FreeLibrary(rt.module);
    rt.module = nullptr;
    ResetRuntimeFunctions(rt);
    return false;
  }

  const bool initialized = rt.init_fn() != 0;
  if (!initialized || GetTickCount64() - started >= budget) {
    HostLog("md_winui_init %s after %llu ms; using Flutter UI",
            initialized ? "returned late" : "failed",
            static_cast<unsigned long long>(GetTickCount64() - started));
    if (initialized) rt.shutdown_fn();
    FreeLibrary(rt.module);
    rt.module = nullptr;
    ResetRuntimeFunctions(rt);
    return false;
  }

  rt.set_event_callback_fn(event_cb, nullptr);
  rt.initialized = true;
  HostLog("md_winui loaded in %llu ms",
          static_cast<unsigned long long>(GetTickCount64() - started));
  return true;
}

bool SessionTopLevelWindowProc(HWND hwnd,
                               UINT message,
                               WPARAM wparam,
                               LPARAM lparam,
                               void* user_data,
                               LRESULT* result);

int ComputeSessionChromeBarHeightPx(const SessionWindowState& session,
                                    const RECT& client) {
  if (!session.remote_chrome_attached || !session.owner_hwnd) {
    return 0;
  }
  if (session.chrome_fullscreen && session.remote_chrome_panels_enabled) {
    return 0;
  }
  UINT dpi = QueryWindowDpi(session.owner_hwnd);
  int bar_h = MulDiv(
      static_cast<int>(std::lround(session.chrome_logical_height)),
      static_cast<int>(dpi), 96);
  int client_h = static_cast<int>(client.bottom - client.top);
  if (client_h < 0) client_h = 0;
  if (bar_h < 0) bar_h = 0;
  if (bar_h > client_h) bar_h = client_h;
  return bar_h;
}

void SendRemoteChromeNcState(HWND owner_hwnd,
                             bool max_hover,
                             bool max_pressed) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(owner_hwnd));
  json += ",\"maxHover\":";
  json += max_hover ? "true" : "false";
  json += ",\"maxPressed\":";
  json += max_pressed ? "true" : "false";
  json.push_back('}');
  RuntimeCall("remoteChromeNcState", json);
}

void SendRemoteChromeActivate(HWND owner_hwnd,
                              bool active,
                              bool click_in_chrome,
                              HWND next_active) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(owner_hwnd));
  json += ",\"active\":";
  json += active ? "true" : "false";
  json += ",\"clickInChrome\":";
  json += click_in_chrome ? "true" : "false";
  json += ",\"nextActiveHwnd\":";
  json += std::to_string(HwndToInt64(next_active));
  json.push_back('}');
  RuntimeCall("remoteChromeActivate", json);
}

std::shared_ptr<SessionWindowState> FindSession(HWND owner_hwnd) {
  auto& rt = Runtime();
  std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
  auto it = rt.sessions.find(owner_hwnd);
  return it == rt.sessions.end() ? nullptr : it->second;
}

bool HasSessionRemoteChrome(const SessionWindowState& session) {
  return !session.destroyed && session.remote_chrome_attached;
}

void RunGallerySessionActions(std::shared_ptr<const flutter::EncodableList> targets,
                              std::string action, size_t next = 0) {
  auto& runtime = Runtime();
  while (next < targets->size()) {
    if (runtime.shutting_down || !runtime.main_hwnd) return;
    const auto* target = std::get_if<flutter::EncodableMap>(&(*targets)[next++]);
    if (!target) continue;
    const auto hwnd = target->find(flutter::EncodableValue("ownerHwnd"));
    const auto sid = target->find(flutter::EncodableValue("sessionID"));
    if (hwnd == target->end() || sid == target->end()) continue;
    const auto* handle64 = std::get_if<int64_t>(&hwnd->second);
    const auto* handle32 = std::get_if<int32_t>(&hwnd->second);
    const auto owner = reinterpret_cast<HWND>(
        static_cast<uintptr_t>(handle64 ? *handle64 : handle32 ? *handle32 : 0));
    const auto* id = std::get_if<std::string>(&sid->second);
    const auto session = FindSession(owner);
    if (!id || id->empty() || !session || !HasSessionRemoteChrome(*session) ||
        !session->chrome_channel || !IsWindow(owner) || !IsWindowEnabled(owner)) continue;
    if (IsIconic(owner)) ShowWindow(owner, SW_RESTORE);
    else if (!IsWindowVisible(owner)) ShowWindow(owner, SW_SHOW);
    if (!SetForegroundWindow(owner) && GetForegroundWindow() != owner) continue;

    flutter::EncodableMap args{
        {flutter::EncodableValue("sessionID"), flutter::EncodableValue(*id)},
        {flutter::EncodableValue("action"), flutter::EncodableValue(action)},
    };
    auto advance = [targets, action, next] { RunGallerySessionActions(targets, action, next); };
    session->chrome_channel->InvokeMethod(
        "action", std::make_unique<flutter::EncodableValue>(std::move(args)),
        std::make_unique<flutter::MethodResultFunctions<>>(
            [advance](const flutter::EncodableValue*) { advance(); },
            [advance](const std::string&, const std::string&, const flutter::EncodableValue*) {
              advance();
            },
            advance));
    return;
  }
}

bool HandleGallerySessionEvent(const flutter::EncodableValue& value) {
  const auto* map = std::get_if<flutter::EncodableMap>(&value);
  if (!map) return false;
  const auto type = map->find(flutter::EncodableValue("type"));
  const auto* name = type != map->end() ? std::get_if<std::string>(&type->second) : nullptr;
  if (!name || *name != "gallerySession") return false;
  const auto id = map->find(flutter::EncodableValue("id"));
  const auto rows = map->find(flutter::EncodableValue("value"));
  if (id == map->end() || rows == map->end()) return true;
  const auto* action = std::get_if<std::string>(&id->second);
  const auto* targets = std::get_if<flutter::EncodableList>(&rows->second);
  if (action && targets && (*action == "select" || *action == "close")) {
    RunGallerySessionActions(std::make_shared<const flutter::EncodableList>(*targets), *action);
  }
  return true;
}

bool HasSessionFileTransfer(const SessionWindowState& session) {
  return !session.destroyed && session.file_transfer_attached;
}

std::shared_ptr<SessionWindowState> LockFileTransferSession(
    const std::weak_ptr<FileTransferAttachment>& weak_transfer) {
  auto transfer = weak_transfer.lock();
  auto session = transfer ? transfer->session.lock() : nullptr;
  if (!session || !HasSessionFileTransfer(*session) ||
      session->file_transfer != transfer) {
    return nullptr;
  }
  return session;
}

int ComputeSessionFileTransferTitleHeightPx(const SessionWindowState& session,
                                            const RECT& client) {
  if (!session.file_transfer_attached || !session.owner_hwnd) {
    return 0;
  }
  UINT dpi = QueryWindowDpi(session.owner_hwnd);
  int title_h = MulDiv(
      static_cast<int>(std::lround(session.ft_titlebar_logical_height)),
      static_cast<int>(dpi), 96);
  int client_h = static_cast<int>(client.bottom - client.top);
  if (client_h < 0) client_h = 0;
  if (title_h < 0) title_h = 0;
  if (title_h > client_h) title_h = client_h;
  return title_h;
}

void SendFileTransferNcState(HWND owner_hwnd,
                             bool max_hover,
                             bool max_pressed) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(owner_hwnd));
  json += ",\"maxHover\":";
  json += max_hover ? "true" : "false";
  json += ",\"maxPressed\":";
  json += max_pressed ? "true" : "false";
  json.push_back('}');
  RuntimeCall("fileTransferNcState", json);
}

void SendFileTransferActivate(HWND owner_hwnd, bool active) {
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(owner_hwnd));
  json += ",\"active\":";
  json += active ? "true" : "false";
  json.push_back('}');
  RuntimeCall("fileTransferActivate", json);
}

UINT UnchangedViewPositionFlags(HWND owner, HWND view,
                                int x, int y, int w, int h) {
  RECT actual{};
  if (!GetWindowRect(view, &actual)) return 0;
  MapWindowPoints(HWND_DESKTOP, owner, reinterpret_cast<POINT*>(&actual), 2);
  UINT flags = 0;
  if (actual.left == x && actual.top == y) flags |= SWP_NOMOVE;
  if (actual.right - actual.left == w && actual.bottom - actual.top == h) {
    flags |= SWP_NOSIZE;
  }
  return flags;
}

bool LayoutSessionFileTransfer(SessionWindowState* session) {
  RECT client{};
  if (!HasSessionFileTransfer(*session) ||
      !GetClientRect(session->owner_hwnd, &client)) {
    return false;
  }
  auto transfer = session->file_transfer;
  int left = static_cast<int>(client.left);
  int top = static_cast<int>(client.top);
  int client_w = static_cast<int>(client.right - client.left);
  int client_h = static_cast<int>(client.bottom - client.top);
  if (client_w < 0) client_w = 0;
  if (client_h < 0) client_h = 0;

  bool show_flutter = session->ft_showing_flutter && !session->ft_conflict_open;
  int title_h = ComputeSessionFileTransferTitleHeightPx(*session, client);
  int island_h = show_flutter ? title_h : client_h;
  int view_h = client_h > title_h ? (client_h - title_h) : 0;
  bool zoomed = IsZoomed(session->owner_hwnd) != FALSE;

  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(session->owner_hwnd));
  json += ",\"x\":";
  json += std::to_string(left);
  json += ",\"y\":";
  json += std::to_string(top);
  json += ",\"w\":";
  json += std::to_string(client_w);
  json += ",\"h\":";
  json += std::to_string(island_h);
  json += ",\"titleOnly\":";
  json += show_flutter ? "true" : "false";
  json += ",\"maximized\":";
  json += zoomed ? "true" : "false";
  json.push_back('}');
  if (transfer->last_layout != json) {
    std::string reply;
    if (!RuntimeCall("fileTransferLayout", json, &reply) || !IsOkReply(reply)) {
      return false;
    }
    transfer->last_layout = std::move(json);
  }

  if (!HasSessionFileTransfer(*session) ||
      session->file_transfer != transfer || !IsWindow(session->view_hwnd) ||
      !IsWindow(session->file_transfer_hwnd)) {
    return false;
  }

  HWND view = session->view_hwnd;
  bool is_visible = (GetWindowLongPtrW(view, GWL_STYLE) & WS_VISIBLE) != 0;
  HWND focused = GetFocus();
  bool had_focus = is_visible && focused && IsHwndOrChild(view, focused);
  UINT flags = SWP_NOACTIVATE | SWP_NOOWNERZORDER;
  if (!show_flutter) {
    flags |= SWP_HIDEWINDOW;
  } else if (!is_visible) {
    flags |= SWP_SHOWWINDOW;
  }
  session->in_ft_layout = true;
  // Keep the Flutter view first for the multi-window plugin's refresh.
  int y = show_flutter ? top + title_h : top;
  int h = show_flutter ? view_h : client_h;
  flags |= UnchangedViewPositionFlags(session->owner_hwnd, view, left, y, client_w, h);
  BOOL moved = SetWindowPos(view, HWND_TOP, left, y, client_w, h, flags);
  session->in_ft_layout = false;
  if (!moved || !HasSessionFileTransfer(*session) ||
      session->file_transfer != transfer || session->view_hwnd != view) {
    return false;
  }
  if (show_flutter && !is_visible) {
    InvalidateRect(view, nullptr, FALSE);
    SetFocus(view);
  } else if (!show_flutter && had_focus && session->file_transfer_hwnd) {
    RuntimeCall("fileTransferFocus", MakeOwnerHwndJson(session->owner_hwnd));
  }
  return HasSessionFileTransfer(*session) && session->file_transfer == transfer &&
         session->view_hwnd == view && IsWindow(session->file_transfer_hwnd);
}

bool LayoutSessionRemoteChrome(SessionWindowState* session) {
  RECT client{};
  if (!HasSessionRemoteChrome(*session) ||
      !GetClientRect(session->owner_hwnd, &client)) {
    return false;
  }
  int left = static_cast<int>(client.left);
  int top = static_cast<int>(client.top);
  int client_w = static_cast<int>(client.right - client.left);
  int client_h = static_cast<int>(client.bottom - client.top);
  if (client_w < 0) client_w = 0;
  if (client_h < 0) client_h = 0;
  int bar_h = ComputeSessionChromeBarHeightPx(*session, client);
  int view_h = client_h > bar_h ? (client_h - bar_h) : 0;

  bool zoomed = IsZoomed(session->owner_hwnd) != FALSE;
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(session->owner_hwnd));
  json += ",\"x\":";
  json += std::to_string(left);
  json += ",\"y\":";
  json += std::to_string(top);
  json += ",\"w\":";
  json += std::to_string(client_w);
  json += ",\"h\":";
  json += std::to_string(bar_h);
  json += ",\"maximized\":";
  json += zoomed ? "true" : "false";
  json.push_back('}');
  if (session->last_chrome_layout != json) {
    std::string reply;
    if (!RuntimeCall("remoteChromeLayout", json, &reply) || !IsOkReply(reply)) {
      return false;
    }
    session->last_chrome_layout = std::move(json);
  }

  if (!HasSessionRemoteChrome(*session) || !IsWindow(session->view_hwnd) ||
      !IsWindow(session->chrome_hwnd)) {
    return false;
  }
  session->in_chrome_layout = true;
  // The multi-window plugin refreshes the owner's first child.
  UINT flags = SWP_NOACTIVATE | SWP_NOOWNERZORDER |
               UnchangedViewPositionFlags(session->owner_hwnd, session->view_hwnd,
                                          left, top + bar_h, client_w, view_h);
  BOOL moved = SetWindowPos(session->view_hwnd, HWND_TOP, left, top + bar_h,
                            client_w, view_h, flags);
  session->in_chrome_layout = false;
  return moved && HasSessionRemoteChrome(*session);
}

LRESULT CALLBACK SessionViewSubclassProc(HWND hwnd,
                                         UINT msg,
                                         WPARAM wparam,
                                         LPARAM lparam,
                                         UINT_PTR id,
                                         DWORD_PTR owner) {
  auto session = FindSession(reinterpret_cast<HWND>(owner));
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, &SessionViewSubclassProc, id);
    if (session && session->view_hwnd == hwnd) {
      session->view_hwnd = nullptr;
    }
    return DefSubclassProc(hwnd, msg, wparam, lparam);
  }

  if (session && session->view_hwnd == hwnd && msg == WM_WINDOWPOSCHANGING &&
      !session->destroyed && lparam != 0) {
    auto* wp = reinterpret_cast<WINDOWPOS*>(lparam);
    // The multi-window plugin uses a zero-width resize to resend metrics.
    if (!(wp->flags & SWP_NOSIZE) && wp->cx == 0) {
      return DefSubclassProc(hwnd, msg, wparam, lparam);
    }
    if (session->remote_chrome_attached && !session->in_chrome_layout) {
      if (!(wp->flags & SWP_NOSIZE) || !(wp->flags & SWP_NOMOVE)) {
        RECT client{};
        if (GetClientRect(session->owner_hwnd, &client)) {
          int bar_h = ComputeSessionChromeBarHeightPx(*session, client);
          int client_w = static_cast<int>(client.right - client.left);
          int client_h = static_cast<int>(client.bottom - client.top);
          if (client_w < 0) client_w = 0;
          if (client_h < 0) client_h = 0;
          int view_h = client_h > bar_h ? (client_h - bar_h) : 0;
          wp->x = static_cast<int>(client.left);
          wp->y = static_cast<int>(client.top) + bar_h;
          wp->cx = client_w;
          wp->cy = view_h;
        }
      }
    } else if (session->file_transfer_attached && !session->in_ft_layout) {
      bool show_flutter =
          session->ft_showing_flutter && !session->ft_conflict_open;
      if (show_flutter) {
        if (!(wp->flags & SWP_NOSIZE) || !(wp->flags & SWP_NOMOVE)) {
          RECT client{};
          if (GetClientRect(session->owner_hwnd, &client)) {
            int title_h =
                ComputeSessionFileTransferTitleHeightPx(*session, client);
            int client_w = static_cast<int>(client.right - client.left);
            int client_h = static_cast<int>(client.bottom - client.top);
            if (client_w < 0) client_w = 0;
            if (client_h < 0) client_h = 0;
            int view_h = client_h > title_h ? (client_h - title_h) : 0;
            wp->x = static_cast<int>(client.left);
            wp->y = static_cast<int>(client.top) + title_h;
            wp->cx = client_w;
            wp->cy = view_h;
          }
        }
      } else {
        wp->flags &= ~SWP_SHOWWINDOW;
        wp->flags |= SWP_HIDEWINDOW;
      }
    }
  }
  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

LRESULT CALLBACK SessionOwnerSubclassProc(HWND hwnd,
                                          UINT msg,
                                          WPARAM wparam,
                                          LPARAM lparam,
                                          UINT_PTR id,
                                          DWORD_PTR) {
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, &SessionOwnerSubclassProc, id);
    return DefSubclassProc(hwnd, msg, wparam, lparam);
  }

  auto session = FindSession(hwnd);
  // Recheck synthetic caption presses from the remote and file transfer
  // title bars immediately before entering the system move loop.
  if (session && msg == WM_NCLBUTTONDOWN && wparam == HTCAPTION && lparam == 0 &&
      (HasSessionRemoteChrome(*session) || HasSessionFileTransfer(*session))) {
    POINT cursor{};
    const int button = GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON;
    if ((HasSessionRemoteChrome(*session) && session->chrome_fullscreen) ||
        GetAsyncKeyState(button) >= 0 || !GetCursorPos(&cursor)) {
      return 0;
    }
    lparam = MAKELPARAM(cursor.x, cursor.y);
  }
  if (session && HasSessionRemoteChrome(*session)) {
    switch (msg) {
      case WM_ERASEBKGND:
        // The chrome and Flutter view cover the client. The plugin otherwise
        // paints black over both children during the system move/size loop.
        return 1;

      case WM_NCHITTEST:
        if (!session->chrome_fullscreen) {
          POINT pt{static_cast<LONG>(static_cast<SHORT>(LOWORD(lparam))),
                   static_cast<LONG>(static_cast<SHORT>(HIWORD(lparam)))};
          ScreenToClient(hwnd, &pt);
          RECT client{};
          if (GetClientRect(hwnd, &client)) {
            UINT dpi = QueryWindowDpi(hwnd);
            int client_w = static_cast<int>(client.right - client.left);
            int bar_h = ComputeSessionChromeBarHeightPx(*session, client);
            int top_edge = MulDiv(5, static_cast<int>(dpi), 96);
            int corner = MulDiv(8, static_cast<int>(dpi), 96);
            int cap_w = MulDiv(46, static_cast<int>(dpi), 96);

            if (!IsZoomed(hwnd) && pt.y >= 0 && pt.y < top_edge) {
              if (pt.x < corner) {
                return HTTOPLEFT;
              }
              if (pt.x >= client_w - corner) {
                return HTTOPRIGHT;
              }
              return HTTOP;
            }
            int max_left = client_w - 2 * cap_w;
            int max_right = client_w - cap_w;
            if (MdWindowsBuild() >= 22000 && pt.x >= max_left &&
                pt.x < max_right && pt.y >= 0 && pt.y < bar_h) {
              return HTMAXBUTTON;
            }
          }
        }
        break;

      case WM_NCMOUSEMOVE:
        if (!session->chrome_fullscreen && wparam == HTMAXBUTTON) {
          if (!session->chrome_tracking_nc_leave) {
            TRACKMOUSEEVENT tme{};
            tme.cbSize = sizeof(tme);
            tme.dwFlags = TME_NONCLIENT | TME_LEAVE;
            tme.hwndTrack = hwnd;
            if (TrackMouseEvent(&tme)) {
              session->chrome_tracking_nc_leave = true;
            }
          }
          SendRemoteChromeNcState(hwnd, true, session->chrome_max_nc_pressed);
          return 0;
        } else if (session->chrome_tracking_nc_leave ||
                   session->chrome_max_nc_pressed) {
          session->chrome_tracking_nc_leave = false;
          session->chrome_max_nc_pressed = false;
          SendRemoteChromeNcState(hwnd, false, false);
        }
        break;

      case WM_NCMOUSELEAVE:
        if (session->chrome_tracking_nc_leave ||
            session->chrome_max_nc_pressed) {
          session->chrome_tracking_nc_leave = false;
          session->chrome_max_nc_pressed = false;
          SendRemoteChromeNcState(hwnd, false, false);
        }
        break;

      case WM_NCLBUTTONDOWN:
        if (!session->chrome_fullscreen && wparam == HTMAXBUTTON) {
          session->chrome_max_nc_pressed = true;
          SendRemoteChromeNcState(hwnd, true, true);
          return 0;
        }
        break;

      case WM_NCLBUTTONUP:
        if (!session->chrome_fullscreen && wparam == HTMAXBUTTON) {
          bool fire = session->chrome_max_nc_pressed;
          session->chrome_max_nc_pressed = false;
          SendRemoteChromeNcState(hwnd, false, false);
          if (fire) {
            PostMessageW(hwnd, WM_SYSCOMMAND,
                         IsZoomed(hwnd) ? SC_RESTORE : SC_MAXIMIZE, 0);
          }
          return 0;
        }
        break;

      case WM_SIZE: {
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        if (wparam != SIZE_MINIMIZED) {
          LayoutSessionRemoteChrome(session.get());
        }
        return r;
      }

      case WM_DPICHANGED: {
        session->last_chrome_layout.clear();
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        LayoutSessionRemoteChrome(session.get());
        return r;
      }

      case WM_ACTIVATE: {
        WORD act = LOWORD(wparam);
        bool active = (act != WA_INACTIVE);
        bool click_in_chrome = false;
        if (act == WA_CLICKACTIVE && session->chrome_hwnd) {
          DWORD pos = GetMessagePos();
          POINT pt{static_cast<LONG>(static_cast<SHORT>(LOWORD(pos))),
                   static_cast<LONG>(static_cast<SHORT>(HIWORD(pos)))};
          click_in_chrome = IsPointInHwnd(session->chrome_hwnd, pt);
        }
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        if (HasSessionRemoteChrome(*session)) {
          SendRemoteChromeActivate(hwnd, active, click_in_chrome,
                                   reinterpret_cast<HWND>(lparam));
        }
        return r;
      }

      case WM_EXITSIZEMOVE: {
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        if (HasSessionRemoteChrome(*session)) {
          RuntimeCall("remoteChromeRestoreCanvas", MakeOwnerHwndJson(hwnd));
        }
        return r;
      }

      default:
        break;
    }
  } else if (session && HasSessionFileTransfer(*session)) {
    switch (msg) {
      case WM_NCHITTEST: {
        POINT pt{static_cast<LONG>(static_cast<SHORT>(LOWORD(lparam))),
                 static_cast<LONG>(static_cast<SHORT>(HIWORD(lparam)))};
        ScreenToClient(hwnd, &pt);
        RECT client{};
        if (GetClientRect(hwnd, &client)) {
          UINT dpi = QueryWindowDpi(hwnd);
          int client_w = static_cast<int>(client.right - client.left);
          int title_h =
              ComputeSessionFileTransferTitleHeightPx(*session, client);
          int top_edge = MulDiv(5, static_cast<int>(dpi), 96);
          int corner = MulDiv(8, static_cast<int>(dpi), 96);
          int cap_w = MulDiv(46, static_cast<int>(dpi), 96);

          if (!IsZoomed(hwnd) && pt.y >= 0 && pt.y < top_edge) {
            if (pt.x < corner) {
              return HTTOPLEFT;
            }
            if (pt.x >= client_w - corner) {
              return HTTOPRIGHT;
            }
            return HTTOP;
          }
          int max_left = client_w - 2 * cap_w;
          int max_right = client_w - cap_w;
          if (MdWindowsBuild() >= 22000 && pt.x >= max_left &&
              pt.x < max_right && pt.y >= 0 && pt.y < title_h) {
            return HTMAXBUTTON;
          }
        }
        break;
      }

      case WM_NCMOUSEMOVE:
        if (wparam == HTMAXBUTTON) {
          if (!session->ft_tracking_nc_leave) {
            TRACKMOUSEEVENT tme{};
            tme.cbSize = sizeof(tme);
            tme.dwFlags = TME_NONCLIENT | TME_LEAVE;
            tme.hwndTrack = hwnd;
            if (TrackMouseEvent(&tme)) {
              session->ft_tracking_nc_leave = true;
            }
          }
          SendFileTransferNcState(hwnd, true, session->ft_max_nc_pressed);
          return 0;
        } else if (session->ft_tracking_nc_leave ||
                   session->ft_max_nc_pressed) {
          session->ft_tracking_nc_leave = false;
          session->ft_max_nc_pressed = false;
          SendFileTransferNcState(hwnd, false, false);
        }
        break;

      case WM_NCMOUSELEAVE:
        if (session->ft_tracking_nc_leave || session->ft_max_nc_pressed) {
          session->ft_tracking_nc_leave = false;
          session->ft_max_nc_pressed = false;
          SendFileTransferNcState(hwnd, false, false);
        }
        break;

      case WM_NCLBUTTONDOWN:
        if (wparam == HTMAXBUTTON) {
          session->ft_max_nc_pressed = true;
          SendFileTransferNcState(hwnd, true, true);
          return 0;
        }
        break;

      case WM_NCLBUTTONUP:
        if (wparam == HTMAXBUTTON) {
          bool fire = session->ft_max_nc_pressed;
          session->ft_max_nc_pressed = false;
          SendFileTransferNcState(hwnd, false, false);
          if (fire && HasSessionFileTransfer(*session)) {
            PostMessageW(hwnd, WM_SYSCOMMAND,
                         IsZoomed(hwnd) ? SC_RESTORE : SC_MAXIMIZE, 0);
          }
          return 0;
        }
        break;

      case WM_SIZE: {
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        if (wparam != SIZE_MINIMIZED) {
          LayoutSessionFileTransfer(session.get());
        }
        return r;
      }

      case WM_DPICHANGED: {
        if (session->file_transfer) session->file_transfer->last_layout.clear();
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        LayoutSessionFileTransfer(session.get());
        return r;
      }

      case WM_ACTIVATE: {
        WORD act = LOWORD(wparam);
        bool active = (act != WA_INACTIVE);
        LRESULT r = DefSubclassProc(hwnd, msg, wparam, lparam);
        if (HasSessionFileTransfer(*session)) {
          SendFileTransferActivate(hwnd, active);
        }
        return r;
      }

      default:
        break;
    }
  }

  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

bool InstallSessionSubclasses(const SessionWindowState& session) {
  if (!SetWindowSubclass(session.view_hwnd, &SessionViewSubclassProc, 0,
                         reinterpret_cast<DWORD_PTR>(session.owner_hwnd))) {
    return false;
  }
  if (!SetWindowSubclass(session.owner_hwnd, &SessionOwnerSubclassProc, 0, 0)) {
    RemoveWindowSubclass(session.view_hwnd, &SessionViewSubclassProc, 0);
    return false;
  }
  return true;
}

void RemoveUnusedSessionSubclasses(const SessionWindowState& session) {
  if (!session.remote_chrome_attached && !session.file_transfer_attached) {
    RemoveWindowSubclass(session.view_hwnd, &SessionViewSubclassProc, 0);
    RemoveWindowSubclass(session.owner_hwnd, &SessionOwnerSubclassProc, 0);
  }
}

void UnsubclassSessionRemoteChrome(SessionWindowState* session) {
  session->remote_chrome_attached = false;
  session->last_chrome_layout.clear();
  session->remote_chrome_panels_enabled = false;
  session->chrome_hwnd = nullptr;
  RemoveUnusedSessionSubclasses(*session);
}

void ReplyAlertCancelled(flutter::MethodResult<>& result) {
  flutter::EncodableMap reply{
      {flutter::EncodableValue("button"), flutter::EncodableValue(-1)}};
  result.Success(flutter::EncodableValue(std::move(reply)));
}

void DetachSessionFileTransfer(SessionWindowState* session,
                               bool reply_pending,
                               bool restore_view) {
  if (!session) {
    return;
  }
  bool was_attached = session->file_transfer_attached;
  session->file_transfer_attached = false;
  session->file_transfer_hwnd = nullptr;
  session->file_transfer.reset();
  session->ft_showing_flutter = false;
  session->ft_conflict_open = false;
  session->ft_max_nc_pressed = false;
  session->ft_tracking_nc_leave = false;

  auto conflicts = std::move(session->pending_ft_overwrite_results);
  session->pending_ft_overwrite_results.clear();

  if (was_attached) {
    RemoveUnusedSessionSubclasses(*session);
    if (session->owner_hwnd) {
      RuntimeCall("fileTransferDetach", MakeOwnerHwndJson(session->owner_hwnd));
    }
    if (restore_view && !session->destroyed &&
        !session->file_transfer_attached && !session->remote_chrome_attached &&
        IsWindow(session->view_hwnd)) {
      RECT client{};
      if (GetClientRect(session->owner_hwnd, &client)) {
        MoveWindow(session->view_hwnd, static_cast<int>(client.left),
                   static_cast<int>(client.top),
                   static_cast<int>(client.right - client.left),
                   static_cast<int>(client.bottom - client.top), TRUE);
      }
      if (!session->destroyed && !session->file_transfer_attached &&
          !session->remote_chrome_attached && session->view_hwnd) {
        ShowWindow(session->view_hwnd, SW_SHOW);
      }
    }
  }

  if (reply_pending && session->registrar) {
    for (auto& kv : conflicts) {
      if (kv.second) {
        ReplyAlertCancelled(*kv.second);
      }
    }
  }
}

void DeliverFileTransferDirResult(
    const std::weak_ptr<FileTransferAttachment>& weak_transfer,
    bool local,
    const std::string& request_id,
    const flutter::EncodableValue* value,
    const std::string* error_message) {
  auto session = LockFileTransferSession(weak_transfer);
  if (!session) {
    return;
  }
  HWND owner_hwnd = session->owner_hwnd;
  std::string json = value && std::holds_alternative<flutter::EncodableMap>(*value)
                         ? MdWinuiHost::EncodableToJson(*value)
                         : "{}";
  json.pop_back();
  if (json.size() > 1) json.push_back(',');
  json += "\"ownerHwnd\":" + std::to_string(HwndToInt64(owner_hwnd));
  json += local ? ",\"local\":true" : ",\"local\":false";
  json += ",\"requestID\":";
  AppendJsonEscaped(request_id, &json);
  if (error_message && !error_message->empty()) {
    json += ",\"channelError\":true,\"error\":";
    AppendJsonEscaped(*error_message, &json);
  }
  json.push_back('}');
  RuntimeCall("fileTransferDirResult", json);
}

void DeliverFileTransferSendDone(
    const std::weak_ptr<FileTransferAttachment>& weak_transfer,
    bool local,
    bool ok,
    const std::string* error_message) {
  auto session = LockFileTransferSession(weak_transfer);
  if (!session) {
    return;
  }
  HWND owner_hwnd = session->owner_hwnd;
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("ownerHwnd")] =
      flutter::EncodableValue(HwndToInt64(owner_hwnd));
  payload[flutter::EncodableValue("local")] = flutter::EncodableValue(local);
  payload[flutter::EncodableValue("ok")] = flutter::EncodableValue(ok);
  if (error_message && !error_message->empty()) {
    payload[flutter::EncodableValue("error")] =
        flutter::EncodableValue(*error_message);
  }
  RuntimeCall("fileTransferSendDone",
              MdWinuiHost::EncodableToJson(
                  flutter::EncodableValue(std::move(payload))));
}

void DeliverFileTransferActionError(
    const std::weak_ptr<FileTransferAttachment>& weak_transfer,
    const std::string& message) {
  auto session = LockFileTransferSession(weak_transfer);
  if (!session) {
    return;
  }
  HWND owner_hwnd = session->owner_hwnd;
  flutter::EncodableMap payload;
  payload[flutter::EncodableValue("ownerHwnd")] =
      flutter::EncodableValue(HwndToInt64(owner_hwnd));
  payload[flutter::EncodableValue("message")] =
      flutter::EncodableValue(message);
  RuntimeCall("fileTransferActionError",
              MdWinuiHost::EncodableToJson(
                  flutter::EncodableValue(std::move(payload))));
}

void OnRemoteChromeActionComplete(
    const std::weak_ptr<SessionWindowState>& weak_session, int64_t seq) {
  auto session = weak_session.lock();
  if (!session || !HasSessionRemoteChrome(*session)) {
    return;
  }
  HWND owner_hwnd = session->owner_hwnd;
  std::string json = "{\"ownerHwnd\":";
  json += std::to_string(HwndToInt64(owner_hwnd));
  json += ",\"seq\":";
  json += std::to_string(seq);
  json.push_back('}');
  RuntimeCall("remoteChromeActionDone", json);
}

void ReplyRemotePresentationUnavailable(HWND owner, flutter::MethodResult<>& result) {
  HWND foreground = GetForegroundWindow();
  if (!IsWindowEnabled(owner) ||
      (foreground != owner && GetAncestor(foreground, GA_ROOTOWNER) != owner)) {
    result.Error("blocked", "Session window unavailable");
  } else {
    result.Error("unavailable", "Native remote presentation unavailable");
  }
}

void DrainSessionEvents(const std::shared_ptr<SessionWindowState>& session) {
  if (!session || session->destroyed) {
    return;
  }
  std::vector<SessionPendingEvent> batch;
  {
    std::lock_guard<std::mutex> lock(session->events_mutex);
    batch.swap(session->pending_events);
  }
  for (const auto& ev : batch) {
    if (session->destroyed) {
      break;
    }
    flutter::EncodableValue payload;
    if (!MdWinuiHost::JsonToEncodable(ev.payload, &payload)) {
      continue;
    }
    const auto* map = std::get_if<flutter::EncodableMap>(&payload);
    if (!map) {
      continue;
    }
    int64_t req_id = 0;
    auto rid_it = map->find(flutter::EncodableValue("requestId"));
    if (rid_it != map->end()) {
      if (const auto* i32 = std::get_if<int32_t>(&rid_it->second)) {
        req_id = *i32;
      } else if (const auto* i64 = std::get_if<int64_t>(&rid_it->second)) {
        req_id = *i64;
      }
    }
    bool ok = false;
    auto ok_it = map->find(flutter::EncodableValue("ok"));
    if (ok_it != map->end()) {
      if (const auto* b = std::get_if<bool>(&ok_it->second)) {
        ok = *b;
      }
    }

    if (ev.name == "alertResult") {
      auto ft_it = session->pending_ft_overwrite_results.find(req_id);
      if (ft_it != session->pending_ft_overwrite_results.end()) {
        auto res = std::move(ft_it->second);
        session->pending_ft_overwrite_results.erase(ft_it);
        session->ft_conflict_open = false;
        auto transfer = session->file_transfer;
        if (HasSessionFileTransfer(*session)) {
          RuntimeCall("fileTransferConflictDone",
                      MakeOwnerHwndJson(session->owner_hwnd));
          if (session->file_transfer == transfer) {
            LayoutSessionFileTransfer(session.get());
          }
        }
        if (!res || !session->registrar) {
          continue;
        }
        if (!HasSessionFileTransfer(*session) ||
            session->file_transfer != transfer) {
          ReplyAlertCancelled(*res);
          continue;
        }
        if (!ok) {
          res->Success();
          continue;
        }
        flutter::EncodableMap reply_map;
        auto copy_key = [&](const char* key) {
          auto it = map->find(flutter::EncodableValue(key));
          if (it != map->end()) {
            reply_map.emplace(flutter::EncodableValue(key), it->second);
          }
        };
        copy_key("button");
        copy_key("checked");
        res->Success(flutter::EncodableValue(std::move(reply_map)));
        continue;
      }
      auto pit = session->pending_alert_results.find(req_id);
      if (pit == session->pending_alert_results.end()) {
        continue;
      }
      auto res = std::move(pit->second);
      session->pending_alert_results.erase(pit);
      if (!res) {
        continue;
      }
      if (!ok) {
        res->Success();
        continue;
      }
      flutter::EncodableMap reply_map;
      auto copy_key = [&](const char* key) {
        auto it = map->find(flutter::EncodableValue(key));
        if (it != map->end()) {
          reply_map.emplace(flutter::EncodableValue(key), it->second);
        }
      };
      copy_key("button");
      copy_key("text");
      copy_key("checked");
      res->Success(flutter::EncodableValue(std::move(reply_map)));
    } else if (ev.name == "menuResult") {
      auto pit = session->pending_menu_results.find(req_id);
      if (pit == session->pending_menu_results.end()) {
        continue;
      }
      auto res = std::move(pit->second);
      session->pending_menu_results.erase(pit);
      if (!res) {
        continue;
      }
      if (!ok) {
        res->Error("unavailable", "Native popup menu unavailable");
        continue;
      }
      auto ch_it = map->find(flutter::EncodableValue("chosen"));
      if (ch_it != map->end()) {
        if (const auto* i32 = std::get_if<int32_t>(&ch_it->second)) {
          res->Success(flutter::EncodableValue(*i32));
          continue;
        }
        if (const auto* i64 = std::get_if<int64_t>(&ch_it->second)) {
          res->Success(flutter::EncodableValue(static_cast<int32_t>(*i64)));
          continue;
        }
      }
      res->Success();
    } else if (ev.name == "remoteChromeCanvasFocus") {
      if (session->chrome_channel) {
        bool focused = false;
        auto fit = map->find(flutter::EncodableValue("focused"));
        if (fit != map->end()) {
          if (const auto* b = std::get_if<bool>(&fit->second)) {
            focused = *b;
          }
        }
        session->chrome_channel->InvokeMethod(
            "canvasFocus",
            std::make_unique<flutter::EncodableValue>(focused));
      }
    } else if (ev.name == "remoteChromeAction") {
      int64_t seq = 0;
      auto seq_it = map->find(flutter::EncodableValue("seq"));
      if (seq_it != map->end()) {
        if (const auto* i32 = std::get_if<int32_t>(&seq_it->second)) {
          seq = *i32;
        } else if (const auto* i64 = std::get_if<int64_t>(&seq_it->second)) {
          seq = *i64;
        }
      }
      if (!session->chrome_channel) {
        OnRemoteChromeActionComplete(session, seq);
        continue;
      }
      flutter::EncodableMap args_map;
      auto sid_it = map->find(flutter::EncodableValue("sessionID"));
      if (sid_it != map->end()) {
        args_map.emplace(flutter::EncodableValue("sessionID"), sid_it->second);
      }
      auto act_it = map->find(flutter::EncodableValue("action"));
      if (act_it != map->end()) {
        args_map.emplace(flutter::EncodableValue("action"), act_it->second);
      }
      std::weak_ptr<SessionWindowState> weak_session = session;
      session->chrome_channel->InvokeMethod(
          "action",
          std::make_unique<flutter::EncodableValue>(std::move(args_map)),
          std::make_unique<flutter::MethodResultFunctions<>>(
              [weak_session, seq](const flutter::EncodableValue*) {
                OnRemoteChromeActionComplete(weak_session, seq);
              },
              [weak_session, seq](const std::string&, const std::string&,
                                  const flutter::EncodableValue*) {
                OnRemoteChromeActionComplete(weak_session, seq);
              },
              [weak_session, seq]() {
                OnRemoteChromeActionComplete(weak_session, seq);
              }));
    } else if (ev.name == "remoteChromeMenuResult") {
      auto pit = session->pending_chrome_menu_results.find(req_id);
      if (pit == session->pending_chrome_menu_results.end()) {
        continue;
      }
      auto res = std::move(pit->second);
      session->pending_chrome_menu_results.erase(pit);
      if (!res) {
        continue;
      }
      auto ch_it = map->find(flutter::EncodableValue("chosen"));
      if (ch_it != map->end()) {
        if (const auto* i32 = std::get_if<int32_t>(&ch_it->second)) {
          res->Success(flutter::EncodableValue(*i32));
          continue;
        }
        if (const auto* i64 = std::get_if<int64_t>(&ch_it->second)) {
          res->Success(flutter::EncodableValue(static_cast<int32_t>(*i64)));
          continue;
        }
      }
      res->Success();
    } else if (ev.name == "remoteChromePanelResult") {
      auto pit = session->pending_chrome_panel_results.find(req_id);
      if (pit == session->pending_chrome_panel_results.end()) {
        continue;
      }
      auto res = std::move(pit->second);
      session->pending_chrome_panel_results.erase(pit);
      if (!res) {
        continue;
      }
      if (!ok) {
        ReplyRemotePresentationUnavailable(session->owner_hwnd, *res);
        continue;
      }
      auto ch_it = map->find(flutter::EncodableValue("chosen"));
      if (ch_it != map->end()) {
        if (const auto* i32 = std::get_if<int32_t>(&ch_it->second)) {
          res->Success(flutter::EncodableValue(*i32));
          continue;
        }
        if (const auto* i64 = std::get_if<int64_t>(&ch_it->second)) {
          res->Success(flutter::EncodableValue(static_cast<int32_t>(*i64)));
          continue;
        }
      }
      res->Success();
    } else if (ev.name == "terminalAction") {
      if (!session->terminal_channel || !session->terminal_attached) continue;
      auto args = *map;
      args.erase(flutter::EncodableValue("ownerHwnd"));
      session->terminal_channel->InvokeMethod(
          "action", std::make_unique<flutter::EncodableValue>(std::move(args)),
          std::make_unique<flutter::MethodResultFunctions<>>(
              [weak = std::weak_ptr<SessionWindowState>(session)](
                  const flutter::EncodableValue* response) {
                const bool* accepted = response ? std::get_if<bool>(response) : nullptr;
                auto current = weak.lock();
                if (accepted && *accepted && current && !current->destroyed &&
                    current->terminal_attached && IsWindow(current->view_hwnd) &&
                    GetForegroundWindow() == current->owner_hwnd &&
                    IsWindowEnabled(current->owner_hwnd)) {
                  SetFocus(current->view_hwnd);
                }
              }, nullptr, nullptr));
    } else if (ev.name == "fileTransferReadDir") {
      if (!session->file_transfer_channel || !session->file_transfer_attached) {
        continue;
      }
      bool local = false;
      if (auto lit = map->find(flutter::EncodableValue("local"));
          lit != map->end()) {
        if (const auto* b = std::get_if<bool>(&lit->second)) {
          local = *b;
        }
      }
      std::string request_id;
      if (auto rit = map->find(flutter::EncodableValue("requestID"));
          rit != map->end()) {
        if (const auto* s = std::get_if<std::string>(&rit->second)) {
          request_id = *s;
        }
      }
      flutter::EncodableMap args_map;
      auto copy_field = [&](const char* key) {
        auto it = map->find(flutter::EncodableValue(key));
        if (it != map->end()) {
          args_map.emplace(flutter::EncodableValue(key), it->second);
        }
      };
      copy_field("sessionID");
      copy_field("requestID");
      copy_field("path");
      copy_field("current");
      copy_field("includeHidden");
      copy_field("navigation");
      std::weak_ptr<FileTransferAttachment> weak_transfer =
          session->file_transfer;
      session->file_transfer_channel->InvokeMethod(
          local ? "readLocalDirectory" : "readRemoteDirectory",
          std::make_unique<flutter::EncodableValue>(std::move(args_map)),
          std::make_unique<flutter::MethodResultFunctions<>>(
              [weak_transfer, local, request_id](
                  const flutter::EncodableValue* val) {
                DeliverFileTransferDirResult(weak_transfer, local, request_id,
                                             val, nullptr);
              },
              [weak_transfer, local, request_id](
                  const std::string&, const std::string& msg,
                  const flutter::EncodableValue*) {
                std::string err = msg.empty() ? "Directory read failed" : msg;
                DeliverFileTransferDirResult(weak_transfer, local, request_id,
                                             nullptr, &err);
              },
              [weak_transfer, local, request_id]() {
                std::string err = "Directory read unimplemented";
                DeliverFileTransferDirResult(weak_transfer, local, request_id,
                                             nullptr, &err);
              }));
    } else if (ev.name == "fileTransferCommitDir") {
      if (!session->file_transfer_channel || !session->file_transfer_attached) {
        continue;
      }
      flutter::EncodableMap args_map;
      for (const char* key : {"sessionID", "local", "path", "includeHidden"}) {
        auto it = map->find(flutter::EncodableValue(key));
        if (it != map->end()) {
          args_map.emplace(flutter::EncodableValue(key), it->second);
        }
      }
      session->file_transfer_channel->InvokeMethod(
          "commitDirectory",
          std::make_unique<flutter::EncodableValue>(std::move(args_map)));
    } else if (ev.name == "fileTransferSendFiles") {
      if (!session->file_transfer_channel || !session->file_transfer_attached) {
        continue;
      }
      bool local = false;
      if (auto lit = map->find(flutter::EncodableValue("local"));
          lit != map->end()) {
        if (const auto* b = std::get_if<bool>(&lit->second)) {
          local = *b;
        }
      }
      flutter::EncodableMap args_map;
      for (const char* key : {"sessionID", "local", "entries"}) {
        auto it = map->find(flutter::EncodableValue(key));
        if (it != map->end()) {
          args_map.emplace(flutter::EncodableValue(key), it->second);
        }
      }
      std::weak_ptr<FileTransferAttachment> weak_transfer =
          session->file_transfer;
      session->file_transfer_channel->InvokeMethod(
          "sendFiles",
          std::make_unique<flutter::EncodableValue>(std::move(args_map)),
          std::make_unique<flutter::MethodResultFunctions<>>(
              [weak_transfer, local](const flutter::EncodableValue*) {
                DeliverFileTransferSendDone(weak_transfer, local, true, nullptr);
              },
              [weak_transfer, local](const std::string&,
                                     const std::string& msg,
                                     const flutter::EncodableValue*) {
                DeliverFileTransferSendDone(weak_transfer, local, false, &msg);
              },
              [weak_transfer, local]() {
                std::string err = "sendFiles unimplemented";
                DeliverFileTransferSendDone(weak_transfer, local, false, &err);
              }));
    } else if (ev.name == "fileTransferJobAction") {
      if (!session->file_transfer_channel || !session->file_transfer_attached) {
        continue;
      }
      std::string action;
      if (auto ait = map->find(flutter::EncodableValue("action"));
          ait != map->end()) {
        if (const auto* s = std::get_if<std::string>(&ait->second)) {
          action = *s;
        }
      }
      if (action != "cancel" && action != "resume" &&
          action != "clearFinished") {
        continue;
      }
      flutter::EncodableMap args_map;
      for (const char* key : {"sessionID", "actionID"}) {
        auto it = map->find(flutter::EncodableValue(key));
        if (it != map->end()) {
          args_map.emplace(flutter::EncodableValue(key), it->second);
        }
      }
      std::weak_ptr<FileTransferAttachment> weak_transfer =
          session->file_transfer;
      session->file_transfer_channel->InvokeMethod(
          action,
          std::make_unique<flutter::EncodableValue>(std::move(args_map)),
          std::make_unique<flutter::MethodResultFunctions<>>(
              [](const flutter::EncodableValue*) {},
              [weak_transfer](const std::string&, const std::string& msg,
                              const flutter::EncodableValue*) {
                DeliverFileTransferActionError(weak_transfer, msg);
              },
              [weak_transfer]() {
                DeliverFileTransferActionError(weak_transfer,
                                               "Job action unavailable");
              }));
    }
  }
}

void MarkSessionWindowDestroyed(SessionWindowState* session,
                                bool reply_pending) {
  if (!session) {
    return;
  }
  bool was_destroyed = session->destroyed;
  session->destroyed = true;
  session->terminal_attached = false;
  if (session->remote_chrome_attached) {
    UnsubclassSessionRemoteChrome(session);
  }
  DetachSessionFileTransfer(session, reply_pending, /*restore_view=*/false);
  if (!was_destroyed && session->owner_hwnd) {
    RuntimeCall("sessionUnregister", MakeOwnerHwndJson(session->owner_hwnd));
  }
  {
    std::lock_guard<std::mutex> lock(session->events_mutex);
    session->pending_events.clear();
  }
  if (reply_pending) {
    auto alerts = std::move(session->pending_alert_results);
    session->pending_alert_results.clear();
    for (auto& kv : alerts) {
      if (kv.second) {
        ReplyAlertCancelled(*kv.second);
      }
    }
    auto menus = std::move(session->pending_menu_results);
    session->pending_menu_results.clear();
    for (auto& kv : menus) {
      if (kv.second) {
        kv.second->Success();
      }
    }
    auto chrome_menus = std::move(session->pending_chrome_menu_results);
    session->pending_chrome_menu_results.clear();
    for (auto& kv : chrome_menus) {
      if (kv.second) {
        kv.second->Success();
      }
    }
    auto chrome_panels = std::move(session->pending_chrome_panel_results);
    session->pending_chrome_panel_results.clear();
    for (auto& kv : chrome_panels) {
      if (kv.second) {
        kv.second->Success();
      }
    }
  } else {
    session->pending_alert_results.clear();
    session->pending_menu_results.clear();
    session->pending_chrome_menu_results.clear();
    session->pending_chrome_panel_results.clear();
  }
}

bool SessionTopLevelWindowProc(HWND hwnd,
                               UINT message,
                               WPARAM wparam,
                               LPARAM lparam,
                               void* user_data,
                               LRESULT* result) {
  (void)wparam;
  (void)lparam;
  auto session = FindSession(hwnd);
  if (!session || session.get() != user_data) {
    return false;
  }
  if (message == MdWinuiHost::kWmEvent) {
    DrainSessionEvents(session);
    if (result) {
      *result = 0;
    }
    return true;
  }
  if (message == WM_DESTROY) {
    MarkSessionWindowDestroyed(session.get(), /*reply_pending=*/true);
    return false;
  }
  return false;
}

void OnSessionRegistrarDestroyed(FlutterDesktopPluginRegistrarRef registrar) {
  auto& rt = Runtime();
  std::shared_ptr<SessionWindowState> session;
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    auto rit = rt.registrar_to_hwnd.find(registrar);
    if (rit != rt.registrar_to_hwnd.end()) {
      HWND owner = rit->second;
      rt.registrar_to_hwnd.erase(rit);
      auto sit = rt.sessions.find(owner);
      if (sit != rt.sessions.end()) {
        session = std::move(sit->second);
        rt.sessions.erase(sit);
      }
    }
  }
  if (!session) {
    return;
  }
  if (session->delegate_registered) {
    FlutterDesktopPluginRegistrarUnregisterTopLevelWindowProcDelegate(
        registrar, &SessionTopLevelWindowProc);
    session->delegate_registered = false;
  }
  session->registrar = nullptr;
  MarkSessionWindowDestroyed(session.get(), /*reply_pending=*/false);
  // A view-owned engine invalidates its messenger before this callback.
  if (FlutterDesktopMessengerIsAvailable(
          FlutterDesktopPluginRegistrarGetMessenger(registrar))) {
    if (session->terminal_channel) {
      session->terminal_channel->SetMethodCallHandler(nullptr);
    }
    if (session->file_transfer_channel) {
      session->file_transfer_channel->SetMethodCallHandler(nullptr);
    }
    if (session->chrome_channel) {
      session->chrome_channel->SetMethodCallHandler(nullptr);
    }
    if (session->channel) {
      session->channel->SetMethodCallHandler(nullptr);
    }
  }
  session->terminal_channel.reset();
  session->file_transfer_channel.reset();
  session->chrome_channel.reset();
  session->channel.reset();
}

void HandleTerminalMethodCall(
    const std::shared_ptr<SessionWindowState>& session,
    const flutter::MethodCall<>& call,
    std::unique_ptr<flutter::MethodResult<>> result) {
  const auto& method = call.method_name();
  if (method != "attach" && method != "update" && method != "detach") {
    result->NotImplemented();
    return;
  }
  if (!session || session->destroyed || session->file_transfer_attached ||
      session->remote_chrome_attached) {
    result->Success(flutter::EncodableValue(false));
    return;
  }

  std::string payload = MakeOwnerHwndJson(session->owner_hwnd);
  if (method == "detach") {
    if (session->terminal_attached) RuntimeCall("terminalDetach", payload);
    session->terminal_attached = false;
    result->Success();
    return;
  }
  const auto* args = call.arguments();
  if (!args || !std::holds_alternative<flutter::EncodableMap>(*args) ||
      (method == "update" && !session->terminal_attached)) {
    result->Success(flutter::EncodableValue(false));
    return;
  }
  payload.pop_back();
  payload += ",\"viewHwnd\":" + std::to_string(HwndToInt64(session->view_hwnd));
  payload += ",\"snapshot\":" + MdWinuiHost::EncodableToJson(*args) + "}";
  std::string reply;
  const bool attaching = method == "attach";
  const bool ok = RuntimeCall(attaching ? "terminalAttach" : "terminalUpdate",
                              payload, &reply) && IsOkReply(reply);
  if (attaching && ok) session->terminal_attached = true;
  result->Success(flutter::EncodableValue(ok));
}

void HandleFileTransferMethodCall(
    const std::shared_ptr<SessionWindowState>& session,
    const flutter::MethodCall<>& call,
    std::unique_ptr<flutter::MethodResult<>> result) {
  auto& rt = Runtime();
  HWND owner_hwnd = session ? session->owner_hwnd : nullptr;

  const std::string& method = call.method_name();
  if (method == "available") {
    bool ok = false;
    if (session && !session->destroyed && rt.initialized) {
      std::string reply;
      ok = RuntimeCall("fileTransferAvailable", "{}", &reply) &&
           IsOkReply(reply);
    }
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "attach") {
    if (!session || session->destroyed || !rt.initialized ||
        session->file_transfer_attached || session->remote_chrome_attached ||
        !session->view_hwnd || !IsWindow(session->view_hwnd) ||
        !call.arguments()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    const auto* raw_map = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!raw_map) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    std::string session_id;
    auto sid_it = raw_map->find(flutter::EncodableValue("sessionID"));
    if (sid_it != raw_map->end()) {
      if (const auto* s = std::get_if<std::string>(&sid_it->second)) {
        session_id = *s;
      }
    }
    if (session_id.empty()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }

    auto transfer = std::make_shared<FileTransferAttachment>(
        FileTransferAttachment{std::move(session_id), session});
    flutter::EncodableMap req = *raw_map;
    req[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    req[flutter::EncodableValue("viewHwnd")] =
        flutter::EncodableValue(HwndToInt64(session->view_hwnd));

    std::string reply;
    flutter::EncodableValue parsed;
    const ULONGLONG started = GetTickCount64();
    if (!RuntimeCall("fileTransferAttach",
                     MdWinuiHost::EncodableToJson(
                         flutter::EncodableValue(std::move(req))),
                     &reply) ||
        !IsOkReply(reply)) {
      RuntimeCall("fileTransferDetach", MakeOwnerHwndJson(owner_hwnd));
      result->Success(flutter::EncodableValue(false));
      return;
    }

    HWND island_hwnd = nullptr;
    const auto* rmap = MdWinuiHost::JsonToEncodable(reply, &parsed)
                           ? std::get_if<flutter::EncodableMap>(&parsed)
                           : nullptr;
    if (rmap) {
      auto iit = rmap->find(flutter::EncodableValue("islandHwnd"));
      if (iit != rmap->end()) {
        if (const auto* i64 = std::get_if<int64_t>(&iit->second)) {
          island_hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(*i64));
        } else if (const auto* i32 = std::get_if<int32_t>(&iit->second)) {
          island_hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(*i32));
        }
      }
    }
    if (session->destroyed) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    if (!IsWindow(island_hwnd) || !InstallSessionSubclasses(*session)) {
      RuntimeCall("fileTransferDetach", MakeOwnerHwndJson(owner_hwnd));
      result->Success(flutter::EncodableValue(false));
      return;
    }

    session->file_transfer_hwnd = island_hwnd;
    session->file_transfer = transfer;
    session->file_transfer_attached = true;
    session->ft_showing_flutter = false;
    session->ft_conflict_open = false;

    if (GetTickCount64() - started >= kNativeAttachBudgetMs ||
        !LayoutSessionFileTransfer(session.get()) ||
        GetTickCount64() - started >= kNativeAttachBudgetMs) {
      HostLog("file transfer: layout failed or over budget (%llu ms); "
              "using Flutter window",
              static_cast<unsigned long long>(GetTickCount64() - started));
      if (session->file_transfer == transfer) {
        DetachSessionFileTransfer(session.get(), /*reply_pending=*/true,
                                  /*restore_view=*/true);
      }
      result->Success(flutter::EncodableValue(false));
      return;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (!session || session->destroyed || !session->file_transfer_attached ||
      !rt.initialized || !call.arguments()) {
    result->Success();
    return;
  }
  const auto* raw_map = std::get_if<flutter::EncodableMap>(call.arguments());
  if (!raw_map) {
    result->Success();
    return;
  }
  auto sid_it = raw_map->find(flutter::EncodableValue("sessionID"));
  if (sid_it == raw_map->end()) {
    result->Success();
    return;
  }
  const auto* sid = std::get_if<std::string>(&sid_it->second);
  if (!sid || *sid != session->file_transfer->session_id) {
    result->Success();
    return;
  }

  if (method == "detach") {
    DetachSessionFileTransfer(session.get(), /*reply_pending=*/true,
                              /*restore_view=*/true);
    result->Success();
    return;
  }

  if (method == "showFlutter") {
    bool show = false;
    auto sit = raw_map->find(flutter::EncodableValue("show"));
    if (sit != raw_map->end()) {
      if (const auto* b = std::get_if<bool>(&sit->second)) {
        show = *b;
      }
    }
    session->ft_showing_flutter = show;
    LayoutSessionFileTransfer(session.get());
    result->Success();
    return;
  }

  if (method == "ready" || method == "state" || method == "jobs" ||
      method == "refresh") {
    flutter::EncodableMap args_map = *raw_map;
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    std::string dll_method;
    if (method == "ready") {
      dll_method = "fileTransferReady";
    } else if (method == "state") {
      dll_method = "fileTransferState";
    } else if (method == "jobs") {
      dll_method = "fileTransferJobs";
    } else {
      dll_method = "fileTransferRefresh";
    }
    RuntimeCall(dll_method.c_str(),
                MdWinuiHost::EncodableToJson(
                    flutter::EncodableValue(std::move(args_map))));
    result->Success();
    return;
  }

  if (method == "overwrite") {
    if (session->ft_conflict_open) {
      result->Success();
      return;
    }
    flutter::EncodableMap args_map = *raw_map;
    int64_t req_id = session->next_request_id++;
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    args_map[flutter::EncodableValue("requestId")] =
        flutter::EncodableValue(req_id);
    session->pending_ft_overwrite_results.emplace(req_id, std::move(result));
    session->ft_conflict_open = true;
    auto transfer = session->file_transfer;
    LayoutSessionFileTransfer(session.get());
    if (!HasSessionFileTransfer(*session) || session->file_transfer != transfer) {
      return;
    }

    std::string reply;
    bool ok = RuntimeCall("fileTransferOverwrite",
                          MdWinuiHost::EncodableToJson(
                              flutter::EncodableValue(std::move(args_map))),
                          &reply) &&
              IsOkReply(reply);
    if (!ok && HasSessionFileTransfer(*session) &&
        session->file_transfer == transfer) {
      session->ft_conflict_open = false;
      LayoutSessionFileTransfer(session.get());
      auto pit = session->pending_ft_overwrite_results.find(req_id);
      if (pit != session->pending_ft_overwrite_results.end()) {
        auto res = std::move(pit->second);
        session->pending_ft_overwrite_results.erase(pit);
        if (res) {
          res->Success();
        }
      }
    }
    return;
  }

  result->NotImplemented();
}

void HandleRemoteChromeMethodCall(
    HWND owner_hwnd,
    const flutter::MethodCall<>& call,
    std::unique_ptr<flutter::MethodResult<>> result) {
  auto& rt = Runtime();
  auto session = FindSession(owner_hwnd);
  const std::string& method = call.method_name();
  if (method == "snapshot") {
    if (session && !session->destroyed && session->remote_chrome_attached &&
        rt.initialized && call.arguments()) {
      flutter::EncodableMap args_map;
      if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
        args_map = *m;
      }
      bool relayout = false;
      auto fs_it = args_map.find(flutter::EncodableValue("fullscreen"));
      if (fs_it != args_map.end()) {
        if (const auto* b = std::get_if<bool>(&fs_it->second)) {
          if (session->chrome_fullscreen != *b) {
            session->chrome_fullscreen = *b;
            relayout = session->remote_chrome_panels_enabled;
            if (*b) {
              session->chrome_max_nc_pressed = false;
              session->chrome_tracking_nc_leave = false;
            }
          }
        }
      }
      args_map[flutter::EncodableValue("ownerHwnd")] =
          flutter::EncodableValue(HwndToInt64(owner_hwnd));
      std::string json =
          MdWinuiHost::EncodableToJson(flutter::EncodableValue(std::move(args_map)));
      RuntimeCall("remoteChromeSnapshot", json);
      if (relayout) LayoutSessionRemoteChrome(session.get());
    }
    result->Success();
    return;
  }

  if (method == "menu") {
    const auto* args = call.arguments()
                           ? std::get_if<flutter::EncodableMap>(call.arguments())
                           : nullptr;
    const bool strict = session && session->remote_chrome_panels_enabled &&
                        args && args->count(flutter::EncodableValue("reportUnavailable"));
    if (!session || session->destroyed || !session->remote_chrome_attached ||
        !rt.initialized || !call.arguments()) {
      if (strict) {
        result->Error("blocked", "Session window unavailable");
      } else {
        result->Success();
      }
      return;
    }
    flutter::EncodableMap args_map;
    if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
      args_map = *m;
    }
    int64_t req_id = session->next_request_id++;
    args_map[flutter::EncodableValue("requestId")] =
        flutter::EncodableValue(req_id);
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    session->pending_chrome_menu_results.emplace(req_id, std::move(result));
    std::string json =
        MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
    std::string reply;
    bool ok = RuntimeCall("remoteChromeMenu", json, &reply) && IsOkReply(reply);
    if (!ok) {
      auto it = session->pending_chrome_menu_results.find(req_id);
      if (it != session->pending_chrome_menu_results.end()) {
        auto res = std::move(it->second);
        session->pending_chrome_menu_results.erase(it);
        if (res) {
          if (strict) {
            ReplyRemotePresentationUnavailable(owner_hwnd, *res);
          } else {
            res->Success();
          }
        }
      }
    }
    return;
  }

  if (method == "canvas") {
    if (session && !session->destroyed && session->remote_chrome_attached &&
        rt.initialized) {
      RuntimeCall("remoteChromeRestoreCanvas", MakeOwnerHwndJson(owner_hwnd));
    }
    result->Success();
    return;
  }

  if (method == "enablePanels") {
    bool enabled = false;
    if (session && !session->destroyed && session->remote_chrome_attached &&
        rt.initialized) {
      std::string reply;
      enabled = RuntimeCall("remoteChromeEnablePanels",
                            MakeOwnerHwndJson(owner_hwnd), &reply) &&
                IsOkReply(reply) && !session->destroyed;
      session->remote_chrome_panels_enabled = enabled;
      if (enabled && session->chrome_fullscreen) {
        LayoutSessionRemoteChrome(session.get());
      }
    }
    result->Success(flutter::EncodableValue(enabled));
    return;
  }

  if (method == "panel") {
    if (!session || session->destroyed || !session->remote_chrome_attached ||
        !rt.initialized || !call.arguments()) {
      result->Error("unavailable", "Native remote panel unavailable");
      return;
    }
    flutter::EncodableMap args_map;
    if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
      args_map = *m;
    }
    int64_t req_id = rt.next_panel_request_id++;
    args_map[flutter::EncodableValue("requestId")] =
        flutter::EncodableValue(req_id);
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    session->pending_chrome_panel_results.emplace(req_id, std::move(result));
    std::string json =
        MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
    std::string reply;
    const ULONGLONG started = GetTickCount64();
    bool ok = RuntimeCall("remoteChromePanel", json, &reply) && IsOkReply(reply);
    if (!ok || GetTickCount64() - started >= kNativeAttachBudgetMs) {
      auto it = session->pending_chrome_panel_results.find(req_id);
      if (it != session->pending_chrome_panel_results.end()) {
        auto res = std::move(it->second);
        session->pending_chrome_panel_results.erase(it);
        RuntimeCall("remoteChromePanelDismiss", json);
        if (res) {
          ReplyRemotePresentationUnavailable(owner_hwnd, *res);
        }
      }
    }
    return;
  }

  if (method == "panelUpdate") {
    if (session && !session->destroyed && session->remote_chrome_attached &&
        rt.initialized && call.arguments()) {
      flutter::EncodableMap args_map;
      if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
        args_map = *m;
      }
      args_map[flutter::EncodableValue("ownerHwnd")] =
          flutter::EncodableValue(HwndToInt64(owner_hwnd));
      std::string json =
          MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
      RuntimeCall("remoteChromePanelUpdate", json);
    }
    result->Success();
    return;
  }

  if (method == "panelDismiss") {
    if (session && !session->destroyed && session->remote_chrome_attached &&
        rt.initialized) {
      flutter::EncodableMap args_map;
      if (call.arguments()) {
        if (const auto* m =
                std::get_if<flutter::EncodableMap>(call.arguments())) {
          args_map = *m;
        }
      }
      args_map[flutter::EncodableValue("ownerHwnd")] =
          flutter::EncodableValue(HwndToInt64(owner_hwnd));
      std::string json =
          MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
      RuntimeCall("remoteChromePanelDismiss", json);
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}

void HandleSessionMethodCall(
    HWND owner_hwnd,
    const flutter::MethodCall<>& call,
    std::unique_ptr<flutter::MethodResult<>> result) {
  auto& rt = Runtime();
  auto session = FindSession(owner_hwnd);

  const std::string& method = call.method_name();
  if (method == "capabilities") {
    flutter::EncodableMap caps;
    if (session && !session->destroyed && rt.initialized) {
      std::string reply;
      flutter::EncodableValue parsed;
      if (RuntimeCall("sessionCapabilities", MakeOwnerHwndJson(owner_hwnd),
                      &reply) &&
          MdWinuiHost::JsonToEncodable(reply, &parsed)) {
        if (const auto* map = std::get_if<flutter::EncodableMap>(&parsed)) {
          if (map->find(flutter::EncodableValue("error")) == map->end()) {
            caps = *map;
          }
        }
      }
    }
    result->Success(flutter::EncodableValue(std::move(caps)));
    return;
  }

  if (method == "alert") {
    if (!session || session->destroyed || !rt.initialized ||
        !call.arguments()) {
      result->Success();
      return;
    }
    flutter::EncodableMap args_map;
    if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
      args_map = *m;
    }
    int64_t req_id = session->next_request_id++;
    args_map[flutter::EncodableValue("requestId")] =
        flutter::EncodableValue(req_id);
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    session->pending_alert_results.emplace(req_id, std::move(result));
    std::string json =
        MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
    std::string reply;
    bool ok = RuntimeCall("alert", json, &reply) && IsOkReply(reply);
    if (!ok) {
      auto it = session->pending_alert_results.find(req_id);
      if (it != session->pending_alert_results.end()) {
        auto res = std::move(it->second);
        session->pending_alert_results.erase(it);
        if (res) {
          res->Success();
        }
      }
    }
    return;
  }

  if (method == "dismissAlerts") {
    if (session && !session->destroyed && rt.initialized) {
      flutter::EncodableMap args_map;
      if (call.arguments()) {
        if (const auto* m =
                std::get_if<flutter::EncodableMap>(call.arguments())) {
          args_map = *m;
        }
      }
      args_map[flutter::EncodableValue("ownerHwnd")] =
          flutter::EncodableValue(HwndToInt64(owner_hwnd));
      std::string json =
          MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
      RuntimeCall("dismissAlerts", json);
    }
    result->Success();
    return;
  }

  if (method == "popUpMenu") {
    if (!session || session->destroyed || !rt.initialized ||
        !call.arguments()) {
      result->Error("unavailable", "Native popup menu unavailable");
      return;
    }
    flutter::EncodableMap args_map;
    if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
      args_map = *m;
    }
    int64_t req_id = session->next_request_id++;
    args_map[flutter::EncodableValue("requestId")] =
        flutter::EncodableValue(req_id);
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    HWND view_hwnd = session->view_hwnd ? session->view_hwnd : owner_hwnd;
    POINT origin{0, 0};
    if (view_hwnd) {
      ClientToScreen(view_hwnd, &origin);
    }
    args_map[flutter::EncodableValue("viewOrigin")] =
        flutter::EncodableValue(flutter::EncodableList{
            flutter::EncodableValue(static_cast<int32_t>(origin.x)),
            flutter::EncodableValue(static_cast<int32_t>(origin.y)),
        });
    args_map[flutter::EncodableValue("dpi")] = flutter::EncodableValue(
        static_cast<int32_t>(MdWinuiHost::GetWindowDpi(owner_hwnd)));
    session->pending_menu_results.emplace(req_id, std::move(result));
    std::string json =
        MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
    std::string reply;
    bool ok = RuntimeCall("popUpMenu", json, &reply) && IsOkReply(reply);
    if (!ok) {
      auto it = session->pending_menu_results.find(req_id);
      if (it != session->pending_menu_results.end()) {
        auto res = std::move(it->second);
        session->pending_menu_results.erase(it);
        if (res) {
          res->Error("unavailable", "Native popup menu unavailable");
        }
      }
    }
    return;
  }

  if (method == "toast") {
    if (!session || session->destroyed || !rt.initialized ||
        !call.arguments()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    flutter::EncodableMap args_map;
    if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
      args_map = *m;
    }
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    std::string json =
        MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
    std::string reply;
    bool ok = RuntimeCall("toast", json, &reply) && IsOkReply(reply);
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "sheetShow") {
    if (!session || session->destroyed || !rt.initialized ||
        !call.arguments()) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    flutter::EncodableMap args_map;
    if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
      args_map = *m;
    }
    args_map[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    std::string json =
        MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
    std::string reply;
    bool shown =
        RuntimeCall("sessionSheetShow", json, &reply) && reply == "true";
    result->Success(flutter::EncodableValue(shown));
    return;
  }

  if (method == "sheetUpdate") {
    if (session && !session->destroyed && rt.initialized && call.arguments()) {
      flutter::EncodableMap args_map;
      if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
        args_map = *m;
      }
      args_map[flutter::EncodableValue("ownerHwnd")] =
          flutter::EncodableValue(HwndToInt64(owner_hwnd));
      std::string json =
          MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
      RuntimeCall("sessionSheetUpdate", json);
    }
    result->Success();
    return;
  }

  if (method == "sheetClose") {
    bool ok = false;
    if (session && !session->destroyed && rt.initialized) {
      flutter::EncodableMap args_map;
      if (call.arguments()) {
        if (const auto* m =
                std::get_if<flutter::EncodableMap>(call.arguments())) {
          args_map = *m;
        }
      }
      args_map[flutter::EncodableValue("ownerHwnd")] =
          flutter::EncodableValue(HwndToInt64(owner_hwnd));
      std::string json =
          MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));
      std::string reply;
      ok = RuntimeCall("sessionSheetClose", json, &reply) && reply == "true";
    }
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "remoteChromeAttach") {
    if (!session || session->destroyed || !rt.initialized ||
        session->file_transfer_attached || !session->messenger ||
        !session->view_hwnd || !IsWindow(session->view_hwnd)) {
      HostLog("remote chrome: not attached (session %d, runtime %d, "
              "file transfer %d, view %d); using Flutter title bar",
              session && !session->destroyed ? 1 : 0, rt.initialized ? 1 : 0,
              session && session->file_transfer_attached ? 1 : 0,
              session && session->view_hwnd && IsWindow(session->view_hwnd)
                  ? 1 : 0);
      result->Success(flutter::EncodableValue(false));
      return;
    }
    double height = 40.0;
    if (call.arguments()) {
      if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
        auto hit = m->find(flutter::EncodableValue("height"));
        if (hit != m->end()) {
          if (const auto* d = std::get_if<double>(&hit->second)) {
            height = *d;
          } else if (const auto* i32 = std::get_if<int32_t>(&hit->second)) {
            height = static_cast<double>(*i32);
          } else if (const auto* i64 = std::get_if<int64_t>(&hit->second)) {
            height = static_cast<double>(*i64);
          }
        }
      }
    }
    if (!std::isfinite(height) || height <= 0.0) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    if (session->remote_chrome_attached) {
      session->chrome_logical_height = height;
      LayoutSessionRemoteChrome(session.get());
      result->Success(flutter::EncodableValue(HasSessionRemoteChrome(*session)));
      return;
    }

    flutter::EncodableMap req;
    req[flutter::EncodableValue("ownerHwnd")] =
        flutter::EncodableValue(HwndToInt64(owner_hwnd));
    req[flutter::EncodableValue("viewHwnd")] =
        flutter::EncodableValue(HwndToInt64(session->view_hwnd));
    req[flutter::EncodableValue("height")] = flutter::EncodableValue(height);
    std::string reply;
    flutter::EncodableValue parsed;
    const ULONGLONG started = GetTickCount64();
    if (!RuntimeCall("remoteChromeAttach",
                     MdWinuiHost::EncodableToJson(
                         flutter::EncodableValue(std::move(req))),
                     &reply) ||
        !IsOkReply(reply)) {
      HostLog("remote chrome: md_winui remoteChromeAttach failed after %llu ms; "
              "using Flutter title bar",
              static_cast<unsigned long long>(GetTickCount64() - started));
      RuntimeCall("remoteChromeDetach", MakeOwnerHwndJson(owner_hwnd));
      result->Success(flutter::EncodableValue(false));
      return;
    }
    HWND chrome_hwnd = nullptr;
    const auto* rmap = MdWinuiHost::JsonToEncodable(reply, &parsed)
                           ? std::get_if<flutter::EncodableMap>(&parsed)
                           : nullptr;
    if (rmap) {
      auto cit = rmap->find(flutter::EncodableValue("chromeHwnd"));
      if (cit != rmap->end()) {
        if (const auto* i64 = std::get_if<int64_t>(&cit->second)) {
          chrome_hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(*i64));
        } else if (const auto* i32 = std::get_if<int32_t>(&cit->second)) {
          chrome_hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(*i32));
        }
      }
    }
    if (session->destroyed) {
      result->Success(flutter::EncodableValue(false));
      return;
    }
    if (!IsWindow(chrome_hwnd) || !InstallSessionSubclasses(*session)) {
      HostLog("remote chrome: %s; using Flutter title bar",
              IsWindow(chrome_hwnd) ? "window subclass failed"
                                    : "no chrome window");
      RuntimeCall("remoteChromeDetach", MakeOwnerHwndJson(owner_hwnd));
      result->Success(flutter::EncodableValue(false));
      return;
    }

    session->chrome_hwnd = chrome_hwnd;
    session->chrome_logical_height = height;
    session->remote_chrome_attached = true;
    if (GetTickCount64() - started >= kNativeAttachBudgetMs ||
        !LayoutSessionRemoteChrome(session.get()) ||
        GetTickCount64() - started >= kNativeAttachBudgetMs) {
      HostLog("remote chrome: layout failed or over budget (%llu ms); "
              "using Flutter title bar",
              static_cast<unsigned long long>(GetTickCount64() - started));
      if (!session->destroyed) {
        UnsubclassSessionRemoteChrome(session.get());
        RuntimeCall("remoteChromeDetach", MakeOwnerHwndJson(owner_hwnd));
        RECT client{};
        if (!session->destroyed && GetClientRect(owner_hwnd, &client)) {
          MoveWindow(session->view_hwnd, client.left, client.top,
                     client.right - client.left, client.bottom - client.top,
                     TRUE);
        }
      }
      result->Success(flutter::EncodableValue(false));
      return;
    }
    session->chrome_channel = std::make_unique<flutter::MethodChannel<>>(
        session->messenger, "mydesk/remote_chrome",
        &flutter::StandardMethodCodec::GetInstance());
    session->chrome_channel->SetMethodCallHandler(
        [owner_hwnd](const flutter::MethodCall<>& chrome_call,
                     std::unique_ptr<flutter::MethodResult<>> chrome_res) {
          HandleRemoteChromeMethodCall(owner_hwnd, chrome_call,
                                       std::move(chrome_res));
        });

    result->Success(flutter::EncodableValue(true));
    return;
  }

  result->NotImplemented();
}

void ShutdownProcessRuntime() {
  auto& rt = Runtime();
  if (rt.shutting_down) {
    return;
  }
  rt.shutting_down = true;
  std::vector<std::shared_ptr<SessionWindowState>> old_sessions;
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    rt.main_host = nullptr;
    rt.main_hwnd = nullptr;
    old_sessions.reserve(rt.sessions.size());
    for (const auto& kv : rt.sessions) {
      old_sessions.push_back(kv.second);
    }
  }
  for (auto& session : old_sessions) {
    MarkSessionWindowDestroyed(session.get(), /*reply_pending=*/true);
    if (session->delegate_registered && session->registrar) {
      FlutterDesktopPluginRegistrarUnregisterTopLevelWindowProcDelegate(
          session->registrar, &SessionTopLevelWindowProc);
      session->delegate_registered = false;
    }
    if (session->terminal_channel) {
      session->terminal_channel->SetMethodCallHandler(nullptr);
      session->terminal_channel.reset();
    }
    if (session->file_transfer_channel) {
      session->file_transfer_channel->SetMethodCallHandler(nullptr);
      session->file_transfer_channel.reset();
    }
    if (session->chrome_channel) {
      session->chrome_channel->SetMethodCallHandler(nullptr);
      session->chrome_channel.reset();
    }
    if (session->channel) {
      session->channel->SetMethodCallHandler(nullptr);
      session->channel.reset();
    }
  }
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    rt.registrar_to_hwnd.clear();
    rt.sessions.clear();
  }
  old_sessions.clear();
  if (rt.main_file_transfer_channel) {
    rt.main_file_transfer_channel->SetMethodCallHandler(nullptr);
    rt.main_file_transfer_channel.reset();
  }

  if (rt.set_event_callback_fn) {
    rt.set_event_callback_fn(nullptr, nullptr);
  }
  if (rt.shutdown_fn) {
    rt.shutdown_fn();
  }
  if (rt.module) {
    FreeLibrary(rt.module);
    rt.module = nullptr;
  }
  ResetRuntimeFunctions(rt);
  rt.initialized = false;
  rt.shutting_down = false;
}

}  // namespace

MdWinuiHost::~MdWinuiHost() {
  Shutdown();
}

// static
UINT MdWinuiHost::GetWindowDpi(HWND hwnd) {
  return QueryWindowDpi(hwnd);
}

// static
std::string MdWinuiHost::Base64Encode(const uint8_t* data, size_t len) {
  static constexpr char kTable[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  if (!data || len == 0) {
    return {};
  }
  std::string out;
  out.reserve(((len + 2) / 3) * 4);
  size_t i = 0;
  while (i + 3 <= len) {
    uint32_t v = (static_cast<uint32_t>(data[i]) << 16) |
                 (static_cast<uint32_t>(data[i + 1]) << 8) |
                 static_cast<uint32_t>(data[i + 2]);
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back(kTable[(v >> 6) & 0x3F]);
    out.push_back(kTable[v & 0x3F]);
    i += 3;
  }
  size_t rem = len - i;
  if (rem == 1) {
    uint32_t v = static_cast<uint32_t>(data[i]) << 16;
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back('=');
    out.push_back('=');
  } else if (rem == 2) {
    uint32_t v = (static_cast<uint32_t>(data[i]) << 16) |
                 (static_cast<uint32_t>(data[i + 1]) << 8);
    out.push_back(kTable[(v >> 18) & 0x3F]);
    out.push_back(kTable[(v >> 12) & 0x3F]);
    out.push_back(kTable[(v >> 6) & 0x3F]);
    out.push_back('=');
  }
  return out;
}

// static
std::string MdWinuiHost::EncodableToJson(const flutter::EncodableValue& value) {
  std::string out;
  out.reserve(256);
  AppendEncodableJson(value, &out);
  return out;
}

// static
bool MdWinuiHost::JsonToEncodable(std::string_view json,
                                  flutter::EncodableValue* out) {
  if (!out) {
    return false;
  }
  EncodableJsonParser parser(json);
  return parser.Parse(out);
}

// static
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

// static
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

// static
bool MdWinuiHost::AttachSessionWindow(flutter::FlutterViewController* controller,
                                      const wchar_t* app_name) {
  if (!controller || !controller->engine() || !controller->view()) {
    return false;
  }
  HWND view_hwnd = controller->view()->GetNativeWindow();
  if (!view_hwnd || !IsWindow(view_hwnd)) {
    return false;
  }
  HWND owner_hwnd = GetAncestor(view_hwnd, GA_ROOT);
  if (!owner_hwnd || !IsWindow(owner_hwnd)) {
    owner_hwnd = GetParent(view_hwnd);
  }
  if (!owner_hwnd || !IsWindow(owner_hwnd)) {
    return false;
  }

  if (!EnsureRuntimeLoaded(app_name, &MdWinuiHost::OnRuntimeEvent)) {
    return false;
  }

  auto& rt = Runtime();
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    if (owner_hwnd == rt.main_hwnd) {
      return false;
    }
    if (rt.sessions.find(owner_hwnd) != rt.sessions.end()) {
      return true;
    }
  }

  std::string reply;
  if (!RuntimeCall("sessionRegister", MakeOwnerHwndJson(owner_hwnd), &reply) ||
      !IsOkReply(reply)) {
    // Old W2/W3/W4 md_winui.dll or registration error: keep Flutter dialogs.
    return false;
  }

  FlutterDesktopPluginRegistrarRef registrar =
      controller->engine()->GetRegistrarForPlugin("MyDeskNativeSession");
  if (!registrar) {
    RuntimeCall("sessionUnregister", MakeOwnerHwndJson(owner_hwnd));
    return false;
  }

  auto session = std::make_shared<SessionWindowState>();
  session->owner_hwnd = owner_hwnd;
  session->view_hwnd = view_hwnd;
  session->registrar = registrar;
  session->messenger = controller->engine()->messenger();
  session->channel = std::make_unique<flutter::MethodChannel<>>(
      session->messenger, "mydesk/native",
      &flutter::StandardMethodCodec::GetInstance());
  session->channel->SetMethodCallHandler(
      [owner_hwnd](const flutter::MethodCall<>& call,
                   std::unique_ptr<flutter::MethodResult<>> result) {
        HandleSessionMethodCall(owner_hwnd, call, std::move(result));
      });
  session->file_transfer_channel = std::make_unique<flutter::MethodChannel<>>(
      session->messenger, "mydesk/file_transfer",
      &flutter::StandardMethodCodec::GetInstance());
  session->file_transfer_channel->SetMethodCallHandler(
      [weak_session = std::weak_ptr<SessionWindowState>(session)](
          const flutter::MethodCall<>& call,
          std::unique_ptr<flutter::MethodResult<>> result) {
        HandleFileTransferMethodCall(weak_session.lock(), call,
                                     std::move(result));
      });

  session->terminal_channel = std::make_unique<flutter::MethodChannel<>>(
      session->messenger, "mydesk/terminal",
      &flutter::StandardMethodCodec::GetInstance());
  session->terminal_channel->SetMethodCallHandler(
      [weak = std::weak_ptr<SessionWindowState>(session)](
          const flutter::MethodCall<>& call,
          std::unique_ptr<flutter::MethodResult<>> result) {
        HandleTerminalMethodCall(weak.lock(), call, std::move(result));
      });

  SessionWindowState* raw_session = session.get();
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    rt.sessions.emplace(owner_hwnd, std::move(session));
    rt.registrar_to_hwnd[registrar] = owner_hwnd;
  }

  FlutterDesktopPluginRegistrarRegisterTopLevelWindowProcDelegate(
      registrar, &SessionTopLevelWindowProc, raw_session);
  raw_session->delegate_registered = true;
  FlutterDesktopPluginRegistrarSetDestructionHandler(
      registrar, &OnSessionRegistrarDestroyed);
  return true;
}

// static
bool MdWinuiHost::PreTranslateGlobalMessage(MSG* msg) {
  auto& rt = Runtime();
  if (!rt.initialized || !rt.pretranslate_fn || !msg) {
    return false;
  }
  return rt.pretranslate_fn(msg) != 0;
}

// static
md_drag_overlay::RenderView MdWinuiHost::LoadDragOverlayView() {
  wchar_t path[MAX_PATH];
  const DWORD length = GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (length == 0 || length >= MAX_PATH) return nullptr;
  std::wstring app_name(path, length);
  app_name.erase(0, app_name.find_last_of(L"\\/") + 1);
  const auto extension = app_name.find_last_of(L'.');
  if (extension != std::wstring::npos) app_name.resize(extension);
  if (!EnsureRuntimeLoaded(app_name.c_str(), &MdWinuiHost::OnRuntimeEvent,
                           std::nullopt, md_drag_overlay::kViewExport)) {
    return nullptr;
  }
  return reinterpret_cast<md_drag_overlay::RenderView>(
      GetProcAddress(Runtime().module, md_drag_overlay::kViewExport));
}

// static
void MdWinuiHost::ShutdownGlobalRuntime() {
  ShutdownProcessRuntime();
}

bool MdWinuiHost::Attach(HWND host_hwnd,
                         const wchar_t* app_name,
                         const char* display_name_utf8) {
  Shutdown();

  if (!host_hwnd || !IsWindow(host_hwnd)) {
    return false;
  }
  const ULONGLONG started = GetTickCount64();
  if (!EnsureRuntimeLoaded(app_name, &MdWinuiHost::OnRuntimeEvent, started)) {
    return false;
  }

  auto& rt = Runtime();
  host_hwnd_ = host_hwnd;
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    rt.main_host = this;
    rt.main_hwnd = host_hwnd;
  }

  if (GetTickCount64() - started >= kMainWindowAttachBudgetMs) {
    HostLog("main window: attach budget used up after loading");
    Shutdown();
    return false;
  }
  sidebar_hwnd_ = rt.attach_fn(host_hwnd);
  topbar_hwnd_ = rt.topbar_hwnd_fn();
  page_hwnd_ = rt.page_hwnd_fn();
  if (!IsWindow(sidebar_hwnd_) || !IsWindow(topbar_hwnd_) ||
      !IsWindow(page_hwnd_) ||
      GetTickCount64() - started >= kMainWindowAttachBudgetMs) {
    HostLog("main window: md_winui_attach failed (sidebar %d, topbar %d, "
            "page %d, %llu ms); using Flutter UI",
            IsWindow(sidebar_hwnd_) ? 1 : 0, IsWindow(topbar_hwnd_) ? 1 : 0,
            IsWindow(page_hwnd_) ? 1 : 0,
            static_cast<unsigned long long>(GetTickCount64() - started));
    Shutdown();
    return false;
  }

  if (display_name_utf8 && *display_name_utf8) {
    std::string cfg = "{\"appName\":";
    AppendJsonEscaped(display_name_utf8, &cfg);
    cfg.push_back('}');
    Call("shellConfig", cfg);
  }
  if (GetTickCount64() - started >= kMainWindowAttachBudgetMs) {
    HostLog("main window: attach budget exceeded during shell configuration");
    Shutdown();
    return false;
  }

  shell_active_ = false;
  page_active_ = false;
  return true;
}

std::string MdWinuiHost::ReadNativeBootstrap(const std::string& request) {
  HMODULE rust = GetModuleHandleW(L"librustdesk.dll");
  if (!rust) return {};
  auto version = reinterpret_cast<decltype(&md_native_core_abi_version)>(
      GetProcAddress(rust, "md_native_core_abi_version"));
  auto bootstrap = reinterpret_cast<decltype(&md_native_core_bootstrap_report)>(
      GetProcAddress(rust, "md_native_core_bootstrap_report"));
  if (!version || version() != 1 || !bootstrap) return {};

  std::string json;
  auto copy = [](uint64_t handle, const uint8_t* bytes, size_t size, void* ctx) noexcept {
    if (handle != 0 || !bytes || size == 0 || size > 1024 * 1024) return;
    auto& output = *static_cast<std::string*>(ctx);
    try {
      output.assign(reinterpret_cast<const char*>(bytes), size);
    } catch (...) {
      output.clear();
    }
  };
  if (bootstrap(reinterpret_cast<const uint8_t*>(request.data()), request.size(),
                copy, &json) != 0) return {};
  return json;
}

void MdWinuiHost::AttachFileTransferProbe(flutter::BinaryMessenger* messenger) {
  if (!messenger || !IsAttached()) {
    return;
  }
  auto& rt = Runtime();
  if (rt.main_file_transfer_channel) {
    rt.main_file_transfer_channel->SetMethodCallHandler(nullptr);
    rt.main_file_transfer_channel.reset();
  }
  rt.main_file_transfer_channel = std::make_unique<flutter::MethodChannel<>>(
      messenger, "mydesk/file_transfer",
      &flutter::StandardMethodCodec::GetInstance());
  rt.main_file_transfer_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<>& call,
         std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() == "available") {
          std::string reply;
          bool ok = RuntimeCall("fileTransferAvailable", "{}", &reply) &&
                    IsOkReply(reply);
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        result->NotImplemented();
      });
}

bool MdWinuiHost::LayoutShell(HWND host_hwnd,
                              const RECT& client_rect,
                              RECT* flutter_rect_out) {
  int left = static_cast<int>(client_rect.left);
  int top = static_cast<int>(client_rect.top);
  int client_w = static_cast<int>(client_rect.right - client_rect.left);
  int client_h = static_cast<int>(client_rect.bottom - client_rect.top);
  if (client_w < 0) client_w = 0;
  if (client_h < 0) client_h = 0;

  auto& rt = Runtime();
  if (flutter_rect_out) *flutter_rect_out = client_rect;
  if (!IsAttached()) return false;

  const auto fail_layout = [this] {
    if (sidebar_hwnd_) {
      HostLog("main window: native layout failed; back to the Flutter shell");
    }
    shell_active_ = false;
    page_active_ = false;
    HWND sidebar = std::exchange(sidebar_hwnd_, nullptr);
    ShowWindow(sidebar, SW_HIDE);
    ShowWindow(topbar_hwnd_, SW_HIDE);
    ShowWindow(page_hwnd_, SW_HIDE);
    RuntimeCall("shellUpdate", "{\"on\":false,\"layoutFailed\":true}");
    return false;
  };
  if (!IsWindow(sidebar_hwnd_) || !IsWindow(topbar_hwnd_) ||
      !IsWindow(page_hwnd_)) {
    return fail_layout();
  }
  if (!shell_active_) {
    if (!rt.layout_shell_fn(0, 0, 0, 0, 0, 0, 0, 0) ||
        !rt.layout_page_fn(0, 0, 0, 0, 0)) {
      return fail_layout();
    }
    return true;
  }

  UINT dpi = QueryWindowDpi(host_hwnd ? host_hwnd : host_hwnd_);
  int logical_w = MulDiv(client_w, 96, static_cast<int>(dpi));
  int sidebar_logical = (logical_w < kNarrowWindowLogicalWidth)
                            ? kSidebarNarrowLogicalWidth
                            : kSidebarLogicalWidth;
  int sidebar_w = MulDiv(sidebar_logical, static_cast<int>(dpi), 96);
  if (sidebar_w < 0) sidebar_w = 0;
  if (sidebar_w > client_w) sidebar_w = client_w;

  int topbar_h = MulDiv(kTopBarLogicalHeight, static_cast<int>(dpi), 96);
  if (topbar_h < 0) topbar_h = 0;
  if (topbar_h > client_h) topbar_h = client_h;

  int right_w = client_w - sidebar_w;
  int body_h = client_h - topbar_h;

  const ULONGLONG started = GetTickCount64();
  if (!rt.layout_shell_fn(left, top, sidebar_w, client_h, left + sidebar_w,
                          top, right_w, topbar_h) ||
      !rt.layout_page_fn(left + sidebar_w, top + topbar_h, right_w, body_h,
                         page_active_ ? 1 : 0) ||
      GetTickCount64() - started >= kNativeAttachBudgetMs) {
    return fail_layout();
  }

  if (flutter_rect_out) {
    flutter_rect_out->left = left + sidebar_w;
    flutter_rect_out->top = top + topbar_h;
    flutter_rect_out->right = left + sidebar_w + right_w;
    flutter_rect_out->bottom = top + topbar_h + body_h;
  }
  return true;
}

bool MdWinuiHost::Call(const char* method,
                       const std::string& json_args,
                       std::string* json_reply_out) {
  if (!IsAttached()) {
    return false;
  }
  return RuntimeCall(method, json_args, json_reply_out);
}

bool MdWinuiHost::PreTranslateMessage(MSG* msg) const {
  return PreTranslateGlobalMessage(msg);
}

void MdWinuiHost::Shutdown() {
  take_focus_handler_ = nullptr;
  shell_event_handler_ = nullptr;
  settings_event_handler_ = nullptr;
  sheet_event_handler_ = nullptr;
  alert_result_handler_ = nullptr;
  menu_result_handler_ = nullptr;
  {
    std::lock_guard<std::mutex> lock(events_mutex_);
    pending_events_.clear();
  }

  auto& rt = Runtime();
  bool owns_runtime = false;
  {
    std::lock_guard<std::mutex> lock(rt.dispatch_mutex);
    if (rt.main_host == this) {
      owns_runtime = true;
    }
  }
  if (owns_runtime) {
    ShutdownProcessRuntime();
  }

  host_hwnd_ = nullptr;
  sidebar_hwnd_ = nullptr;
  topbar_hwnd_ = nullptr;
  page_hwnd_ = nullptr;
  shell_active_ = false;
  page_active_ = false;
}

void MdWinuiHost::FocusNativePage() {
  if (ShouldHideFlutter()) {
    Call("focusPage", "{}");
  }
}

bool MdWinuiHost::IsFocusInIsland() const {
  if (!IsAttached() || !shell_active_) {
    return false;
  }
  HWND focused = GetFocus();
  if (!focused) {
    return false;
  }
  return IsHwndOrChild(sidebar_hwnd_, focused) ||
         IsHwndOrChild(topbar_hwnd_, focused) ||
         (page_active_ && IsHwndOrChild(page_hwnd_, focused));
}

bool MdWinuiHost::IsScreenPointInIsland(POINT screen_pt) const {
  if (!IsAttached() || !shell_active_) {
    return false;
  }
  return IsPointInHwnd(sidebar_hwnd_, screen_pt) ||
         IsPointInHwnd(topbar_hwnd_, screen_pt) ||
         (page_active_ && IsPointInHwnd(page_hwnd_, screen_pt));
}

void MdWinuiHost::SetTakeFocusHandler(std::function<void()> handler) {
  take_focus_handler_ = std::move(handler);
}

void MdWinuiHost::SetShellEventHandler(
    std::function<void(flutter::EncodableValue)> handler) {
  shell_event_handler_ = std::move(handler);
}

void MdWinuiHost::SetSettingsEventHandler(
    std::function<void(flutter::EncodableValue)> handler) {
  settings_event_handler_ = std::move(handler);
}

void MdWinuiHost::SetSheetEventHandler(
    std::function<void(flutter::EncodableValue)> handler) {
  sheet_event_handler_ = std::move(handler);
}

void MdWinuiHost::SetAlertResultHandler(
    std::function<void(flutter::EncodableValue)> handler) {
  alert_result_handler_ = std::move(handler);
}

void MdWinuiHost::SetMenuResultHandler(
    std::function<void(flutter::EncodableValue)> handler) {
  menu_result_handler_ = std::move(handler);
}

void MdWinuiHost::DrainEvents() {
  std::vector<PendingEvent> batch;
  {
    std::lock_guard<std::mutex> lock(events_mutex_);
    batch.swap(pending_events_);
  }
  for (const auto& ev : batch) {
    if (ev.name == "takeFocus") {
      if (take_focus_handler_) {
        take_focus_handler_();
      }
    } else if (ev.name == "shellEvent") {
      flutter::EncodableValue value;
      if (JsonToEncodable(ev.payload, &value) && !HandleGallerySessionEvent(value) &&
          shell_event_handler_) {
        shell_event_handler_(std::move(value));
      }
    } else if (ev.name == "settingsEvent") {
      if (settings_event_handler_) {
        flutter::EncodableValue value;
        if (JsonToEncodable(ev.payload, &value)) {
          settings_event_handler_(std::move(value));
        }
      }
    } else if (ev.name == "sheetEvent") {
      if (sheet_event_handler_) {
        flutter::EncodableValue value;
        if (JsonToEncodable(ev.payload, &value)) {
          sheet_event_handler_(std::move(value));
        }
      }
    } else if (ev.name == "alertResult") {
      if (alert_result_handler_) {
        flutter::EncodableValue value;
        if (JsonToEncodable(ev.payload, &value)) {
          alert_result_handler_(std::move(value));
        }
      }
    } else if (ev.name == "menuResult") {
      if (menu_result_handler_) {
        flutter::EncodableValue value;
        if (JsonToEncodable(ev.payload, &value)) {
          menu_result_handler_(std::move(value));
        }
      }
    }
  }
}

void MdWinuiHost::EnqueueEvent(const char* event_name,
                               const char* json_payload) {
  HWND host = host_hwnd_;
  if (!host || !event_name) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(events_mutex_);
    pending_events_.push_back(
        PendingEvent{event_name, json_payload ? json_payload : ""});
  }
  PostMessageW(host, kWmEvent, 0, 0);
}

// static
void MdWinuiHost::OnRuntimeEvent(const char* event_name,
                                 const char* json_payload,
                                 void* ctx) {
  (void)ctx;
  if (!event_name) {
    return;
  }
  auto& rt = Runtime();
  std::string_view ev(event_name);
  bool is_window_scoped = (ev == "alertResult" || ev == "menuResult" ||
                           ev == "sessionSheetEvent" ||
                           ev == "terminalAction" ||
                           ev == "remoteChromeAction" ||
                           ev == "remoteChromeMenuResult" ||
                           ev == "remoteChromePanelResult" ||
                           ev == "remoteChromeCanvasFocus" ||
                           ev == "fileTransferReadDir" ||
                           ev == "fileTransferCommitDir" ||
                           ev == "fileTransferSendFiles" ||
                           ev == "fileTransferJobAction");
  HWND target_owner =
      is_window_scoped ? ExtractOwnerHwndFromJson(json_payload) : nullptr;

  std::unique_lock<std::mutex> lock(rt.dispatch_mutex);
  const bool session_only = ev == "sessionSheetEvent" ||
                            ev == "terminalAction" ||
                            ev == "remoteChromePanelResult";
  if (session_only && (!target_owner || target_owner == rt.main_hwnd)) return;
  if (is_window_scoped && target_owner && target_owner != rt.main_hwnd) {
    auto it = rt.sessions.find(target_owner);
    if (it == rt.sessions.end() || !it->second) return;
    auto session = it->second;
    if (ev == "sessionSheetEvent") {
      lock.unlock();
      // The sheet's UI thread can deliver a forced close during unregister.
      if (!session->registrar || !session->channel) return;
      flutter::EncodableValue payload;
      if (!JsonToEncodable(json_payload, &payload)) return;
      auto* map = std::get_if<flutter::EncodableMap>(&payload);
      if (!map) return;
      if (session->destroyed) {
        auto id = map->find(flutter::EncodableValue("id"));
        auto value = id == map->end() ? nullptr : std::get_if<std::string>(&id->second);
        if (!value || *value != "_closed") return;
      }
      map->erase(flutter::EncodableValue("ownerHwnd"));
      session->channel->InvokeMethod(
          "sheetEvent", std::make_unique<flutter::EncodableValue>(std::move(payload)));
      return;
    }
    if (!session->destroyed) {
      {
        std::lock_guard<std::mutex> ev_lock(session->events_mutex);
        session->pending_events.push_back(
            SessionPendingEvent{event_name, json_payload ? json_payload : ""});
      }
      if (!PostMessageW(target_owner, kWmEvent, 0, 0) &&
          (session->remote_chrome_panels_enabled || session_only) &&
          GetWindowThreadProcessId(target_owner, nullptr) == GetCurrentThreadId()) {
        lock.unlock();
        DrainSessionEvents(session);
      }
    }
    return;
  }

  if (rt.main_host) {
    rt.main_host->EnqueueEvent(event_name, json_payload);
  }
}
