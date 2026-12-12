#pragma once

#include <windows.h>

#include <cstddef>
#include <cstdint>

namespace md_drag_overlay {

enum class ViewAction { kCancel, kSend, kSelectTarget };

struct ViewTarget {
  int64_t conn;
  const wchar_t* name;
};

struct ViewContent {
  bool confirming;
  bool ready;
  bool sending;
  bool focus;
  const wchar_t* title;
  const wchar_t* hint;
  const wchar_t* summary;
  const wchar_t* path;
  const wchar_t* recipient;
  const wchar_t* cancel;
  const wchar_t* send;
  const wchar_t* error;
  const ViewTarget* targets;
  size_t target_count;
  int64_t selected;
  void (*action)(ViewAction, int64_t);
};

inline constexpr char kViewExport[] = "md_winui_drag_overlay_view_v1";
using RenderView = int (*)(HWND, const ViewContent*);

}  // namespace md_drag_overlay

#ifdef MD_WINUI_EXPORTS
#include "pch.h"

namespace md_drag_overlay::winui {

using namespace winrt::Microsoft::UI::Xaml;
using namespace winrt::Microsoft::UI::Xaml::Controls;
using winrt::Microsoft::UI::Xaml::Hosting::DesktopWindowXamlSource;

inline constexpr wchar_t kViewXaml[] = LR"XAML(
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      RequestedTheme="Light">
  <Grid x:Name="DropZone" IsHitTestVisible="False">
    <Rectangle x:Name="DropOutline" Fill="#F5F8F8" Stroke="#16825D"
               StrokeThickness="2" StrokeDashArray="2 2.5" RadiusX="17" RadiusY="17"
               Margin="1" />
    <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center" Spacing="10">
      <Border Background="#DDF0E7" Width="52" Height="52" CornerRadius="26"
              HorizontalAlignment="Center">
        <Path Data="M7.5,13 L13,7.5 L18.5,13 M13,7.5 L13,20.5"
              Stroke="#16825D" StrokeThickness="2" StrokeLineJoin="Round"
              StrokeStartLineCap="Round" StrokeEndLineCap="Round"
              Width="26" Height="26" HorizontalAlignment="Center" VerticalAlignment="Center" />
      </Border>
      <TextBlock x:Name="DropTitle" MaxWidth="220" FontSize="14" FontWeight="Bold"
                 Foreground="#1C2320" TextWrapping="Wrap" TextAlignment="Center" />
      <TextBlock x:Name="DropHint" MaxWidth="256" FontSize="12" Foreground="#69746D"
                 TextWrapping="Wrap" TextAlignment="Center" />
    </StackPanel>
  </Grid>
  <Border x:Name="Confirmation" Visibility="Collapsed" Background="White" CornerRadius="18"
          Padding="24,16">
    <Grid RowSpacing="10" TabFocusNavigation="Cycle">
      <Grid.RowDefinitions>
        <RowDefinition Height="22" />
        <RowDefinition Height="*" />
        <RowDefinition Height="Auto" />
      </Grid.RowDefinitions>
      <TextBlock x:Name="Title" FontSize="18" FontWeight="Bold" Foreground="#1C2320"
                 VerticalAlignment="Center" TextTrimming="CharacterEllipsis" />
      <Border Grid.Row="1" Background="#F3F4F1" CornerRadius="10" Padding="12,0"
              MaxHeight="56">
        <Grid ColumnSpacing="10">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="22" />
            <ColumnDefinition Width="*" />
          </Grid.ColumnDefinitions>
          <Path Data="M6.5,2.75 L13,2.75 L16.5,6.25 L16.5,19.25 L6.5,19.25 Z M13,2.75 L13,6.25 L16.5,6.25"
                Stroke="#5C6660" StrokeThickness="1.8" StrokeLineJoin="Round"
                Width="22" Height="22" VerticalAlignment="Center" />
          <StackPanel Grid.Column="1" VerticalAlignment="Center" Spacing="2">
            <TextBlock x:Name="Summary" FontSize="13" FontWeight="Bold" Foreground="#1C2320"
                       TextTrimming="CharacterEllipsis" />
            <TextBlock x:Name="PathLabel" FontSize="12" Foreground="#69746D"
                       TextTrimming="CharacterEllipsis" />
          </StackPanel>
        </Grid>
      </Border>
      <StackPanel Grid.Row="2" Spacing="6">
        <ComboBox x:Name="Recipients" HorizontalAlignment="Stretch" Height="34"
                  Visibility="Collapsed" />
        <TextBlock x:Name="Recipient" FontSize="12" Foreground="#69746D"
                   TextWrapping="Wrap" MaxLines="2" TextTrimming="CharacterEllipsis" />
        <Grid ColumnSpacing="8" Height="34">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*" />
            <ColumnDefinition Width="Auto" />
            <ColumnDefinition Width="Auto" />
          </Grid.ColumnDefinitions>
          <TextBlock x:Name="SendError" FontSize="12" Foreground="#A4262C"
                     VerticalAlignment="Center" TextWrapping="Wrap" MaxLines="2"
                     TextTrimming="CharacterEllipsis" />
          <Button Grid.Column="1" x:Name="Cancel" Height="34" MinWidth="62" Padding="16,0"
                  CornerRadius="17" BorderThickness="0" FontSize="13" FontWeight="Bold"
                  Background="#E6E8E3" Foreground="#1C2320">
            <Button.Resources>
              <SolidColorBrush x:Key="ButtonBackgroundPointerOver" Color="#DADFD9" />
              <SolidColorBrush x:Key="ButtonBackgroundPressed" Color="#CED6CF" />
            </Button.Resources>
          </Button>
          <Button Grid.Column="2" x:Name="Send" Height="34" MinWidth="62" Padding="16,0"
                  CornerRadius="17" BorderThickness="0" FontSize="13" FontWeight="Bold"
                  Background="#16825D" Foreground="White">
            <Button.Resources>
              <SolidColorBrush x:Key="ButtonBackgroundPointerOver" Color="#177354" />
              <SolidColorBrush x:Key="ButtonBackgroundPressed" Color="#126448" />
              <SolidColorBrush x:Key="ButtonForegroundPointerOver" Color="White" />
              <SolidColorBrush x:Key="ButtonForegroundPressed" Color="White" />
            </Button.Resources>
          </Button>
        </Grid>
      </StackPanel>
    </Grid>
  </Border>
</Grid>
)XAML";

