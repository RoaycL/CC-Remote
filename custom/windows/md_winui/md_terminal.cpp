#include "pch.h"

#include "md_session_palette.h"
#include "md_winui_internal.h"
#include "resource.h"

#include <commctrl.h>
#include <windowsx.h>

#pragma comment(lib, "comctl32.lib")

namespace md_winui_internal {
namespace {

constexpr int kHeaderHeight = 64;
constexpr int kMargin = 28;
constexpr int kColumnGap = 16;
constexpr int kSidebarWidth = 300;
constexpr int kSidebarMinWindowWidth = 780;

using Source = MUX::Hosting::DesktopWindowXamlSource;

struct TerminalWindow {
  HWND owner = nullptr;
  HWND view = nullptr;
  HWND island = nullptr;
  Source source{nullptr};
  MUX::FrameworkElement root{nullptr};
  SessionPalette palette;
  std::string tab_key;
  MdJsonValue commands;
  bool can_act = false;
  bool can_insert = false;
};

std::unordered_map<HWND, std::shared_ptr<TerminalWindow>> g_terminals;

std::shared_ptr<TerminalWindow> FindTerminal(HWND owner) {
  const auto it = g_terminals.find(owner);
  return it == g_terminals.end() ? nullptr : it->second;
}

template <typename Element>
Element Named(const TerminalWindow& terminal, const wchar_t* name) {
  return terminal.root.FindName(name).as<Element>();
}

int Pixels(HWND owner, int dip) {
  const auto dpi = GetDpiForWindow(owner);
  return MulDiv(dip, dpi ? static_cast<int>(dpi) : 96, 96);
}

struct TerminalLayout {
  RECT client{};
  RECT view{};
  bool show_sidebar = false;
};

TerminalLayout LayoutFor(HWND owner) {
  TerminalLayout layout;
  GetClientRect(owner, &layout.client);
  const int width = layout.client.right;
  const int height = layout.client.bottom;
  const int margin = Pixels(owner, kMargin);
  layout.show_sidebar = width >= Pixels(owner, kSidebarMinWindowWidth);
  const int sidebar = layout.show_sidebar
                          ? Pixels(owner, kColumnGap + kSidebarWidth)
                          : 0;
  const int top = std::min(height, Pixels(owner, kHeaderHeight));
  const int left = std::min(width, margin);
  layout.view = {left, top, std::max(left, width - margin - sidebar),
                 std::max(top, height - margin)};
  return layout;
}

void SetCaptionName(const MUXC::Button& button, const winrt::hstring& label) {
  MUX::Automation::AutomationProperties::SetName(button, label);
  MUXC::ToolTipService::SetToolTip(button, winrt::box_value(label));
}

bool ApplyLayout(const TerminalWindow& terminal) {
  if (IsIconic(terminal.owner)) return true;
  const auto layout = LayoutFor(terminal.owner);
  auto bridge = terminal.source.SiteBridge();
  if (!bridge || !IsWindow(terminal.view)) return false;
  bridge.MoveAndResize({0, 0, layout.client.right, layout.client.bottom});
  bridge.Show();
  Named<MUXC::Border>(terminal, L"Sidebar").Visibility(
      layout.show_sidebar ? MUX::Visibility::Visible : MUX::Visibility::Collapsed);
  Named<MUXC::FontIcon>(terminal, L"MaximizeIcon")
      .Glyph(IsZoomed(terminal.owner) ? L"\uE923" : L"\uE922");
  const RECT& view = layout.view;
  return SetWindowPos(terminal.view, HWND_TOP, view.left, view.top,
                      view.right - view.left, view.bottom - view.top,
                      SWP_NOACTIVATE | SWP_NOOWNERZORDER) != FALSE;
}

LRESULT HitTest(const TerminalWindow& terminal, LPARAM position) {
  POINT pt{GET_X_LPARAM(position), GET_Y_LPARAM(position)};
  const HWND owner = terminal.owner;
  RECT bounds{};
  if (!ScreenToClient(owner, &pt) || !GetClientRect(owner, &bounds) ||
      !PtInRect(&bounds, pt)) {
    return HTCLIENT;
  }
  const int edge = Pixels(owner, 6);
  if (!IsZoomed(owner)) {
    const bool left = pt.x < edge;
    const bool right = pt.x >= bounds.right - edge;
    if (pt.y < edge) return left ? HTTOPLEFT : (right ? HTTOPRIGHT : HTTOP);
    if (pt.y >= bounds.bottom - edge) {
      return left ? HTBOTTOMLEFT : (right ? HTBOTTOMRIGHT : HTBOTTOM);
    }
    if (left) return HTLEFT;
    if (right) return HTRIGHT;
  }
  const auto tools = Named<MUXC::StackPanel>(terminal, L"HeaderActions");
  const int tools_left = bounds.right - Pixels(owner, static_cast<int>(
      std::ceil(tools.ActualWidth())));
  if (pt.y < Pixels(owner, kHeaderHeight) && pt.x >= Pixels(owner, 64) &&
      pt.x < tools_left) {
    return HTCAPTION;
  }
  return HTCLIENT;
}

LRESULT CALLBACK OwnerProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                           UINT_PTR, DWORD_PTR) {
  if (msg == WM_NCDESTROY) {
    DetachTerminal(hwnd, false);
    return DefSubclassProc(hwnd, msg, wp, lp);
  }
  if (msg == WM_NCHITTEST) {
    if (auto terminal = FindTerminal(hwnd)) {
      try {
        const auto hit = HitTest(*terminal, lp);
        if (hit != HTCLIENT) return hit;
      } catch (const winrt::hresult_error&) {
      }
    }
  }

  const LRESULT result = DefSubclassProc(hwnd, msg, wp, lp);
  if (msg == WM_SIZE || msg == WM_DPICHANGED || (msg == WM_SHOWWINDOW && wp)) {
    if (auto terminal = FindTerminal(hwnd)) {
      try {
        ApplyLayout(*terminal);
      } catch (const winrt::hresult_error& error) {
        LogHresult("Terminal layout failed", error.code());
      }
    }
  }
  return result;
}

LRESULT CALLBACK ViewProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                          UINT_PTR id, DWORD_PTR owner) {
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, ViewProc, id);
  } else if (msg == WM_WINDOWPOSCHANGING && lp) {
    auto* pos = reinterpret_cast<WINDOWPOS*>(lp);
    // Preserve desktop_multi_window's zero-width refresh of Flutter metrics.
    if (!((pos->flags & SWP_NOSIZE) == 0 && pos->cx == 0)) {
      const RECT view = LayoutFor(reinterpret_cast<HWND>(owner)).view;
      pos->x = view.left;
      pos->y = view.top;
      pos->cx = view.right - view.left;
      pos->cy = view.bottom - view.top;
    }
  }
  return DefSubclassProc(hwnd, msg, wp, lp);
}

