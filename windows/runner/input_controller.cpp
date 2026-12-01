#include "input_controller.h"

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

double Dist(double v, double lo, double hi) {
  return v < lo ? lo - v : (v > hi ? v - hi : 0);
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
    for (const RECT& r : Monitors()) {
      list.push_back(EncodableValue(EncodableList{
          EncodableValue(static_cast<double>(r.left)),
          EncodableValue(static_cast<double>(r.top)),
          EncodableValue(static_cast<double>(r.right - r.left)),
          EncodableValue(static_cast<double>(r.bottom - r.top))}));
    }
    result->Success(EncodableValue(list));
  } else if (name == "arm") {
    armed_.clear();
    if (a) {
      auto it = a->find(EncodableValue("sides"));
      if (it != a->end()) {
        if (auto l = std::get_if<EncodableList>(&it->second)) {
          for (const auto& v : *l) {
            if (auto s = std::get_if<std::string>(&v)) armed_.insert(*s);
          }
        }
      }
    }
    result->Success();
  } else if (name == "stopRemote") {
    StopRemote(GetString(a, "side", "right"), GetDouble(a, "pos", 0.5));
    result->Success();
  } else if (name == "warpEdge") {
    POINT p = EdgePoint(GetString(a, "side", "right"), GetDouble(a, "pos", 0.5));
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
  if (remote_ || armed_.empty()) return;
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
  std::string side;
  double pos;
  if (EdgePush(p, dx, dy, &side, &pos)) {
    EnterRemote();
    Emit(EncodableMap{{EncodableValue("t"), EncodableValue("edge")},
                      {EncodableValue("side"), EncodableValue(side)},
                      {EncodableValue("pos"), EncodableValue(pos)},
                      {EncodableValue("src"), EncodableValue("local")}});
  }
}

void InputController::OnDisplayChange() {
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("screens")}});
}

LRESULT CALLBACK InputController::MouseProc(int code, WPARAM wparam,
                                            LPARAM lparam) {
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
  StopRemote(armed_.empty() ? "right" : *armed_.begin(), 0.5);
  Emit(EncodableMap{{EncodableValue("t"), EncodableValue("exit")}});
  return true;
}

void InputController::EnterRemote() {
  remote_ = true;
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

void InputController::StopRemote(const std::string& side, double pos) {
  remote_ = false;
  if (cursor_hidden_) {
    RestoreSystemCursors();
    cursor_hidden_ = false;
  }
  POINT p = EdgePoint(side, pos);
  SetCursorPos(p.x, p.y);
}

// --------------------------------------------------------------- geometry

static BOOL CALLBACK CollectMonitor(HMONITOR mon, HDC, LPRECT, LPARAM data) {
  MONITORINFO mi{sizeof(mi)};
  if (GetMonitorInfoW(mon, &mi)) {
    reinterpret_cast<std::vector<RECT>*>(data)->push_back(mi.rcMonitor);
  }
  return TRUE;
}

std::vector<RECT> InputController::Monitors() const {
  std::vector<RECT> out;
  EnumDisplayMonitors(nullptr, nullptr, CollectMonitor,
                      reinterpret_cast<LPARAM>(&out));
  return out;
}

RECT InputController::Desktop() const {
  RECT r;
  r.left = GetSystemMetrics(SM_XVIRTUALSCREEN);
  r.top = GetSystemMetrics(SM_YVIRTUALSCREEN);
  r.right = r.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
  r.bottom = r.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
  return r;
}

bool InputController::OnScreen(POINT p) const {
  return MonitorFromPoint(p, MONITOR_DEFAULTTONULL) != nullptr;
}

double InputController::ScaleAt(POINT p) const {
  UINT dx = 96, dy = 96;
  HMONITOR mon = MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST);
  if (FAILED(GetDpiForMonitor(mon, MDT_EFFECTIVE_DPI, &dx, &dy))) return 1.0;
  return dx / 96.0;
}

double InputController::Fraction(POINT p, const std::string& side) const {
  RECT u = Desktop();
  double f = (side == "left" || side == "right")
                 ? double(p.y - u.top) / std::max<LONG>(u.bottom - u.top, 1)
                 : double(p.x - u.left) / std::max<LONG>(u.right - u.left, 1);
  return std::clamp(f, 0.0, 1.0);
}

bool InputController::EdgePush(POINT p, double dx, double dy, std::string* side,
                               double* pos) const {
  for (const std::string& s : armed_) {
    POINT probe = p;
    bool pushing = false;
    if (s == "right") {
      probe.x += 2;
      pushing = dx > 0;
    } else if (s == "left") {
      probe.x -= 2;
      pushing = dx < 0;
    } else if (s == "top") {
      probe.y -= 2;
      pushing = dy < 0;
    } else {
      probe.y += 2;
      pushing = dy > 0;
    }
    if (pushing && !OnScreen(probe)) {
      *side = s;
      *pos = Fraction(p, s);
      return true;
    }
  }
  return false;
}

POINT InputController::EdgePoint(const std::string& side, double pos,
                                 int inset) const {
  RECT u = Desktop();
  const bool horizontal = side == "left" || side == "right";
  const double target = horizontal ? u.top + pos * (u.bottom - u.top)
                                   : u.left + pos * (u.right - u.left);
  const RECT* best = nullptr;
  double best_d = std::numeric_limits<double>::max();
  std::vector<RECT> mons = Monitors();
  for (const RECT& r : mons) {
    bool touches = side == "right"  ? r.right >= u.right - 1
                   : side == "left" ? r.left <= u.left + 1
                   : side == "top"  ? r.top <= u.top + 1
                                    : r.bottom >= u.bottom - 1;
    if (!touches) continue;
    double d = horizontal ? Dist(target, r.top, r.bottom)
                          : Dist(target, r.left, r.right);
    if (d < best_d) {
      best_d = d;
      best = &r;
    }
  }
  RECT d = best ? *best : u;
  POINT p;
  if (horizontal) {
    p.y = static_cast<LONG>(std::clamp(target, double(d.top + 1), double(d.bottom - 2)));
    p.x = side == "right" ? d.right - inset : d.left + inset;
  } else {
    p.x = static_cast<LONG>(std::clamp(target, double(d.left + 1), double(d.right - 2)));
    p.y = side == "bottom" ? d.bottom - inset : d.top + inset;
  }
  return p;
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
    HMONITOR mon = MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST);
    MONITORINFO mi{sizeof(mi)};
    GetMonitorInfoW(mon, &mi);
    p.x = std::clamp(p.x, mi.rcMonitor.left, mi.rcMonitor.right - 1);
    p.y = std::clamp(p.y, mi.rcMonitor.top, mi.rcMonitor.bottom - 1);
    std::string side;
    double pos;
    if (EdgePush(p, dx, dy, &side, &pos)) {
      Emit(EncodableMap{{EncodableValue("t"), EncodableValue("edge")},
                        {EncodableValue("side"), EncodableValue(side)},
                        {EncodableValue("pos"), EncodableValue(pos)},
                        {EncodableValue("src"), EncodableValue("inject")}});
    }
  }
  RECT u = Desktop();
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
