#pragma once

#include <functional>
#include <optional>

#include "md_json.h"

namespace md_winui_internal {

enum class NativeCoreSurface { Assist, Devices, AllDevices, Favorites, AssistPage, Incoming, Account, TopBar };

using NativeCoreRender = std::function<void(const MdJsonValue&)>;

bool HasNativeCore();
void UpdateNativeCore(const MdJsonValue& state, const NativeCoreRender& render);
void DeactivateNativeCore();
void DetachNativeCore();
void SendNativeCoreAction(NativeCoreSurface surface, int64_t revision,
                          std::string_view id,
                          std::optional<std::string_view> value = {},
                          bool double_click = false) noexcept;
void SendNativeCoreFavoriteMenu(int64_t revision, std::string_view peer,
                                int64_t choice) noexcept;
void SendNativeCoreAssistAction(int64_t revision, std::string_view id,
                                MdJsonValue value,
                                std::function<void()> apply = {}) noexcept;
void SendNativeCoreIncomingAction(int64_t revision, bool rust, std::string_view id,
                                  const int64_t* value = nullptr) noexcept;
void SendBootstrapIncomingAction(int64_t revision, std::string_view id,
                                 const int64_t* value = nullptr);
void UpdateNativeCoreIncomingTimers(const MdJsonValue& args);
void DispatchTopBarAction(int64_t revision, std::string_view id,
                          const int64_t* choice = nullptr);

void RenderNativeCoreSidebar(const MdJsonValue& state);
void RenderNativeCoreContent(const MdJsonValue& state);
void InvalidateNativeCoreContent();
void InvalidateNativeCorePage();
void EmitNativeCoreShellFailed();

}  // namespace md_winui_internal
