#include "input_controller.h"

#include "vdd_installer.h"
#include "video_codec.h"
#include "input_helper_proto.h"

#include <flutter/standard_method_codec.h>
#include <dwmapi.h>
#include <shellscalingapi.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <limits>
#include <mutex>
#include <thread>

namespace {

InputController* g_instance = nullptr;

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

double GetDouble(const EncodableMap* m, const char* key, double def) {
  if (!m) return def;
  auto it = m->find(EncodableValue(key));
  if (it == m->end()) return def;
  if (auto d = std::get_if<double>(&it->second)) return *d;
  if (auto i = std::get_if<int32_t>(&it->second)) return *i;
  if (auto l = std::get_if<int64_t>(&it->second)) return static_cast<double>(*l);
  return def;
}

int GetInt(const EncodableMap* m, const char* key, int def) {
  return static_cast<int>(GetDouble(m, key, def));
}

bool GetBool(const EncodableMap* m, const char* key, bool def) {
  if (!m) return def;
  auto it = m->find(EncodableValue(key));
  if (it == m->end()) return def;
  if (auto b = std::get_if<bool>(&it->second)) return *b;
  return def;
}

std::string GetString(const EncodableMap* m, const char* key,
                      const std::string& def) {
  if (!m) return def;
  auto it = m->find(EncodableValue(key));
  if (it == m->end()) return def;
  if (auto s = std::get_if<std::string>(&it->second)) return *s;
  return def;
}

// System cursor ids (OCR_*) replaced by a blank cursor while controlling the
// other computer, so the pointer disappears everywhere.
const DWORD kCursorIds[] = {32512, 32513, 32514, 32515, 32516, 32642, 32643,
                            32644, 32645, 32646, 32648, 32649, 32650, 32651};

void HideSystemCursors() {
  BYTE and_mask[128];
  BYTE xor_mask[128];
  memset(and_mask, 0xFF, sizeof(and_mask));
  memset(xor_mask, 0x00, sizeof(xor_mask));
  for (DWORD id : kCursorIds) {
    HCURSOR blank = CreateCursor(GetModuleHandle(nullptr), 0, 0, 32, 32,
                                 and_mask, xor_mask);
    if (blank) SetSystemCursor(blank, id);  // takes ownership
  }
}

void RestoreSystemCursors() {
  SystemParametersInfoW(SPI_SETCURSORS, 0, nullptr, 0);
}

std::string Utf8(const wchar_t* w) {
  int len = WideCharToMultiByte(CP_UTF8, 0, w, -1, nullptr, 0, nullptr, nullptr);
  if (len <= 1) return std::string();
  std::string s(len, '\0');
  WideCharToMultiByte(CP_UTF8, 0, w, -1, s.data(), len, nullptr, nullptr);
  s.resize(len - 1);  // drop the terminator
  return s;
}

std::string DeviceOf(HMONITOR mon) {
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(mon, &mi)) return std::string();
  return Utf8(mi.szDevice);
}

// Graphics adapter name for a display device, e.g. "Virtual Display Driver".
std::string AdapterOf(const std::wstring& device) {
  DISPLAY_DEVICEW dd{};
  dd.cb = sizeof(dd);
  for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &dd, 0); i++) {
    if (device == dd.DeviceName) return Utf8(dd.DeviceString);
    dd.cb = sizeof(dd);
  }
  return std::string();
}

struct MonitorEntry {
  HMONITOR handle;
  RECT rect;
  std::wstring device;
  bool primary;
};

BOOL CALLBACK CollectAll(HMONITOR mon, HDC, LPRECT, LPARAM data) {
  MONITORINFOEXW mi{};
  mi.cbSize = sizeof(mi);
  if (GetMonitorInfoW(mon, &mi)) {
    reinterpret_cast<std::vector<MonitorEntry>*>(data)->push_back(
        {mon, mi.rcMonitor, mi.szDevice, (mi.dwFlags & MONITORINFOF_PRIMARY) != 0});
  }
  return TRUE;
}

std::vector<MonitorEntry> AllMonitors() {
  std::vector<MonitorEntry> out;
  EnumDisplayMonitors(nullptr, nullptr, CollectAll, reinterpret_cast<LPARAM>(&out));
  return out;
}

struct VddDevice {
  std::wstring name;
  bool attached;  // part of the desktop right now
};

// The virtual display driver's outputs. Their names (\\.\DISPLAYn) change
// when Windows restarts, so they are always found by their adapter.
std::vector<VddDevice> VddDevices() {
  std::vector<VddDevice> out;
  DISPLAY_DEVICEW dd{};
  dd.cb = sizeof(dd);
  for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &dd, 0); i++) {
    if (wcsstr(dd.DeviceString, L"Virtual Display") != nullptr) {
      out.push_back({dd.DeviceName,
                     (dd.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP) != 0});
    }
    dd.cb = sizeof(dd);
  }
  return out;
}

// Windows puts the cursor in the middle of the main screen whenever the
// displays change: back to where the user had it.
class KeepCursor {
 public:
  KeepCursor() { ok_ = GetCursorPos(&at_) != FALSE; }
  ~KeepCursor() {
    POINT now;
    if (!ok_ || !GetCursorPos(&now)) return;
    if (now.x == at_.x && now.y == at_.y) return;
    if (MonitorFromPoint(at_, MONITOR_DEFAULTTONULL)) SetCursorPos(at_.x, at_.y);
  }
  KeepCursor(const KeepCursor&) = delete;
  KeepCursor& operator=(const KeepCursor&) = delete;

 private:
  POINT at_{};
  bool ok_ = false;
};

// Makes a driver output part of the desktop, to the right of everything.
bool AttachVdd(const std::wstring& dev) {
  KeepCursor keep;
  DEVMODEW dm{};
  dm.dmSize = sizeof(dm);
  if (!EnumDisplaySettingsW(dev.c_str(), ENUM_REGISTRY_SETTINGS, &dm) ||
      dm.dmPelsWidth == 0 || dm.dmPelsHeight == 0) {
    dm = DEVMODEW{};
    dm.dmSize = sizeof(dm);
    if (!EnumDisplaySettingsW(dev.c_str(), 0, &dm)) return false;
  }
  LONG right = 0;
  for (const auto& m : AllMonitors()) right = std::max(right, m.rect.right);
  dm.dmPosition.x = right;
  dm.dmPosition.y = 0;
  dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
  if (ChangeDisplaySettingsExW(dev.c_str(), &dm, nullptr,
                               CDS_UPDATEREGISTRY | CDS_NORESET,
                               nullptr) != DISP_CHANGE_SUCCESSFUL) {
    return false;
  }
  return ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr) ==
         DISP_CHANGE_SUCCESSFUL;
}

// Takes a driver output off the desktop: Windows moves its windows back to
// the real screens. Left on, it is a screen nobody sees that swallows the
// cursor and windows.
void DetachVdd(const std::wstring& dev) {
  KeepCursor keep;
  DEVMODEW dm{};
  dm.dmSize = sizeof(dm);
  dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
  if (ChangeDisplaySettingsExW(dev.c_str(), &dm, nullptr,
                               CDS_UPDATEREGISTRY | CDS_NORESET,
                               nullptr) == DISP_CHANGE_SUCCESSFUL) {
    ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr);
  }
}

}  // namespace

namespace {

// Input goes through OmniDrop's elevated helper when it runs (set up once
// from Settings): then it also reaches windows running as administrator,
// which Windows keeps a normal program's input away from. Else directly.
std::mutex g_helper_mu;
HANDLE g_helper = INVALID_HANDLE_VALUE;
ULONGLONG g_helper_retry = 0;

UINT Inject(INPUT* in, UINT n) {
  {
    std::lock_guard<std::mutex> lock(g_helper_mu);
    const ULONGLONG now = GetTickCount64();
    if (g_helper == INVALID_HANDLE_VALUE && now >= g_helper_retry) {
      g_helper = CreateFileW(omnidrop_input::PipeName().c_str(),
                             GENERIC_READ | GENERIC_WRITE, 0, nullptr,
                             OPEN_EXISTING, 0, nullptr);
      if (g_helper == INVALID_HANDLE_VALUE) g_helper_retry = now + 5000;
    }
    if (g_helper != INVALID_HANDLE_VALUE) {
      const omnidrop_input::Header h{omnidrop_input::kMagic,
                                     omnidrop_input::kInput, n};
      DWORD w = 0, r = 0;
      UINT sent = 0;
      if (WriteFile(g_helper, &h, sizeof(h), &w, nullptr) &&
          WriteFile(g_helper, in, static_cast<DWORD>(n * sizeof(INPUT)), &w,
                    nullptr) &&
          ReadFile(g_helper, &sent, sizeof(sent), &r, nullptr) &&
          r == sizeof(sent)) {
        return sent;
      }
      CloseHandle(g_helper);
      g_helper = INVALID_HANDLE_VALUE;
      g_helper_retry = now + 5000;
    }
  }
  return SendInput(n, in, sizeof(INPUT));
}

bool HelperRunning() {
  std::lock_guard<std::mutex> lock(g_helper_mu);
  if (g_helper != INVALID_HANDLE_VALUE) return true;
  return WaitNamedPipeW(omnidrop_input::PipeName().c_str(), 0) ||
         GetLastError() == ERROR_SEM_TIMEOUT;
}

}  // namespace

InputController::InputController(flutter::BinaryMessenger* messenger,
                                 HWND window)
    : window_(window) {
  g_instance = this;
  // In case a previous run crashed while the cursor was hidden.
  RestoreSystemCursors();
  EnsureRealScreen();
  RefreshVirtualCache();
  channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "omnidrop/input",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        HandleCall(call, std::move(result));
      });
}

InputController::~InputController() {
  // Nobody looks after the virtual display when the app is closed.
  if (virtual_wanted_.exchange(false)) ResolveVirtual(false, "app");
  captures_.clear();  // joins the capture threads before anything else goes
  proxies_.reset();
  if (hook_thread_.joinable()) {
    PostThreadMessageW(hook_thread_id_, WM_QUIT, 0, 0);
    hook_thread_.join();
  }
  if (cursor_hidden_) RestoreSystemCursors();
  if (vdd_process_) CloseHandle(vdd_process_);
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  g_instance = nullptr;
}

