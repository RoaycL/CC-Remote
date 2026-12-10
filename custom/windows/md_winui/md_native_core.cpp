#include "pch.h"

#include <objbase.h>

#include <array>
#include <condition_variable>
#include <cstring>
#include <mutex>
#include <thread>

#include "../../native_core/ffi.h"
#include "md_native_core.h"
#include "md_winui_internal.h"

namespace md_winui_internal {
namespace {

constexpr size_t kJsonLimit = 16 * 1024;
constexpr size_t kPageInputLimit = 256 * 1024;
constexpr size_t kPageReplyLimit = 1024 * 1024;
constexpr size_t kAssist = static_cast<size_t>(NativeCoreSurface::Assist);
constexpr size_t kDevices = static_cast<size_t>(NativeCoreSurface::Devices);
constexpr size_t kAllDevices = static_cast<size_t>(NativeCoreSurface::AllDevices);
constexpr size_t kAssistPage = static_cast<size_t>(NativeCoreSurface::AssistPage);
constexpr size_t kIncoming = static_cast<size_t>(NativeCoreSurface::Incoming);
constexpr size_t kTopBar = static_cast<size_t>(NativeCoreSurface::TopBar);

struct SurfaceSpec {
  const char* key;
  const char* kind;
  const char* context_op;
  const char* action_op;
  const char* event;
  bool page;
};

constexpr std::array<SurfaceSpec, 8> kSurfaces{{
    {"nativeCore", "assist", "context", "activate", "nativeCoreNavigate", false},
    {"nativeCoreDevices", "devices", "devices_context", "devices_activate",
     "nativeCoreDevicesNavigate", false},
    {"nativeCoreAllDevices", "allDevices", "all_devices_context",
     "all_devices_activate", "nativeCoreAllDevicesAction", true},
    {"nativeCoreFavorites", "favorites", "favorites_context",
     "favorites_activate", "nativeCoreFavoritesAction", true},
    {"nativeCoreAssistPage", "assist", "assist_page_context",
     "assist_page_activate", "nativeCoreAssistPageAction", true},
    {"nativeCoreIncoming", "incoming", "incoming_context", "incoming_activate",
     "nativeCoreIncomingAction", false},
    {"nativeCoreAccount", "account", "account_context", nullptr, nullptr, false},
    {"nativeCoreTopBar", "top bar", "top_bar_context", "top_bar_activate",
     "nativeCoreTopBarAction", false},
}};
constexpr size_t kAccount = static_cast<size_t>(NativeCoreSurface::Account);

bool CopyPeerId(HWND owner, const MdJsonValue& copy) {
  const auto text = Utf8ToWide(copy.GetString("text"));
  const auto copied = copy.GetString("copied");
  const auto failed = copy.GetString("failed");
  if (text.empty() || copied.empty() || failed.empty()) return false;

  const auto bytes = (text.size() + 1) * sizeof(wchar_t);
  auto data = GlobalAlloc(GMEM_MOVEABLE, bytes);
  if (!data) return false;
  auto buffer = GlobalLock(data);
  if (!buffer) {
    GlobalFree(data);
    return false;
  }
  std::memcpy(buffer, text.c_str(), bytes);
  GlobalUnlock(data);
  if (!OpenClipboard(owner)) {
    GlobalFree(data);
    return false;
  }
  const bool cleared = EmptyClipboard();
  const bool written = cleared && SetClipboardData(CF_UNICODETEXT, data);
  CloseClipboard();
  if (!written) GlobalFree(data);
  if (!cleared) return false;

  MdJsonValue toast;
  toast.type = MdJsonValue::Type::kObject;
  auto& message = toast.object_val["text"];
  message.type = MdJsonValue::Type::kString;
  message.string_val = written ? copied : failed;
  ShowNativeToast(owner, toast);
  return true;
}

void LogCore(const char* message) noexcept {
  try {
    LogDebug(message);
  } catch (...) {
    // LogDebug writes to the debugger before appending to the log file.
  }
}

void LogFallback(size_t index, const char* reason) noexcept {
  char message[160];
  std::snprintf(message, sizeof(message),
                "WinUI native core falling back to Dart for %s: %s",
                index == kAssistPage ? "assist page" : kSurfaces[index].kind,
                reason);
  LogCore(message);
}

MdJsonValue JsonObject() {
  MdJsonValue value;
  value.type = MdJsonValue::Type::kObject;
  return value;
}

MdJsonValue JsonInt(int64_t number) {
  MdJsonValue value;
  value.type = MdJsonValue::Type::kInt;
  value.int_val = number;
  return value;
}

MdJsonValue JsonString(std::string_view str) {
  MdJsonValue value;
  value.type = MdJsonValue::Type::kString;
  value.string_val = str;
  return value;
}

int64_t Revision(const MdJsonValue& value) {
  const auto* revision = value.Find("revision");
  return revision && revision->IsInt() ? revision->int_val : 0;
}

struct Request {
  int64_t revision;
  const char* op;
  const char* expected_op;
  MdJsonValue payload;
  bool large_context = false;
};

using ReceiveReply = std::function<void(MdJsonValue)>;

class Connection {
 public:
  explicit Connection(MUD::DispatcherQueue queue)
      : queue_(std::move(queue)), worker_([this] { Run(); }) {}

