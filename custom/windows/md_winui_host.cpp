#include "md_winui_host.h"

#include <knownfolders.h>
#include <shlobj.h>

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <utility>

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

bool MdWinuiHost::Attach(HWND host_hwnd,
                         const wchar_t* app_name,
                         const char* display_name_utf8) {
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

  init_fn_ = reinterpret_cast<md_winui_init_fn>(
      GetProcAddress(module_, "md_winui_init"));
  attach_fn_ = reinterpret_cast<md_winui_attach_fn>(
      GetProcAddress(module_, "md_winui_attach"));
  topbar_hwnd_fn_ = reinterpret_cast<md_winui_topbar_hwnd_fn>(
      GetProcAddress(module_, "md_winui_topbar_hwnd"));
  page_hwnd_fn_ = reinterpret_cast<md_winui_page_hwnd_fn>(
      GetProcAddress(module_, "md_winui_page_hwnd"));
  layout_fn_ = reinterpret_cast<md_winui_layout_fn>(
      GetProcAddress(module_, "md_winui_layout"));
  layout_shell_fn_ = reinterpret_cast<md_winui_layout_shell_fn>(
      GetProcAddress(module_, "md_winui_layout_shell"));
  layout_page_fn_ = reinterpret_cast<md_winui_layout_page_fn>(
      GetProcAddress(module_, "md_winui_layout_page"));
  set_event_callback_fn_ = reinterpret_cast<md_winui_set_event_callback_fn>(
      GetProcAddress(module_, "md_winui_set_event_callback"));
  call_fn_ = reinterpret_cast<md_winui_call_fn>(
      GetProcAddress(module_, "md_winui_call"));
  free_fn_ = reinterpret_cast<md_winui_free_fn>(
      GetProcAddress(module_, "md_winui_free"));
  pretranslate_fn_ = reinterpret_cast<md_winui_pretranslate_fn>(
      GetProcAddress(module_, "md_winui_pretranslate"));
  shutdown_fn_ = reinterpret_cast<md_winui_shutdown_fn>(
      GetProcAddress(module_, "md_winui_shutdown"));

  if (!init_fn_ || !attach_fn_ || !topbar_hwnd_fn_ || !page_hwnd_fn_ ||
      !layout_fn_ || !layout_shell_fn_ || !layout_page_fn_ ||
      !set_event_callback_fn_ || !call_fn_ || !free_fn_ || !pretranslate_fn_ ||
      !shutdown_fn_) {
    OutputDebugStringA("mydesk: md_winui.dll missing required W2 exports.\n");
    Shutdown();
    return false;
  }

  if (init_fn_() == 0) {
    OutputDebugStringA("mydesk: md_winui_init() failed; using Flutter UI.\n");
    Shutdown();
    return false;
  }

  host_hwnd_ = host_hwnd;
  set_event_callback_fn_(&MdWinuiHost::OnWinuiEvent, this);
  sidebar_hwnd_ = attach_fn_(host_hwnd);
  topbar_hwnd_ = topbar_hwnd_fn_();
  page_hwnd_ = page_hwnd_fn_();
  if (!sidebar_hwnd_ || !topbar_hwnd_ || !page_hwnd_) {
    OutputDebugStringA("mydesk: md_winui_attach() failed; using Flutter UI.\n");
    Shutdown();
    return false;
  }

  if (display_name_utf8 && *display_name_utf8) {
    std::string cfg = "{\"appName\":";
    AppendJsonEscaped(display_name_utf8, &cfg);
    cfg.push_back('}');
    Call("shellConfig", cfg);
  }

  shell_active_ = false;
  page_active_ = false;
  return true;
}

void MdWinuiHost::LayoutShell(HWND host_hwnd,
                              const RECT& client_rect,
                              RECT* flutter_rect_out) {
  int left = static_cast<int>(client_rect.left);
  int top = static_cast<int>(client_rect.top);
  int client_w = static_cast<int>(client_rect.right - client_rect.left);
  int client_h = static_cast<int>(client_rect.bottom - client_rect.top);
  if (client_w < 0) client_w = 0;
  if (client_h < 0) client_h = 0;

  if (!IsAttached() || !layout_shell_fn_) {
    if (flutter_rect_out) {
      *flutter_rect_out = client_rect;
    }
    return;
  }

  if (!shell_active_) {
    layout_shell_fn_(0, 0, 0, 0, 0, 0, 0, 0);
    if (layout_page_fn_) {
      layout_page_fn_(0, 0, 0, 0, 0);
    }
    if (flutter_rect_out) {
      *flutter_rect_out = client_rect;
    }
    return;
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

  layout_shell_fn_(left, top, sidebar_w, client_h, left + sidebar_w, top,
                   right_w, topbar_h);
  if (layout_page_fn_) {
    layout_page_fn_(left + sidebar_w, top + topbar_h, right_w, body_h,
                    page_active_ ? 1 : 0);
  }

  if (flutter_rect_out) {
    flutter_rect_out->left = left + sidebar_w;
    flutter_rect_out->top = top + topbar_h;
    flutter_rect_out->right = left + sidebar_w + right_w;
    flutter_rect_out->bottom = top + topbar_h + body_h;
  }
}

bool MdWinuiHost::Call(const char* method,
                       const std::string& json_args,
                       std::string* json_reply_out) {
  if (!IsAttached() || !call_fn_ || !free_fn_ || !method) {
    return false;
  }
  char* raw = call_fn_(method, json_args.c_str());
  if (!raw) {
    return false;
  }
  if (json_reply_out) {
    *json_reply_out = raw;
  }
  free_fn_(raw);
  return true;
}

bool MdWinuiHost::PreTranslateMessage(MSG* msg) const {
  if (!IsAttached() || !pretranslate_fn_ || !msg) {
    return false;
  }
  return pretranslate_fn_(msg) != 0;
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
  sidebar_hwnd_ = nullptr;
  topbar_hwnd_ = nullptr;
  page_hwnd_ = nullptr;
  shell_active_ = false;
  page_active_ = false;
  init_fn_ = nullptr;
  attach_fn_ = nullptr;
  topbar_hwnd_fn_ = nullptr;
  page_hwnd_fn_ = nullptr;
  layout_fn_ = nullptr;
  layout_shell_fn_ = nullptr;
  layout_page_fn_ = nullptr;
  set_event_callback_fn_ = nullptr;
  call_fn_ = nullptr;
  free_fn_ = nullptr;
  pretranslate_fn_ = nullptr;
  shutdown_fn_ = nullptr;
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
      if (shell_event_handler_) {
        flutter::EncodableValue value;
        if (JsonToEncodable(ev.payload, &value)) {
          shell_event_handler_(std::move(value));
        }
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

// static
void MdWinuiHost::OnWinuiEvent(const char* event_name,
                               const char* json_payload,
                               void* ctx) {
  auto* self = static_cast<MdWinuiHost*>(ctx);
  if (!self || !event_name) {
    return;
  }
  HWND host = self->host_hwnd_;
  if (!host) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(self->events_mutex_);
    self->pending_events_.push_back(
        PendingEvent{event_name, json_payload ? json_payload : ""});
  }
  PostMessageW(host, kWmEvent, 0, 0);
}