void InputController::HandleCall(
    const flutter::MethodCall<EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const auto* a = std::get_if<EncodableMap>(call.arguments());
  const std::string& name = call.method_name();
  DrainEvents();  // in case a wake-up message got lost
  if (name == "hasPermission") {
    result->Success(EncodableValue(true));
  } else if (name == "requestPermission") {
    result->Success();
  } else if (name == "start") {
    result->Success(EncodableValue(Start()));
  } else if (name == "screens") {
    EncodableList list;
    // Physical pixels = the coordinates the cursor uses. The DPI scale is
    // reported separately ("unitScale").
    for (const RECT& r : Monitors()) {
      list.push_back(EncodableValue(EncodableList{
          EncodableValue(static_cast<double>(r.left)),
          EncodableValue(static_cast<double>(r.top)),
          EncodableValue(static_cast<double>(r.right - r.left)),
          EncodableValue(static_cast<double>(r.bottom - r.top))}));
    }
    result->Success(EncodableValue(list));
  } else if (name == "debug") {
    EncodableList armed;
    std::vector<RECT> rects;
    {
      std::lock_guard<std::mutex> lock(mu_);
      rects = peer_rects_;
    }
    for (const RECT& pr : rects) {
      armed.push_back(EncodableValue(EncodableList{
          EncodableValue(static_cast<double>(pr.left)),
          EncodableValue(static_cast<double>(pr.top)),
          EncodableValue(static_cast<double>(pr.right - pr.left)),
          EncodableValue(static_cast<double>(pr.bottom - pr.top))}));
    }
    POINT cur;
    GetCursorPos(&cur);
    EncodableList video;
    for (const auto& c : captures_) {
      video.push_back(EncodableValue(c.first + ": " + c.second->Summary()));
    }
    result->Success(EncodableValue(EncodableMap{
        {EncodableValue("video"), EncodableValue(video)},
        {EncodableValue("hooks"), EncodableValue(hooks_ok_.load())},
        {EncodableValue("peerRects"), EncodableValue(armed)},
        {EncodableValue("remote"), EncodableValue(remote_.load())},
        {EncodableValue("virtualDevice"), EncodableValue(VirtualDevice())},
        {EncodableValue("vddInstalled"), EncodableValue(vdd::IsInstalled())},
        {EncodableValue("cursor"),
         EncodableValue(EncodableList{EncodableValue(static_cast<double>(cur.x)),
                                      EncodableValue(static_cast<double>(cur.y))})},
    }));
  } else if (name == "placeVirtual") {
    bool ok = false;
    if (a) {
      auto it = a->find(EncodableValue("origins"));
      if (it != a->end()) {
        if (auto l = std::get_if<EncodableList>(&it->second)) {
          if (!l->empty()) {
            if (auto xy = std::get_if<EncodableList>(&(*l)[0])) {
              if (xy->size() == 2) {
                auto num = [](const EncodableValue& x) {
                  if (auto d = std::get_if<double>(&x)) return *d;
                  if (auto n = std::get_if<int32_t>(&x)) return double(*n);
                  return 0.0;
                };
                ok = PlaceVirtual(static_cast<LONG>(std::lround(num((*xy)[0]))),
                                  static_cast<LONG>(std::lround(num((*xy)[1]))));
              }
            }
          }
        }
      }
    }
    result->Success(EncodableValue(ok));
  } else if (name == "vddInstalled") {
    result->Success(EncodableValue(vdd::IsInstalled()));
  } else if (name == "vddOutdated") {
    result->Success(EncodableValue(
        vdd::Outdated(GetInt(a, "n", 1), GetString(a, "sizes", ""))));
  } else if (name == "vddInstall" || name == "vddUninstall") {
    if (vdd_process_) {
      result->Success(EncodableValue(false));  // already running
      return;
    }
    std::wstring args = L"--uninstall-vdd";
    if (name == "vddInstall") {
      args = L"--install-vdd " + std::to_wstring(GetInt(a, "w", 0)) + L" " +
             std::to_wstring(GetInt(a, "h", 0)) + L" " +
             std::to_wstring(GetInt(a, "n", 1));
      // Only digits, 'x' and spaces go on the command line.
      for (char c : " " + GetString(a, "sizes", "")) {
        if (c == ' ' || c == 'x' || (c >= '0' && c <= '9')) {
          args += static_cast<wchar_t>(c);
        }
      }
    }
    vdd_process_ = vdd::RunElevated(args);
    result->Success(EncodableValue(vdd_process_ != nullptr));
  } else if (name == "vddStatus") {
    // null while running, otherwise the helper's exit code.
    if (!vdd_process_) {
      result->Success(EncodableValue(-1));
      return;
    }
    DWORD code = STILL_ACTIVE;
    GetExitCodeProcess(vdd_process_, &code);
    if (code == STILL_ACTIVE) {
      result->Success();
      return;
    }
    CloseHandle(vdd_process_);
    vdd_process_ = nullptr;
    result->Success(EncodableValue(static_cast<int>(code)));
    OnDisplayChange();
  } else if (name == "monitors") {
    EncodableList list;
    for (const auto& m : AllMonitors()) {
      POINT c{(m.rect.left + m.rect.right) / 2, (m.rect.top + m.rect.bottom) / 2};
      const double s = ScaleAt(c);
      list.push_back(EncodableValue(EncodableMap{
          {EncodableValue("device"), EncodableValue(Utf8(m.device.c_str()))},
          {EncodableValue("adapter"), EncodableValue(AdapterOf(m.device))},
          {EncodableValue("primary"), EncodableValue(m.primary)},
          {EncodableValue("w"), EncodableValue((m.rect.right - m.rect.left) / s)},
          {EncodableValue("h"), EncodableValue((m.rect.bottom - m.rect.top) / s)},
      }));
    }
    for (const auto& v : VddDevices()) {
      if (v.attached) continue;  // above; these are only there when needed
      list.push_back(EncodableValue(EncodableMap{
          {EncodableValue("device"), EncodableValue(Utf8(v.name.c_str()))},
          {EncodableValue("adapter"), EncodableValue("Virtual Display Driver")},
          {EncodableValue("primary"), EncodableValue(false)},
          {EncodableValue("w"), EncodableValue(0.0)},
          {EncodableValue("h"), EncodableValue(0.0)},
      }));
    }
    result->Success(EncodableValue(list));
  } else if (name == "virtualScreens") {
    EncodableList list;
    RECT r;
    if (VirtualRect(&r)) {
      RefreshVirtualCache();
      // In layout units: at 200 % it stands for the same size.
      double s = 1.0;
      {
        std::lock_guard<std::mutex> lock(vr_mu_);
        s = vr_scale_;
      }
      list.push_back(EncodableValue(EncodableList{
          EncodableValue(static_cast<double>(r.left)),
          EncodableValue(static_cast<double>(r.top)),
          EncodableValue(std::round((r.right - r.left) / s)),
          EncodableValue(std::round((r.bottom - r.top) / s))}));
    }
    result->Success(EncodableValue(list));
  } else if (name == "setVirtual") {
    const bool enable = GetBool(a, "enable", false);
    const std::string chosen = GetString(a, "monitor", "");
    virtual_wanted_ = enable;
    const std::string dev = ResolveVirtual(enable, chosen);
    // Match the other computer's size so the scale is 1:1.
    if (!dev.empty() && a) {
      auto it = a->find(EncodableValue("sizes"));
      if (it != a->end()) {
        if (auto l = std::get_if<EncodableList>(&it->second)) {
          if (!l->empty()) {
            if (auto wh = std::get_if<EncodableList>(&(*l)[0])) {
              if (wh->size() == 2) {
                auto num = [](const EncodableValue& x) {
                  if (auto d = std::get_if<double>(&x)) return *d;
                  if (auto n = std::get_if<int32_t>(&x)) return double(*n);
                  return 0.0;
                };
                SizeVirtualSharp(static_cast<DWORD>(num((*wh)[0])),
                                 static_cast<DWORD>(num((*wh)[1])),
                                 GetBool(a, "sharp", false));
              }
            }
          }
        }
      }
    }
    result->Success(EncodableValue(true));
    OnDisplayChange();
    // Left on a screen nobody sees: back where it can be found.
    POINT at;
    RECT vr;
    if (!remote_ && GetCursorPos(&at) && CachedVirtualRect(&vr) &&
        PtInRect(&vr, at)) {
      const POINT back = Inside(at);
      SetCursorPos(back.x, back.y);
    }
  } else if (name == "arm") {
    std::vector<RECT> rects;
    if (a) {
      auto it = a->find(EncodableValue("rects"));
      if (it != a->end()) {
        if (auto list = std::get_if<EncodableList>(&it->second)) {
          for (const auto& item : *list) {
            auto l = std::get_if<EncodableList>(&item);
            if (!l || l->size() != 4) continue;
            double v[4];
            for (int k = 0; k < 4; k++) {
              const auto& x = (*l)[k];
              if (auto d = std::get_if<double>(&x)) {
                v[k] = *d;
              } else if (auto n = std::get_if<int32_t>(&x)) {
                v[k] = *n;
              } else {
                v[k] = 0;
              }
            }
            if (v[2] <= 0 || v[3] <= 0) continue;
            rects.push_back(RECT{static_cast<LONG>(std::lround(v[0])),
                                 static_cast<LONG>(std::lround(v[1])),
                                 static_cast<LONG>(std::lround(v[0] + v[2])),
                                 static_cast<LONG>(std::lround(v[1] + v[3]))});
          }
        }
      }
    }
    const bool any = !rects.empty();
    {
      std::lock_guard<std::mutex> lock(mu_);
      peer_rects_ = std::move(rects);
    }
    armed_ = any;
    result->Success();
  } else if (name == "unitScale") {
    result->Success(EncodableValue(ScaleAt(POINT{0, 0})));
  } else if (name == "stopRemote") {
    StopRemote(POINT{static_cast<LONG>(GetDouble(a, "x", 0)),
                     static_cast<LONG>(GetDouble(a, "y", 0))});
    result->Success();
  } else if (name == "startCapture") {
    const std::string ext = GetString(a, "ext", "");
    const std::string key = ext.empty() ? std::string("desk") : ext;
    RECT e;
    if (!ext.empty() && !ExtRect(ext, &e)) {
      result->Success(EncodableValue("noext"));
      return;
    }
    captures_.erase(key);  // stops a previous one first
    auto cap = std::make_unique<ScreenCapture>(
        [this, key](std::vector<uint8_t> jpeg, RECT r, RECT pr, int pw,
                    int ph, int kind) {
          EncodableMap e{
              {EncodableValue("t"), EncodableValue("frame")},
              {EncodableValue("id"), EncodableValue(key)},
              {EncodableValue("px"),
               EncodableValue(EncodableList{
                   EncodableValue(static_cast<int32_t>(pr.left)),
                   EncodableValue(static_cast<int32_t>(pr.top)),
                   EncodableValue(static_cast<int32_t>(pr.right - pr.left)),
                   EncodableValue(static_cast<int32_t>(pr.bottom - pr.top))})},
              {EncodableValue("pw"), EncodableValue(pw)},
              {EncodableValue("ph"), EncodableValue(ph)},
              {EncodableValue("data"), EncodableValue(std::move(jpeg))},
              {EncodableValue("rect"),
               EncodableValue(EncodableList{
                   EncodableValue(static_cast<double>(r.left)),
                   EncodableValue(static_cast<double>(r.top)),
                   EncodableValue(static_cast<double>(r.right - r.left)),
                   EncodableValue(static_cast<double>(r.bottom - r.top))})}};
          if (kind != ScreenCapture::kJpeg) {
            // H.264: always the whole picture, no patch.
            e.erase(EncodableValue("px"));
            e[EncodableValue("v")] = EncodableValue("h264");
            e[EncodableValue("key")] =
                EncodableValue(kind == ScreenCapture::kVideoWhole);
          }
          return EmitFrame(key, std::move(e));
        },
        [this, ext, key, gone_since = std::chrono::steady_clock::time_point{},
         told = false]() mutable {
          RECT u{0, 0, 0, 0};
          if (!ext.empty()) {
            if (ExtRect(ext, &u)) {
              gone_since = {};
              return u;
            }
            // Its monitor went away (driver reset, display change): after a
            // while tell Dart, which starts it again or tells the viewer,
            // instead of a picture that never changes.
            const auto now = std::chrono::steady_clock::now();
            if (gone_since == std::chrono::steady_clock::time_point{}) {
              gone_since = now;
            } else if (!told && now - gone_since > std::chrono::seconds(3)) {
              told = true;
              Emit(EncodableMap{
                  {EncodableValue("t"), EncodableValue("captureStopped")},
                  {EncodableValue("id"), EncodableValue(key)}});
            }
            return RECT{0, 0, 0, 0};
          }
          bool first = true;
          for (const RECT& r : Monitors()) {
            if (first) {
              u = r;
              first = false;
            } else {
              UnionRect(&u, &u, &r);
            }
          }
          return u;
        });
    cap->Start(GetInt(a, "maxWidth", 1600), GetInt(a, "fps", 20));
    captures_[key] = std::move(cap);
    result->Success();  // null = started
  } else if (name == "captureControl") {
    // Key frame and quality for one capture ("desk", a device id, "w<id>").
    auto it = captures_.find(GetString(a, "key", "desk"));
    if (it != captures_.end()) {
      if (GetBool(a, "keyFrame", false)) it->second->RequestKeyFrame();
      if (GetBool(a, "ack", false)) it->second->Ack();
      const double q = GetDouble(a, "quality", 0);
      if (q > 0) it->second->SetQuality(static_cast<float>(q));
    }
    result->Success();
  } else if (name == "stopCapture") {
    const std::string ext = GetString(a, "ext", "");
    captures_.erase(ext.empty() ? std::string("desk") : ext);
    result->Success();
  } else if (name == "extendStart") {
    const std::string err =
        ExtendStart(GetString(a, "id", ""), GetInt(a, "w", 0),
                    GetInt(a, "h", 0), GetDouble(a, "dpr", 1.0));
    if (err.empty()) {
      result->Success();
    } else {
      result->Success(EncodableValue(err));
    }
    OnDisplayChange();
  } else if (name == "extendStop") {
    ExtendStop(GetString(a, "id", ""));
    result->Success();
    OnDisplayChange();
  } else if (name == "pointTo") {
    result->Success(EncodableValue(
        InjectPoint(GetDouble(a, "x", 0), GetDouble(a, "y", 0),
                    GetBool(a, "any", false), GetBool(a, "win", false))));
  } else if (name == "pointBy") {
    InjectPointBy(GetDouble(a, "dx", 0), GetDouble(a, "dy", 0),
                  GetString(a, "ext", ""), GetBool(a, "home", false));
    result->Success();
  } else if (name == "placeExtended") {
    const bool ok =
        PlaceExtended(GetString(a, "id", ""),
                      static_cast<LONG>(std::lround(GetDouble(a, "x", 0))),
                      static_cast<LONG>(std::lround(GetDouble(a, "y", 0))));
    result->Success(EncodableValue(ok));
    OnDisplayChange();
  } else if (name == "lockScreen") {
    result->Success(EncodableValue(LockWorkStation() != FALSE));
  } else if (name == "idleSeconds") {
    LASTINPUTINFO li{};
    li.cbSize = sizeof(li);
    double idle = 0;
    if (GetLastInputInfo(&li)) idle = (GetTickCount() - li.dwTime) / 1000.0;
    result->Success(EncodableValue(idle));
  } else if (name == "standInWindows") {
    result->Success(EncodableValue(StandInWindows()));
  } else if (name == "bringBackWindow") {
    // Its computer is gone: from the stand-in back onto our own screens.
    const HWND hwnd = reinterpret_cast<HWND>(
        static_cast<intptr_t>(static_cast<int64_t>(GetDouble(a, "id", 0))));
    RECT wr, vr;
    if (IsWindow(hwnd) && GetWindowRect(hwnd, &wr) && CachedVirtualRect(&vr) &&
        PtInRect(&vr, POINT{(wr.left + wr.right) / 2,
                            (wr.top + wr.bottom) / 2})) {
      if (IsZoomed(hwnd)) ShowWindow(hwnd, SW_RESTORE);
      GetWindowRect(hwnd, &wr);
      MONITORINFO mi{sizeof(mi)};
      GetMonitorInfoW(MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY),
                      &mi);
      const RECT& work = mi.rcWork;
      const LONG w = std::min<LONG>(wr.right - wr.left, work.right - work.left);
      const LONG h = std::min<LONG>(wr.bottom - wr.top, work.bottom - work.top);
      SetWindowPos(hwnd, nullptr, work.left + (work.right - work.left - w) / 2,
                   work.top + (work.bottom - work.top - h) / 2, w, h,
                   SWP_NOZORDER | SWP_NOACTIVATE);
    }
    result->Success();
  } else if (name == "moveWindow") {
    // Its copy on the other computer was dragged: the real window goes to
    // the same place ([x],[y]: top-left of its visible frame).
    const HWND hwnd = reinterpret_cast<HWND>(
        static_cast<intptr_t>(static_cast<int64_t>(GetDouble(a, "id", 0))));
    if (IsWindow(hwnd)) {
      if (IsZoomed(hwnd)) ShowWindow(hwnd, SW_RESTORE);
      RECT wr{}, fr{};
      GetWindowRect(hwnd, &wr);
      if (FAILED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &fr,
                                       sizeof(fr)))) {
        fr = wr;
      }
      double tx = GetDouble(a, "x", 0), ty = GetDouble(a, "y", 0);
      // Its size too, when given (its copy was snapped or resized).
      const double lw = GetDouble(a, "w", 0), lh = GetDouble(a, "h", 0);
      double bx = tx + lw, by = ty + lh;
      ToPhysical(&tx, &ty);
      ToPhysical(&bx, &by);
      const LONG x = static_cast<LONG>(tx) - (fr.left - wr.left);
      const LONG y = static_cast<LONG>(ty) - (fr.top - wr.top);
      const LONG fw = fr.right - fr.left, fh = fr.bottom - fr.top;
      const LONG nw = static_cast<LONG>(bx - tx), nh = static_cast<LONG>(by - ty);
      const bool resize = lw >= 40 && lh >= 40 &&
                          (std::abs(nw - fw) > 2 || std::abs(nh - fh) > 2);
      SetWindowPos(hwnd, nullptr, x, y,
                   resize ? nw + (wr.right - wr.left) - fw : 0,
                   resize ? nh + (wr.bottom - wr.top) - fh : 0,
                   (resize ? 0 : SWP_NOSIZE) | SWP_NOZORDER | SWP_NOACTIVATE);
    }
    result->Success();
  } else if (name == "windowState") {
    const HWND hwnd = reinterpret_cast<HWND>(
        static_cast<intptr_t>(static_cast<int64_t>(GetDouble(a, "id", 0))));
    const char* state = !IsWindow(hwnd) || !IsWindowVisible(hwnd) ? "gone"
                        : IsIconic(hwnd)                          ? "min"
                                                                  : "ok";
    result->Success(EncodableValue(state));
  } else if (name == "windowAct") {
    const HWND hwnd = reinterpret_cast<HWND>(
        static_cast<intptr_t>(static_cast<int64_t>(GetDouble(a, "id", 0))));
    const std::string act = GetString(a, "act", "");
    if (IsWindow(hwnd)) {
      if (act == "restore" && IsIconic(hwnd)) ShowWindowAsync(hwnd, SW_RESTORE);
      if (act == "close") PostMessageW(hwnd, WM_SYSCOMMAND, SC_CLOSE, 0);
    }
    result->Success();
  } else if (name == "windowButton") {
    // Where the cursor was put last (GetCursorPos may lag behind).
    const HWND hwnd = reinterpret_cast<HWND>(
        static_cast<intptr_t>(static_cast<int64_t>(GetDouble(a, "id", 0))));
    POINT at = inj_pos_;
    if (!inj_valid_) GetCursorPos(&at);
    // The button can belong to a window inside it (new Windows apps).
    const HWND under = WindowFromPoint(at);
    DWORD_PTR hit = HTNOWHERE;
    if (under && GetAncestor(under, GA_ROOT) == hwnd) {
      const LPARAM where = MAKELPARAM(at.x, at.y);
      SendMessageTimeoutW(under, WM_NCHITTEST, 0, where, SMTO_ABORTIFHUNG, 60,
                          &hit);
      if (hit != HTMAXBUTTON && under != hwnd) {
        SendMessageTimeoutW(hwnd, WM_NCHITTEST, 0, where, SMTO_ABORTIFHUNG, 60,
                            &hit);
      }
    }
    if (hit == HTMAXBUTTON && !IsZoomed(hwnd)) {
      result->Success(EncodableValue("max"));
    } else {
      result->Success();  // an ordinary click (also closes and minimizes)
    }
  } else if (name == "focusWindow") {
    // Keys typed into this window's copy on the other computer go to the
    // front window here: make it this one.
    const HWND hwnd = reinterpret_cast<HWND>(
        static_cast<intptr_t>(static_cast<int64_t>(GetDouble(a, "id", 0))));
    if (IsWindow(hwnd) && GetForegroundWindow() != hwnd) {
      SetForegroundWindow(hwnd);
    }
    result->Success();
  } else if (name == "videoCodecs") {
    static const bool h264 = H264Available();
    EncodableList codecs;
    if (h264) codecs.push_back(EncodableValue("h264"));
    result->Success(EncodableValue(codecs));
  } else if (name == "startWindowCapture") {
    const auto id = static_cast<int64_t>(GetDouble(a, "id", 0));
    const HWND hwnd = reinterpret_cast<HWND>(static_cast<intptr_t>(id));
    if (!IsWindow(hwnd)) {
      result->Success(EncodableValue("gone"));
      return;
    }
    const std::string key = "w" + std::to_string(id);
    captures_.erase(key);
    auto cap = std::make_unique<ScreenCapture>(
        [this, key](std::vector<uint8_t> jpeg, RECT r, RECT pr, int pw,
                    int ph, int kind) {
          EncodableMap e{
              {EncodableValue("t"), EncodableValue("frame")},
              {EncodableValue("id"), EncodableValue(key)},
              {EncodableValue("px"),
               EncodableValue(EncodableList{
                   EncodableValue(static_cast<int32_t>(pr.left)),
                   EncodableValue(static_cast<int32_t>(pr.top)),
                   EncodableValue(static_cast<int32_t>(pr.right - pr.left)),
                   EncodableValue(static_cast<int32_t>(pr.bottom - pr.top))})},
              {EncodableValue("pw"), EncodableValue(pw)},
              {EncodableValue("ph"), EncodableValue(ph)},
              {EncodableValue("data"), EncodableValue(std::move(jpeg))},
              {EncodableValue("rect"),
               EncodableValue(EncodableList{
                   EncodableValue(static_cast<double>(r.left)),
                   EncodableValue(static_cast<double>(r.top)),
                   EncodableValue(static_cast<double>(r.right - r.left)),
                   EncodableValue(static_cast<double>(r.bottom - r.top))})}};
          if (kind != ScreenCapture::kJpeg) {
            // H.264: always the whole picture, no patch.
            e.erase(EncodableValue("px"));
            e[EncodableValue("v")] = EncodableValue("h264");
            e[EncodableValue("key")] =
                EncodableValue(kind == ScreenCapture::kVideoWhole);
          }
          return EmitFrame(key, std::move(e));
        },
        [hwnd]() {
          RECT r{0, 0, 0, 0};
          if (!IsWindow(hwnd) ||
              FAILED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS,
                                           &r, sizeof(r)))) {
            GetWindowRect(hwnd, &r);
          }
          return r;
        });
    cap->SetWindow(hwnd);
    cap->SetVideo(GetString(a, "codec", "") == "h264");
    cap->Start(GetInt(a, "maxWidth", 2560), 30);
    captures_[key] = std::move(cap);
    result->Success();
  } else if (name == "stopWindowCapture") {
    captures_.erase("w" + std::to_string(static_cast<int64_t>(GetDouble(a, "id", 0))));
    result->Success();
  } else if (name == "proxyShow" || name == "proxyFrame" ||
             name == "proxyClose" || name == "proxyAct") {
    if (!proxies_) {
      proxies_ = std::make_unique<ProxyWindows>(
          [this](EncodableMap e) { Emit(std::move(e)); },
          [this](POINT p) { return Inside(p, 16); },
          [this](double* x, double* y) { ToLayout(x, y); },
          [this](double* x, double* y) { ToPhysical(x, y); });
    }
    const std::string key = GetString(a, "key", "");
    if (name == "proxyClose") {
      proxies_->Close(key);
    } else if (name == "proxyAct") {
      proxies_->Act(key, GetString(a, "act", ""));
    } else if (name == "proxyFrame") {
      if (a) {
        auto it = a->find(EncodableValue("data"));
        if (it != a->end()) {
          if (auto d = std::get_if<std::vector<uint8_t>>(&it->second)) {
            int patch[4] = {0, 0, 0, 0};
            int size[2] = {0, 0};
            bool has_patch = false;
            auto pit = a->find(EncodableValue("patch"));
            auto sit = a->find(EncodableValue("size"));
            if (pit != a->end() && sit != a->end()) {
              auto pl = std::get_if<EncodableList>(&pit->second);
              auto sl = std::get_if<EncodableList>(&sit->second);
              if (pl && sl && pl->size() == 4 && sl->size() == 2) {
                has_patch = true;
                for (int k = 0; k < 4; k++) {
                  if (auto n = std::get_if<int32_t>(&(*pl)[k])) patch[k] = *n;
                }
                for (int k = 0; k < 2; k++) {
                  if (auto n = std::get_if<int32_t>(&(*sl)[k])) size[k] = *n;
                }
              }
            }
            if (GetString(a, "codec", "") == "h264") {
              // Video carries its picture size but never a patch.
              int vs[2] = {0, 0};
              auto vit = a->find(EncodableValue("size"));
              if (vit != a->end()) {
                if (auto sl = std::get_if<EncodableList>(&vit->second)) {
                  for (size_t k = 0; k < 2 && k < sl->size(); k++) {
                    if (auto n = std::get_if<int32_t>(&(*sl)[k])) vs[k] = *n;
                  }
                }
              }
              proxies_->Frame(key, *d, nullptr, vs[0], vs[1], true);
            } else {
              proxies_->Frame(key, *d, has_patch ? patch : nullptr, size[0],
                              size[1], false);
            }
          }
        }
      }
    } else {
      RECT r{0, 0, 0, 0};
      const EncodableList* l = nullptr;
      if (a) {
        auto it = a->find(EncodableValue("rect"));
        if (it != a->end()) l = std::get_if<EncodableList>(&it->second);
      }
      {
        if (l) {
          if (l->size() == 4) {
            double v[4];
            for (int k = 0; k < 4; k++) {
              const auto& x = (*l)[k];
              if (auto d = std::get_if<double>(&x)) {
                v[k] = *d;
              } else if (auto n = std::get_if<int32_t>(&x)) {
                v[k] = *n;
              } else {
                v[k] = 0;
              }
            }
            r = RECT{static_cast<LONG>(std::lround(v[0])),
                     static_cast<LONG>(std::lround(v[1])),
                     static_cast<LONG>(std::lround(v[0] + v[2])),
                     static_cast<LONG>(std::lround(v[1] + v[3]))};
          }
        }
      }
      const std::string title = GetString(a, "title", "");
      const int n = MultiByteToWideChar(CP_UTF8, 0, title.c_str(), -1, nullptr, 0);
      std::wstring wt(n > 0 ? n - 1 : 0, L'\0');
      if (n > 1) MultiByteToWideChar(CP_UTF8, 0, title.c_str(), -1, wt.data(), n);
      proxies_->Show(key, r, wt);
    }
    result->Success();
  } else if (name == "warpTo") {
    POINT p = Inside(POINT{static_cast<LONG>(GetDouble(a, "x", 0)),
                           static_cast<LONG>(GetDouble(a, "y", 0))});
    SetCursorPos(p.x, p.y);
    move_rest_x_ = move_rest_y_ = 0;
    inj_pos_ = p;
    inj_valid_ = true;
    inj_time_ = GetTickCount64();
    result->Success();
  } else if (name == "move") {
    InjectMove(GetDouble(a, "dx", 0), GetDouble(a, "dy", 0));
    result->Success();
  } else if (name == "button") {
    InjectButton(GetInt(a, "b", 0), GetBool(a, "d", false));
    result->Success();
  } else if (name == "wheel") {
    InjectWheel(GetDouble(a, "dx", 0), GetDouble(a, "dy", 0));
    result->Success();
  } else if (name == "key") {
    InjectKey(GetInt(a, "code", -1), GetBool(a, "d", false));
    result->Success();
  } else if (name == "checkPassword") {
    // Setup of "Lås upp med telefonen": is this really the Windows password
    // (before it is stored)? 0 = yes, else the Windows error.
    auto wide = [](const std::string& u) {
      std::wstring w;
      const int n = MultiByteToWideChar(CP_UTF8, 0, u.c_str(),
                                        static_cast<int>(u.size()), nullptr, 0);
      if (n > 0) {
        w.resize(static_cast<size_t>(n));
        MultiByteToWideChar(CP_UTF8, 0, u.c_str(), static_cast<int>(u.size()),
                            w.data(), n);
      }
      return w;
    };
    std::wstring user = wide(GetString(a, "user", ""));
    std::wstring domain = wide(GetString(a, "domain", ""));
    std::wstring pw = wide(GetString(a, "password", ""));
    HANDLE tok = nullptr;
    DWORD err = 0;
    if (LogonUserW(user.c_str(), domain.c_str(), pw.c_str(),
                   LOGON32_LOGON_INTERACTIVE, LOGON32_PROVIDER_DEFAULT, &tok)) {
      CloseHandle(tok);
    } else {
      err = GetLastError();
    }
    SecureZeroMemory(pw.data(), pw.size() * sizeof(wchar_t));
    result->Success(EncodableValue(static_cast<int32_t>(err)));
  } else if (name == "inputHelperRunning") {
    result->Success(EncodableValue(HelperRunning()));
  } else if (name == "typeText") {
    // As text, whatever the keyboard layout and app. On a thread of its
    // own: it waits for the app before restoring the clipboard.
    const std::string utf8 = GetString(a, "text", "");
    std::wstring text;
    const int n = MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                      static_cast<int>(utf8.size()), nullptr, 0);
    if (n > 0) {
      text.resize(static_cast<size_t>(n));
      MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                          static_cast<int>(utf8.size()), text.data(), n);
    }
    std::thread([text]() {
      // Pasted: put on the clipboard, Ctrl+V, then the clipboard back as it
      // was. Characters typed one by one come out garbled in some apps
      // (Windows 11 Notepad reads them later than they arrive).
      auto key = [](WORD vk, bool up) {
        INPUT in{};
        in.type = INPUT_KEYBOARD;
        in.ki.wVk = vk;
        in.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
        Inject(&in, 1);
      };
      std::wstring saved;
      bool had = false;
      bool ok = false;
      for (int tries = 0; tries < 10 && !ok; tries++) {
        if (OpenClipboard(nullptr)) {
          if (HANDLE old = GetClipboardData(CF_UNICODETEXT)) {
            if (auto* p = static_cast<const wchar_t*>(GlobalLock(old))) {
              saved = p;
              had = true;
              GlobalUnlock(old);
            }
          }
          std::wstring t;
          for (wchar_t c : text) {
            if (c == L'\n') t += L"\r\n";
            else if (c != L'\r') t += c;
          }
          const size_t bytes = (t.size() + 1) * sizeof(wchar_t);
          if (HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE, bytes)) {
            std::memcpy(GlobalLock(g), t.c_str(), bytes);
            GlobalUnlock(g);
            EmptyClipboard();
            ok = SetClipboardData(CF_UNICODETEXT, g) != nullptr;
            if (!ok) GlobalFree(g);
          }
          CloseClipboard();
        }
        if (!ok) Sleep(30);
      }
      if (!ok) return;
      key(VK_CONTROL, false);
      key('V', false);
      key('V', true);
      key(VK_CONTROL, true);
      // Give the app time to read it before the clipboard goes back.
      Sleep(400);
      if (OpenClipboard(nullptr)) {
        EmptyClipboard();
        if (had) {
          const size_t bytes = (saved.size() + 1) * sizeof(wchar_t);
          if (HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE, bytes)) {
            std::memcpy(GlobalLock(g), saved.c_str(), bytes);
            GlobalUnlock(g);
            if (!SetClipboardData(CF_UNICODETEXT, g)) GlobalFree(g);
          }
        }
        CloseClipboard();
      }
    }).detach();
    result->Success();
  } else {
    result->NotImplemented();
  }
}

