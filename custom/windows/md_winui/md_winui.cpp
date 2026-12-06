#include "pch.h"

#define MD_WINUI_EXPORTS
#include "md_winui.h"
#include "resource.h"

namespace {

namespace MUC = winrt::Microsoft::UI::Content;
namespace MUCSB = winrt::Microsoft::UI::Composition::SystemBackdrops;
namespace MUD = winrt::Microsoft::UI::Dispatching;
namespace MUX = winrt::Microsoft::UI::Xaml;
namespace MUXC = winrt::Microsoft::UI::Xaml::Controls;
namespace MUXH = winrt::Microsoft::UI::Xaml::Hosting;
namespace MUXM = winrt::Microsoft::UI::Xaml::Markup;
namespace MUXMedia = winrt::Microsoft::UI::Xaml::Media;
namespace MUXTI = winrt::Microsoft::UI::Xaml::XamlTypeInfo;

using ContentPreTranslateMessageFn = BOOL(WINAPI*)(const MSG* pmsg);

void LogDebug(const char* message) {
  OutputDebugStringA("md_winui: ");
  OutputDebugStringA(message);
  OutputDebugStringA("\n");
}

void LogHresult(const char* context, HRESULT hr) {
  char buf[256];
  std::snprintf(buf, sizeof(buf), "%s (hr=0x%08lX)", context,
                static_cast<unsigned long>(hr));
  LogDebug(buf);
}

std::string WideToUtf8(std::wstring_view wide) {
  if (wide.empty()) {
    return {};
  }
  int needed = WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                   static_cast<int>(wide.size()), nullptr, 0,
                                   nullptr, nullptr);
  if (needed <= 0) {
    return {};
  }
  std::string utf8(static_cast<size_t>(needed), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                      utf8.data(), needed, nullptr, nullptr);
  return utf8;
}

std::wstring Utf8ToWide(std::string_view utf8) {
  if (utf8.empty()) {
    return {};
  }
  int needed = MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                   static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) {
    return {};
  }
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      wide.data(), needed);
  return wide;
}

std::string JsonEscape(std::string_view input) {
  std::string out;
  out.reserve(input.size() + 8);
  for (unsigned char c : input) {
    switch (c) {
      case '"':
        out += "\\\"";
        break;
      case '\\':
        out += "\\\\";
        break;
      case '\b':
        out += "\\b";
        break;
      case '\f':
        out += "\\f";
        break;
      case '\n':
        out += "\\n";
        break;
      case '\r':
        out += "\\r";
        break;
      case '\t':
        out += "\\t";
        break;
      default:
        if (c < 0x20) {
          char hex[7];
          std::snprintf(hex, sizeof(hex), "\\u%04x", c);
          out += hex;
        } else {
          out.push_back(static_cast<char>(c));
        }
        break;
    }
  }
  return out;
}

char* AllocUtf8(std::string_view text) {
  char* copy = static_cast<char*>(std::malloc(text.size() + 1));
  if (!copy) {
    return nullptr;
  }
  if (!text.empty()) {
    std::memcpy(copy, text.data(), text.size());
  }
  copy[text.size()] = '\0';
  return copy;
}

// Minimal WinUI 3 Application subclass so WinUI controls can resolve default
// XamlControlsResources and metadata when hosted inside a Win32 XAML Island.
struct MdXamlApplication
    : MUX::ApplicationT<MdXamlApplication, MUXM::IXamlMetadataProvider> {
  MUXM::IXamlType GetXamlType(
      winrt::Windows::UI::Xaml::Interop::TypeName const& type) {
    return provider_.GetXamlType(type);
  }

  MUXM::IXamlType GetXamlType(winrt::hstring const& full_name) {
    return provider_.GetXamlType(full_name);
  }

  winrt::com_array<MUXM::XmlnsDefinition> GetXmlnsDefinitions() {
    return provider_.GetXmlnsDefinitions();
  }

 private:
  MUXTI::XamlControlsXamlMetaDataProvider provider_;
};

struct WinuiState {
  HMODULE dll_module = nullptr;

  // Activation context loaded from this DLL's embedded SxS manifest (if any)
  // so UndockedRegFreeWinRT classes resolve even when hosted by a non-WinUI EXE.
  HANDLE act_ctx = INVALID_HANDLE_VALUE;
  ULONG_PTR act_ctx_cookie = 0;
  bool act_ctx_active = false;

  bool com_initialized = false;
  bool initialized = false;
  bool mica_active = false;

