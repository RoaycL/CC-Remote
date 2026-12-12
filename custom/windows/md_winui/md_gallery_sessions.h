// Included by md_pages.cpp in the device gallery.

MUXC::Button GallerySessionButton(std::string_view label, bool danger) {
  const auto& colors = GalleryColors();
  const auto bg = danger ? colors.danger_bg : colors.background;
  const auto fg = danger ? colors.danger : colors.ink;
  auto button = MakeGalleryButton(label, 24, bg);
  button.Padding({10, 0, 10, 0});
  button.FontSize(12);
  button.FontWeight(kWeightSemiBold);
  StyleFlatButton(button, bg, colors.surface, colors.window_border, fg, fg, fg);
  return button;
}

MUXC::Border GallerySessionBadge(std::string_view label, WUI::Color bg, WUI::Color fg) {
  MUXC::Border badge;
  badge.Height(17);
  badge.Padding({7, 0, 7, 0});
  badge.Background(Brush(bg));
  badge.CornerRadius(UniformRadius(6));
  auto text = MakeText(label, 11, kWeightSemiBold, fg);
  text.VerticalAlignment(MUX::VerticalAlignment::Center);
  badge.Child(text);
  return badge;
}

void SendGallerySessionAction(uint64_t generation, std::string_view action,
                              const std::vector<GalleryOutgoingSession>& sessions) {
  if (!GalleryPageCanAct(generation) || sessions.empty()) return;
  std::string value = "[";
  for (const auto& session : sessions) {
    if (std::find(g_pages.gallery_outgoing.begin(), g_pages.gallery_outgoing.end(), session) ==
        g_pages.gallery_outgoing.end()) continue;
    if (value.size() > 1) value += ',';
    value += "{\"ownerHwnd\":" +
             std::to_string(reinterpret_cast<uintptr_t>(session.owner)) +
             ",\"sessionID\":\"" + MdJsonEscape(session.id) + "\"}";
  }
  if (value.size() > 1) EmitShellEventRawValue("gallerySession", action, value + ']');
}

void DisconnectGalleryIncoming(uint64_t generation, int64_t revision,
                               std::optional<int64_t> session_id = {}) {
  if (!GalleryPageCanAct(generation) || revision <= 0) return;
  auto value = "{\"action\":\"disconnectIncoming\",\"revision\":" + std::to_string(revision);
  if (session_id) value += ",\"sessionId\":" + std::to_string(*session_id);
  EmitShellEventRawValue("windowsDeviceMenu", "run", value + '}');
}

MUXC::Grid GallerySessionColumns() {
  MUXC::Grid grid;
  grid.ColumnSpacing(12);
  for (auto type : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star, MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition column;
    column.Width({1, type});
    grid.ColumnDefinitions().Append(column);
  }
  return grid;
}

MUXC::Grid GallerySessionRow(std::string_view title, std::string_view info, int64_t since,
                             bool incoming, bool chinese) {
  const auto& colors = GalleryColors();
  auto row = GallerySessionColumns();
  row.Height(38);
  MUXC::Border preview;
  preview.Width(60);
  preview.Height(38);
  preview.CornerRadius(UniformRadius(6));
  preview.Background(Brush(incoming ? colors.mint : GalleryRgb(0x2b5f8a)));
  MUXC::Border screen;
  screen.Width(33);
  screen.Height(21);
  screen.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  screen.VerticalAlignment(MUX::VerticalAlignment::Center);
  screen.CornerRadius(UniformRadius(2));
  screen.Background(Brush(incoming ? colors.accent : GalleryRgb(0x1e1e1e)));
  preview.Child(screen);
  row.Children().Append(preview);

  MUXC::StackPanel details;
  details.VerticalAlignment(MUX::VerticalAlignment::Center);
  details.Spacing(2);
  MUXC::StackPanel badges;
  badges.Orientation(MUXC::Orientation::Horizontal);
  badges.Spacing(6);
  auto name = MakeText(title, 14, kWeightSemiBold, colors.ink);
  name.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  name.MaxWidth(240);
  badges.Children().Append(name);
  if (incoming) {
    badges.Children().Append(GallerySessionBadge(chinese ? "本机" : "This device",
                                                colors.surface, colors.muted));
    badges.Children().Append(GallerySessionBadge(chinese ? "被控中" : "Incoming",
                                                colors.warning_bg, colors.warning));
  } else {
    badges.Children().Append(GallerySessionBadge(chinese ? "远程控制" : "Remote control",
                                                colors.mint, colors.green));
  }
  details.Children().Append(badges);
  auto description = MakeText(since ? FormatElapsedText(since, info) : std::string(info),
                              12, kWeightNormal, colors.muted);
  description.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  details.Children().Append(description);
  if (since) g_pages.elapsed_entries.push_back({description, since, std::string(info)});
  MUXC::Grid::SetColumn(details, 1);
  row.Children().Append(details);
  return row;
}

void AddGallerySessionActions(const MUXC::Grid& row, const MUXC::StackPanel& actions) {
  actions.Orientation(MUXC::Orientation::Horizontal);
  actions.VerticalAlignment(MUX::VerticalAlignment::Center);
  actions.Spacing(8);
  MUXC::Grid::SetColumn(actions, 2);
  row.Children().Append(actions);
}