struct View {
  HWND hwnd = nullptr;
  DesktopWindowXamlSource source{nullptr};
  Grid root{nullptr};
  decltype(ViewContent::action) action = nullptr;
  bool updating_recipients = false;
};

inline View g_view;

template <class T>
T Named(const wchar_t* name) {
  return g_view.root.FindName(name).as<T>();
}

inline bool IsVisible(HWND hwnd = nullptr) {
  return g_view.hwnd && (!hwnd || g_view.hwnd == hwnd) &&
         IsWindowVisible(g_view.hwnd);
}

inline void Close(HWND hwnd = nullptr) noexcept {
  if (hwnd && hwnd != g_view.hwnd) return;
  auto view = std::exchange(g_view, View{});
  if (view.source) {
    try {
      view.source.Close();
    } catch (const winrt::hresult_error&) {
      OutputDebugStringW(L"MyDesk: could not close the WinUI drag overlay.\n");
    }
  }
}

inline void Create(HWND hwnd) {
  g_view.hwnd = hwnd;
  g_view.source = DesktopWindowXamlSource();
  g_view.source.Initialize(winrt::Microsoft::UI::GetWindowIdFromWindow(hwnd));
  g_view.root = Markup::XamlReader::Load(kViewXaml).as<Grid>();
  Named<Button>(L"Cancel").Click([](auto&&, auto&&) {
    if (g_view.action) g_view.action(ViewAction::kCancel, 0);
  });
  Named<Button>(L"Send").Click([](auto&&, auto&&) {
    if (g_view.action) g_view.action(ViewAction::kSend, 0);
  });
  Named<ComboBox>(L"Recipients").SelectionChanged([](auto&& sender, auto&&) {
    if (g_view.updating_recipients || !g_view.action) return;
    if (auto item = sender.template as<ComboBox>().SelectedItem().template try_as<ComboBoxItem>()) {
      g_view.action(ViewAction::kSelectTarget, winrt::unbox_value<int64_t>(item.Tag()));
    }
  });
  g_view.root.PreviewKeyDown([](auto&&, Input::KeyRoutedEventArgs const& args) {
    if (g_view.action && args.Key() == winrt::Windows::System::VirtualKey::Escape &&
        Named<Border>(L"Confirmation").Visibility() == Visibility::Visible &&
        !Named<ComboBox>(L"Recipients").IsDropDownOpen()) {
      args.Handled(true);
      g_view.action(ViewAction::kCancel, 0);
    }
  });
  g_view.source.Content(g_view.root);
}

