#ifndef RUNNER_INPUT_CONTROLLER_H_
#define RUNNER_INPUT_CONTROLLER_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include "proxy_window.h"
#include "screen_capture.h"

#include <atomic>
#include <deque>
#include <future>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

// How hard the cursor must be pushed against an edge to go over to the
// other computer. Sideways a light push; up and down (the taskbar, title
// bars and menus are there) a firm one that lasts a moment.
// The same numbers are in macos/Runner/MainFlutterWindow.swift.
class EdgeGate {
 public:
  // [timed] false: moves from another computer come in bursts over the
  // network, so only how far counts, not for how long.
  bool Push(double dx, double dy, bool timed);

 private:
  double sum_ = 0;
  ULONGLONG since_ = 0;
  ULONGLONG last_ = 0;
};

// Captures the local mouse/keyboard when the cursor leaves the screen towards
// the other computer, and injects input coming from it.
class InputController {
 public:
  InputController(flutter::BinaryMessenger* messenger, HWND window);
  ~InputController();

  // Forwarded from the top-level window procedure.
  void OnRawInput(LPARAM lparam);
  void OnDisplayChange();
  // A real screen must stay on and be the main one: the virtual display
  // must never leave the user looking at a black screen.
  bool EnsureRealScreen();  // true if it had to fix something

  // Posted to the window when events from the hook thread are waiting;
  // the window procedure then calls DrainEvents() on the platform thread.
  static constexpr UINT kEmitMessage = WM_APP + 0x4F44;
  void DrainEvents();

 private:
  static LRESULT CALLBACK MouseProc(int code, WPARAM wparam, LPARAM lparam);
  // A window was dropped on the stand-in: cross after Windows has let go.
  static VOID CALLBACK FollowDrop(HWND, UINT, UINT_PTR id, DWORD);
  POINT follow_at_{0, 0};
  static LRESULT CALLBACK KeyboardProc(int code, WPARAM wparam, LPARAM lparam);

  void HandleCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  bool Start();
  void HookThread(std::promise<bool>* ready);
  // Thread-safe: queued and delivered to Dart on the platform thread.
  void Emit(flutter::EncodableMap event);
  // Queues a captured picture unless two from the same capture are still
  // waiting (Dart is behind): then false, and the capture sends a whole one
  // next instead of letting the queue grow.
  bool EmitFrame(const std::string& id, flutter::EncodableMap event);
  // The stand-in monitor's rectangle, cached: the mouse hook must stay
  // cheap or Windows silently removes it.
  bool CachedVirtualRect(RECT* out) const;
  void RefreshVirtualCache();
  // The stand-in monitor may run at 200 % (twice the other computer's
  // pixels, so windows there are drawn sharp for its retina screen). Dart
  // works in "layout" units, where it is the other computer's size: these
  // convert a point between that and our physical pixels.
  void ToLayout(double* x, double* y) const;
  void ToPhysical(double* x, double* y) const;
  // [inside]: a point well inside the stand-in (a window dropped there),
  // converted to layout units. Crossings at its edge are not: along the
  // border they are where the cursor left our own screen.
  void EmitEdge(POINT p, const char* src, bool inside = false);
  // Sets the stand-in to [w]x[h] layout units; [sharp]: at 200 % (twice
  // the pixels) when the driver has that size.
  void SizeVirtualSharp(DWORD w, DWORD h, bool sharp);

  // Return true to swallow the event (it goes to the other computer).
  bool OnRemoteMouse(WPARAM msg, const MSLLHOOKSTRUCT* m);
  bool OnRemoteKey(WPARAM msg, const KBDLLHOOKSTRUCT* k);
  bool CheckEscapeHatch();

  // False if already controlling the other computer.
  bool EnterRemote(POINT left_at);
  void StopRemote(POINT at);

  std::vector<RECT> Monitors() const;  // real ones (not the stand-in)
  bool IsVirtual(HMONITOR mon) const;
  bool VirtualRect(RECT* out) const;
  POINT ClampToMonitors(POINT p) const;
  bool OnScreen(POINT p) const;
  double ScaleAt(POINT p) const;
  bool InPeer(POINT p, bool sideways) const;
  // At the edge towards another computer, and pushed hard enough.
  bool PushedOver(POINT at, double dx, double dy, EdgeGate* gate,
                  POINT* enter) const;
  // Picks the stand-in monitor (and puts it on the desktop), or with
  // [enable] off takes the driver's monitors off it. Returns its name.
  std::string ResolveVirtual(bool enable, const std::string& chosen);
  std::vector<RECT> CachedMonitors() const;  // Monitors(), cheap
  bool EdgePush(POINT p, double dx, double dy, POINT* enter) const;
  POINT Inside(POINT p, int inset = 3) const;
  bool PlaceVirtual(LONG x, LONG y);
  bool SizeVirtual(DWORD w, DWORD h);
  std::wstring VirtualDeviceW() const;
  std::string VirtualDevice() const;
  // Extended screen: the virtual display driver's monitor, shown on another
  // device. Returns an error to show there, or empty on success.
  std::string ExtendStart(const std::string& id, int w, int h, double dpr);
  void ExtendStop(const std::string& id);
  bool ExtRect(const std::string& id, RECT* out) const;