  ~Connection() {
    {
      std::lock_guard lock(mutex_);
      closing_ = true;
      jobs_.clear();
    }
    ready_.notify_one();
    worker_.join();
  }

  bool Send(Request request, ReceiveReply receive) {
    std::lock_guard lock(mutex_);
    if (delivery_failed_.load()) return false;
    jobs_.push_back({std::move(request), std::move(receive)});
    ready_.notify_one();
    return true;
  }

  bool DeliveryFailed() const { return delivery_failed_.load(); }

 private:
  struct Job {
    Request request{};
    ReceiveReply receive;
  };

  struct ReplySlot {
    uint64_t handle = 0;
    size_t limit = kJsonLimit;
    bool invalid = false;
    std::string bytes;
  };

  // The v1 callback runs synchronously on worker_, with bytes borrowed
  // from Rust. Keep the callback context alive until stop accepts it.
  static void CollectReply(uint64_t handle, const uint8_t* json, size_t len,
                           void* ctx) noexcept {
    auto& reply = *static_cast<ReplySlot*>(ctx);
    if (reply.invalid || !reply.bytes.empty() || handle != reply.handle ||
        !json || !len || len > reply.limit) {
      reply.invalid = true;
      return;
    }
    try {
      reply.bytes.assign(reinterpret_cast<const char*>(json), len);
    } catch (...) {
      reply.invalid = true;
    }
  }

  void Start() {
    // The Flutter runner keeps this module loaded through shell shutdown.
    const HMODULE module = GetModuleHandleW(L"librustdesk.dll");
    if (!module) {
      LogCore("WinUI native core unavailable: Rust library not loaded");
      return;
    }
    const auto version = reinterpret_cast<decltype(&md_native_core_abi_version)>(
        GetProcAddress(module, "md_native_core_abi_version"));
    const auto start = reinterpret_cast<decltype(&md_native_core_start)>(
        GetProcAddress(module, "md_native_core_start"));
    event_ = reinterpret_cast<decltype(&md_native_core_event)>(
        GetProcAddress(module, "md_native_core_event"));
    stop_ = reinterpret_cast<decltype(&md_native_core_stop)>(
        GetProcAddress(module, "md_native_core_stop"));
    if (!version || !start || !event_ || !stop_) {
      LogCore("WinUI native core unavailable: missing ABI symbols");
      return;
    }
    const auto abi = version();
    char message[96];
    if (abi != 1) {
      std::snprintf(message, sizeof(message),
                    "WinUI native core unavailable: unsupported ABI %u", abi);
      LogCore(message);
      return;
    }
    uint64_t handle = 0;
    const auto status = start(CollectReply, reply_.get(), &handle);
    if (status == 0 && handle != 0) {
      reply_->handle = handle;
      std::snprintf(message, sizeof(message),
                    "WinUI native core started (ABI %u)", abi);
    } else {
      std::snprintf(message, sizeof(message),
                    "WinUI native core start failed (status %d)", status);
    }
    LogCore(message);
  }

  MdJsonValue Call(const Request& request) {
    if (!reply_->handle) return {};
    std::string input = "{\"op\":\"";
    input += request.op;
    input += "\",\"revision\":";
    input += std::to_string(request.revision);
    input += ",\"payload\":";
    MdJsonStringifyInto(request.payload, &input);
    input.push_back('}');
    if (input.size() > (request.large_context ? kPageInputLimit : kJsonLimit)) {
      return {};
    }
    reply_->limit = request.large_context ? kPageReplyLimit : kJsonLimit;
    reply_->invalid = false;
    reply_->bytes.clear();
    const int32_t status = event_(reply_->handle,
                                  reinterpret_cast<const uint8_t*>(input.data()),
                                  input.size());
    MdJsonValue message;
    if (status != 0 || reply_->invalid ||
        !MdJsonParse(reply_->bytes, &message) ||
        message.GetString("op") != request.expected_op ||
        Revision(message) != request.revision) {
      return {};
    }
    auto payload = message.object_val.find("payload");
    if (payload == message.object_val.end() || !payload->second.IsObject()) {
      return {};
    }
    return std::move(payload->second);
  }