LRESULT CALLBACK IslandProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp,
                            UINT_PTR id, DWORD_PTR owner) {
  if (msg == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, IslandProc, id);
  } else if (msg == WM_NCHITTEST) {
    if (auto terminal = FindTerminal(reinterpret_cast<HWND>(owner))) {
      try {
        if (HitTest(*terminal, lp) != HTCLIENT) return HTTRANSPARENT;
      } catch (const winrt::hresult_error&) {
      }
    }
  }
  return DefSubclassProc(hwnd, msg, wp, lp);
}

void SendAction(const TerminalWindow& terminal, std::string_view action,
                std::string_view command = {}) {
  if (terminal.tab_key.empty() || !terminal.can_act ||
      IsWindowModalAlertOpen(terminal.owner) ||
      IsWindowSessionSheetOpen(terminal.owner)) {
    return;
  }
  EmitTerminalAction(terminal.owner, terminal.tab_key, action, command);
}

void BuildCommandButtons(const std::shared_ptr<TerminalWindow>& terminal) {
  auto children = Named<MUXC::StackPanel>(*terminal, L"CommandList").Children();
  children.Clear();
  for (const auto& command : terminal->commands.array_val) {
    const auto id = command.GetString("id");
    const auto text = command.GetString("text");
    if (id.empty() || text.empty()) continue;
    MUXC::Button button;
    button.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    button.HorizontalContentAlignment(MUX::HorizontalAlignment::Left);
    button.Background(MUXMedia::SolidColorBrush(kColorTransparent));
    button.BorderThickness({0, 0, 0, 0});
    button.CornerRadius({8, 8, 8, 8});
    button.Padding({10, 8, 10, 8});
    button.AllowFocusOnInteraction(false);
    MUXC::StackPanel content;
    MUXC::TextBlock command_text;
    command_text.Text(winrt::to_hstring(text));
    command_text.FontFamily(MUXMedia::FontFamily(L"Cascadia Mono, Consolas"));
    command_text.FontSize(13);
    command_text.FontWeight(winrt::Microsoft::UI::Text::FontWeights::SemiBold());
    content.Children().Append(command_text);
    MUXC::TextBlock description;
    description.Text(winrt::to_hstring(command.GetString("description")));
    description.FontSize(12);
    description.Foreground(terminal->palette(
        {{255, 92, 102, 96}, session_night::secondary}));
    description.TextWrapping(MUX::TextWrapping::Wrap);
    content.Children().Append(description);
    button.Content(content);
    MUX::Automation::AutomationProperties::SetName(button, command_text.Text());
    button.Click([weak = std::weak_ptr(terminal), key = terminal->tab_key, id](
                     const auto&, const auto&) {
      if (auto current = weak.lock(); current && current->tab_key == key &&
                                      current->can_insert) {
        SendAction(*current, "insertCommand", id);
      }
    });
    children.Append(button);
  }
}