bool InputController::Start() {
  if (hook_thread_.joinable() && !hooks_ok_) {
    // Installing failed last time: try again from scratch.
    PostThreadMessageW(hook_thread_id_, WM_QUIT, 0, 0);
    hook_thread_.join();
  }
  if (!hook_thread_.joinable()) {
    std::promise<bool> ready;
    std::future<bool> installed = ready.get_future();
    hook_thread_ = std::thread(&InputController::HookThread, this, &ready);
    hooks_ok_ = installed.get();
  }
  // Raw input tells us how hard the mouse pushes against a screen edge even
  // though the cursor itself is stopped there.
  RAWINPUTDEVICE rid{};
  rid.usUsagePage = 0x01;
  rid.usUsage = 0x02;
  rid.dwFlags = RIDEV_INPUTSINK;
  rid.hwndTarget = window_;
  RegisterRawInputDevices(&rid, 1, sizeof(rid));
  return hooks_ok_;
}

void InputController::HookThread(std::promise<bool>* ready) {
  hook_thread_id_ = GetCurrentThreadId();
  // Hooks must answer within LowLevelHooksTimeout even when the machine is
  // busy, or Windows drops them.
  SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL);
  MSG msg;
  // Create this thread's message queue so WM_QUIT can be posted to it.
  PeekMessageW(&msg, nullptr, WM_USER, WM_USER, PM_NOREMOVE);
  HINSTANCE inst = GetModuleHandle(nullptr);
  mouse_hook_ = SetWindowsHookExW(WH_MOUSE_LL, MouseProc, inst, 0);
  keyboard_hook_ = SetWindowsHookExW(WH_KEYBOARD_LL, KeyboardProc, inst, 0);
  ready->set_value(mouse_hook_ != nullptr && keyboard_hook_ != nullptr);
  // Hook callbacks are delivered while this loop waits for messages.
  while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
    DispatchMessageW(&msg);
  }
  if (mouse_hook_) UnhookWindowsHookEx(mouse_hook_);
  if (keyboard_hook_) UnhookWindowsHookEx(keyboard_hook_);
  mouse_hook_ = keyboard_hook_ = nullptr;
}