  void Run() noexcept {
    const HRESULT apartment = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    try {
      if (SUCCEEDED(apartment)) Start();
      RunJobs();
    } catch (...) {
      delivery_failed_.store(true);
      LogCore("WinUI native core worker failed.");
    }
    if (reply_->handle) {
      const int32_t status = stop_(reply_->handle);
      if (status != 0 && status != 3) {
        LogCore("WinUI native core could not stop the Rust handle.");
        (void)reply_.release();
      } else {
        LogCore("WinUI native core stopped");
      }
    }
    if (SUCCEEDED(apartment)) CoUninitialize();
  }

  void RunJobs() {
    for (;;) {
      Job job;
      {
        std::unique_lock lock(mutex_);
        ready_.wait(lock, [this] { return closing_ || !jobs_.empty(); });
        if (closing_) break;
        job = std::move(jobs_.front());
        jobs_.pop_front();
      }
      MdJsonValue reply;
      try {
        reply = Call(job.request);
      } catch (...) {
        // An empty reply takes the affected surface back to Dart.
      }
      try {
        if (queue_.TryEnqueue([receive = std::move(job.receive),
                               reply = std::move(reply)]() mutable {
              receive(std::move(reply));
            })) {
          continue;
        }
      } catch (...) {
        // Treat dispatcher failure the same as a queue that has shut down.
      }
      delivery_failed_.store(true);
      LogCore("WinUI native core could not deliver a reply.");
      break;
    }
  }

  MUD::DispatcherQueue queue_;
  std::mutex mutex_;
  std::condition_variable ready_;
  std::deque<Job> jobs_;
  bool closing_ = false;
  std::atomic<bool> delivery_failed_{false};
  std::unique_ptr<ReplySlot> reply_ = std::make_unique<ReplySlot>();
  decltype(&md_native_core_event) event_ = nullptr;
  decltype(&md_native_core_stop) stop_ = nullptr;
  std::thread worker_;
};

struct SurfaceState {
  bool failed = false;
  bool adopted = false;
  int64_t revision = 0;
  int64_t displayed = 0;
  MdJsonValue snapshot;