void ApplySnapshot(const std::shared_ptr<TerminalWindow>& terminal,
                   const MdJsonValue& snapshot) {
  auto& t = *terminal;
  const auto key = snapshot.GetString("tabKey");
  const auto* commands = snapshot.Find("commands");
  if (key != t.tab_key || (commands && !(*commands == t.commands))) {
    t.tab_key = key;
    t.commands = commands && commands->IsArray() ? *commands : MdJsonValue{};
    BuildCommandButtons(terminal);
  }
  t.can_act = !key.empty() && snapshot.GetBool("canAct");
  t.can_insert = t.can_act && snapshot.GetBool("canInsert");
  const auto& labels = *snapshot.Find("labels");
  auto label = [&labels](std::string_view name) {
    return winrt::to_hstring(labels.GetString(name));
  };
  const auto set_text = [&t](const wchar_t* name, const winrt::hstring& value) {
    Named<MUXC::TextBlock>(t, name).Text(value);
  };
  set_text(L"TerminalTitle", winrt::to_hstring(snapshot.GetString("title")));
  set_text(L"StatusLabel", winrt::to_hstring(snapshot.GetString("statusLabel")));
  const bool connected = snapshot.GetString("status") == "connected";
  const auto status_brush = connected
      ? t.palette({{255, 22, 130, 93}, session_night::accent_text})
      : t.palette({{255, 92, 102, 96}, session_night::secondary});
  Named<MUXS::Ellipse>(t, L"StatusDot").Fill(status_brush);
  Named<MUXC::TextBlock>(t, L"StatusLabel").Foreground(status_brush);
  auto clear = Named<MUXC::Button>(t, L"Clear");
  auto copy = Named<MUXC::Button>(t, L"CopyOutput");
  clear.Content(winrt::box_value(label("clear")));
  copy.Content(winrt::box_value(label("copyOutput")));
  clear.IsEnabled(t.can_act);
  copy.IsEnabled(t.can_act);
  SetCaptionName(Named<MUXC::Button>(t, L"Back"), label("back"));
  set_text(L"CommandHeading", label("commonCommands"));
  set_text(L"PeerHeading", label("peer"));
  set_text(L"PlatformLabel", label("platform"));
  set_text(L"InputHint", label("inputHint"));
  const auto platform = winrt::to_hstring(snapshot.GetString("platform"));
  set_text(L"PlatformValue", platform);
  Named<MUXC::StackPanel>(t, L"PeerSection").Visibility(
      platform.empty() ? MUX::Visibility::Collapsed : MUX::Visibility::Visible);
  auto buttons = Named<MUXC::StackPanel>(t, L"CommandList").Children();
  const auto show_commands = buttons.Size() ? MUX::Visibility::Visible
                                            : MUX::Visibility::Collapsed;
  Named<MUXC::StackPanel>(t, L"CommandSection").Visibility(show_commands);
  Named<MUXC::Border>(t, L"InputNote").Visibility(show_commands);
  for (const auto& element : buttons) {
    element.as<MUXC::Button>().IsEnabled(t.can_insert);
  }
}

bool ValidSnapshot(const MdJsonValue& snapshot) {
  const auto* labels = snapshot.Find("labels");
  return snapshot.IsObject() && labels && labels->IsObject();
}

}  // namespace