inline void UpdateConfirmation(const ViewContent& content) {
  Named<TextBlock>(L"Title").Text(content.title);
  Named<TextBlock>(L"Summary").Text(content.summary);
  Named<TextBlock>(L"PathLabel").Text(content.path);
  auto cancel = Named<Button>(L"Cancel");
  cancel.Content(winrt::box_value(winrt::hstring(content.cancel)));
  auto send = Named<Button>(L"Send");
  send.Content(winrt::box_value(winrt::hstring(content.send)));
  send.IsEnabled(!content.sending);

  auto recipient = Named<TextBlock>(L"Recipient");
  recipient.Text(content.recipient);
  recipient.Visibility(content.target_count == 1 ? Visibility::Visible : Visibility::Collapsed);
  Named<TextBlock>(L"SendError").Text(content.error);

  auto recipients = Named<ComboBox>(L"Recipients");
  recipients.IsEnabled(!content.sending);
  recipients.Visibility(content.target_count > 1 ? Visibility::Visible : Visibility::Collapsed);
  if (content.target_count > 1) {
    Automation::AutomationProperties::SetName(recipients, content.title);
    g_view.updating_recipients = true;
    recipients.Items().Clear();
    for (size_t i = 0; i < content.target_count; ++i) {
      const auto& target = content.targets[i];
      ComboBoxItem item;
      item.Content(winrt::box_value(winrt::hstring(target.name)));
      item.Tag(winrt::box_value(target.conn));
      recipients.Items().Append(item);
      if (target.conn == content.selected) recipients.SelectedItem(item);
    }
    g_view.updating_recipients = false;
  }
  if (content.focus) cancel.Focus(FocusState::Programmatic);
}

inline void Update(HWND hwnd, const ViewContent& content) {
  if (!g_view.hwnd) Create(hwnd);
  g_view.action = content.action;
  Named<Grid>(L"DropZone").Visibility(content.confirming ? Visibility::Collapsed : Visibility::Visible);
  Named<Border>(L"Confirmation").Visibility(content.confirming ? Visibility::Visible : Visibility::Collapsed);
  if (content.confirming) {
    UpdateConfirmation(content);
  } else {
    Named<TextBlock>(L"DropTitle").Text(content.title);
    Named<TextBlock>(L"DropHint").Text(content.hint);
    const auto fill = content.ready ? winrt::Windows::UI::Color{255, 0xED, 0xF8, 0xF2}
                                    : winrt::Windows::UI::Color{255, 0xF5, 0xF8, 0xF8};
    Named<Shapes::Rectangle>(L"DropOutline").Fill(Media::SolidColorBrush(fill));
  }
  RECT bounds{};
  winrt::check_bool(GetClientRect(hwnd, &bounds));
  auto bridge = g_view.source.SiteBridge();
  bridge.MoveAndResize({0, 0, bounds.right, bounds.bottom});
  bridge.Show();
}

}  // namespace md_drag_overlay::winui
#endif  // MD_WINUI_EXPORTS