  void Clear() {
    revision = 0;
    displayed = 0;
    snapshot.Clear();
  }
};

MdJsonValue* FindSection(MdJsonValue& state, std::string_view id) {
  auto sections = state.object_val.find("sections");
  if (sections == state.object_val.end() || !sections->second.IsArray()) {
    return nullptr;
  }
  MdJsonValue* match = nullptr;
  for (auto& section : sections->second.array_val) {
    if (section.GetString("id") != id) continue;
    if (match) return nullptr;
    match = &section;
  }
  return match;
}

void MarkSection(MdJsonValue& section, bool toggle, int64_t revision) {
  if (toggle) section.object_val["nativeCoreRevision"] = JsonInt(revision);
  auto& items = section.object_val.at("items").array_val;
  for (auto& item : items) {
    item.object_val["nativeCoreRevision"] = JsonInt(revision);
  }
}

bool MergeAccount(MdJsonValue& state, const MdJsonValue& snapshot) {
  auto tools = state.object_val.find("tools");
  const auto* tool = snapshot.Find("tool");
  const auto* header = snapshot.Find("header");
  const auto* avatar = snapshot.Find("avatar");
  if (tools == state.object_val.end() || !tools->second.IsArray() ||
      !tool || !header || !avatar || (!avatar->IsNull() && !avatar->IsString())) {
    return false;
  }
  MdJsonValue* target = nullptr;
  for (auto& item : tools->second.array_val) {
    auto id = item.GetString("id");
    if (id != "account" && id != "login") continue;
    if (target) return false;
    target = &item;
  }
  if (target ? !(*target == *tool) : !tool->IsNull()) return false;

  auto page = state.object_val.find("page");
  if (page != state.object_val.end() &&
      page->second.GetString("kind") == "account") {
    auto& fields = page->second;
    const auto* dart_avatar = fields.Find("avatar");
    if (dart_avatar ? !(*dart_avatar == *avatar) : !avatar->IsNull()) {
      return false;
    }
    for (const char* key : {"name", "handle", "initial"}) {
      const auto* value = header->Find(key);
      const auto* dart_value = fields.Find(key);
      if (!value || !value->IsString() || !dart_value || !(*value == *dart_value)) {
        return false;
      }
    }
    for (const char* key : {"name", "handle", "initial"}) {
      fields.object_val[key] = *header->Find(key);
    }
    if (avatar->IsString()) fields.object_val["avatar"] = *avatar;
  } else if (!header->IsNull()) {
    return false;
  }
  if (target) *target = *tool;
  return true;
}

void BindIncomingTimers(MdJsonValue& full, const MdJsonValue& timers) {
  if (const auto* title = timers.Find("title")) full.object_val["title"] = *title;
  const auto* durations = timers.Find("durations");
  auto sessions = full.object_val.find("sessions");
  if (!durations || sessions == full.object_val.end()) return;
  for (auto& row : sessions->second.array_val) {
    const auto* duration = durations->Find(std::to_string(row.GetInt("id", -1)));
    if (duration) row.object_val["duration"] = *duration;
  }
}

MdJsonValue IncomingDisplayTimers(const MdJsonValue& full) {
  auto timers = JsonObject();
  if (const auto* title = full.Find("title")) timers.object_val["title"] = *title;
  auto durations = JsonObject();
  if (const auto* sessions = full.Find("sessions")) {
    for (const auto& row : sessions->array_val) {
      if (const auto* duration = row.Find("duration")) {
        durations.object_val[std::to_string(row.GetInt("id", -1))] = *duration;
      }
    }
  }
  timers.object_val["durations"] = std::move(durations);
  return timers;
}

bool MergeIncoming(MdJsonValue& state, const MdJsonValue& snapshot, int64_t revision) {
  auto fields = snapshot;
  for (const char* key : {"banner", "full"}) {
    auto& projected = fields.object_val.at(key);
    const auto* dart = state.Find(key);
    if (!dart && projected.IsNull()) continue;
    if (!dart || !dart->IsObject() || !projected.IsObject()) return false;
    auto expected = *dart;
    expected.object_val.erase("nativeCoreInputRevision");
    if (std::string_view(key) == "full") {
      BindIncomingTimers(projected, IncomingDisplayTimers(*dart));
    }
    if (!(projected == expected)) return false;
    projected.object_val["nativeCoreInputRevision"] = JsonInt(revision);
    projected.object_val["nativeCoreRevision"] = JsonInt(revision);
  }
  for (auto& [key, field] : fields.object_val) {
    if (!field.IsNull()) state.object_val[key] = std::move(field);
  }
  return true;
}

bool MergeTopBar(MdJsonValue& state, const MdJsonValue& snapshot, int64_t revision) {
  const auto* bar = snapshot.Find("bar");
  const auto* tools = snapshot.Find("tools");
  const auto* dart_bar = state.Find("bar");
  const auto* dart_tools = state.Find("tools");
  const auto* title = snapshot.Find("windowTitle");
  if (!bar || !bar->IsObject() || !tools || !tools->IsArray() ||
      !title || !title->IsNull() || !dart_bar || !dart_tools ||
      !(*dart_bar == *bar) || !(*dart_tools == *tools)) return false;

  state.object_val["bar"] = *bar;
  state.object_val["bar"].object_val["nativeCoreRevision"] = JsonInt(revision);
  state.object_val["tools"] = *tools;
  for (auto& tool : state.object_val["tools"].array_val) {
    tool.object_val["nativeCoreRevision"] = JsonInt(revision);
  }
  return true;
}

class NativeCore {
 public:
  void Update(const MdJsonValue& report, const NativeCoreRender& render) {
    MdJsonValue cover;
    if (report.Find("full") && !report.Find("tools") && surfaces_[kTopBar].displayed) {
      if (const auto* tools = raw_.Find("tools")) {
        // The Windows incoming cover leaves the toolbar interactive.
        cover = report;
        cover.object_val["tools"] = *tools;
      }
    }
    const auto& state = cover.IsObject() ? cover : report;
    const bool unblocked = !state.GetBool("blocked");
    const bool normal = unblocked && state.Find("nativeCore") && !state.Find("full");
    const bool incoming = unblocked && state.Find(kSurfaces[kIncoming].key);
    // The incoming overlay covers just the page on Windows. Restore the
    // last Dart sidebar so it can still navigate while that overlay is up.
    const bool restore_sidebar = state.Find("full") &&
        !state.Find("sections") &&
        (surfaces_[kAssist].displayed || surfaces_[kDevices].displayed);
    if (!normal && !incoming) {
      ClearContexts();
      if (restore_sidebar) RenderNativeCoreSidebar(raw_);
      raw_.Clear();
      render(state);
      return;
    }
    if (surfaces_[kAssist].failed) {
      RenderDartFallback(state, render);
      return;
    }

    if (restore_sidebar) RenderNativeCoreSidebar(raw_);
    raw_ = state;
    try {
      if (!connection_) {
        if (auto queue = GetDispatcherQueue()) {
          connection_ = std::make_shared<Connection>(std::move(queue));
        }
      }
      if (!connection_ || connection_->DeliveryFailed()) {
        Fail(kAssist, "reply dispatcher unavailable");
      }
      for (size_t i = 0; i < kSurfaces.size() && connection_; ++i) {
        if (normal || i == kIncoming) {
          ReceiveContext(i);
        } else {
          surfaces_[i].Clear();
        }
      }
    } catch (...) {
      Fail(kAssist, "native core could not accept the Dart context");
    }
    ApplyLatest(render);
  }

  void Deactivate() {
    connection_.reset();
    ClearContexts();
    raw_.Clear();
  }