  MUD::DispatcherQueueController dispatcher_controller{nullptr};
  winrt::com_ptr<MdXamlApplication> app;
  MUXH::WindowsXamlManager xaml_manager{nullptr};
  MUXH::DesktopWindowXamlSource xaml_source{nullptr};

  MUXC::ListView nav_list{nullptr};
  MUXC::TextBox ime_box{nullptr};
  MUXC::TextBlock status_text{nullptr};

  MUXC::ListView::SelectionChanged_revoker nav_changed_revoker;
  MUXC::TextBox::TextChanged_revoker text_changed_revoker;
  MUXH::DesktopWindowXamlSource::TakeFocusRequested_revoker take_focus_revoker;

  HWND host_hwnd = nullptr;
  HWND island_hwnd = nullptr;

  HMODULE windowing_core_owned = nullptr;
  ContentPreTranslateMessageFn content_pretranslate = nullptr;

  md_winui_event_cb event_cb = nullptr;
  void* event_ctx = nullptr;
};

WinuiState g_state;

void EmitEvent(const char* event_name, std::string_view json_payload) {
  if (!g_state.event_cb || !event_name) {
    return;
  }
  std::string owned(json_payload);
  g_state.event_cb(event_name, owned.c_str(), g_state.event_ctx);
}

void TryActivateDllManifest() {
  if (g_state.act_ctx_active || !g_state.dll_module) {
    return;
  }

  // First try the isolation-aware manifest resource (ID 2) embedded in this DLL.
  ACTCTXW ctx{};
  ctx.cbSize = sizeof(ctx);
  ctx.dwFlags = ACTCTX_FLAG_HMODULE_VALID | ACTCTX_FLAG_RESOURCE_NAME_VALID;
  ctx.hModule = g_state.dll_module;
  ctx.lpResourceName = ISOLATIONAWARE_MANIFEST_RESOURCE_ID;

  HANDLE handle = CreateActCtxW(&ctx);
  if (handle == INVALID_HANDLE_VALUE) {
    // Fallback to a sidecar manifest file next to md_winui.dll if present.
    wchar_t module_path[MAX_PATH] = {};
    DWORD len = GetModuleFileNameW(g_state.dll_module, module_path, MAX_PATH);
    if (len > 0 && len < MAX_PATH) {
      std::wstring manifest_path(module_path, len);
      manifest_path += L".manifest";
      if (GetFileAttributesW(manifest_path.c_str()) != INVALID_FILE_ATTRIBUTES) {
        ACTCTXW file_ctx{};
        file_ctx.cbSize = sizeof(file_ctx);
        file_ctx.lpSource = manifest_path.c_str();
        handle = CreateActCtxW(&file_ctx);
      }
    }
  }

  if (handle == INVALID_HANDLE_VALUE) {
    return;
  }

  ULONG_PTR cookie = 0;
  if (ActivateActCtx(handle, &cookie)) {
    g_state.act_ctx = handle;
    g_state.act_ctx_cookie = cookie;
    g_state.act_ctx_active = true;
    LogDebug("Activated DLL SxS manifest context.");
  } else {
    ReleaseActCtx(handle);
  }
}

void DeactivateDllManifest() {
  if (g_state.act_ctx_active) {
    DeactivateActCtx(0, g_state.act_ctx_cookie);
    g_state.act_ctx_active = false;
    g_state.act_ctx_cookie = 0;
  }
  if (g_state.act_ctx != INVALID_HANDLE_VALUE) {
    ReleaseActCtx(g_state.act_ctx);
    g_state.act_ctx = INVALID_HANDLE_VALUE;
  }
}

void ResolveContentPreTranslate() {
  if (g_state.content_pretranslate) {
    return;
  }
  HMODULE mod = GetModuleHandleW(L"Microsoft.UI.Windowing.Core.dll");
  if (!mod) {
    mod = LoadLibraryW(L"Microsoft.UI.Windowing.Core.dll");
    g_state.windowing_core_owned = mod;
  }
  if (mod) {
    g_state.content_pretranslate = reinterpret_cast<ContentPreTranslateMessageFn>(
        GetProcAddress(mod, "ContentPreTranslateMessage"));
  }
  if (!g_state.content_pretranslate) {
    LogDebug("ContentPreTranslateMessage could not be resolved.");
  }
}