void PaintGallerySessions() {
  const auto* menu = g_pages.last_page.Find("deviceGridMenu");
  const auto* incoming = menu ? menu->Find("incoming") : nullptr;
  const auto* incoming_rows = incoming ? incoming->Find("rows") : nullptr;
  const auto incoming_count = incoming && incoming_rows ? incoming->GetInt("count", 0) : 0;
  const auto& outgoing = g_pages.gallery_outgoing;
  auto host = g_pages.gallery_sessions;
  if (outgoing.empty() && incoming_count <= 0) {
    host.Child(nullptr);
    host.Visibility(MUX::Visibility::Collapsed);
    return;
  }

  const auto& colors = GalleryColors();
  const bool chinese = g_pages.gallery_chinese;
  const auto generation = g_pages.generation;
  const auto revision = incoming ? incoming->GetInt("revision", 0) : 0;
  const bool busy = incoming && incoming->GetBool("busy");
  const auto close = chinese ? "断开" : "Disconnect";
  MUXC::StackPanel content;
  content.Spacing(10);
  auto header = GallerySessionColumns();
  header.Height(32);
  header.ColumnSpacing(10);
  MUXC::Border icon;
  icon.Width(32);
  icon.Height(32);
  icon.CornerRadius(UniformRadius(16));
  icon.Background(Brush(colors.mint));
  icon.Child(MakeGalleryIcon(18, L"M3 3H15Q16 3 16 4V11.5Q16 12.5 15 12.5H3"
      L"Q2 12.5 2 11.5V4Q2 3 3 3Z M9 12.5V15.5M6.5 15.5H11.5"
      L"M7 7.9L8.4 9.2L11.2 6.4",
      IsDeviceGalleryDark() ? GalleryRgb(0x4cc38a) : colors.accent, 1.5));
  header.Children().Append(icon);
  MUXC::StackPanel heading;
  heading.Orientation(MUXC::Orientation::Horizontal);
  heading.Spacing(10);
  heading.VerticalAlignment(MUX::VerticalAlignment::Center);
  heading.Children().Append(MakeText(chinese ? "正在远控" : "Active remote sessions",
                                     15, kWeightBold, colors.ink));
  const auto count = std::to_string(outgoing.size() + std::max<int64_t>(0, incoming_count));
  heading.Children().Append(MakeText(
      count + (chinese ? " 个连接" : count == "1" ? " connection" : " connections"),
      13, kWeightNormal, colors.weak));
  if (incoming) {
    const auto notice = incoming->GetString("notice");
    if (!notice.empty()) {
      auto line = MakeText(notice, 12, kWeightNormal, colors.muted);
      line.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
      heading.Children().Append(line);
    }
  }
  MUXC::Grid::SetColumn(heading, 1);
  header.Children().Append(heading);
  const bool incoming_can_close = incoming_rows && !busy &&
      std::any_of(incoming_rows->array_val.begin(), incoming_rows->array_val.end(),
                  [](const auto& row) { return !row.GetString("disconnect").empty(); });
  auto all = GallerySessionButton(chinese ? "全部断开" : "Disconnect all", true);
  all.IsEnabled(!outgoing.empty() || incoming_can_close);
  if (incoming_can_close || !outgoing.empty()) {
    all.Click([generation, incoming_can_close, revision, outgoing](auto const&, auto const&) {
      if (incoming_can_close) DisconnectGalleryIncoming(generation, revision);
      SendGallerySessionAction(generation, "close", outgoing);
    });
  }
  MUXC::Grid::SetColumn(all, 2);
  header.Children().Append(all);
  content.Children().Append(header);

  for (const auto& session : outgoing) {
    content.Children().Append(MakeDivider(0, 0, colors.rule));
    auto row = GallerySessionRow(session.name, chinese ? "本机正在控制，已连接 {0}"
                                                       : "Controlling from this device · {0}",
                                 session.connected_at, false, chinese);
    MUXC::StackPanel actions;
    auto back = GallerySessionButton(chinese ? "回到窗口" : "Return to window", false);
    back.Click([generation, session](auto const&, auto const&) {
      SendGallerySessionAction(generation, "select", {session});
    });
    actions.Children().Append(back);
    auto disconnect = GallerySessionButton(close, true);
    disconnect.Click([generation, session](auto const&, auto const&) {
      SendGallerySessionAction(generation, "close", {session});
    });
    actions.Children().Append(disconnect);
    AddGallerySessionActions(row, actions);
    content.Children().Append(row);
  }
  if (incoming_rows) {
    for (const auto& session : incoming_rows->array_val) {
      content.Children().Append(MakeDivider(0, 0, colors.rule));
      const auto peer = session.GetString("title");
      const auto trailing = session.GetString("trailing");
      const auto info = trailing.empty()
          ? peer + (chinese ? " 正在远控，已连接 {0}" : " is connected · {0}")
          : peer + " · " + trailing;
      const auto name = incoming->GetString("name", chinese ? "本机" : "This device");
      auto row = GallerySessionRow(name, info,
          trailing.empty() ? session.GetInt("connectedAt", 0) : 0, true, chinese);
      if (!session.GetString("disconnect").empty()) {
        MUXC::StackPanel actions;
        auto disconnect = GallerySessionButton(close, true);
        disconnect.IsEnabled(!busy);
        disconnect.Click([generation, revision, id = session.GetInt("id")](auto const&, auto const&) {
          DisconnectGalleryIncoming(generation, revision, id);
        });
        actions.Children().Append(disconnect);
        AddGallerySessionActions(row, actions);
      }
      content.Children().Append(row);
    }
  }
  auto card = GalleryCard(content);
  card.Name(L"DeviceGalleryActiveSessions");
  card.Padding({20, 12, 20, 12});
  host.Child(card);
  host.Visibility(MUX::Visibility::Visible);
}
