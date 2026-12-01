#include "input_controller.h"

#include "vdd_installer.h"

#include <flutter/standard_method_codec.h>
#include <shellscalingapi.h>

#include <algorithm>
#include <cmath>
#include <limits>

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

}  // namespace

InputController::InputController(flutter::BinaryMessenger* messenger,
                                 HWND window)
    : window_(window) {
  g_instance = this;
  // In case a previous run crashed while the cursor was hidden.
  RestoreSystemCursors();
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
  if (mouse_hook_) UnhookWindowsHookEx(mouse_hook_);
  if (keyboard_hook_) UnhookWindowsHookEx(keyboard_hook_);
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
    if (armed_) {
      armed = EncodableList{
          EncodableValue(static_cast<double>(peer_rect_.left)),
          EncodableValue(static_cast<double>(peer_rect_.top)),
          EncodableValue(static_cast<double>(peer_rect_.right - peer_rect_.left)),
          EncodableValue(static_cast<double>(peer_rect_.bottom - peer_rect_.top))};
    }
    POINT cur;
    GetCursorPos(&cur);
    result->Success(EncodableValue(EncodableMap{
        {EncodableValue("hooks"), EncodableValue(mouse_hook_ != nullptr &&
                                                 keyboard_hook_ != nullptr)},
        {EncodableValue("peerRect"), EncodableValue(armed)},
        {EncodableValue("remote"), EncodableValue(remote_)},
        {EncodableValue("virtualDevice"), EncodableValue(virtual_device_)},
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
  } else if (name == "vddInstall" || name == "vddUninstall") {
    if (vdd_process_) {
      result->Success(EncodableValue(false));  // already running
      return;
    }
    std::wstring args = L"--uninstall-vdd";
    if (name == "vddInstall") {
      args = L"--install-vdd " + std::to_wstring(GetInt(a, "w", 0)) + L" " +
             std::to_wstring(GetInt(a, "h", 0));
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
    result->Success(EncodableValue(list));
  } else if (name == "virtualScreens") {
    EncodableList list;
    RECT r;
    if (VirtualRect(&r)) {
      list.push_back(EncodableValue(EncodableList{
          EncodableValue(static_cast<double>(r.left)),
          EncodableValue(static_cast<double>(r.top)),
          EncodableValue(static_cast<double>(r.right - r.left)),
          EncodableValue(static_cast<double>(r.bottom - r.top))}));
    }
    result->Success(EncodableValue(list));
  } else if (name == "setVirtual") {
    virtual_device_ =
        GetBool(a, "enable", false) ? GetString(a, "monitor", "") : std::string();
    // Match the other computer's size so the scale is 1:1.
    if (!virtual_device_.empty() && a) {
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
                SizeVirtual(static_cast<DWORD>(num((*wh)[0])),
                            static_cast<DWORD>(num((*wh)[1])));
              }
            }
          }
        }
      }
    }
    result->Success(EncodableValue(true));
    OnDisplayChange();
  } else if (name == "arm") {
    armed_ = false;
    if (a) {
      auto it = a->find(EncodableValue("rect"));
      if (it != a->end()) {
        if (auto l = std::get_if<EncodableList>(&it->second)) {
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
            peer_rect_ = RECT{static_cast<LONG>(std::lround(v[0])),
                              static_cast<LONG>(std::lround(v[1])),
                              static_cast<LONG>(std::lround(v[0] + v[2])),
                              static_cast<LONG>(std::lround(v[1] + v[3]))};
            armed_ = v[2] > 0 && v[3] > 0;
          }
        }
      }
    }
    result->Success();
  } else if (name == "unitScale") {
    result->Success(EncodableValue(ScaleAt(POINT{0, 0})));
  } else if (name == "stopRemote") {
    StopRemote(POINT{static_cast<LONG>(GetDouble(a, "x", 0)),
                     static_cast<LONG>(GetDouble(a, "y", 0))});
    result->Success();
  } else if (name == "warpTo") {
    POINT p = Inside(POINT{static_cast<LONG>(GetDouble(a, "x", 0)),
                           static_cast<LONG>(GetDouble(a, "y", 0))});
    SetCursorPos(p.x, p.y);
    move_rest_x_ = move_rest_y_ = 0;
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
  } else {
    result->NotImplemented();
  }
}

bool InputController::Start() {
  if (mouse_hook_) return true;
  HINSTANCE inst = GetModuleHandle(nullptr);
  mouse_hook_ = SetWindowsHookExW(WH_MOUSE_LL, MouseProc, inst, 0);
  keyboard_hook_ = SetWindowsHookExW(WH_KEYBOARD_LL, KeyboardProc, inst, 0);
  // Raw input tells us how hard the mouse pushes against a screen edge even
  // though the cursor itself is stopped there.
  RAWINPUTDEVICE rid{};
  rid.usUsagePage = 0x01;
  rid.usUsage = 0x02;
  rid.dwFlags = RIDEV_INPUTSINK;
  rid.hwndTarget = window_;
  RegisterRawInputDevices(&rid, 1, sizeof(rid));
  return mouse_hook_ != nullptr && keyboard_hook_ != nullptr;
}