  void IncomingTimers(int64_t revision, const MdJsonValue& clock, MdJsonValue dart) {
    auto full = raw_.object_val.find("full");
    if (full != raw_.object_val.end() &&
        full->second.GetInt("nativeCoreInputRevision") == revision) {
      BindIncomingTimers(full->second, dart);
    }
    if (!connection_ || !DisplaysIncoming(revision)) {
      UpdateIncomingTimers(dart, revision);
      return;
    }
    if (!Send({revision, "incoming_timers", "timers", clock, true},
              [this, revision, dart](MdJsonValue reply) {
                const auto* full = raw_.Find("full");
                if (!DisplaysIncoming(revision) || !full ||
                    !(IncomingDisplayTimers(*full) == dart)) return;
                if (!(reply == dart)) {
                  Fail(kIncoming, "Rust timers differ from Dart");
                  Refresh();
                  UpdateIncomingTimers(dart, revision);
                } else {
                  UpdateIncomingTimers(reply, revision);
                }
              })) {
      Fail(kAssist, "reply dispatcher unavailable");
      Refresh();
      UpdateIncomingTimers(dart, revision);
    }
  }

  bool CanUseDartIncoming(int64_t revision) const {
    const auto* args = raw_.Find(kSurfaces[kIncoming].key);
    const auto& incoming = surfaces_[kIncoming];
    return !incoming.displayed &&
        (args ? Revision(*args) : incoming.revision) == revision;
  }

  void Activate(size_t index, int64_t revision, std::string_view id,
                MdJsonValue value, bool double_click,
                std::function<void()> apply = {}) {
    if (!connection_) return;
    if (connection_->DeliveryFailed()) {
      Fail(kAssist, "reply dispatcher unavailable");
      Refresh();
      return;
    }
    const std::string peer = double_click && value.IsString()
                                 ? value.string_val : std::string{};
    if (!CanActivate(index, revision, peer)) return;
    const auto& spec = kSurfaces[index];
    const bool toggle = index == kDevices && id == "devices";
    const bool presentation = index == kIncoming || index == kTopBar;
    MdJsonValue action = JsonObject();
    action.object_val["id"] = JsonString(id);
    if (!value.IsNull()) action.object_val["value"] = std::move(value);
    try {
      const bool sent = Send(
          {revision, spec.action_op,
           presentation ? "presentation_action"
                              : (spec.page ? "page_action" : (toggle ? "toggle" : "navigate")),
           action},
          [this, index, revision, action, peer, double_click, toggle, presentation,
           apply = std::move(apply)](MdJsonValue reply) {
            if (!CanActivate(index, revision, peer)) return;
            if ((index == kAssistPage || presentation) && reply.object_val.size() == 1 &&
                reply.GetBool("rejected")) return;
            auto copy = index == kTopBar ? reply.object_val.extract("copyPeerId")
                                          : decltype(reply.object_val)::node_type{};
            const auto id = action.GetString("id");
            auto readback = index == kAllDevices && (id == "tip" || id == "group")
                && reply.GetBool("preferenceReadback")
                ? reply.object_val.extract("preferenceReadback")
                : decltype(reply.object_val)::node_type{};
            if (!(reply == action)) {
              Fail(index, "Rust action reply missing or invalid");
              Refresh();
              return;
            }
            if (copy && reply.GetString("id") == "peerMenu") {
              const auto owner = GetHostHwnd();
              if (!IsWindowVisible(owner) || raw_.Find("full")) return;
              if (CopyPeerId(owner, copy.mapped())) return;
            }
            if (apply) {
              apply();
              return;
            }
            const auto& spec = kSurfaces[index];
            if (spec.page || presentation) {
              if (readback) reply.object_val.insert(std::move(readback));
              if (presentation) reply.object_val.erase("id");
              reply.object_val["revision"] = JsonInt(revision);
              if (double_click) {
                auto& follow = reply.object_val["follow"];
                follow.type = MdJsonValue::Type::kBool;
                follow.bool_val = true;
              }
              EmitShellEventRawValue(spec.event, id, MdJsonStringify(reply));
            } else {
              EmitShellEvent(toggle ? "nativeCoreDevicesToggle" : spec.event,
                             &id, &revision);
            }
          });
      if (!sent) {
        Fail(kAssist, "reply dispatcher unavailable");
        Refresh();
      }
    } catch (...) {
      Fail(kAssist, "native core could not send an action");
      Refresh();
    }
  }

 private:
  bool DisplaysIncoming(int64_t revision) const {
    const auto& surface = surfaces_[kIncoming];
    return surface.revision == revision && surface.displayed == revision;
  }

  void ClearContexts() {
    for (auto& surface : surfaces_) surface.Clear();
  }