std::wstring LoadSidebarXamlResource() {
  if (!g_state.dll_module) {
    return {};
  }
  HRSRC res = FindResourceW(g_state.dll_module,
                            MAKEINTRESOURCEW(IDR_SIDEBAR_XAML), RT_RCDATA);
  if (!res) {
    return {};
  }
  HGLOBAL loaded = LoadResource(g_state.dll_module, res);
  if (!loaded) {
    return {};
  }
  DWORD size = SizeofResource(g_state.dll_module, res);
  const char* data = static_cast<const char*>(LockResource(loaded));
  if (!data || size == 0) {
    return {};
  }

  std::string_view utf8(data, size);
  // Strip UTF-8 BOM if present.
  if (utf8.size() >= 3 && static_cast<unsigned char>(utf8[0]) == 0xEF &&
      static_cast<unsigned char>(utf8[1]) == 0xBB &&
      static_cast<unsigned char>(utf8[2]) == 0xBF) {
    utf8.remove_prefix(3);
  }
  // XamlReader::Load rejects the <?xml ...?> processing instruction.
  while (!utf8.empty() &&
         (utf8.front() == ' ' || utf8.front() == '\t' ||
          utf8.front() == '\r' || utf8.front() == '\n')) {
    utf8.remove_prefix(1);
  }
  if (utf8.rfind("<?xml", 0) == 0) {
    size_t close = utf8.find("?>");
    if (close != std::string_view::npos) {
      utf8.remove_prefix(close + 2);
    }
  }
  return Utf8ToWide(utf8);
}