void InputController::Emit(EncodableMap event) {
  bool wake;
  {
    std::lock_guard<std::mutex> lock(queue_mu_);
    wake = queue_.empty();
    queue_.push_back(std::move(event));
  }
  if (wake) PostMessageW(window_, kEmitMessage, 0, 0);
}

bool InputController::EmitFrame(const std::string& id, EncodableMap event) {
  bool wake;
  {
    std::lock_guard<std::mutex> lock(queue_mu_);
    int pending = 0;
    for (const auto& e : queue_) {
      auto it = e.find(EncodableValue("id"));
      if (it != e.end()) {
        if (auto s = std::get_if<std::string>(&it->second)) {
          if (*s == id) pending++;
        }
      }
    }
    // (Video holds itself back, see ScreenCapture: dropping a piece of it
    // would cost a whole picture.)
    const bool video = event.count(EncodableValue("v")) > 0;
    if (pending >= (video ? 6 : 2)) return false;
    wake = queue_.empty();
    queue_.push_back(std::move(event));
  }
  if (wake) PostMessageW(window_, kEmitMessage, 0, 0);
  return true;
}

bool InputController::CachedVirtualRect(RECT* out) const {
  std::lock_guard<std::mutex> lock(vr_mu_);
  if (!vr_valid_) return false;
  *out = vr_cache_;
  return true;
}

void InputController::RefreshVirtualCache() {
  // Every virtual display that isn't another device's extra screen is off
  // limits for the cursor, also one that is not (yet) our stand-in.
  std::set<std::string> ext, ghosts;
  std::string dev;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : ext_devices_) ext.insert(kv.second);
    dev = virtual_device_;
  }
  for (const auto& v : VddDevices()) {
    const std::string n = Utf8(v.name.c_str());
    if (v.attached && ext.count(n) == 0) ghosts.insert(n);
  }
  if (!dev.empty()) ghosts.insert(dev);
  const std::vector<RECT> real = Monitors();
  {
    std::lock_guard<std::mutex> lock(vr_mu_);
    ghosts_ = std::move(ghosts);
    real_cache_ = real;
  }
  RECT r;
  const bool ok = VirtualRect(&r);
  double s = 1.0;
  if (ok) {
    UINT dx = 96, dy = 96;
    HMONITOR mon = MonitorFromPoint(POINT{r.left + 1, r.top + 1},
                                    MONITOR_DEFAULTTONULL);
    if (mon && SUCCEEDED(GetDpiForMonitor(mon, MDT_EFFECTIVE_DPI, &dx, &dy))) {
      s = std::max(1.0, dx / 96.0);
    }
  }
  std::lock_guard<std::mutex> lock(vr_mu_);
  vr_valid_ = ok;
  if (ok) vr_cache_ = r;
  vr_scale_ = s;
}