  void InjectMove(double dx, double dy);
  // Absolute (screen viewer). [anywhere]: also onto the stand-in monitor.
  // [window]: from a copy of one of our windows; false = ignored because
  // our own mouse is being used.
  bool InjectPoint(double x, double y, bool anywhere = false,
                   bool window = false);
  // Relative (a phone used as a touchpad): over our own monitors and the
  // extra screen of device [ext].
  void InjectPointBy(double dx, double dy, const std::string& ext, bool home);
  void PutCursor(POINT p);
  bool PlaceDevice(const std::wstring& dev, LONG x, LONG y);
  bool PlaceExtended(const std::string& id, LONG x, LONG y);
  // Next to our monitors where no other monitor or computer is.
  void PlaceExtendedFree(const std::wstring& dev);
  flutter::EncodableList StandInWindows() const;
  void InjectButton(int b, bool down);
  void InjectWheel(double dx, double dy);
  void InjectKey(int code, bool down);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_;

  // The low-level hooks live on their own thread with its own message loop.
  // On the platform thread they were silently removed by Windows whenever
  // that thread stalled for ~300 ms (display mode changes, UAC prompts,
  // clipboard reads), after which the mouse no longer crossed over.
  std::thread hook_thread_;
  DWORD hook_thread_id_ = 0;
  std::atomic<bool> hooks_ok_{false};
  HHOOK mouse_hook_ = nullptr;     // touched only on the hook thread
  HHOOK keyboard_hook_ = nullptr;  // touched only on the hook thread

  std::mutex queue_mu_;
  std::deque<flutter::EncodableMap> queue_;

  // Shared between the platform thread and the hook thread.
  mutable std::mutex mu_;  // guards the fields below that aren't atomic
  std::atomic<bool> armed_{false};
  std::atomic<bool> remote_{false};
  // When our own mouse last moved our own cursor.
  std::atomic<ULONGLONG> own_move_{0};
  std::atomic<bool> cursor_hidden_{false};
  // The other computers' desktops placed on ours (physical pixels).
  std::vector<RECT> peer_rects_;
  POINT left_at_{0, 0};  // where the cursor left for the other computer
  // Device name (\\.\DISPLAYn) of the monitor standing in for the other
  // computer, e.g. from a virtual display driver. Empty = none.
  std::string virtual_device_;
  std::atomic<bool> virtual_wanted_{false};
  EdgeGate raw_gate_;   // platform thread
  EdgeGate hook_gate_;  // hook thread
  EdgeGate inj_gate_;   // platform thread
  // Extended screens: other device's id -> monitor device name.
  std::map<std::string, std::string> ext_devices_;
  POINT park_{0, 0};
  double park_scale_ = 1.0;
  // Moves still computed from before the cursor was parked are dropped.
  bool await_park_ = false;
  ULONGLONG park_time_ = 0;
  std::vector<ULONGLONG> esc_times_;
  // Keys/buttons held when control went to the other computer: their
  // release still belongs to this one, or they would stay stuck here.
  std::set<DWORD> local_keys_;
  std::set<int> local_buttons_;

  HANDLE vdd_process_ = nullptr;  // elevated driver install in progress

  // Screen sharing (someone is watching this PC).
  // "desk" (whole desktop) and one per extended screen (device id).
  std::map<std::string, std::unique_ptr<ScreenCapture>> captures_;
  // Other computers' windows shown here.
  std::unique_ptr<ProxyWindows> proxies_;
  mutable std::mutex vr_mu_;
  RECT vr_cache_{0, 0, 0, 0};
  bool vr_valid_ = false;
  std::set<std::string> ghosts_;  // virtual displays: no place for the cursor
  std::vector<RECT> real_cache_;
  double vr_scale_ = 1.0;  // the stand-in's DPI scale (1 or 2)
  std::mutex remote_mu_;  // EnterRemote / StopRemote one at a time
  std::atomic<bool> ensuring_{false};
  std::vector<ULONGLONG> ensure_times_;
  // Local left button held / a drag went onto the stand-in monitor (the
  // window being dragged goes to the other computer).
  std::atomic<bool> lbutton_{false};
  std::atomic<bool> dragged_over_{false};

  // Platform thread only.
  double move_rest_x_ = 0, move_rest_y_ = 0;
  double wheel_rest_x_ = 0, wheel_rest_y_ = 0;
  // Where our injected moves have put the cursor. GetCursorPos lags behind
  // SendInput, so reading it back for every move loses or repeats motion.
  bool inj_valid_ = false;
  POINT inj_pos_{0, 0};
  ULONGLONG inj_time_ = 0;
};

#endif  // RUNNER_INPUT_CONTROLLER_H_