MUXC::Grid BuildFallbackSidebar() {
  MUXC::Grid root;
  root.Name(L"SidebarRoot");
  root.RequestedTheme(MUX::ElementTheme::Light);
  root.Padding(MUX::Thickness{12, 16, 12, 12});
  root.BorderThickness(MUX::Thickness{0, 0, 1, 0});
  root.BorderBrush(MUXMedia::SolidColorBrush(
      winrt::Windows::UI::Color{255, 0xE5, 0xE5, 0xE5}));

  MUXC::RowDefinition r0;
  r0.Height(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::RowDefinition r1;
  r1.Height(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  MUXC::RowDefinition r2;
  r2.Height(MUX::GridLength{1.0, MUX::GridUnitType::Star});
  MUXC::RowDefinition r3;
  r3.Height(MUX::GridLength{0.0, MUX::GridUnitType::Auto});
  root.RowDefinitions().Append(r0);
  root.RowDefinitions().Append(r1);
  root.RowDefinitions().Append(r2);
  root.RowDefinitions().Append(r3);

  MUXC::TextBlock header;
  header.Text(L"CC\u8FDC\u7A0B (W0)");
  header.FontSize(15.0);
  header.Margin(MUX::Thickness{4, 0, 4, 12});
  MUXC::Grid::SetRow(header, 0);
  root.Children().Append(header);

  MUXC::TextBox ime_box;
  ime_box.Name(L"ImeTestBox");
  ime_box.PlaceholderText(L"\u641C\u7D22\u6216\u8F93\u5165\u4E2D\u6587\u6D4B\u8BD5 IME...");
  ime_box.Margin(MUX::Thickness{0, 0, 0, 12});
  MUXC::Grid::SetRow(ime_box, 1);
  root.Children().Append(ime_box);

  MUXC::ListView nav_list;
  nav_list.Name(L"NavList");
  nav_list.SelectionMode(MUXC::ListViewSelectionMode::Single);

  struct NavSpec {
    const wchar_t* tag;
    const wchar_t* glyph;
    const wchar_t* label;
  };
  constexpr NavSpec kItems[] = {
      {L"devices", L"\uE7F4", L"\u5168\u90E8\u8BBE\u5907"},
      {L"favorites", L"\uE734", L"\u6211\u7684\u6536\u85CF"},
      {L"assist", L"\uE8F2", L"\u8FDC\u7A0B\u534F\u52A9"},
      {L"me", L"\uE77B", L"\u6211\u7684"},
  };

  MUXMedia::FontFamily icon_font(L"Segoe Fluent Icons, Segoe MDL2 Assets");
  for (const auto& spec : kItems) {
    MUXC::StackPanel row;
    row.Orientation(MUXC::Orientation::Horizontal);
    row.Spacing(10.0);

    MUXC::FontIcon icon;
    icon.FontFamily(icon_font);
    icon.Glyph(spec.glyph);
    icon.FontSize(16.0);

    MUXC::TextBlock text;
    text.Text(spec.label);
    text.FontSize(13.0);

    row.Children().Append(icon);
    row.Children().Append(text);

    MUXC::ListViewItem item;
    item.Tag(winrt::box_value(spec.tag));
    item.Content(row);
    nav_list.Items().Append(item);
  }
  nav_list.SelectedIndex(0);
  MUXC::Grid::SetRow(nav_list, 2);
  root.Children().Append(nav_list);

  MUXC::TextBlock status;
  status.Name(L"StatusText");
  status.Text(L"WinUI 3 Island (W0 fallback)");
  status.FontSize(11.0);
  status.Margin(MUX::Thickness{4, 8, 4, 0});
  MUXC::Grid::SetRow(status, 3);
  root.Children().Append(status);

  return root;
}

void UpdateStatusLabel(std::wstring_view detail) {
  if (!g_state.status_text) {
    return;
  }
  std::wstring text = g_state.mica_active ? L"W0 \u00B7 Mica" : L"W0 \u00B7 Solid";
  if (!detail.empty()) {
    text += L" \u00B7 ";
    text += detail;
  }
  g_state.status_text.Text(text);
}

void DetachIsland() {
  g_state.nav_changed_revoker.revoke();
  g_state.text_changed_revoker.revoke();
  g_state.take_focus_revoker.revoke();

  g_state.nav_list = nullptr;
  g_state.ime_box = nullptr;
  g_state.status_text = nullptr;

  if (g_state.xaml_source) {
    try {
      g_state.xaml_source.Content(nullptr);
      g_state.xaml_source.Close();
    } catch (...) {
    }
    g_state.xaml_source = nullptr;
  }
  g_state.host_hwnd = nullptr;
  g_state.island_hwnd = nullptr;
  g_state.mica_active = false;
}

}  // namespace

BOOL APIENTRY DllMain(HMODULE module, DWORD reason, LPVOID /*reserved*/) {
  if (reason == DLL_PROCESS_ATTACH) {
    g_state.dll_module = module;
    DisableThreadLibraryCalls(module);
  }
  return TRUE;
}

extern "C" {

MD_WINUI_API int md_winui_init(void) {
  if (g_state.initialized) {
    return 1;
  }

  TryActivateDllManifest();

  HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  if (hr == S_OK) {
    g_state.com_initialized = true;
  } else if (hr == S_FALSE) {
    g_state.com_initialized = false;
  } else {
    LogHresult("CoInitializeEx(STA) failed", hr);
    DeactivateDllManifest();
    return 0;
  }

  try {
    g_state.dispatcher_controller =
        MUD::DispatcherQueueController::CreateOnCurrentThread();

    try {
      g_state.app = winrt::make_self<MdXamlApplication>();
      g_state.app->RequestedTheme(MUX::ApplicationTheme::Light);
    } catch (const winrt::hresult_error& e) {
      LogHresult("MdXamlApplication creation skipped", e.code());
      g_state.app = nullptr;
    }

    g_state.xaml_manager = MUXH::WindowsXamlManager::InitializeForCurrentThread();

    try {
      auto app = MUX::Application::Current();
      if (app) {
        app.Resources().MergedDictionaries().Append(
            MUXC::XamlControlsResources());
      }
    } catch (const winrt::hresult_error& e) {
      LogHresult("Merging XamlControlsResources failed", e.code());
    }

    ResolveContentPreTranslate();
    g_state.initialized = true;
    LogDebug("Initialized WinUI 3 runtime.");
    return 1;
  } catch (const winrt::hresult_error& e) {
    LogHresult("md_winui_init failed", e.code());
  } catch (...) {
    LogDebug("md_winui_init failed with unknown exception.");
  }

  md_winui_shutdown();
  return 0;
}

MD_WINUI_API HWND md_winui_attach(HWND host) {
  if (!g_state.initialized || !host || !IsWindow(host)) {
    return nullptr;
  }

  DetachIsland();

  try {
    winrt::Microsoft::UI::WindowId host_id =
        winrt::Microsoft::UI::GetWindowIdFromWindow(host);

    MUXH::DesktopWindowXamlSource source;
    source.Initialize(host_id);

    bool mica_active = false;
    if (MUCSB::MicaController::IsSupported()) {
      try {
        MUXMedia::MicaBackdrop mica;
        mica.Kind(MUCSB::MicaKind::Base);
        source.SystemBackdrop(mica);
        mica_active = true;
      } catch (const winrt::hresult_error& e) {
        LogHresult("MicaBackdrop unavailable; falling back to solid", e.code());
      }
    }
    g_state.mica_active = mica_active;

    MUX::FrameworkElement root{nullptr};
    std::wstring xaml_text = LoadSidebarXamlResource();
    if (!xaml_text.empty()) {
      try {
        auto parsed = MUXM::XamlReader::Load(xaml_text);
        root = parsed.try_as<MUX::FrameworkElement>();
      } catch (const winrt::hresult_error& e) {
        LogHresult("XamlReader::Load(Sidebar.xaml) failed; using fallback UI",
                   e.code());
      }
    }
    if (!root) {
      root = BuildFallbackSidebar();
    }

    if (auto grid = root.try_as<MUXC::Grid>()) {
      if (mica_active) {
        grid.Background(MUXMedia::SolidColorBrush(
            winrt::Windows::UI::Color{0, 0, 0, 0}));
      } else {
        grid.Background(MUXMedia::SolidColorBrush(
            winrt::Windows::UI::Color{255, 0xF9, 0xF9, 0xF9}));
      }
    }

    g_state.nav_list = root.FindName(L"NavList").try_as<MUXC::ListView>();
    g_state.ime_box = root.FindName(L"ImeTestBox").try_as<MUXC::TextBox>();
    g_state.status_text =
        root.FindName(L"StatusText").try_as<MUXC::TextBlock>();

    if (g_state.nav_list) {
      g_state.nav_changed_revoker = g_state.nav_list.SelectionChanged(
          winrt::auto_revoke,
          [](winrt::Windows::Foundation::IInspectable const&,
             MUXC::SelectionChangedEventArgs const&) {
            if (!g_state.nav_list) {
              return;
            }
            auto selected =
                g_state.nav_list.SelectedItem().try_as<MUXC::ListViewItem>();
            if (!selected) {
              return;
            }
            winrt::hstring tag =
                winrt::unbox_value_or<winrt::hstring>(selected.Tag(), L"");
            UpdateStatusLabel(tag);
            std::string payload = "{\"type\":\"nav\",\"id\":\"" +
                                  JsonEscape(WideToUtf8(tag)) + "\"}";
            EmitEvent("shellEvent", payload);
          });
    }

    if (g_state.ime_box) {
      g_state.text_changed_revoker = g_state.ime_box.TextChanged(
          winrt::auto_revoke,
          [](winrt::Windows::Foundation::IInspectable const&,
             MUXC::TextChangedEventArgs const&) {
            if (!g_state.ime_box) {
              return;
            }
            winrt::hstring value = g_state.ime_box.Text();
            std::wstring detail =
                L"IME(" + std::to_wstring(value.size()) + L")";
            UpdateStatusLabel(detail);
            std::string payload =
                "{\"type\":\"input\",\"id\":\"ime_test\",\"value\":\"" +
                JsonEscape(WideToUtf8(value)) + "\"}";
            EmitEvent("shellEvent", payload);
          });
    }

    g_state.take_focus_revoker = source.TakeFocusRequested(
        winrt::auto_revoke,
        [](MUXH::DesktopWindowXamlSource const&,
           MUXH::DesktopWindowXamlSourceTakeFocusRequestedEventArgs const&
               args) {
          const char* reason = "programmatic";
          switch (args.Request().Reason()) {
            case MUXH::XamlSourceFocusNavigationReason::First:
              reason = "first";
              break;
            case MUXH::XamlSourceFocusNavigationReason::Last:
              reason = "last";
              break;
            case MUXH::XamlSourceFocusNavigationReason::Left:
              reason = "left";
              break;
            case MUXH::XamlSourceFocusNavigationReason::Up:
              reason = "up";
              break;
            case MUXH::XamlSourceFocusNavigationReason::Right:
              reason = "right";
              break;
            case MUXH::XamlSourceFocusNavigationReason::Down:
              reason = "down";
              break;
            default:
              break;
          }
          std::string payload =
              std::string("{\"reason\":\"") + reason + "\"}";
          EmitEvent("takeFocus", payload);
        });

    UpdateStatusLabel(L"devices");
    source.Content(root);

    auto bridge = source.SiteBridge();
    if (!bridge) {
      LogDebug("DesktopWindowXamlSource.SiteBridge() returned null.");
      source.Close();
      return nullptr;
    }
    bridge.Show();

    HWND island_hwnd =
        winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId());
    if (!island_hwnd) {
      LogDebug("GetWindowFromWindowId(SiteBridge.WindowId) returned null.");
      source.Close();
      return nullptr;
    }

    g_state.xaml_source = std::move(source);
    g_state.host_hwnd = host;
    g_state.island_hwnd = island_hwnd;

    // Resolve again in case Microsoft.UI.Windowing.Core.dll loaded lazily here.
    ResolveContentPreTranslate();
    LogDebug("Attached DesktopWindowXamlSource to host window.");
    return island_hwnd;
  } catch (const winrt::hresult_error& e) {
    LogHresult("md_winui_attach failed", e.code());
  } catch (...) {
    LogDebug("md_winui_attach failed with unknown exception.");
  }

  DetachIsland();
  return nullptr;
}

MD_WINUI_API void md_winui_layout(int x, int y, int w, int h) {
  if (!g_state.xaml_source) {
    return;
  }
  if (w < 0) w = 0;
  if (h < 0) h = 0;

  try {
    if (auto bridge = g_state.xaml_source.SiteBridge()) {
      bridge.MoveAndResize(winrt::Windows::Graphics::RectInt32{x, y, w, h});
    }
  } catch (const winrt::hresult_error& e) {
    LogHresult("md_winui_layout failed", e.code());
  } catch (...) {
  }
}

MD_WINUI_API void md_winui_set_event_callback(md_winui_event_cb cb, void* ctx) {
  g_state.event_cb = cb;
  g_state.event_ctx = cb ? ctx : nullptr;
}

MD_WINUI_API char* md_winui_call(const char* method, const char* json_args) {
  if (!method) {
    return AllocUtf8("{\"ok\":false,\"error\":\"null_method\"}");
  }

  std::string_view name(method);
  if (name == "shellAvailable") {
    return AllocUtf8(g_state.island_hwnd != nullptr ? "true" : "false");
  }

  if (name == "ping") {
    std::string reply = "{\"ok\":true,\"phase\":\"W0\",\"attached\":";
    reply += (g_state.island_hwnd != nullptr ? "true" : "false");
    reply += ",\"mica\":";
    reply += (g_state.mica_active ? "true" : "false");
    reply += "}";
    return AllocUtf8(reply);
  }

  if (name == "focus") {
    if (!g_state.xaml_source) {
      return AllocUtf8("{\"ok\":false,\"error\":\"not_attached\"}");
    }
    try {
      auto reason = MUXH::XamlSourceFocusNavigationReason::First;
      if (json_args && std::strstr(json_args, "\"last\"") != nullptr) {
        reason = MUXH::XamlSourceFocusNavigationReason::Last;
      }
      MUXH::XamlSourceFocusNavigationRequest request(reason);
      auto result = g_state.xaml_source.NavigateFocus(request);
      return AllocUtf8(result.WasFocusMoved() ? "{\"ok\":true,\"moved\":true}"
                                              : "{\"ok\":true,\"moved\":false}");
    } catch (const winrt::hresult_error& e) {
      LogHresult("md_winui_call(focus) failed", e.code());
      return AllocUtf8("{\"ok\":false,\"error\":\"focus_failed\"}");
    }
  }

  return AllocUtf8("{\"ok\":false,\"error\":\"unimplemented\"}");
}

MD_WINUI_API void md_winui_free(void* ptr) {
  std::free(ptr);
}

MD_WINUI_API int md_winui_pretranslate(MSG* msg) {
  if (!msg || !g_state.initialized || !g_state.content_pretranslate) {
    return 0;
  }
  return g_state.content_pretranslate(msg) ? 1 : 0;
}

MD_WINUI_API void md_winui_shutdown(void) {
  g_state.event_cb = nullptr;
  g_state.event_ctx = nullptr;

  DetachIsland();

  if (g_state.xaml_manager) {
    try {
      g_state.xaml_manager.Close();
    } catch (...) {
    }
    g_state.xaml_manager = nullptr;
  }

  g_state.app = nullptr;

  if (g_state.dispatcher_controller) {
    try {
      auto shutdown_op = g_state.dispatcher_controller.ShutdownQueueAsync();
      (void)shutdown_op;
    } catch (...) {
    }
    g_state.dispatcher_controller = nullptr;
  }

  g_state.content_pretranslate = nullptr;
  if (g_state.windowing_core_owned) {
    FreeLibrary(g_state.windowing_core_owned);
    g_state.windowing_core_owned = nullptr;
  }

  g_state.initialized = false;

  if (g_state.com_initialized) {
    CoUninitialize();
    g_state.com_initialized = false;
  }

  DeactivateDllManifest();
}

}  // extern "C"