void InputController::ToLayout(double* x, double* y) const {
  RECT vr;
  double s;
  {
    std::lock_guard<std::mutex> lock(vr_mu_);
    if (!vr_valid_ || vr_scale_ < 1.01) return;
    vr = vr_cache_;
    s = vr_scale_;
  }
  if (*x >= vr.left && *x < vr.right && *y >= vr.top && *y < vr.bottom) {
    *x = vr.left + (*x - vr.left) / s;
    *y = vr.top + (*y - vr.top) / s;
  }
}

void InputController::ToPhysical(double* x, double* y) const {
  RECT vr;
  double s;
  {
    std::lock_guard<std::mutex> lock(vr_mu_);
    if (!vr_valid_ || vr_scale_ < 1.01) return;
    vr = vr_cache_;
    s = vr_scale_;
  }
  const double r = vr.left + (vr.right - vr.left) / s;
  const double b = vr.top + (vr.bottom - vr.top) / s;
  if (*x >= vr.left && *x < r && *y >= vr.top && *y < b) {
    *x = vr.left + (*x - vr.left) * s;
    *y = vr.top + (*y - vr.top) * s;
  }
}

void InputController::EmitEdge(POINT p, const char* src, bool inside) {
  double x = p.x, y = p.y;
  if (inside) ToLayout(&x, &y);
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("edge")},
                    {EncodableValue("x"), EncodableValue(x)},
                    {EncodableValue("y"), EncodableValue(y)},
                    {EncodableValue("src"), EncodableValue(src)}});
}

void InputController::DrainEvents() {
  std::deque<EncodableMap> events;
  {
    std::lock_guard<std::mutex> lock(queue_mu_);
    events.swap(queue_);
  }
  for (auto& e : events) {
    channel_->InvokeMethod("event",
                           std::make_unique<EncodableValue>(std::move(e)));
  }
}

// ---------------------------------------------------------------- capture

static bool AnyButtonDown();

void InputController::OnRawInput(LPARAM lparam) {
  if (remote_ || !armed_) return;
  RAWINPUT raw;
  UINT size = sizeof(raw);
  if (GetRawInputData(reinterpret_cast<HRAWINPUT>(lparam), RID_INPUT, &raw,
                      &size, sizeof(RAWINPUTHEADER)) == static_cast<UINT>(-1)) {
    return;
  }
  if (raw.header.dwType != RIM_TYPEMOUSE) return;
  // Injected input (e.g. us being controlled) has no device.
  if (raw.header.hDevice == nullptr) return;
  if (raw.data.mouse.usFlags & MOUSE_MOVE_ABSOLUTE) return;
  const LONG dx = raw.data.mouse.lLastX;
  const LONG dy = raw.data.mouse.lLastY;
  if (dx == 0 && dy == 0) return;
  POINT p;
  GetCursorPos(&p);
  POINT q;
  // Something is being dragged: it stays here (a window goes on to the
  // stand-in monitor; the mouse hook lets it through).
  if (AnyButtonDown()) return;
  if (PushedOver(p, dx, dy, &raw_gate_, &q)) {
    if (!EnterRemote(p)) return;
    EmitEdge(q, "local");
  }
}

void InputController::OnDisplayChange() {
  // Our own display changes broadcast WM_DISPLAYCHANGE straight back into
  // here: never nest, and give up after a few tries a minute.
  if (!ensuring_.exchange(true)) {
    const ULONGLONG now = GetTickCount64();
    ensure_times_.erase(
        std::remove_if(ensure_times_.begin(), ensure_times_.end(),
                       [now](ULONGLONG t) { return now - t > 60000; }),
        ensure_times_.end());
    // Only fixes count toward the limit (most display changes need none).
    if (ensure_times_.size() < 3 && EnsureRealScreen()) {
      ensure_times_.push_back(now);
    }
    ensuring_ = false;
  }
  // Our stand-in's name can change (the driver restarted): find it again.
  if (virtual_wanted_) {
    RECT r;
    if (!VirtualRect(&r)) {
      for (const auto& v : VddDevices()) {
        const std::string n = Utf8(v.name.c_str());
        std::lock_guard<std::mutex> lock(mu_);
        bool taken = false;
        for (const auto& kv : ext_devices_) taken = taken || kv.second == n;
        if (v.attached && !taken) {
          virtual_device_ = n;
          break;
        }
      }
    }
  }
  RefreshVirtualCache();
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("screens")}});
}

bool InputController::EnsureRealScreen() {
  const auto mons = AllMonitors();
  const MonitorEntry* real = nullptr;
  const MonitorEntry* primary = nullptr;
  bool any_virtual = false;
  for (const auto& m : mons) {
    const bool v = AdapterOf(m.device).find("Virtual Display") != std::string::npos;
    any_virtual = any_virtual || v;
    if (!v && !real) real = &m;
    if (m.primary) primary = &m;
  }
  if (!any_virtual) return false;
  if (!real) {
    // Only the virtual display is on ("second screen only"): turn the
    // real ones back on.
    SetDisplayConfig(0, nullptr, 0, nullptr, SDC_TOPOLOGY_EXTEND | SDC_APPLY);
    return true;
  }
  if (!primary || AdapterOf(primary->device).find("Virtual Display") ==
                      std::string::npos) {
    return false;
  }
  // The virtual display became the main one (taskbar, new windows and the
  // sign-in screen go there): make a real screen main again. The main
  // screen is the one at (0,0), so shift everything.
  const LONG sx = real->rect.left, sy = real->rect.top;
  for (const auto& m : mons) {
    DEVMODEW dm{};
    dm.dmSize = sizeof(dm);
    if (!EnumDisplaySettingsW(m.device.c_str(), ENUM_CURRENT_SETTINGS, &dm)) {
      continue;
    }
    dm.dmPosition.x = m.rect.left - sx;
    dm.dmPosition.y = m.rect.top - sy;
    dm.dmFields = DM_POSITION;
    DWORD flags = CDS_UPDATEREGISTRY | CDS_NORESET;
    if (&m == real) flags |= CDS_SET_PRIMARY;
    ChangeDisplaySettingsExW(m.device.c_str(), &dm, nullptr, flags, nullptr);
  }
  ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr);
  return true;
}

static bool AnyButtonDown() {
  for (int vk : {VK_LBUTTON, VK_RBUTTON, VK_MBUTTON}) {
    if (GetAsyncKeyState(vk) & 0x8000) return true;
  }
  return false;
}

// Whether the (logical) left button is physically down right now.
static bool LeftButtonDown() {
  const int vk = GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON;
  return (GetAsyncKeyState(vk) & 0x8000) != 0;
}

VOID CALLBACK InputController::FollowDrop(HWND, UINT, UINT_PTR id, DWORD) {
  KillTimer(nullptr, id);
  if (!g_instance || g_instance->remote_) return;
  const POINT at = g_instance->follow_at_;
  POINT cur = at;
  if (g_instance->EnterRemote(cur)) g_instance->EmitEdge(at, "local", true);
}

LRESULT CALLBACK InputController::MouseProc(int code, WPARAM wparam,
                                            LPARAM lparam) {
  // The cursor never stays on the stand-in monitor: entering it means
  // crossing to the other computer, otherwise it is held back.
  if (code == HC_ACTION && g_instance && !g_instance->remote_) {
    const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
    const bool local = !(m->flags & LLMHF_INJECTED);
    if (local) g_instance->own_move_ = GetTickCount64();
    if (local && wparam == WM_LBUTTONDOWN) g_instance->lbutton_ = true;
    if (local && wparam == WM_LBUTTONUP) {
      g_instance->lbutton_ = false;
      RECT vr;
      // Dropped a dragged window on the other computer: follow it there.
      if (g_instance->dragged_over_.exchange(false) && g_instance->armed_ &&
          g_instance->CachedVirtualRect(&vr) && PtInRect(&vr, m->pt)) {
        // Only follow a window that was really dropped there (not a text
        // selection or a slider): else back onto our own screens.
        HWND under = GetAncestor(WindowFromPoint(m->pt), GA_ROOT);
        RECT wr{};
        DWORD owner = 0;
        if (under) GetWindowThreadProcessId(under, &owner);
        wchar_t cls[64] = L"";
        if (under) GetClassNameW(under, cls, 64);
        // Ours only if it is a copy of the other computer's window being
        // dragged back there (not OmniDrop's own window).
        const bool ours_ok = wcscmp(cls, L"OmniDropRemoteWindow") == 0;
        const bool window_there = under &&
                                  (owner != GetCurrentProcessId() || ours_ok) &&
                                  GetWindowRect(under, &wr) &&
                                  PtInRect(&vr, POINT{(wr.left + wr.right) / 2,
                                                      (wr.top + wr.bottom) / 2});
        if (!window_there) {
          const POINT back = g_instance->Inside(m->pt);
          SetCursorPos(back.x, back.y);
          return CallNextHookEx(nullptr, code, wparam, lparam);
        }
        // Not now: the window's own drag still holds the button until this
        // release reaches it, and moving the cursor away (parking) would
        // drag the window right back onto our screens.
        g_instance->follow_at_ = m->pt;
        SetTimer(nullptr, 0, 60, &InputController::FollowDrop);
      }
    }
  }
  if (code == HC_ACTION && g_instance && !g_instance->remote_ &&
      wparam == WM_MOUSEMOVE) {
    const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
    RECT vr;
    // (A release missed while over there or during Ctrl+Alt+Del must not
    // leave it "held".)
    if (g_instance->lbutton_ && !LeftButtonDown()) g_instance->lbutton_ = false;
    if (!(m->flags & LLMHF_INJECTED) && g_instance->lbutton_ &&
        g_instance->armed_ && g_instance->CachedVirtualRect(&vr) &&
        PtInRect(&vr, m->pt)) {
      // Dragging (a window) onto the stand-in monitor: let it go there.
      g_instance->dragged_over_ = true;
      return CallNextHookEx(nullptr, code, wparam, lparam);
    }
    if (!(m->flags & LLMHF_INJECTED) && g_instance->CachedVirtualRect(&vr) &&
        PtInRect(&vr, m->pt)) {
      POINT cur;
      GetCursorPos(&cur);
      if (PtInRect(&vr, cur)) {
        // Already there: put there by the other computer using a shared
        // window, not a crossing. Our own mouse starts on our own screens.
        const POINT back = g_instance->Inside(cur);
        SetCursorPos(back.x, back.y);
        return 1;
      }
      // Up to the edge, and over it only when pushed (see EdgeGate).
      const POINT edge = g_instance->ClampToMonitors(m->pt);
      POINT q;
      if (g_instance->armed_ && !AnyButtonDown() &&
          g_instance->PushedOver(edge, m->pt.x - edge.x, m->pt.y - edge.y,
                                 &g_instance->hook_gate_, &q)) {
        if (g_instance->EnterRemote(cur)) g_instance->EmitEdge(q, "local");
      } else if (edge.x != cur.x || edge.y != cur.y) {
        SetCursorPos(edge.x, edge.y);
      }
      return 1;  // the cursor never stays on the stand-in monitor
    }
  }
  if (code == HC_ACTION && g_instance && g_instance->remote_) {
    const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
    if ((m->flags & LLMHF_INJECTED) && wparam == WM_MOUSEMOVE) {
      // The other computer uses a shared window here and moved the cursor:
      // our own motion now counts from where it is.
      std::lock_guard<std::mutex> lock(g_instance->mu_);
      g_instance->park_ = m->pt;
      g_instance->await_park_ = false;
    }
    if (!(m->flags & LLMHF_INJECTED) && g_instance->OnRemoteMouse(wparam, m)) {
      return 1;  // swallow: the other computer gets it
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

LRESULT CALLBACK InputController::KeyboardProc(int code, WPARAM wparam,
                                               LPARAM lparam) {
  if (code == HC_ACTION && g_instance && g_instance->remote_) {
    const auto* k = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lparam);
    if (!(k->flags & LLKHF_INJECTED) && g_instance->OnRemoteKey(wparam, k)) {
      return 1;
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

bool InputController::OnRemoteMouse(WPARAM msg, const MSLLHOOKSTRUCT* m) {
  // A button held down before crossing is released here, not over there.
  auto local_up = [this](int b) {
    std::lock_guard<std::mutex> lock(mu_);
    return local_buttons_.erase(b) > 0;
  };
  bool pass = false;
  auto btn = [this, &pass, &local_up](int b, bool down) {
    if (!down && local_up(b)) {
      pass = true;
      return;
    }
    Emit(EncodableMap{{EncodableValue("t"), EncodableValue("btn")},
                      {EncodableValue("b"), EncodableValue(b)},
                      {EncodableValue("d"), EncodableValue(down)}});
  };
  switch (msg) {
    case WM_MOUSEMOVE: {
      // The move is blocked, so the cursor stays parked; the difference is
      // the (accelerated) motion the user made.
      POINT park;
      double scale;
      {
        std::lock_guard<std::mutex> lock(mu_);
        park = park_;
        scale = park_scale_;
        if (await_park_) {
          // Moves already queued when we parked still hold the old edge
          // position and would send a jump of half a screen.
          const bool near_park = std::abs(m->pt.x - park.x) < 64 &&
                                 std::abs(m->pt.y - park.y) < 64;
          if (!near_park && GetTickCount64() - park_time_ < 200) break;
          await_park_ = false;
        }
        // The motion is counted from where the cursor really is. Moved by
        // something else (Windows centres it when the displays change), a
        // stale position would add the same big jump to every movement.
        POINT cur;
        if (GetCursorPos(&cur) && (cur.x != park.x || cur.y != park.y)) {
          park_ = park = cur;
        }
      }
      const double dx = (m->pt.x - park.x) / scale;
      const double dy = (m->pt.y - park.y) / scale;
      if (dx != 0 || dy != 0) {
        Emit(EncodableMap{{EncodableValue("t"), EncodableValue("move")},
                          {EncodableValue("dx"), EncodableValue(dx)},
                          {EncodableValue("dy"), EncodableValue(dy)}});
      }
      break;
    }
    case WM_LBUTTONDOWN: btn(0, true); break;
    case WM_LBUTTONUP: btn(0, false); break;
    case WM_RBUTTONDOWN: btn(1, true); break;
    case WM_RBUTTONUP: btn(1, false); break;
    case WM_MBUTTONDOWN: btn(2, true); break;
    case WM_MBUTTONUP: btn(2, false); break;
    case WM_XBUTTONDOWN:
    case WM_XBUTTONUP:
      btn(HIWORD(m->mouseData) == XBUTTON1 ? 3 : 4, msg == WM_XBUTTONDOWN);
      break;
    case WM_MOUSEWHEEL:
    case WM_MOUSEHWHEEL: {
      // 120 units per notch ≈ 40 pixels of scrolling.
      const double px = static_cast<short>(HIWORD(m->mouseData)) / 3.0;
      const bool horizontal = msg == WM_MOUSEHWHEEL;
      Emit(EncodableMap{{EncodableValue("t"), EncodableValue("wheel")},
                        {EncodableValue("dx"), EncodableValue(horizontal ? -px : 0.0)},
                        {EncodableValue("dy"), EncodableValue(horizontal ? 0.0 : px)}});
      break;
    }
  }
  return !pass;
}

bool InputController::OnRemoteKey(WPARAM msg, const KBDLLHOOKSTRUCT* k) {
  const bool down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
  {
    // Held before crossing: its auto-repeat is dropped and its release
    // stays here, so it can't get stuck on either computer.
    std::lock_guard<std::mutex> lock(mu_);
    if (local_keys_.count(k->vkCode)) {
      if (down) return true;
      local_keys_.erase(k->vkCode);
      return false;
    }
  }
  if (down && k->vkCode == VK_ESCAPE && CheckEscapeHatch()) return true;
  int scan = static_cast<int>(k->scanCode);
  if (k->vkCode == VK_NUMLOCK) {
    scan = 0x45;
  } else if (scan == 0) {
    scan = static_cast<int>(MapVirtualKeyW(k->vkCode, MAPVK_VK_TO_VSC_EX));
  } else if (k->flags & LLKHF_EXTENDED) {
    scan |= 0xE000;
  }
  if (scan == 0) return true;
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("key")},
                    {EncodableValue("code"), EncodableValue(scan)},
                    {EncodableValue("d"), EncodableValue(down)}});
  return true;
}

bool InputController::CheckEscapeHatch() {
  const ULONGLONG now = GetTickCount64();
  POINT back;
  {
    std::lock_guard<std::mutex> lock(mu_);
    esc_times_.erase(
        std::remove_if(esc_times_.begin(), esc_times_.end(),
                       [now](ULONGLONG t) { return now - t > 1000; }),
        esc_times_.end());
    esc_times_.push_back(now);
    if (esc_times_.size() < 3) return false;
    esc_times_.clear();
    back = left_at_;
  }
  StopRemote(back);
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("exit")}});
  return true;
}

