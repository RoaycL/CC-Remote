#pragma once

struct PortForwardActions {
  int64_t revision;
  bool busy;
  uint64_t generation = g_pages.generation;

  void Send(std::string_view id, MdJsonValue event = {}) const {
    if (!revision || busy || generation != g_pages.generation ||
        g_pages.incoming_expanded || IsShellBlocked() ||
        !IsWindowVisible(GetHostHwnd())) {
      return;
    }
    event.type = MdJsonValue::Type::kObject;
    Number(event, "revision", revision);
    EmitShellEventRawValue("portForward", id, MdJsonStringify(event));
  }

  static void Text(MdJsonValue& event, std::string_view key, std::string value) {
    auto& field = event.object_val[std::string(key)];
    field.type = MdJsonValue::Type::kString;
    field.string_val = std::move(value);
  }

  static void Number(MdJsonValue& event, std::string_view key, int64_t value) {
    auto& field = event.object_val[std::string(key)];
    field.type = MdJsonValue::Type::kInt;
    field.int_val = value;
  }
};

constexpr SessionPaint kPortBackground{kGalleryBackground, session_night::page};
constexpr SessionPaint kPortInk{kGalleryInk, session_night::text};
constexpr SessionPaint kPortSecondary{kGalleryMuted, session_night::secondary};
constexpr SessionPaint kPortMint{kGalleryMint, session_night::accent_fill};
constexpr SessionPaint kPortGreen{kGalleryGreen, session_night::accent_on_fill};
constexpr SessionPaint kPortError{{255, 0x9D, 0x2C, 0x26}, session_night::danger};

MUXC::TextBlock PortForwardText(const SessionPalette& palette, std::string_view value,
                                SessionPaint color = kPortSecondary,
                                double size = 13, WUIT::FontWeight weight = kWeightNormal) {
  auto text = MakeText(value, size, weight, color.light);
  text.Foreground(palette(color));
  text.TextWrapping(MUX::TextWrapping::Wrap);
  return text;
}

MUXC::Button PortForwardButton(const SessionPalette& palette, std::string_view label,
                               double height, SessionPaint fill, double radius) {
  auto button = MakeGalleryButton(label, height, fill.light, radius);
  StyleSessionButton(button, palette, fill, {kGallerySurface, session_night::raised},
                     {kGalleryBorder, session_night::outline}, kPortInk, kPortInk, kPortInk);
  return button;
}

MUXC::Button PortForwardPrimary(const SessionPalette& palette, std::string_view label) {
  auto button = MakeGalleryPrimaryButton(label, 38);
  StyleSessionButton(button, palette, {kGalleryAccent, session_night::accent},
                     {kGalleryGreen, {255, 0x29, 0x91, 0x6A}},
                     {{255, 0x0A, 0x51, 0x39}, {255, 0x24, 0x81, 0x5E}},
                     kColorWhite, kColorWhite, kColorWhite);
  const auto resources = button.Resources();
  resources.Insert(winrt::box_value(L"ButtonBackgroundDisabled"),
                   palette({kGallerySurface, session_night::raised}));
  resources.Insert(winrt::box_value(L"ButtonForegroundDisabled"), palette(kPortSecondary));
  return button;
}

MUXC::Border PortForwardCard(const SessionPalette& palette, const MUX::UIElement& content) {
  auto card = GalleryCard(content);
  card.Background(palette({kColorWhite, session_night::card}));
  card.BorderBrush(palette({{255, 0xE2, 0xE5, 0xE0}, session_night::border}));
  return card;
}

MUXC::Border PortForwardEndpoint(const SessionPalette& palette, std::string_view value,
                                bool local) {
  MUXC::Border chip;
  chip.Padding(MUX::Thickness{9, 5, 9, 5});
  chip.Background(palette(local ? kPortMint : kPortBackground));
  chip.CornerRadius(UniformRadius(8));
  auto text = MakeText(value, 13, local ? kWeightSemiBold : kWeightNormal,
                       local ? kGalleryGreen : kGalleryInk);
  text.Foreground(palette(local ? kPortGreen : kPortInk));
  text.MaxWidth(156);
  text.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  if (local) text.FontFamily(MUXMedia::FontFamily(L"Consolas"));
  SetTooltipIfNonEmpty(chip, value);
  chip.Child(text);
  return chip;
}

