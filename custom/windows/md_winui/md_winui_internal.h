#pragma once

#include "../md_windows_version.h"

#include "pch.h"
#include "md_json.h"
#include "md_symbols.h"

namespace md_winui_internal {

namespace MUD = winrt::Microsoft::UI::Dispatching;
namespace MUX = winrt::Microsoft::UI::Xaml;
namespace MUXA = winrt::Microsoft::UI::Xaml::Media::Animation;
namespace MUXC = winrt::Microsoft::UI::Xaml::Controls;
namespace MUXCP = winrt::Microsoft::UI::Xaml::Controls::Primitives;
namespace MUXD = winrt::Microsoft::UI::Xaml::Documents;
namespace MUXI = winrt::Microsoft::UI::Xaml::Input;
namespace MUXMedia = winrt::Microsoft::UI::Xaml::Media;
namespace MUXImaging = winrt::Microsoft::UI::Xaml::Media::Imaging;
namespace MUXS = winrt::Microsoft::UI::Xaml::Shapes;
namespace WUI = winrt::Windows::UI;
namespace WUIT = winrt::Windows::UI::Text;

// UU Windows 4.50 palette (theme.dart MdWin / MdColors + GameViewer.exe QSS).
inline constexpr WUI::Color kColorTransparent{0, 0, 0, 0};
inline constexpr WUI::Color kColorWhite{255, 0xFF, 0xFF, 0xFF};
inline constexpr WUI::Color kColorChrome{255, 0xF0, 0xF5, 0xF8};
inline constexpr WUI::Color kColorChromeLine{255, 0xEB, 0xEE, 0xF0};
inline constexpr WUI::Color kColorContentBg{255, 0xF8, 0xFB, 0xFD};
inline constexpr WUI::Color kColorSelected{255, 0xE4, 0xE9, 0xEB};
inline constexpr WUI::Color kColorHover{255, 0xE9, 0xEE, 0xF1};
inline constexpr WUI::Color kColorPressed{255, 0xDF, 0xE5, 0xE8};
inline constexpr WUI::Color kColorCardBg{255, 0xFA, 0xFA, 0xFA};
inline constexpr WUI::Color kColorCardHover{255, 0xF5, 0xF5, 0xF5};
inline constexpr WUI::Color kColorCardBorder{255, 0xEB, 0xEB, 0xEB};
inline constexpr WUI::Color kColorWinCardBorder{255, 0xE4, 0xE4, 0xE4};
inline constexpr WUI::Color kColorDivider{255, 0xF0, 0xF0, 0xF0};
inline constexpr WUI::Color kColorToolSep{255, 0xDF, 0xE1, 0xE3};
inline constexpr WUI::Color kColorFieldBorder{0x18, 0x00, 0x00, 0x00};
inline constexpr WUI::Color kColorSoftBorder{0x0F, 0x00, 0x00, 0x00};
inline constexpr WUI::Color kColorAccent{255, 0x3A, 0x7B, 0xFC};
inline constexpr WUI::Color kColorAccentHover{255, 0x27, 0x5B, 0xD6};
inline constexpr WUI::Color kColorAccentPressed{255, 0x17, 0x40, 0xB0};
inline constexpr WUI::Color kColorAccentSoft{255, 0xDE, 0xEA, 0xFF};
inline constexpr WUI::Color kColorTextPrimary{255, 0x26, 0x26, 0x26};
inline constexpr WUI::Color kColorTextSecondary{255, 0x60, 0x62, 0x66};
inline constexpr WUI::Color kColorTextMuted{255, 0x8A, 0x8D, 0x91};
inline constexpr WUI::Color kColorActionDisabled{255, 0xB0, 0xB3, 0xB8};
inline constexpr WUI::Color kColorOnline{255, 0x33, 0xDD, 0x36};
inline constexpr WUI::Color kColorOfflineDot{255, 0xD0, 0xD2, 0xD6};
inline constexpr WUI::Color kColorOfflineTile{255, 0xB0, 0xB3, 0xB8};
inline constexpr WUI::Color kColorPillDark{255, 0x26, 0x26, 0x26};
inline constexpr WUI::Color kColorPillGrey{255, 0xE9, 0xEC, 0xF1};
inline constexpr WUI::Color kColorGreyBtn{255, 0xE9, 0xEB, 0xEE};
inline constexpr WUI::Color kColorGreyBtnHover{255, 0xDF, 0xE1, 0xE5};
inline constexpr WUI::Color kColorFavRowBg{255, 0xF7, 0xF8, 0xFA};
inline constexpr WUI::Color kColorFavRowHover{255, 0xF2, 0xF3, 0xF5};
inline constexpr WUI::Color kColorFavRowBorder{255, 0xEB, 0xED, 0xF0};
inline constexpr WUI::Color kColorDanger{255, 0xE6, 0x3E, 0x2A};
inline constexpr WUI::Color kColorDangerHover{255, 0xCC, 0x32, 0x20};
inline constexpr WUI::Color kColorDangerPressed{255, 0xB0, 0x26, 0x16};
inline constexpr WUI::Color kColorDangerSoft{255, 0xFF, 0xEC, 0xEA};
inline constexpr WUI::Color kColorShellBorder{0x73, 0x75, 0x75, 0x75};
inline constexpr WUI::Color kColorBannerStart{255, 0x26, 0x78, 0xF6};
inline constexpr WUI::Color kColorBannerEnd{255, 0x53, 0x97, 0xFF};
inline constexpr WUI::Color kColorControlledStart{255, 0x31, 0x8A, 0xFF};
inline constexpr WUI::Color kColorControlledEnd{255, 0x4D, 0x9A, 0xFF};
inline constexpr WUI::Color kColorControlledHoverStart{255, 0x46, 0x96, 0xFF};
inline constexpr WUI::Color kColorControlledHoverEnd{255, 0x5F, 0xA4, 0xFF};
inline constexpr WUI::Color kColorControlledPressedStart{255, 0x30, 0x86, 0xF7};
inline constexpr WUI::Color kColorControlledPressedEnd{255, 0x4B, 0x95, 0xF7};
inline constexpr WUI::Color kColorControlledBlue{255, 0x0B, 0x66, 0xDD};
inline constexpr WUI::Color kColorControlledBadgeBg{0x4D, 0xFF, 0xFF, 0xFF};
inline constexpr WUI::Color kColorIncomingCardBorder{255, 0xED, 0xEF, 0xF2};
inline constexpr WUI::Color kColorIncomingSep{255, 0xD5, 0xD8, 0xDD};
inline constexpr WUI::Color kColorIncomingPillGrey{255, 0xEB, 0xED, 0xF0};
inline constexpr WUI::Color kColorIncomingPillGreyHover{255, 0xE1, 0xE4, 0xE8};
inline constexpr WUI::Color kColorIncomingPillGreyPressed{255, 0xD7, 0xDB, 0xE0};
inline constexpr WUI::Color kColorIncomingPillWhiteHover{255, 0xF2, 0xF5, 0xFA};
inline constexpr WUI::Color kColorIncomingPillWhitePressed{255, 0xE5, 0xEC, 0xF6};
inline constexpr WUI::Color kColorSessionsBar{255, 0xDE, 0xF0, 0xFF};
inline constexpr WUI::Color kColorSessionsBorder{255, 0xD6, 0xED, 0xFF};
inline constexpr WUI::Color kColorOutlineBorder{255, 0xC3, 0xC8, 0xD0};
inline constexpr WUI::Color kColorOutlineHoverBg{255, 0xF5, 0xF8, 0xFF};
inline constexpr WUI::Color kColorWarnBg{255, 0xFE, 0xF3, 0xC7};
inline constexpr WUI::Color kColorWarnAccent{255, 0xD9, 0x77, 0x06};
inline constexpr WUI::Color kColorOnlineChipBg{255, 0xE8, 0xF8, 0xEC};
inline constexpr WUI::Color kColorOnlineChipText{255, 0x24, 0x8A, 0x3D};
inline constexpr WUI::Color kColorOfflineChipBg{255, 0xF0, 0xF1, 0xF3};
inline constexpr WUI::Color kColorSignOutHoverBg{255, 0xFF, 0xF1, 0xF1};
inline constexpr WUI::Color kColorSignOutHoverBorder{255, 0xF6, 0xC9, 0xCA};
inline constexpr WUI::Color kColorErrorText{255, 0xB4, 0x23, 0x2A};
inline constexpr WUI::Color kColorTagOutline{255, 0xC9, 0xCD, 0xD4};

// UU Windows sets Microsoft YaHei UI, which only has Regular and Bold:
// Medium reads as Regular, SemiBold and Bold as Bold.
inline constexpr WUIT::FontWeight kWeightNormal{400};
inline constexpr WUIT::FontWeight kWeightMedium{400};
inline constexpr WUIT::FontWeight kWeightSemiBold{700};
inline constexpr WUIT::FontWeight kWeightBold{700};

// The surrounding ScrollViewer supplies the viewport to the repeater.
MUXC::ItemsRepeater MakeVirtualRows(
    std::function<MUX::UIElement(size_t)> build_row);
void SetVirtualRowCount(MUXC::ItemsRepeater const& rows, size_t count);

// Shared utilities implemented in md_winui.cpp.
void LogDebug(const char* message);
void LogHresult(const char* context, HRESULT hr);
std::wstring Utf8ToWide(std::string_view utf8);
std::string WideToUtf8(std::wstring_view wide);
MUXMedia::FontFamily UiFont();
const wchar_t* GdiUiFontName();
MUXMedia::FontFamily IconFont();
MUXMedia::SolidColorBrush Brush(WUI::Color c);
MUX::CornerRadius UniformRadius(double r);
void SetTooltipIfNonEmpty(MUX::DependencyObject const& target,
                          std::string_view text);
void StyleFlatButton(MUXC::Button const& btn,
                     WUI::Color normal_bg,
                     WUI::Color hover_bg,
                     WUI::Color pressed_bg,
                     WUI::Color normal_fg,
                     WUI::Color hover_fg,
                     WUI::Color pressed_fg);
void PopulateMenuItems(
    winrt::Windows::Foundation::Collections::IVector<
        MUXC::MenuFlyoutItemBase> const& target,
    const MdJsonValue& nodes,
    const std::function<void(int64_t)>& on_pick);
void ShowMenuFlyoutAt(MUX::FrameworkElement const& anchor,
                      const MdJsonValue& nodes,
                      MUXCP::FlyoutPlacementMode placement,
                      std::function<void(int64_t)> on_pick);

void EmitShellEvent(std::string_view type,
                    const std::string* id = nullptr,
                    const int64_t* int_value = nullptr);
void EmitShellEventString(std::string_view type,
                          std::string_view id,
                          std::string_view value);
void EmitShellEventBool(std::string_view type,
                        std::string_view id,
                        bool value);
void EmitShellEventRawValue(std::string_view type,
                            std::string_view id,
                            std::string_view raw_json_value);

MUXImaging::BitmapImage FindCachedImage(std::string_view key_or_name);
MUD::DispatcherQueue GetDispatcherQueue();
std::shared_ptr<std::atomic<bool>> GetLifetime();
bool IsShellBlocked();
HMODULE GetDllModule();
HWND GetHostHwnd();
std::wstring LoadXamlResource(int resource_id);
winrt::Windows::Foundation::IInspectable LoadEmbeddedXaml(
    const std::wstring& xaml);
void EmitSettingsEvent(std::string_view id,
                       std::string_view raw_json_value = {});
void EmitSheetEvent(std::string_view sheet_token,
                    std::string_view id,
                    std::string_view raw_json_value = {});
void EmitSessionSheetEvent(HWND owner_hwnd,
                           std::string_view sheet_token,
                           std::string_view id,
                           std::string_view raw_json_value = {});
void EmitAlertResult(HWND owner_hwnd,
                     int64_t request_id,
                     bool ok,
                     int button = -1,
                     std::string_view text = {},
                     bool checked = false);
void EmitMenuResult(HWND owner_hwnd,
                    int64_t request_id,
                    bool ok,
                    const int64_t* chosen_id = nullptr);
void EmitRemoteChromeAction(HWND owner_hwnd,
                            int64_t seq,
                            std::string_view session_id,
                            std::string_view action);
void EmitRemoteChromeMenuResult(HWND owner_hwnd,
                                int64_t request_id,
                                const int64_t* chosen_id = nullptr);
void EmitRemoteChromePanelResult(HWND owner_hwnd,
                                 int64_t request_id,
                                 bool ok,
                                 const int64_t* chosen_id = nullptr);
void EmitRemoteChromeCanvasFocus(HWND owner_hwnd, bool focused);
void EmitFileTransferReadDir(HWND owner_hwnd,
                             std::string_view session_id,
                             bool local,
                             std::string_view request_id,
                             std::string_view path,
                             std::string_view current,
                             bool include_hidden,
                             std::string_view navigation);
void EmitFileTransferCommitDir(HWND owner_hwnd,
                               std::string_view session_id,
                               bool local,
                               std::string_view path,
                               bool include_hidden);
void EmitFileTransferSendFiles(HWND owner_hwnd,
                               std::string_view session_id,
                               bool local,
                               std::string_view entries_json);
void EmitFileTransferJobAction(HWND owner_hwnd,
                               std::string_view session_id,
                               std::string_view action,
                               const int64_t* action_id = nullptr);
void EnsureBrandIconLoaded();
void EnsureContentPreTranslateResolved();
bool IsSessionWindowRegistered(HWND owner_hwnd);
MUX::XamlRoot GetMainPageXamlRoot();
bool GetVisibleMenuAnchor(MUX::FrameworkElement* out_element, HWND* out_hwnd);
void NotifyMainModalStateChanged();

// Page island hooks implemented in md_pages.cpp.
MUXC::Grid BuildFallbackPageHost();
void InitPageHost(MUX::FrameworkElement const& page_fe);
void UpdateNativePage(const MdJsonValue& full_shell_state);
void UpdateIncomingTimers(const MdJsonValue& timers, int64_t revision = 0);
void OnPageImageUpdated(std::string_view name, std::string_view key);
void DetachPageHost();

// Settings window hooks implemented in md_settings.cpp.
bool ShowSettingsWindow(const MdJsonValue& state);
void UpdateSettingsWindow(const MdJsonValue& state);
bool CloseSettingsWindow(bool emit_closed);
bool IsSettingsWindowOpen();
HWND GetSettingsHwnd();
MUX::XamlRoot GetSettingsXamlRoot();
void FocusSettingsProxyButton();
void OnMainShellBlockingChanged(bool shell_on, bool blocked);
void ShutdownSettingsWindow();

// Dialog / sheet / alert / popup menu / toast hooks implemented in md_dialogs.cpp.
bool ShowFormSheet(const MdJsonValue& state);
void UpdateFormSheet(const MdJsonValue& state);
bool CloseFormSheet(const MdJsonValue& args);
bool ShowNativeAlert(HWND owner_hwnd, const MdJsonValue& args);
void DismissNativeAlerts(HWND owner_hwnd, const MdJsonValue& args);
void DismissInactiveSessionCards(HWND owner_hwnd, std::string_view selected);
bool ShowNativePopUpMenu(HWND owner_hwnd, const MdJsonValue& args);
bool ShowNativeToast(HWND owner_hwnd, const MdJsonValue& args);
bool IsMainModalDialogOpen();
MUX::Hosting::DesktopWindowXamlSource GetMainWindowModalSource();
bool IsWindowModalAlertOpen(HWND owner_hwnd);
bool IsAnyDialogWindowOpen();
void CleanupWindowDialogs(HWND owner_hwnd);
void OnSettingsWindowClosing();
void OnMainShellDeactivated(bool layout_failed = false);
void ShutdownDialogs();

// Session-window remote chrome hooks implemented in md_remote_chrome.cpp.
bool AttachRemoteChrome(HWND owner_hwnd,
                        HWND view_hwnd,
                        double logical_height,
                        HWND* out_chrome_hwnd);
bool EnableRemoteChromePanels(HWND owner_hwnd);
bool IsRemoteChromePanelsEnabled(HWND owner_hwnd);
bool IsRemoteSessionSelected(HWND owner_hwnd, std::string_view session_id);
bool GetRemotePanelAnchor(HWND owner_hwnd,
                          std::string_view session_id,
                          MUX::FrameworkElement* out_anchor,
                          bool* out_align_right,
                          RECT* out_bounds);
bool CanShowRemoteFormSheet(HWND owner_hwnd, std::string_view session_id);
bool LayoutRemoteChrome(HWND owner_hwnd,
                        int x,
                        int y,
                        int w,
                        int h,
                        bool maximized);
void UpdateRemoteChromeSnapshot(HWND owner_hwnd, const MdJsonValue& args);
bool ShowRemoteChromeMenu(HWND owner_hwnd, const MdJsonValue& args);
void OnRemoteChromeActionDone(HWND owner_hwnd, int64_t seq);
void SetFullscreenQualityOpen(HWND owner_hwnd, bool open);
void RestoreRemoteChromeCanvas(HWND owner_hwnd);
void OnRemoteChromeWindowActivate(HWND owner_hwnd,
                                  bool active,
                                  bool click_in_chrome,
                                  HWND next_active);
void OnRemoteChromeNcState(HWND owner_hwnd, bool max_hover, bool max_pressed);
void OnRemoteChromeModalChanged(HWND owner_hwnd, bool modal_open);
void OnRemoteChromeBrandIconUpdated();
void DetachRemoteChrome(HWND owner_hwnd);
bool HasAnyRemoteChrome();
size_t GetRemoteChromeCount();
bool IsRemoteChromeFlutterViewHwnd(HWND hwnd);
void ShutdownRemoteChromes();

// Session-window remote panels and session-owned form sheets (md_remote_panels.cpp).
bool ShowRemotePanel(HWND owner_hwnd, const MdJsonValue& args);
void UpdateRemotePanel(HWND owner_hwnd, const MdJsonValue& args);
void DismissRemotePanel(HWND owner_hwnd, const MdJsonValue& args);
void CloseRemotePanel(HWND owner_hwnd);
bool HasActiveRemotePanel(HWND owner_hwnd);
size_t GetActiveRemotePanelCount();
bool ShowSessionFormSheet(HWND owner_hwnd, const MdJsonValue& state);
void UpdateSessionFormSheet(HWND owner_hwnd, const MdJsonValue& state);
bool CloseSessionFormSheet(HWND owner_hwnd, const MdJsonValue& args);
bool DismissSessionFormSheet(HWND owner_hwnd, bool restore_focus,
                             bool remote_only = true);
bool IsWindowSessionSheetOpen(HWND owner_hwnd);
bool HasAnySessionSheet();
size_t GetSessionSheetCount();
void CleanupWindowRemotePanels(HWND owner_hwnd);
void ShutdownRemotePanels();

// Session-window native file-transfer hooks implemented in md_file_transfer.cpp.
bool AttachFileTransfer(HWND owner_hwnd,
                        HWND view_hwnd,
                        const MdJsonValue& args,
                        HWND* out_island_hwnd);
bool LayoutFileTransfer(HWND owner_hwnd,
                        int x,
                        int y,
                        int w,
                        int h,
                        bool title_only,
                        bool maximized);
void FocusFileTransfer(HWND owner_hwnd);
void OnFileTransferReady(HWND owner_hwnd, const MdJsonValue& args);
void OnFileTransferState(HWND owner_hwnd, const MdJsonValue& args);
void OnFileTransferJobs(HWND owner_hwnd, const MdJsonValue& args);
void OnFileTransferRefresh(HWND owner_hwnd);
void OnFileTransferDirResult(HWND owner_hwnd, const MdJsonValue& args);
void OnFileTransferSendDone(HWND owner_hwnd, const MdJsonValue& args);
void OnFileTransferActionError(HWND owner_hwnd, const MdJsonValue& args);
bool ShowFileTransferOverwrite(HWND owner_hwnd, const MdJsonValue& args);
void OnFileTransferConflictDone(HWND owner_hwnd);
void OnFileTransferWindowActivate(HWND owner_hwnd, bool active);
void OnFileTransferNcState(HWND owner_hwnd, bool max_hover, bool max_pressed);
void OnFileTransferBrandIconUpdated();
void DetachFileTransfer(HWND owner_hwnd);
bool HasAnyFileTransfer();
size_t GetFileTransferCount();
bool IsFileTransferFlutterViewHwnd(HWND hwnd);
void ShutdownFileTransfers();

bool AttachTerminal(HWND owner, HWND view, const MdJsonValue& snapshot);
bool UpdateTerminal(HWND owner, const MdJsonValue& snapshot);
void DetachTerminal(HWND owner, bool restore_view);
bool HasAnyTerminal();
bool IsTerminalFlutterViewHwnd(HWND hwnd);
void ShutdownTerminals();
void EmitTerminalAction(HWND owner, std::string_view tab_key,
                        std::string_view action, std::string_view command);

}  // namespace md_winui_internal