bool InputController::EnterRemote(POINT left_at) {
  std::lock_guard<std::mutex> once(remote_mu_);
  if (remote_) return false;  // both the hook and raw input saw the crossing
  // What is physically held right now was pressed on this computer, so its
  // release must reach this computer too.
  std::set<DWORD> keys;
  std::set<int> buttons;
  const int kButtonVk[] = {VK_LBUTTON, VK_RBUTTON, VK_MBUTTON, VK_XBUTTON1,
                           VK_XBUTTON2};
  for (int b = 0; b < 5; b++) {
    if (GetAsyncKeyState(kButtonVk[b]) & 0x8000) buttons.insert(b);
  }
  for (int vk = 0x08; vk < 0xFF; vk++) {
    if (vk == VK_XBUTTON1 || vk == VK_XBUTTON2) continue;
    if (GetAsyncKeyState(vk) & 0x8000) keys.insert(static_cast<DWORD>(vk));
  }
  POINT cur;
  GetCursorPos(&cur);
  // Crossed by dropping a window on the stand-in: park on a real screen
  // (its scaling, and not over the dropped window).
  RECT vr;
  if (CachedVirtualRect(&vr) && PtInRect(&vr, cur)) cur = Inside(cur);
  HMONITOR mon = MonitorFromPoint(cur, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{sizeof(mi)};
  GetMonitorInfoW(mon, &mi);
  POINT park{(mi.rcMonitor.left + mi.rcMonitor.right) / 2,
             (mi.rcMonitor.top + mi.rcMonitor.bottom) / 2};
  const double scale = ScaleAt(park);
  {
    std::lock_guard<std::mutex> lock(mu_);
    left_at_ = left_at;
    park_ = park;
    park_scale_ = scale;
    await_park_ = true;
    park_time_ = GetTickCount64();
    local_keys_ = std::move(keys);
    local_buttons_ = std::move(buttons);
  }
  remote_ = true;
  SetCursorPos(park.x, park.y);
  if (!cursor_hidden_.exchange(true)) HideSystemCursors();
  return true;
}

void InputController::StopRemote(POINT at) {
  std::lock_guard<std::mutex> once(remote_mu_);
  remote_ = false;
  lbutton_ = LeftButtonDown();
  if (cursor_hidden_.exchange(false)) RestoreSystemCursors();
  POINT p = Inside(at);
  SetCursorPos(p.x, p.y);
}

// --------------------------------------------------------------- geometry

std::vector<RECT> InputController::Monitors() const {
  std::vector<RECT> out;
  const std::string dev = VirtualDevice();
  std::set<std::string> ext;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : ext_devices_) ext.insert(kv.second);
  }
  // Our own screens: not the stand-in, not extra screens shown on phones.
  // A virtual-display-driver monitor never is (also before Dart has said
  // which one is the stand-in: right after starting, it would otherwise
  // count as ours and make this computer look much bigger to the others).
  for (const auto& m : AllMonitors()) {
    const std::string d = Utf8(m.device.c_str());
    if (AdapterOf(m.device).find("Virtual Display") != std::string::npos) {
      continue;
    }
    if ((dev.empty() || d != dev) && ext.count(d) == 0) {
      out.push_back(m.rect);
    }
  }
  return out;
}

std::string InputController::VirtualDevice() const {
  std::lock_guard<std::mutex> lock(mu_);
  return virtual_device_;
}

std::string InputController::ResolveVirtual(bool enable,
                                            const std::string& chosen) {
  std::set<std::string> taken;
  {
    std::lock_guard<std::mutex> lock(mu_);
    for (const auto& kv : ext_devices_) taken.insert(kv.second);
  }
  const auto vdds = VddDevices();
  std::string dev;
  if (enable) {
    const VddDevice* best = nullptr;
    for (const auto& v : vdds) {
      if (taken.count(Utf8(v.name.c_str()))) continue;
      const bool is_chosen = Utf8(v.name.c_str()) == chosen;
      if (!best || (v.attached && !best->attached) ||
          (is_chosen && v.attached == best->attached)) {
        best = &v;
      }
    }
    if (best) {
      if (best->attached || AttachVdd(best->name)) {
        dev = Utf8(best->name.c_str());
      }
    } else if (vdds.empty()) {
      // Not our driver: a monitor the user picked (a dummy plug). Only if
      // it is there and not the main screen (the names get reused).
      for (const auto& m : AllMonitors()) {
        if (!m.primary && Utf8(m.device.c_str()) == chosen) dev = chosen;
      }
    }
  }
  {
    std::lock_guard<std::mutex> lock(mu_);
    virtual_device_ = dev;
  }
  // The driver's monitors nobody uses are off the desktop (also the spare
  // ones next to our stand-in).
  if (!dev.empty() || (!enable && !chosen.empty())) {
    for (const auto& v : vdds) {
      const std::string n = Utf8(v.name.c_str());
      if (v.attached && n != dev && taken.count(n) == 0) {
        DetachVdd(v.name);
      }
    }
  }
  return dev;
}

bool InputController::IsVirtual(HMONITOR mon) const {
  const std::string d = DeviceOf(mon);
  std::lock_guard<std::mutex> lock(vr_mu_);
  return ghosts_.count(d) > 0;
}

std::vector<RECT> InputController::CachedMonitors() const {
  {
    std::lock_guard<std::mutex> lock(vr_mu_);
    if (!real_cache_.empty()) return real_cache_;
  }
  return Monitors();
}

bool InputController::PushedOver(POINT at, double dx, double dy, EdgeGate* gate,
                                 POINT* enter) const {
  return EdgePush(at, dx, dy, enter) && gate->Push(dx, dy, gate != &inj_gate_);
}

bool EdgeGate::Push(double dx, double dy, bool timed) {
  const ULONGLONG now = GetTickCount64();
  if (now - last_ > 250) {
    sum_ = 0;
    since_ = now;
  }
  last_ = now;
  const bool sideways = std::abs(dx) >= std::abs(dy);
  sum_ += sideways ? std::abs(dx) : std::abs(dy);
  if (sum_ < (sideways ? 40 : 120)) return false;
  if (timed && now - since_ < (sideways ? 60u : 180u)) return false;
  last_ = 0;
  return true;
}

bool InputController::VirtualRect(RECT* out) const {
  const std::string dev = VirtualDevice();
  if (dev.empty()) return false;
  for (const auto& m : AllMonitors()) {
    if (Utf8(m.device.c_str()) == dev) {
      *out = m.rect;
      return true;
    }
  }
  return false;
}

POINT InputController::ClampToMonitors(POINT p) const {
  POINT best = p;
  double best_d = std::numeric_limits<double>::max();
  for (const RECT& r : CachedMonitors()) {
    POINT c{std::clamp(p.x, r.left, r.right - 1),
            std::clamp(p.y, r.top, r.bottom - 1)};
    const double d = std::hypot(double(c.x - p.x), double(c.y - p.y));
    if (d < best_d) {
      best_d = d;
      best = c;
    }
  }
  return best;
}

bool InputController::OnScreen(POINT p) const {
  HMONITOR mon = MonitorFromPoint(p, MONITOR_DEFAULTTONULL);
  return mon != nullptr && !IsVirtual(mon);
}

double InputController::ScaleAt(POINT p) const {
  UINT dx = 96, dy = 96;
  HMONITOR mon = MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST);
  if (FAILED(GetDpiForMonitor(mon, MDT_EFFECTIVE_DPI, &dx, &dy))) return 1.0;
  return dx / 96.0;
}