void InputController::Emit(EncodableMap event) {
  channel_->InvokeMethod("event",
                         std::make_unique<EncodableValue>(std::move(event)));
}

// ---------------------------------------------------------------- capture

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
  if (EdgePush(p, dx, dy, &q)) {
    EnterRemote(p);
    Emit(EncodableMap{{EncodableValue("t"), EncodableValue("edge")},
                      {EncodableValue("x"), EncodableValue(double(q.x))},
                      {EncodableValue("y"), EncodableValue(double(q.y))},
                      {EncodableValue("src"), EncodableValue("local")}});
  }
}

void InputController::OnDisplayChange() {
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("screens")}});
}

LRESULT CALLBACK InputController::MouseProc(int code, WPARAM wparam,
                                            LPARAM lparam) {
  // The cursor never stays on the stand-in monitor: entering it means
  // crossing to the other computer, otherwise it is held back.
  if (code == HC_ACTION && g_instance && !g_instance->remote_ &&
      wparam == WM_MOUSEMOVE && !g_instance->virtual_device_.empty()) {
    const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
    RECT vr;
    if (!(m->flags & LLMHF_INJECTED) && g_instance->VirtualRect(&vr) &&
        PtInRect(&vr, m->pt)) {
      if (g_instance->armed_) {
        POINT cur;
        GetCursorPos(&cur);
        g_instance->EnterRemote(cur);
        g_instance->Emit(
            EncodableMap{{EncodableValue("t"), EncodableValue("edge")},
                         {EncodableValue("x"), EncodableValue(double(m->pt.x))},
                         {EncodableValue("y"), EncodableValue(double(m->pt.y))},
                         {EncodableValue("src"), EncodableValue("local")}});
      }
      return 1;  // the cursor never stays on the stand-in monitor
    }
  }
  if (code == HC_ACTION && g_instance && g_instance->remote_) {
    const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lparam);
    if (!(m->flags & LLMHF_INJECTED)) {
      g_instance->OnRemoteMouse(wparam, m);
      return 1;  // swallow: the other computer gets it
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

LRESULT CALLBACK InputController::KeyboardProc(int code, WPARAM wparam,
                                               LPARAM lparam) {
  if (code == HC_ACTION && g_instance && g_instance->remote_) {
    const auto* k = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lparam);
    if (!(k->flags & LLKHF_INJECTED)) {
      g_instance->OnRemoteKey(wparam, k);
      return 1;
    }
  }
  return CallNextHookEx(nullptr, code, wparam, lparam);
}

void InputController::OnRemoteMouse(WPARAM msg, const MSLLHOOKSTRUCT* m) {
  auto btn = [this](int b, bool down) {
    Emit(EncodableMap{{EncodableValue("t"), EncodableValue("btn")},
                      {EncodableValue("b"), EncodableValue(b)},
                      {EncodableValue("d"), EncodableValue(down)}});
  };
  switch (msg) {
    case WM_MOUSEMOVE: {
      // The move is blocked, so the cursor stays parked; the difference is
      // the (accelerated) motion the user made.
      const double dx = (m->pt.x - park_.x) / park_scale_;
      const double dy = (m->pt.y - park_.y) / park_scale_;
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
}

void InputController::OnRemoteKey(WPARAM msg, const KBDLLHOOKSTRUCT* k) {
  const bool down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
  if (down && k->vkCode == VK_ESCAPE && CheckEscapeHatch()) return;
  int scan = static_cast<int>(k->scanCode);
  if (k->vkCode == VK_NUMLOCK) {
    scan = 0x45;
  } else if (scan == 0) {
    scan = static_cast<int>(MapVirtualKeyW(k->vkCode, MAPVK_VK_TO_VSC_EX));
  } else if (k->flags & LLKHF_EXTENDED) {
    scan |= 0xE000;
  }
  if (scan == 0) return;
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("key")},
                    {EncodableValue("code"), EncodableValue(scan)},
                    {EncodableValue("d"), EncodableValue(down)}});
}

bool InputController::CheckEscapeHatch() {
  const ULONGLONG now = GetTickCount64();
  esc_times_.erase(std::remove_if(esc_times_.begin(), esc_times_.end(),
                                  [now](ULONGLONG t) { return now - t > 1000; }),
                   esc_times_.end());
  esc_times_.push_back(now);
  if (esc_times_.size() < 3) return false;
  esc_times_.clear();
  StopRemote(left_at_);
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("exit")}});
  return true;
}