  void Fail(size_t index, const char* reason) noexcept {
    if (!surfaces_[index].failed) {
      LogFallback(index, reason);
      if (index == kAssist) {
        try {
          const auto* page = raw_.Find("page");
          const auto kind = page ? page->GetString("kind") : std::string{};
          for (size_t i = kAssist + 1; i < surfaces_.size(); ++i) {
            const auto& spec = kSurfaces[i];
            if (!surfaces_[i].failed && raw_.Find(spec.key) &&
                (!spec.page || kind == spec.kind)) {
              LogFallback(i, reason);
            }
          }
        } catch (...) {
          // A failed diagnostic must still allow the shell to fall back.
        }
      }
    }
    surfaces_[index].failed = true;
    surfaces_[index].Clear();
    if (index == kAssist) {
      connection_.reset();
      ClearContexts();
    }
  }

  bool Send(Request request, ReceiveReply receive) {
    const std::weak_ptr<Connection> active = connection_;
    return connection_->Send(
        std::move(request),
        [this, active, receive = std::move(receive)](MdJsonValue reply) {
          if (active.expired() || !IsWindow(GetHostHwnd())) return;
          try {
            receive(std::move(reply));
          } catch (...) {
            Fail(kAssist, "native core could not process a reply");
            Refresh();
          }
        });
  }

  void ReceiveContext(size_t index) {
    auto& surface = surfaces_[index];
    const auto& spec = kSurfaces[index];
    const auto* args = raw_.Find(spec.key);
    if (!args || surface.failed) {
      if (surface.revision && surface.displayed) {
        const auto* page = spec.page ? raw_.Find("page") : nullptr;
        if (!spec.page || (page && page->GetString("kind") == spec.kind)) {
          LogFallback(index, "native core context unavailable");
        }
      }
      surface.Clear();
      return;
    }
    const int64_t revision = Revision(*args);
    const auto* payload = index == kAssist ? args : args->Find("payload");
    const auto* page = spec.page ? raw_.Find("page") : nullptr;
    const auto kind = page ? page->GetString("kind") : std::string{};
    if (kind == "device" && !payload && revision > 0) {
      // Dart omits the payload on the detail opened by this page's row.
      if (surface.revision != revision) surface.Clear();
      return;
    }
    if (revision <= 0 || !payload || !payload->IsObject() ||
        (spec.page && kind != spec.kind) ||
        (surface.revision && revision < surface.revision)) {
      Fail(index, "invalid or stale Dart context");
      return;
    }
    if (surface.revision == revision) return;
    surface.revision = revision;
    surface.snapshot.Clear();
    const bool large_context = (spec.page && index != kAssistPage) || index == kIncoming ||
                               (index == kDevices && payload->GetBool("signedIn"));
    Request request{revision, spec.context_op, "snapshot", *payload,
                    large_context};
    if (index == kAssist) request.payload.object_val.erase("revision");
    const bool sent = Send(
        std::move(request), [this, index, revision](MdJsonValue snapshot) {
          auto& surface = surfaces_[index];
          const auto& spec = kSurfaces[index];
          if (surface.revision != revision) return;
          if (spec.page) {
            const auto* page = raw_.Find("page");
            if (!page || page->GetString("kind") != spec.kind) return;
          }
          const auto* device = index == kAssistPage ? snapshot.Find("device") : nullptr;
          const bool valid = index == kTopBar
              ? snapshot.object_val.size() == 3 && snapshot.Find("bar") &&
                    snapshot.Find("tools") && snapshot.Find("windowTitle")
              : index == kIncoming
              ? snapshot.object_val.size() == 2 && snapshot.Find("banner") && snapshot.Find("full")
              : snapshot.GetString(spec.page ? "kind" : "id") == spec.kind &&
                    (index != kAssistPage ||
                     (device && device->IsObject() && !device->Find("code")));
          if (valid) {
            surface.snapshot = std::move(snapshot);
          } else if (index == kAccount || index == kTopBar) {
            return;
          } else {
            Fail(index, "Rust snapshot missing or invalid");
          }
          Refresh();
        });
    if (!sent) Fail(kAssist, "reply dispatcher unavailable");
  }

  bool CanActivate(size_t index, int64_t revision, std::string_view peer) const {
    const auto& surface = surfaces_[index];
    if (surface.revision != revision || !surface.snapshot.IsObject() ||
        IsShellBlocked() || !IsWindow(GetHostHwnd())) {
      return false;
    }
    const auto& spec = kSurfaces[index];
    if (!spec.page) return surface.displayed == revision;
    const auto* page = raw_.Find("page");
    if (!page) return false;
    const auto kind = page->GetString("kind");
    if (kind == spec.kind) return surface.displayed == revision;
    if (index == kAssistPage) return false;
    return kind == "device" && !peer.empty() && page->GetString("id") == peer;
  }