bool InputController::InPeer(POINT p, bool sideways) const {
  if (!armed_) return false;
  std::lock_guard<std::mutex> lock(mu_);
  for (RECT r : peer_rects_) {
    InflateRect(&r, sideways ? 3 : 0, sideways ? 0 : 3);
    if (PtInRect(&r, p)) return true;
  }
  return false;
}

// Straight across the edge the two screens share, and not from the corners
// of a screen: the clock, Start and "show desktop" are there.
bool InputController::EdgePush(POINT p, double dx, double dy,
                               POINT* enter) const {
  if (dx == 0 && dy == 0) return false;
  const bool sideways = std::abs(dx) >= std::abs(dy);
  const POINT q = sideways ? POINT{p.x + (dx > 0 ? 2 : -2), p.y}
                           : POINT{p.x, p.y + (dy > 0 ? 2 : -2)};
  if (OnScreen(q) || !InPeer(q, sideways)) return false;
  MONITORINFO mi{sizeof(mi)};
  HMONITOR mon = MonitorFromPoint(p, MONITOR_DEFAULTTONULL);
  if (mon && GetMonitorInfoW(mon, &mi)) {
    const RECT& r = mi.rcMonitor;
    const LONG off = sideways ? std::min(p.y - r.top, r.bottom - 1 - p.y)
                              : std::min(p.x - r.left, r.right - 1 - p.x);
    if (off < 12) return false;
  }
  *enter = q;
  return true;
}

POINT InputController::Inside(POINT p, int inset) const {
  POINT best = p;
  double best_d = std::numeric_limits<double>::max();
  for (RECT r : CachedMonitors()) {
    InflateRect(&r, -std::min<LONG>(inset, (r.right - r.left) / 2 - 1),
                -std::min<LONG>(inset, (r.bottom - r.top) / 2 - 1));
    POINT c{std::clamp(p.x, r.left, r.right - 1),
            std::clamp(p.y, r.top, r.bottom - 1)};
    const double d = std::hypot(double(c.x - p.x), double(c.y - p.y));
    if (d < best_d) {
      best_d = d;
      best = c;
    }
  }
  return best;
}

std::wstring InputController::VirtualDeviceW() const {
  const std::string dev = VirtualDevice();
  if (dev.empty()) return std::wstring();
  for (const auto& m : AllMonitors()) {
    if (Utf8(m.device.c_str()) == dev) return m.device;
  }
  return std::wstring();
}

// Sets the stand-in monitor's resolution, if the driver offers that mode.
bool InputController::SizeVirtual(DWORD w, DWORD h) {
  KeepCursor keep;
  const std::wstring dev = VirtualDeviceW();
  if (dev.empty() || w == 0 || h == 0) return false;
  DEVMODEW cur{};
  cur.dmSize = sizeof(cur);
  if (!EnumDisplaySettingsW(dev.c_str(), ENUM_CURRENT_SETTINGS, &cur)) {
    return false;
  }
  if (cur.dmPelsWidth == w && cur.dmPelsHeight == h) return true;
  DEVMODEW dm{};
  dm.dmSize = sizeof(dm);
  for (DWORD i = 0; EnumDisplaySettingsW(dev.c_str(), i, &dm); i++) {
    if (dm.dmPelsWidth == w && dm.dmPelsHeight == h) {
      dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT;
      return ChangeDisplaySettingsExW(dev.c_str(), &dm, nullptr,
                                      CDS_UPDATEREGISTRY, nullptr) ==
             DISP_CHANGE_SUCCESSFUL;
    }
    dm.dmSize = sizeof(dm);
  }
  return false;
}

namespace {

// Windows' per-monitor scale (Settings > Display > Scale) has no public
// API: this is the one Settings itself uses (DisplayConfig types -3/-4,
// steps relative to the recommended scale).
struct DpiScaleGet {
  DISPLAYCONFIG_DEVICE_INFO_HEADER header;
  INT32 min_rel;
  INT32 cur_rel;
  INT32 max_rel;
};
struct DpiScaleSet {
  DISPLAYCONFIG_DEVICE_INFO_HEADER header;
  INT32 rel;
};
const UINT32 kDpiSteps[] = {100, 125, 150, 175, 200, 225,
                            250, 300, 350, 400, 450, 500};

bool SetMonitorScale(const std::wstring& gdi, UINT32 percent) {
  int want = -1;
  for (int i = 0; i < 12; i++) {
    if (kDpiSteps[i] == percent) want = i;
  }
  UINT32 np = 0, nm = 0;
  if (want < 0 || GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &np,
                                              &nm) != ERROR_SUCCESS) {
    return false;
  }
  std::vector<DISPLAYCONFIG_PATH_INFO> paths(np);
  std::vector<DISPLAYCONFIG_MODE_INFO> modes(nm);
  if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &np, paths.data(), &nm,
                         modes.data(), nullptr) != ERROR_SUCCESS) {
    return false;
  }
  for (UINT32 i = 0; i < np; i++) {
    const auto& src = paths[i].sourceInfo;
    DISPLAYCONFIG_SOURCE_DEVICE_NAME name{};
    name.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
    name.header.size = sizeof(name);
    name.header.adapterId = src.adapterId;
    name.header.id = src.id;
    if (DisplayConfigGetDeviceInfo(&name.header) != ERROR_SUCCESS ||
        gdi != name.viewGdiDeviceName) {
      continue;
    }
    DpiScaleGet g{};
    g.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-3);
    g.header.size = sizeof(g);
    g.header.adapterId = src.adapterId;
    g.header.id = src.id;
    if (DisplayConfigGetDeviceInfo(&g.header) != ERROR_SUCCESS) return false;
    const int rel = want - std::abs(g.min_rel);
    if (rel < g.min_rel || rel > g.max_rel) return false;
    if (rel == g.cur_rel) return true;
    DpiScaleSet st{};
    st.header.type = static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(-4);
    st.header.size = sizeof(st);
    st.header.adapterId = src.adapterId;
    st.header.id = src.id;
    st.rel = rel;
    return DisplayConfigSetDeviceInfo(&st.header) == ERROR_SUCCESS;
  }
  return false;
}

}  // namespace

void InputController::SizeVirtualSharp(DWORD w, DWORD h, bool sharp) {
  KeepCursor keep;
  // Twice the pixels at 200 %: windows dragged there are drawn sharp for a
  // retina screen, and still take the other computer's size in the layout.
  if (sharp && SizeVirtual(w * 2, h * 2)) {
    const std::wstring dev = VirtualDeviceW();
    if (!dev.empty() && SetMonitorScale(dev, 200)) {
      RefreshVirtualCache();
      return;
    }
  }
  SizeVirtual(w, h);
  const std::wstring dev = VirtualDeviceW();
  if (!dev.empty()) SetMonitorScale(dev, 100);
  RefreshVirtualCache();
}

// ------------------------------------------------------------ extended screen

std::string InputController::ExtendStart(const std::string& id, int w,
                                         int h, double dpr) {
  if (w < 200 || h < 200) return "badsize";
  KeepCursor keep;
  ExtendStop(id);
  // A driver monitor that is neither the mouse-sharing stand-in nor
  // another device's extended screen.
  std::set<std::string> taken;
  {
    std::lock_guard<std::mutex> lock(mu_);
    taken.insert(virtual_device_);
    for (const auto& kv : ext_devices_) taken.insert(kv.second);
  }
  std::wstring dev;
  bool any = false;
  for (const auto& m : AllMonitors()) {
    if (AdapterOf(m.device).find("Virtual Display") == std::string::npos) {
      continue;
    }
    any = true;
    if (taken.count(Utf8(m.device.c_str())) == 0) {
      dev = m.device;
      break;
    }
  }
  if (dev.empty()) {
    // One that is not on the desktop right now: put it there.
    for (const auto& v : VddDevices()) {
      any = true;
      if (v.attached || taken.count(Utf8(v.name.c_str()))) continue;
      if (AttachVdd(v.name)) {
        dev = v.name;
        break;
      }
    }
  }
  if (!any) return "novdd";
  if (dev.empty()) {
    // Only taken by mouse sharing: say so, it can be switched off there.
    return taken.size() == 1 && !VirtualDevice().empty() ? "inuse" : "nofree";
  }
  const std::string dev8 = Utf8(dev.c_str());
  // Windows draws the driver's monitor at 100 %: aim for a size where
  // text is readable on the other device, then take the closest mode.
  const double k = std::clamp(dpr, 1.0, 1.5);
  const double tw = w / k, th = h / k;
  DEVMODEW dm{};
  dm.dmSize = sizeof(dm);
  DEVMODEW best{};
  double best_score = std::numeric_limits<double>::max();
  for (DWORD i = 0; EnumDisplaySettingsW(dev.c_str(), i, &dm); i++) {
    if (dm.dmPelsWidth > 0 && dm.dmPelsHeight > 0) {
      const double aspect = std::log((double(dm.dmPelsWidth) / dm.dmPelsHeight) / (tw / th));
      const double area = std::log((double(dm.dmPelsWidth) * dm.dmPelsHeight) / (tw * th));
      const double score = 4 * std::abs(aspect) + std::abs(area);
      if (score < best_score) {
        best_score = score;
        best = dm;
      }
    }
    dm.dmSize = sizeof(dm);
  }
  if (best_score < std::numeric_limits<double>::max()) {
    best.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT;
    ChangeDisplaySettingsExW(dev.c_str(), &best, nullptr, CDS_UPDATEREGISTRY,
                             nullptr);
  }
  {
    std::lock_guard<std::mutex> lock(mu_);
    ext_devices_[id] = dev8;
  }
  PlaceExtendedFree(dev);
  RefreshVirtualCache();
  return std::string();
}

void InputController::PlaceExtendedFree(const std::wstring& dev) {
  RECT me{};
  std::vector<RECT> real, blocked;
  for (const auto& m : AllMonitors()) {
    if (m.device == dev) {
      me = m.rect;
      continue;
    }
    blocked.push_back(m.rect);
    if (AdapterOf(m.device).find("Virtual Display") == std::string::npos) {
      if (m.primary) {
        real.insert(real.begin(), m.rect);
      } else {
        real.push_back(m.rect);
      }
    }
  }
  const LONG w = me.right - me.left, h = me.bottom - me.top;
  if (w <= 0 || h <= 0) return;
  {
    // Where the other computers are: the mouse must still get to them.
    std::lock_guard<std::mutex> lock(mu_);
    blocked.insert(blocked.end(), peer_rects_.begin(), peer_rects_.end());
  }
  for (const RECT& r : real) {
    const LONG cx = (r.left + r.right - w) / 2, cy = (r.top + r.bottom - h) / 2;
    for (const POINT& p : {POINT{cx, r.bottom}, POINT{r.right, cy},
                           POINT{r.left - w, cy}, POINT{cx, r.top - h}}) {
      const RECT at{p.x, p.y, p.x + w, p.y + h};
      const bool hit =
          std::any_of(blocked.begin(), blocked.end(), [&at](const RECT& b) {
            RECT x;
            return IntersectRect(&x, &at, &b) != FALSE;
          });
      if (hit) continue;
      PlaceDevice(dev, p.x, p.y);
      return;
    }
  }
}

bool InputController::PlaceExtended(const std::string& id, LONG x, LONG y) {
  std::string dev;
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = ext_devices_.find(id);
    if (it != ext_devices_.end()) dev = it->second;
  }
  for (const auto& m : AllMonitors()) {
    if (Utf8(m.device.c_str()) != dev) continue;
    if (m.rect.left == x && m.rect.top == y) return true;
    return PlaceDevice(m.device, x, y);
  }
  return false;
}

void InputController::ExtendStop(const std::string& id) {
  captures_.erase(id);
  std::string dev;
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = ext_devices_.find(id);
    if (it == ext_devices_.end()) return;
    dev = it->second;
    ext_devices_.erase(it);
    if (dev == virtual_device_) dev.clear();
  }
  for (const auto& v : VddDevices()) {
    if (v.attached && Utf8(v.name.c_str()) == dev) DetachVdd(v.name);
  }
  RefreshVirtualCache();
}