void InputController::EnterRemote(POINT left_at) {
  remote_ = true;
  left_at_ = left_at;
  POINT cur;
  GetCursorPos(&cur);
  HMONITOR mon = MonitorFromPoint(cur, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{sizeof(mi)};
  GetMonitorInfoW(mon, &mi);
  park_.x = (mi.rcMonitor.left + mi.rcMonitor.right) / 2;
  park_.y = (mi.rcMonitor.top + mi.rcMonitor.bottom) / 2;
  park_scale_ = ScaleAt(park_);
  SetCursorPos(park_.x, park_.y);
  if (!cursor_hidden_) {
    HideSystemCursors();
    cursor_hidden_ = true;
  }
}

void InputController::StopRemote(POINT at) {
  remote_ = false;
  if (cursor_hidden_) {
    RestoreSystemCursors();
    cursor_hidden_ = false;
  }
  POINT p = Inside(at);
  SetCursorPos(p.x, p.y);
}

// --------------------------------------------------------------- geometry

std::vector<RECT> InputController::Monitors() const {
  std::vector<RECT> out;
  for (const auto& m : AllMonitors()) {
    if (virtual_device_.empty() || Utf8(m.device.c_str()) != virtual_device_) {
      out.push_back(m.rect);
    }
  }
  return out;
}

bool InputController::IsVirtual(HMONITOR mon) const {
  return !virtual_device_.empty() && DeviceOf(mon) == virtual_device_;
}

bool InputController::VirtualRect(RECT* out) const {
  if (virtual_device_.empty()) return false;
  for (const auto& m : AllMonitors()) {
    if (Utf8(m.device.c_str()) == virtual_device_) {
      *out = m.rect;
      return true;
    }
  }
  return false;
}

POINT InputController::ClampToMonitors(POINT p) const {
  POINT best = p;
  double best_d = std::numeric_limits<double>::max();
  for (const RECT& r : Monitors()) {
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

bool InputController::InPeer(POINT p) const {
  if (!armed_) return false;
  RECT r = peer_rect_;
  InflateRect(&r, 3, 3);
  return PtInRect(&r, p) != FALSE;
}

bool InputController::EdgePush(POINT p, double dx, double dy,
                               POINT* enter) const {
  POINT probes[4];
  int n = 0;
  if (dx > 0) probes[n++] = POINT{p.x + 2, p.y};
  if (dx < 0) probes[n++] = POINT{p.x - 2, p.y};
  if (dy > 0) probes[n++] = POINT{p.x, p.y + 2};
  if (dy < 0) probes[n++] = POINT{p.x, p.y - 2};
  for (int i = 0; i < n; i++) {
    if (!OnScreen(probes[i]) && InPeer(probes[i])) {
      *enter = probes[i];
      return true;
    }
  }
  return false;
}

POINT InputController::Inside(POINT p, int inset) const {
  POINT best = p;
  double best_d = std::numeric_limits<double>::max();
  for (RECT r : Monitors()) {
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
  if (virtual_device_.empty()) return std::wstring();
  for (const auto& m : AllMonitors()) {
    if (Utf8(m.device.c_str()) == virtual_device_) return m.device;
  }
  return std::wstring();
}

// Sets the stand-in monitor's resolution, if the driver offers that mode.
bool InputController::SizeVirtual(DWORD w, DWORD h) {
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

// Moves the stand-in monitor in Windows' display arrangement.
bool InputController::PlaceVirtual(LONG x, LONG y) {
  const std::wstring dev = VirtualDeviceW();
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
  GetCursorPos(&cur);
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
    if (InPeer(want)) {
      Emit(EncodableMap{{EncodableValue("t"), EncodableValue("edge")},
                        {EncodableValue("x"), EncodableValue(double(want.x))},
                        {EncodableValue("y"), EncodableValue(double(want.y))},
                        {EncodableValue("src"), EncodableValue("inject")}});
    }
  }
  // Absolute coordinates are relative to the whole virtual desktop.
  RECT u;
  u.left = GetSystemMetrics(SM_XVIRTUALSCREEN);
  u.top = GetSystemMetrics(SM_YVIRTUALSCREEN);
  u.right = u.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
  u.bottom = u.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
  INPUT in{};
  in.type = INPUT_MOUSE;
  in.mi.dx = MulDiv(p.x - u.left, 65535, std::max<LONG>(u.right - u.left - 1, 1));
  in.mi.dy = MulDiv(p.y - u.top, 65535, std::max<LONG>(u.bottom - u.top - 1, 1));
  in.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
  SendInput(1, &in, sizeof(INPUT));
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
  SendInput(1, &in, sizeof(INPUT));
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
    SendInput(1, &in, sizeof(INPUT));
  }
  if (ix != 0) {
    INPUT in{};
    in.type = INPUT_MOUSE;
    in.mi.dwFlags = MOUSEEVENTF_HWHEEL;
    in.mi.mouseData = static_cast<DWORD>(-ix);
    SendInput(1, &in, sizeof(INPUT));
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
  SendInput(1, &in, sizeof(INPUT));
}