MUXC::Grid BuildPortForwardRule(const MdJsonValue& row, const MdJsonValue& labels,
                               PortForwardActions actions, const SessionPalette& palette) {
  MUXC::Grid body;
  body.Padding(MUX::Thickness{8, 9, 8, 9});
  body.ColumnSpacing(12);
  for (const auto unit : {MUX::GridUnitType::Star, MUX::GridUnitType::Auto,
                         MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition col;
    col.Width({1, unit});
    body.ColumnDefinitions().Append(col);
  }
  for (int i = 0; i < 2; ++i) {
    MUXC::RowDefinition line;
    line.Height({1, MUX::GridUnitType::Auto});
    body.RowDefinitions().Append(line);
  }

  const auto peer = row.GetString("peerName");
  const auto remote_host = row.GetString("remoteHost");
  const auto host = remote_host.find(':') != std::string::npos && remote_host.front() != '['
      ? "[" + remote_host + "]" : remote_host;
  const auto remote_port = std::to_string(row.GetInt("remotePort"));
  const auto remote = peer + (remote_host.empty() || remote_host == "127.0.0.1" ||
                              remote_host == "localhost" ? ":" : " / " + host + ":") +
                      remote_port;
  auto name = row.GetString("name");
  if (name.empty()) name = peer + ":" + remote_port;

  MUXC::Grid identity;
  identity.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::ColumnDefinition icon_column;
  icon_column.Width({54, MUX::GridUnitType::Pixel});
  identity.ColumnDefinitions().Append(icon_column);
  identity.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  MUXC::Border icon;
  icon.Width(44);
  icon.Height(30);
  icon.HorizontalAlignment(MUX::HorizontalAlignment::Left);
  icon.CornerRadius(UniformRadius(6));
  icon.Background(Brush(WUI::Color{255, 0x29, 0x59, 0x81}));
  icon.Child(MakeIcon("arrow.left.arrow.right", 16, kColorWhite));
  identity.Children().Append(icon);
  MUXC::StackPanel name_column;
  auto title = MakeText(name, 14, kWeightSemiBold, kGalleryInk);
  title.Foreground(palette(kPortInk));
  title.TextTrimming(MUX::TextTrimming::CharacterEllipsis);
  SetTooltipIfNonEmpty(title, name);
  name_column.Children().Append(title);
  name_column.Children().Append(PortForwardText(palette, "TCP"));
  MUXC::Grid::SetColumn(name_column, 1);
  identity.Children().Append(name_column);
  body.Children().Append(identity);

  MUXC::StackPanel endpoints;
  endpoints.Orientation(MUXC::Orientation::Horizontal);
  endpoints.Spacing(9);
  endpoints.VerticalAlignment(MUX::VerticalAlignment::Center);
  endpoints.Children().Append(PortForwardEndpoint(palette, remote, false));
  auto arrow = PortForwardText(palette, "→");
  arrow.VerticalAlignment(MUX::VerticalAlignment::Center);
  endpoints.Children().Append(arrow);
  endpoints.Children().Append(PortForwardEndpoint(palette, row.GetString("localAddress"), true));
  MUXC::Grid::SetColumn(endpoints, 1);
  body.Children().Append(endpoints);

  MdJsonValue target;
  PortForwardActions::Text(target, "peerId", row.GetString("peerId"));
  PortForwardActions::Number(target, "localPort", row.GetInt("localPort"));
  MUXC::StackPanel commands;
  commands.Orientation(MUXC::Orientation::Horizontal);
  commands.Spacing(4);
  commands.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  commands.VerticalAlignment(MUX::VerticalAlignment::Center);
  auto copy = PortForwardButton(palette, labels.GetString("copy"), 32, kPortBackground, 16);
  copy.IsEnabled(!actions.busy);
  copy.Click([actions, target](auto const&, auto const&) { actions.Send("copy", target); });
  commands.Children().Append(copy);
  const auto add_icon = [&](std::string id, std::string_view symbol, bool enabled) {
    auto button = PortForwardButton(palette, "", 32, kColorTransparent, 16);
    button.Width(32);
    button.Padding(MUX::Thickness{0, 0, 0, 0});
    auto icon = MakeIcon(symbol, 14, kGalleryMuted);
    icon.Foreground(palette(kPortSecondary));
    button.Content(icon);
    const auto label = labels.GetString(id);
    SetGalleryButtonLabel(button, label);
    SetTooltipIfNonEmpty(button, label);
    button.IsEnabled(enabled && !actions.busy);
    button.Click([actions, target, id = std::move(id)](auto const&, auto const&) {
      actions.Send(id, target);
    });
    commands.Children().Append(button);
  };
  add_icon("openSession", "arrow.up.right", row.GetBool("canOpenSession"));
  add_icon("delete", "trash", true);
  MUXC::Grid::SetColumn(commands, 2);
  body.Children().Append(commands);
  body.SizeChanged([endpoints](auto const&, const MUX::SizeChangedEventArgs& args) {
    const bool compact = args.NewSize().Width < 610;
    MUXC::Grid::SetRow(endpoints, compact ? 1 : 0);
    MUXC::Grid::SetColumn(endpoints, compact ? 0 : 1);
    MUXC::Grid::SetColumnSpan(endpoints, compact ? 3 : 1);
    endpoints.Margin(compact ? MUX::Thickness{0, 8, 0, 0} : MUX::Thickness{});
  });
  return body;
}

MUXC::Border BuildPortForwardForm(const MdJsonValue& page, const MdJsonValue& form,
                                 const MdJsonValue& labels, PortForwardActions actions,
                                 const SessionPalette& palette) {
  auto& draft = g_pages.port_forward_draft;
  const auto draft_id = form.GetInt("id");
  if (draft.id != draft_id) {
    draft = {draft_id, form.GetString("peerId"), form.GetString("localPort"),
             form.GetString("remotePort"), form.GetString("name")};
  }
  MUXC::StackPanel content;
  content.Spacing(13);
  auto title = MakeText(labels.GetString("formTitle"), 19, kWeightBold, kGalleryInk);
  title.Foreground(palette(kPortInk));
  content.Children().Append(title);

  MUXC::ComboBox device;
  device.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  device.FontFamily(UiFont());
  device.Header(winrt::box_value(Utf8ToWide(labels.GetString("device"))));
  device.PlaceholderText(Utf8ToWide(labels.GetString("chooseDevice")));
  device.IsEnabled(!actions.busy);
  std::vector<std::pair<std::string, std::string>> choices;
  int selected = -1;
  bool has_selectable_device = false;
  if (const auto* devices = page.Find("devices"); devices && devices->IsArray()) {
    for (const auto& peer : devices->array_val) {
      const auto id = peer.GetString("id");
      const auto name = peer.GetString("name", id);
      const auto selectable = peer.GetBool("selectable");
      has_selectable_device = has_selectable_device || selectable;
      MUXC::ComboBoxItem item;
      item.Content(winrt::box_value(Utf8ToWide(name == id ? id : name + " (" + id + ")")));
      item.IsEnabled(selectable);
      if (selectable && id == draft.peer) selected = static_cast<int>(choices.size());
      choices.emplace_back(id, name);
      device.Items().Append(item);
    }
  }
  device.SelectedIndex(selected);
  if (selected < 0) draft.peer.clear();
  if (choices.empty()) {
    device.PlaceholderText(Utf8ToWide(labels.GetString("noDevices")));
    device.IsEnabled(false);
  }
  content.Children().Append(device);

  MUXC::Grid ports;
  ports.ColumnSpacing(10);
  ports.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  ports.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  const auto make_field = [&](std::string_view label, std::string_view value,
                              std::string_view placeholder, int max_length) {
    MUXC::TextBox field;
    field.FontFamily(UiFont());
    field.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
    field.Header(winrt::box_value(Utf8ToWide(label)));
    field.PlaceholderText(Utf8ToWide(placeholder));
    field.MinHeight(40);
    field.MaxLength(max_length);
    field.Text(Utf8ToWide(value));
    field.IsEnabled(!actions.busy);
    return field;
  };
  auto remote = make_field(labels.GetString("remotePort"), draft.remote, "8080", 0);
  auto local = make_field(labels.GetString("localPort"), draft.local, "8080", 0);
  ports.Children().Append(remote);
  MUXC::Grid::SetColumn(local, 1);
  ports.Children().Append(local);
  content.Children().Append(ports);
  auto name = make_field(labels.GetString("name"), draft.name, labels.GetString("optional"), 128);
  content.Children().Append(name);

  MUXC::StackPanel protocol;
  protocol.Spacing(6);
  protocol.Children().Append(PortForwardText(palette, labels.GetString("protocol")));
  MUXC::Grid protocols;
  protocols.ColumnSpacing(4);
  protocols.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  protocols.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  protocols.Background(palette(kPortBackground));
  protocols.CornerRadius(UniformRadius(8));
  auto tcp = MakeText("TCP", 13, kWeightSemiBold, kGalleryInk);
  tcp.Foreground(palette(kPortInk));
  tcp.HorizontalAlignment(MUX::HorizontalAlignment::Center);
  tcp.VerticalAlignment(MUX::VerticalAlignment::Center);
  protocols.Children().Append(tcp);
  auto udp = PortForwardButton(palette, labels.GetString("udp"), 34, kColorTransparent, 8);
  udp.HorizontalAlignment(MUX::HorizontalAlignment::Stretch);
  udp.IsEnabled(false);
  MUXC::Grid::SetColumn(udp, 1);
  protocols.Children().Append(udp);
  protocol.Children().Append(protocols);
  content.Children().Append(protocol);

  MUXC::Border preview;
  preview.Padding(MUX::Thickness{12, 10, 12, 10});
  preview.CornerRadius(UniformRadius(10));
  preview.Background(palette(kPortMint));
  auto preview_text = PortForwardText(palette, "", kPortGreen);
  preview.Child(preview_text);
  content.Children().Append(preview);
  const auto update_preview = [text = winrt::make_weak(preview_text), choices] {
    const auto& draft = g_pages.port_forward_draft;
    const auto selected = std::find_if(choices.begin(), choices.end(), [&](const auto& peer) {
      return peer.first == draft.peer;
    });
    const auto display_port = [](const std::string& value) -> std::string {
      int port = 0;
      if (value.empty() || value.size() > 5) return "…";
      for (const auto digit : value) {
        if (digit < '0' || digit > '9') return "…";
        port = port * 10 + (digit - '0');
      }
      return port > 0 && port <= 65535 ? std::to_string(port) : "…";
    };
    if (auto label = text.get()) {
      const auto target = selected == choices.end() ? "…" : selected->second;
      label.Text(Utf8ToWide("127.0.0.1:" + display_port(draft.local) +
                            " → " + target + ":" + display_port(draft.remote)));
    }
  };
  update_preview();
  device.SelectionChanged([actions, choices, update_preview](auto const& sender, auto const&) {
    if (actions.generation != g_pages.generation) return;
    const auto index = sender.template as<MUXC::ComboBox>().SelectedIndex();
    g_pages.port_forward_draft.peer =
        index >= 0 && index < static_cast<int>(choices.size()) ? choices[index].first : "";
    update_preview();
  });
  for (const auto& [field, member] : {
           std::pair{local, &PortForwardDraft::local}, {remote, &PortForwardDraft::remote},
           {name, &PortForwardDraft::name}}) {
    field.TextChanged([actions, member, update_preview](auto const& sender, auto const&) {
      if (actions.generation != g_pages.generation) return;
      const auto value = sender.template as<MUXC::TextBox>().Text();
      g_pages.port_forward_draft.*member = WideToUtf8(std::wstring_view(value));
      update_preview();
    });
  }

  const auto error = page.GetString("error");
  if (!error.empty()) {
    content.Children().Append(PortForwardText(palette, error, kPortError));
  }
  MUXC::StackPanel footer;
  footer.Orientation(MUXC::Orientation::Horizontal);
  footer.Spacing(8);
  footer.HorizontalAlignment(MUX::HorizontalAlignment::Right);
  auto cancel = PortForwardButton(palette, labels.GetString("cancel"), 38, kPortBackground, 19);
  cancel.IsEnabled(!actions.busy);
  cancel.Click([actions](auto const&, auto const&) { actions.Send("cancel"); });
  footer.Children().Append(cancel);
  auto create = PortForwardPrimary(palette, labels.GetString("create"));
  create.IsEnabled(!actions.busy && has_selectable_device);
  create.Click([actions](auto const&, auto const&) {
    const auto& draft = g_pages.port_forward_draft;
    MdJsonValue value;
    PortForwardActions::Text(value, "peerId", draft.peer);
    PortForwardActions::Text(value, "localPort", draft.local);
    PortForwardActions::Text(value, "remotePort", draft.remote);
    PortForwardActions::Text(value, "name", draft.name);
    PortForwardActions::Text(value, "protocol", "tcp");
    actions.Send("create", std::move(value));
  });
  footer.Children().Append(create);
  content.Children().Append(footer);
  auto card = PortForwardCard(palette, content);
  card.Padding(MUX::Thickness{22, 20, 22, 20});
  return card;
}

MUX::UIElement BuildPortForwardPage(const MdJsonValue& page) {
  const auto* labels = page.Find("labels");
  if (!labels) return nullptr;
  const auto* form = page.Find("form");
  const bool creating = form && form->IsObject();
  const PortForwardActions actions{page.GetInt("revision"), page.GetBool("busy")};
  MUXC::Grid layout;
  SessionPalette palette;
  palette.Bind(layout);
  g_pages.root.Background(palette(
      {g_pages.gallery_rendered ? kGalleryBackground : kColorContentBg, session_night::page}));
  layout.Padding(MUX::Thickness{40, 12, 40, 24});
  layout.ColumnDefinitions().Append(MUXC::ColumnDefinition());
  if (creating) {
    layout.ColumnSpacing(20);
    layout.RowSpacing(16);
    MUXC::ColumnDefinition side;
    side.Width({1, MUX::GridUnitType::Auto});
    layout.ColumnDefinitions().Append(side);
    for (int i = 0; i < 2; ++i) {
      MUXC::RowDefinition row;
      row.Height({1, MUX::GridUnitType::Auto});
      layout.RowDefinitions().Append(row);
    }
  }
  MUXC::StackPanel list;
  list.Spacing(14);
  MUXC::Grid header;
  header.ColumnSpacing(12);
  for (const auto unit : {MUX::GridUnitType::Auto, MUX::GridUnitType::Star,
                         MUX::GridUnitType::Auto}) {
    MUXC::ColumnDefinition col;
    col.Width({1, unit});
    header.ColumnDefinitions().Append(col);
  }
  auto title = MakeText(labels->GetString("title"), 24, kWeightBold, kGalleryInk);
  title.Foreground(palette(kPortInk));
  title.VerticalAlignment(MUX::VerticalAlignment::Center);
  header.Children().Append(title);
  auto detail = PortForwardText(palette, labels->GetString("description"));
  detail.VerticalAlignment(MUX::VerticalAlignment::Center);
  MUXC::Grid::SetColumn(detail, 1);
  header.Children().Append(detail);
  MUXC::StackPanel buttons;
  buttons.Orientation(MUXC::Orientation::Horizontal);
  buttons.Spacing(6);
  auto refresh = PortForwardButton(palette, "", 34, kColorTransparent, 17);
  refresh.Width(34);
  refresh.Padding(MUX::Thickness{});
  auto refresh_icon = MakeIcon("arrow.clockwise", 15, kGalleryMuted);
  refresh_icon.Foreground(palette(kPortSecondary));
  refresh.Content(refresh_icon);
  const auto refresh_label = labels->GetString("refresh");
  SetGalleryButtonLabel(refresh, refresh_label);
  SetTooltipIfNonEmpty(refresh, refresh_label);
  refresh.IsEnabled(!actions.busy);
  refresh.Click([actions](auto const&, auto const&) { actions.Send("refresh"); });
  buttons.Children().Append(refresh);
  auto add = PortForwardPrimary(palette, "+ " + labels->GetString("new"));
  add.IsEnabled(!actions.busy && !creating);
  add.Click([actions](auto const&, auto const&) { actions.Send("new"); });
  buttons.Children().Append(add);
  MUXC::Grid::SetColumn(buttons, 2);
  header.Children().Append(buttons);
  list.Children().Append(header);

  MUXC::StackPanel rows;
  const auto* rules = page.Find("rules");
  if (!rules || !rules->IsArray() || rules->array_val.empty()) {
    auto empty = PortForwardText(palette, labels->GetString("empty"));
    empty.Margin(MUX::Thickness{8, 16, 8, 16});
    rows.Children().Append(empty);
  } else {
    for (const auto& rule : rules->array_val) {
      if (rows.Children().Size()) {
        auto divider = MakeDivider(0, 0, kGalleryBackground);
        divider.Background(palette({kGalleryBackground, session_night::divider}));
        rows.Children().Append(divider);
      }
      rows.Children().Append(BuildPortForwardRule(rule, *labels, actions, palette));
    }
  }
  list.Children().Append(PortForwardCard(palette, rows));
  const auto notice = page.GetString("notice");
  const auto error = page.GetString("error");
  if (!notice.empty()) list.Children().Append(PortForwardText(palette, notice, kPortGreen));
  if (!creating && !error.empty()) {
    list.Children().Append(PortForwardText(palette, error, kPortError));
  }
  if (rules && !rules->array_val.empty()) {
    list.Children().Append(PortForwardText(palette, labels->GetString("hint")));
  }
  layout.Children().Append(list);
  if (creating) {
    auto panel = BuildPortForwardForm(page, *form, *labels, actions, palette);
    panel.Width(360);
    MUXC::Grid::SetColumn(panel, 1);
    layout.Children().Append(panel);
    layout.SizeChanged([panel](auto const&, const MUX::SizeChangedEventArgs& args) {
      const bool side_by_side = args.NewSize().Width >= 930;
      panel.Width(side_by_side ? 360 : (std::max)(0.0, args.NewSize().Width - 80.0));
      MUXC::Grid::SetColumn(panel, side_by_side ? 1 : 0);
      MUXC::Grid::SetRow(panel, side_by_side ? 0 : 1);
    });
  } else {
    g_pages.port_forward_draft = {};
  }
  return layout;
}