bool InputController::ExtRect(const std::string& id, RECT* out) const {
  std::string dev;
  {
    std::lock_guard<std::mutex> lock(mu_);
    auto it = ext_devices_.find(id);
    if (it != ext_devices_.end()) dev = it->second;
  }
  if (dev.empty()) return false;
  for (const auto& m : AllMonitors()) {
    if (Utf8(m.device.c_str()) == dev) {
      *out = m.rect;
      return true;
    }
  }
  return false;
}

// Moves the stand-in monitor in Windows' display arrangement.
bool InputController::PlaceVirtual(LONG x, LONG y) {
  return PlaceDevice(VirtualDeviceW(), x, y);
}

bool InputController::PlaceDevice(const std::wstring& dev, LONG x, LONG y) {
  KeepCursor keep;
  if (dev.empty()) return false;
  DEVMODEW dm{};
  dm.dmSize = sizeof(dm);
  if (!EnumDisplaySettingsW(dev.c_str(), ENUM_CURRENT_SETTINGS, &dm)) {
    return false;
  }
  dm.dmPosition.x = x;
  dm.dmPosition.y = y;
  dm.dmFields = DM_POSITION;
  if (ChangeDisplaySettingsExW(dev.c_str(), &dm, nullptr,
                               CDS_UPDATEREGISTRY | CDS_NORESET,
                               nullptr) != DISP_CHANGE_SUCCESSFUL) {
    return false;
  }
  return ChangeDisplaySettingsExW(nullptr, nullptr, nullptr, 0, nullptr) ==
         DISP_CHANGE_SUCCESSFUL;
}

// -------------------------------------------------------------- injection

void InputController::InjectMove(double dx, double dy) {
  POINT cur;
  const ULONGLONG now = GetTickCount64();
  if (inj_valid_ && now - inj_time_ < 250) {
    cur = inj_pos_;  // GetCursorPos may not have caught up with SendInput
  } else {
    GetCursorPos(&cur);
  }
  const double scale = ScaleAt(cur);
  move_rest_x_ += dx * scale;
  move_rest_y_ += dy * scale;
  const LONG ix = static_cast<LONG>(move_rest_x_);
  const LONG iy = static_cast<LONG>(move_rest_y_);
  move_rest_x_ -= ix;
  move_rest_y_ -= iy;
  POINT p{cur.x + ix, cur.y + iy};
  if (!OnScreen(p)) {
    const POINT want = p;
    p = ClampToMonitors(p);
    // Pushed off our screens: the computer with the mouse decides where the
    // cursor goes (back, on to another computer, or stays here).
    POINT q;
    if (!armed_) {
      EmitEdge(want, "inject");  // no layout known here
    } else if (!AnyButtonDown() && PushedOver(p, dx, dy, &inj_gate_, &q)) {
      EmitEdge(q, "inject");
    }
  }
  // Absolute coordinates are relative to the whole virtual desktop.
  RECT u;
  u.left = GetSystemMetrics(SM_XVIRTUALSCREEN);
  u.top = GetSystemMetrics(SM_YVIRTUALSCREEN);
  u.right = u.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
  u.bottom = u.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
  inj_pos_ = p;
  inj_valid_ = true;
  inj_time_ = now;
  // Windows maps n back to the pixel floor(n * size / 65536); rounding up
  // here makes that exactly p (the old 65535/(size-1) form could land one
  // pixel off, on the neighbouring monitor).
  const LONGLONG uw = std::max<LONG>(u.right - u.left, 1);
  const LONGLONG uh = std::max<LONG>(u.bottom - u.top, 1);
  INPUT in{};
  in.type = INPUT_MOUSE;
  in.mi.dx = static_cast<LONG>(((p.x - u.left) * 65536LL + uw - 1) / uw);
  in.mi.dy = static_cast<LONG>(((p.y - u.top) * 65536LL + uh - 1) / uh);
  in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  Inject(&in, 1);
}

namespace {

struct WindowScan {
  RECT stand;
  double scale;  // the stand-in's DPI scale: its pixels per layout unit
  DWORD me;
  EncodableList out;
};

BOOL CALLBACK ScanWindow(HWND hwnd, LPARAM data) {
  auto* s = reinterpret_cast<WindowScan*>(data);
  if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return TRUE;
  // Windows that belong to another one: only dialogs ("Save changes?"),
  // which would otherwise wait unseen.
  if (GetWindow(hwnd, GW_OWNER) != nullptr &&
      (GetWindowLongW(hwnd, GWL_STYLE) & WS_CAPTION) != WS_CAPTION) {
    return TRUE;
  }
  if (GetWindowLongW(hwnd, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) return TRUE;
  DWORD pid = 0;
  GetWindowThreadProcessId(hwnd, &pid);
  if (pid == s->me) return TRUE;
  BOOL cloaked = FALSE;
  DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked));
  if (cloaked) return TRUE;
  RECT r;
  if (FAILED(DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS, &r,
                                   sizeof(r)))) {
    GetWindowRect(hwnd, &r);
  }
  if (r.right - r.left < 40 || r.bottom - r.top < 40) return TRUE;
  // Partly on the stand-in is enough (a corner dragged over shows there).
  RECT both;
  if (!IntersectRect(&both, &s->stand, &r) || both.right - both.left < 32 ||
      both.bottom - both.top < 32) {
    return TRUE;
  }
  wchar_t title[256] = {0};
  GetWindowTextW(hwnd, title, 256);
  // In layout units: a window on a 200 % stand-in is twice its size in
  // pixels (drawn sharp), the same size for the computer it stands for.
  double x = r.left, y = r.top;
  double w = r.right - r.left, h = r.bottom - r.top;
  if (s->scale > 1.01) {
    MONITORINFO mi{sizeof(mi)};
    const bool on_stand =
        GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                        &mi) &&
        EqualRect(&mi.rcMonitor, &s->stand);
    if (on_stand) {
      w /= s->scale;
      h /= s->scale;
    }
    if (x >= s->stand.left && x < s->stand.right && y >= s->stand.top &&
        y < s->stand.bottom) {
      x = s->stand.left + (x - s->stand.left) / s->scale;
      y = s->stand.top + (y - s->stand.top) / s->scale;
    }
  }
  s->out.push_back(EncodableValue(EncodableMap{
      {EncodableValue("id"),
       EncodableValue(static_cast<int64_t>(reinterpret_cast<intptr_t>(hwnd)))},
      {EncodableValue("rect"),
       EncodableValue(EncodableList{EncodableValue(x), EncodableValue(y),
                                    EncodableValue(w), EncodableValue(h)})},
      {EncodableValue("title"), EncodableValue(Utf8(title))}}));
  return TRUE;
}

}  // namespace

// Normal windows whose middle lies on the stand-in monitor, i.e. that were
// dragged over to the other computer.
EncodableList InputController::StandInWindows() const {
  WindowScan s{};
  if (!VirtualRect(&s.stand)) return EncodableList();
  {
    std::lock_guard<std::mutex> lock(vr_mu_);
    s.scale = vr_valid_ && EqualRect(&vr_cache_, &s.stand) ? vr_scale_ : 1.0;
  }
  s.me = GetCurrentProcessId();
  EnumWindows(ScanWindow, reinterpret_cast<LPARAM>(&s));
  return s.out;
}

void InputController::InjectPointBy(double dx, double dy,
                                    const std::string& ext, bool home) {
  RECT er{};
  const bool has_ext = ExtRect(ext, &er);
  POINT cur;
  if (inj_valid_ && GetTickCount64() - inj_time_ < 250) {
    cur = inj_pos_;  // GetCursorPos may not have caught up with SendInput
  } else {
    GetCursorPos(&cur);
    move_rest_x_ = move_rest_y_ = 0;
  }
  if (home && has_ext && !PtInRect(&er, cur)) {
    cur = POINT{(er.left + er.right) / 2, (er.top + er.bottom) / 2};
  }
  move_rest_x_ += dx;
  move_rest_y_ += dy;
  const LONG ix = static_cast<LONG>(move_rest_x_);
  const LONG iy = static_cast<LONG>(move_rest_y_);
  const double rx = move_rest_x_ - ix, ry = move_rest_y_ - iy;
  const POINT want{cur.x + ix, cur.y + iy};
  POINT p = ClampToMonitors(want);
  if (has_ext) {
    const POINT q{std::clamp(want.x, er.left, er.right - 1),
                  std::clamp(want.y, er.top, er.bottom - 1)};
    if (std::hypot(double(q.x - want.x), double(q.y - want.y)) <=
        std::hypot(double(p.x - want.x), double(p.y - want.y))) {
      p = q;
    }
  }
  PutCursor(p);
  move_rest_x_ = rx;  // slow movement is made of parts of a pixel
  move_rest_y_ = ry;
}

bool InputController::InjectPoint(double x, double y, bool anywhere,
                                  bool window) {
  // Two that pull at one cursor make it jump back and forth: whoever sits
  // here goes first.
  if (window && !remote_ && GetTickCount64() - own_move_ < 500) return false;
  ToPhysical(&x, &y);
  const POINT want{static_cast<LONG>(std::lround(x)),
                   static_cast<LONG>(std::lround(y))};
  PutCursor(anywhere ? want : ClampToMonitors(want));
  return true;
}

void InputController::PutCursor(POINT p) {
  ProxyWindows::CursorPutAt(p);
  RECT u;
  u.left = GetSystemMetrics(SM_XVIRTUALSCREEN);
  u.top = GetSystemMetrics(SM_YVIRTUALSCREEN);
  u.right = u.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
  u.bottom = u.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
  inj_pos_ = p;
  inj_valid_ = true;
  inj_time_ = GetTickCount64();
  move_rest_x_ = move_rest_y_ = 0;
  const LONGLONG uw = std::max<LONG>(u.right - u.left, 1);
  const LONGLONG uh = std::max<LONG>(u.bottom - u.top, 1);
  INPUT in{};
  in.type = INPUT_MOUSE;
  in.mi.dx = static_cast<LONG>(((p.x - u.left) * 65536LL + uw - 1) / uw);
  in.mi.dy = static_cast<LONG>(((p.y - u.top) * 65536LL + uh - 1) / uh);
  in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  Inject(&in, 1);
}

void InputController::InjectButton(int b, bool down) {
  INPUT in{};
  in.type = INPUT_MOUSE;
  switch (b) {
    case 0: in.mi.dwFlags = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
    case 1: in.mi.dwFlags = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
    case 2: in.mi.dwFlags = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
    default:
      in.mi.dwFlags = down ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
      in.mi.mouseData = b == 3 ? XBUTTON1 : XBUTTON2;
  }
  Inject(&in, 1);
}

void InputController::InjectWheel(double dx, double dy) {
  wheel_rest_x_ += dx * 3.0;
  wheel_rest_y_ += dy * 3.0;
  const int ix = static_cast<int>(wheel_rest_x_);
  const int iy = static_cast<int>(wheel_rest_y_);
  wheel_rest_x_ -= ix;
  wheel_rest_y_ -= iy;
  if (iy != 0) {
    INPUT in{};
    in.type = INPUT_MOUSE;
    in.mi.dwFlags = MOUSEEVENTF_WHEEL;
    in.mi.mouseData = static_cast<DWORD>(iy);
    Inject(&in, 1);
  }
  if (ix != 0) {
    INPUT in{};
    in.type = INPUT_MOUSE;
    in.mi.dwFlags = MOUSEEVENTF_HWHEEL;
    in.mi.mouseData = static_cast<DWORD>(-ix);
    Inject(&in, 1);
  }
}

void InputController::InjectKey(int code, bool down) {
  if (code <= 0) return;
  INPUT in{};
  in.type = INPUT_KEYBOARD;
  in.ki.wScan = static_cast<WORD>(code & 0xFF);
  in.ki.dwFlags = KEYEVENTF_SCANCODE;
  if ((code & 0xFF00) == 0xE000) in.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
  if (!down) in.ki.dwFlags |= KEYEVENTF_KEYUP;
  Inject(&in, 1);
}