  void ApplyLatest(const NativeCoreRender& render) {
    if (surfaces_[kAssist].failed) {
      RenderDartFallback(render);
      return;
    }
    MdJsonValue merged;
    std::array<int64_t, kSurfaces.size()> displayed{};
    for (size_t i = 0; i < kSurfaces.size(); ++i) {
      auto& surface = surfaces_[i];
      const auto& spec = kSurfaces[i];
      if (!surface.snapshot.IsObject()) continue;
      if (merged.IsNull()) merged = raw_;
      if (i == kAccount) {
        if (MergeAccount(merged, surface.snapshot)) {
          displayed[i] = surface.revision;
        } else {
          surface.snapshot.Clear();
        }
        continue;
      }
      if (i == kIncoming) {
        if (MergeIncoming(merged, surface.snapshot, surface.revision)) {
          displayed[i] = surface.revision;
        } else {
          Fail(i, "Rust snapshot differs from Dart");
        }
        continue;
      }
      if (i == kTopBar) {
        if (MergeTopBar(merged, surface.snapshot, surface.revision)) {
          displayed[i] = surface.revision;
        }
        continue;
      }
      MdJsonValue* target;
      if (spec.page) {
        auto page = merged.object_val.find("page");
        if (page == merged.object_val.end() ||
            page->second.GetString("kind") != spec.kind) continue;
        target = &page->second;
      } else {
        target = FindSection(merged, spec.kind);
      }
      const auto* projected = &surface.snapshot;
      MdJsonValue assist_page;
      if (i == kAssistPage && target) {
        const auto* device = target->Find("device");
        const auto* code = device ? device->Find("code") : nullptr;
        const auto* revision = target->Find("nativeCoreAssistRevision");
        if (code && code->IsString() && revision && revision->IsInt() &&
            revision->int_val == surface.revision) {
          assist_page = surface.snapshot;
          auto& display = assist_page.object_val.at("device");
          display.object_val["code"] = display.GetBool("temp") ? *code : JsonString("");
          assist_page.object_val["nativeCoreAssistRevision"] = *revision;
        }
        projected = &assist_page;
      }
      if (!target || !(*target == *projected)) {
        Fail(i, "Rust snapshot differs from Dart");
        if (i == kAssist) {
          RenderDartFallback(render);
          return;
        }
        continue;
      }
      *target = i == kAssistPage ? std::move(assist_page) : surface.snapshot;
      if (spec.page) {
        target->object_val["nativeCoreRevision"] = JsonInt(surface.revision);
      } else {
        MarkSection(*target, i == kDevices, surface.revision);
      }
      displayed[i] = surface.revision;
    }
    if (std::all_of(displayed.begin(), displayed.end(),
                    [](int64_t revision) { return revision == 0; })) {
      render(raw_);
    } else {
      try {
        try {
          render(merged);
        } catch (...) {
          if (!displayed[kAssistPage] && !displayed[kIncoming]) throw;
          if (displayed[kAssistPage]) {
            Fail(kAssistPage, "native renderer rejected the snapshot");
            displayed[kAssistPage] = 0;
            merged.object_val.at("page") = raw_.object_val.at("page");
            InvalidateNativeCorePage();
          }
          if (displayed[kIncoming]) {
            Fail(kIncoming, "native renderer rejected the snapshot");
            displayed[kIncoming] = 0;
            for (const char* key : {"banner", "full"}) {
              if (const auto* dart = raw_.Find(key)) merged.object_val[key] = *dart;
            }
            InvalidateNativeCoreContent();
          }
          render(merged);
        }
      } catch (...) {
        Fail(kAssist, "native renderer rejected the snapshot");
        InvalidateNativeCoreContent();
        RenderDartFallback(render);
        return;
      }
    }
    for (size_t i = 0; i < kSurfaces.size(); ++i) {
      auto& surface = surfaces_[i];
      surface.displayed = displayed[i];
      if (surface.displayed && !surface.adopted) {
        surface.adopted = true;
        char message[96];
        std::snprintf(message, sizeof(message),
                      "WinUI native core adopted %s",
                      i == kAssistPage ? "assist page" : kSurfaces[i].kind);
        LogCore(message);
      }
    }
  }

  void RenderDartFallback(const NativeCoreRender& render) {
    auto state = std::move(raw_);
    raw_.Clear();
    RenderDartFallback(state, render);
  }

  void RenderDartFallback(const MdJsonValue& state, const NativeCoreRender& render) {
    render(state);
    const auto* args = state.Find(kSurfaces[kIncoming].key);
    surfaces_[kIncoming].revision = args ? Revision(*args) : 0;
  }

  void Refresh() noexcept {
    try {
      ApplyLatest(RenderNativeCoreContent);
      return;
    } catch (const winrt::hresult_error& error) {
      char message[128];
      std::snprintf(message, sizeof(message),
                    "WinUI native core could not restore Dart state (hr=0x%08lX).",
                    static_cast<unsigned long>(static_cast<HRESULT>(error.code())));
      LogCore(message);
    } catch (...) {
      LogCore("WinUI native core could not restore Dart state.");
    }
    Fail(kAssist, "native shell could not render");
    raw_.Clear();
    try {
      EmitNativeCoreShellFailed();
    } catch (...) {
      LogCore("WinUI native core could not notify the Flutter shell.");
    }
  }