bool AttachTerminal(HWND owner, HWND view, const MdJsonValue& snapshot) {
  if (!IsWindow(owner) || GetParent(view) != owner || !ValidSnapshot(snapshot)) {
    return false;
  }
  if (FindTerminal(owner)) return UpdateTerminal(owner, snapshot);

  auto terminal = std::make_shared<TerminalWindow>();
  terminal->owner = owner;
  terminal->view = view;
  g_terminals.emplace(owner, terminal);
  try {
    EnsureContentPreTranslateResolved();
    terminal->root = LoadEmbeddedXaml(LoadXamlResource(IDR_TERMINAL_XAML))
                         .as<MUX::FrameworkElement>();
    terminal->palette.Bind(terminal->root);
    ApplySnapshot(terminal, snapshot);
    const auto weak = std::weak_ptr(terminal);
    Named<MUXC::Button>(*terminal, L"Clear").Click([weak](const auto&, const auto&) {
      if (auto current = weak.lock()) SendAction(*current, "clear");
    });
    Named<MUXC::Button>(*terminal, L"CopyOutput").Click([weak](const auto&, const auto&) {
      if (auto current = weak.lock()) SendAction(*current, "copyOutput");
    });
    for (const auto* button : {L"Back", L"Close"}) {
      Named<MUXC::Button>(*terminal, button).Click([owner](const auto&, const auto&) {
        PostMessageW(owner, WM_CLOSE, 0, 0);
      });
    }
    auto minimize = Named<MUXC::Button>(*terminal, L"Minimize");
    auto maximize = Named<MUXC::Button>(*terminal, L"Maximize");
    SetCaptionName(minimize, L"Minimize");
    SetCaptionName(maximize, L"Maximize / Restore");
    SetCaptionName(Named<MUXC::Button>(*terminal, L"Close"), L"Close");
    minimize.Click([owner](const auto&, const auto&) {
      PostMessageW(owner, WM_SYSCOMMAND, SC_MINIMIZE, 0);
    });
    maximize.Click([owner](const auto&, const auto&) {
      PostMessageW(owner, WM_SYSCOMMAND, IsZoomed(owner) ? SC_RESTORE : SC_MAXIMIZE, 0);
    });

    terminal->source = Source();
    terminal->source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(owner));
    terminal->source.Content(terminal->root);
    terminal->source.TakeFocusRequested([view](const auto&, const auto&) {
      if (IsWindow(view)) SetFocus(view);
    });
    if (auto bridge = terminal->source.SiteBridge()) {
      terminal->island = winrt::Microsoft::UI::GetWindowFromWindowId(bridge.WindowId());
      const auto data = reinterpret_cast<DWORD_PTR>(owner);
      if (IsWindow(terminal->island) &&
          SetWindowSubclass(terminal->island, IslandProc, 0, data) &&
          SetWindowSubclass(owner, OwnerProc, 0, 0) &&
          SetWindowSubclass(view, ViewProc, 0, data) && ApplyLayout(*terminal)) {
        return true;
      }
    }
  } catch (const winrt::hresult_error& error) {
    LogHresult("Terminal attach failed", error.code());
  } catch (...) {
    LogDebug("Terminal attach failed.");
  }
  DetachTerminal(owner, true);
  return false;
}

bool UpdateTerminal(HWND owner, const MdJsonValue& snapshot) {
  const auto terminal = FindTerminal(owner);
  if (!terminal || !ValidSnapshot(snapshot)) return false;
  ApplySnapshot(terminal, snapshot);
  return true;
}

void DetachTerminal(HWND owner, bool restore_view) {
  const auto terminal = FindTerminal(owner);
  if (!terminal) return;
  g_terminals.erase(owner);
  RemoveWindowSubclass(owner, OwnerProc, 0);
  RemoveWindowSubclass(terminal->view, ViewProc, 0);
  RemoveWindowSubclass(terminal->island, IslandProc, 0);
  if (terminal->source) {
    try {
      terminal->source.Close();
    } catch (const winrt::hresult_error& error) {
      LogHresult("Terminal detach failed", error.code());
    }
  }
  RECT client{};
  if (restore_view && IsWindow(terminal->view) && GetClientRect(owner, &client)) {
    SetWindowPos(terminal->view, HWND_TOP, 0, 0, client.right, client.bottom,
                 SWP_NOACTIVATE | SWP_NOOWNERZORDER);
  }
}

bool HasAnyTerminal() {
  return !g_terminals.empty();
}

bool IsTerminalFlutterViewHwnd(HWND hwnd) {
  if (g_terminals.empty() || !hwnd) return false;
  const auto terminal = FindTerminal(GetAncestor(hwnd, GA_ROOT));
  return terminal && (hwnd == terminal->view || IsChild(terminal->view, hwnd));
}

void ShutdownTerminals() {
  while (!g_terminals.empty()) DetachTerminal(g_terminals.begin()->first, true);
}

}  // namespace md_winui_internal