  MdJsonValue raw_;
  std::array<SurfaceState, kSurfaces.size()> surfaces_;
  std::shared_ptr<Connection> connection_;
};

std::unique_ptr<NativeCore> g_native_core;

}  // namespace

bool HasNativeCore() {
  return g_native_core != nullptr;
}

void UpdateNativeCore(const MdJsonValue& state, const NativeCoreRender& render) {
  try {
    if (!g_native_core) g_native_core = std::make_unique<NativeCore>();
    g_native_core->Update(state, render);
  } catch (...) {
    DeactivateNativeCore();
    throw;
  }
}

void DeactivateNativeCore() {
  if (g_native_core) g_native_core->Deactivate();
}

void DetachNativeCore() {
  g_native_core.reset();
}

void SendNativeCoreAction(NativeCoreSurface surface, int64_t revision,
                          std::string_view id,
                          std::optional<std::string_view> value,
                          bool double_click) noexcept {
  if (!g_native_core) return;
  try {
    g_native_core->Activate(static_cast<size_t>(surface), revision, id,
                            value ? JsonString(*value) : MdJsonValue{},
                            double_click);
  } catch (...) {
    LogCore("WinUI native core could not send an action.");
  }
}

void SendNativeCoreFavoriteMenu(int64_t revision, std::string_view peer,
                                int64_t choice) noexcept {
  if (!g_native_core) return;
  try {
    auto value = JsonObject();
    value.object_val["peer"] = JsonString(peer);
    value.object_val["choice"] = JsonInt(choice);
    g_native_core->Activate(static_cast<size_t>(NativeCoreSurface::Favorites),
                            revision, "menu", std::move(value), false);
  } catch (...) {
    LogCore("WinUI native core could not send a Favorites menu action.");
  }
}

void SendNativeCoreAssistAction(int64_t revision, std::string_view id,
                                MdJsonValue value,
                                std::function<void()> apply) noexcept {
  if (!g_native_core) return;
  try {
    g_native_core->Activate(kAssistPage, revision, id, std::move(value), false,
                            std::move(apply));
  } catch (...) {
    LogCore("WinUI native core could not send an Assist action.");
  }
}

void SendNativeCoreIncomingAction(int64_t revision, bool rust, std::string_view id,
                                  const int64_t* value) noexcept {
  try {
    if (!g_native_core || IsShellBlocked() || !IsWindow(GetHostHwnd())) return;
    if (rust) {
      g_native_core->Activate(kIncoming, revision, id,
                              value ? JsonInt(*value) : MdJsonValue{}, false);
    } else if (g_native_core->CanUseDartIncoming(revision)) {
      auto event = JsonObject();
      event.object_val["revision"] = JsonInt(revision);
      if (value) event.object_val["value"] = JsonInt(*value);
      EmitShellEventRawValue(kSurfaces[kIncoming].event, id, MdJsonStringify(event));
    }
  } catch (...) {
    LogCore("WinUI native core could not send an incoming action.");
  }
}

void SendBootstrapIncomingAction(int64_t revision, std::string_view id,
                                 const int64_t* value) {
  if (revision <= 0 || IsShellBlocked() || !IsWindowVisible(GetHostHwnd())) return;
  auto event = JsonObject();
  event.object_val["revision"] = JsonInt(revision);
  if (value) event.object_val["value"] = JsonInt(*value);
  EmitShellEventRawValue("bootstrapIncoming", id, MdJsonStringify(event));
}

void DispatchTopBarAction(int64_t revision, std::string_view id,
                          const int64_t* choice) {
  if (revision <= 0) {
    if (id == "peerMenu") {
      EmitShellEvent("peerMenu", nullptr, choice);
    } else {
      const std::string tool(id);
      EmitShellEvent("tool", &tool, choice);
    }
    return;
  }
  if (!g_native_core) return;
  try {
    g_native_core->Activate(kTopBar, revision, id,
                            choice ? JsonInt(*choice) : MdJsonValue{}, false);
  } catch (...) {
    LogCore("WinUI native core could not send a top bar action.");
  }
}

void UpdateNativeCoreIncomingTimers(const MdJsonValue& args) {
  const auto* sample = args.Find(kSurfaces[kIncoming].key);
  const auto* clock = sample ? sample->Find("payload") : nullptr;
  if (!sample || Revision(*sample) <= 0 || !clock || !clock->IsObject()) return;
  auto dart = args;
  dart.object_val.erase(kSurfaces[kIncoming].key);
  if (g_native_core) {
    g_native_core->IncomingTimers(Revision(*sample), *clock, std::move(dart));
  } else {
    UpdateIncomingTimers(dart, Revision(*sample));
  }
}

}  // namespace md_winui_internal
