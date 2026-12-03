#ifndef RUNNER_INPUT_CONTROLLER_H_
#define RUNNER_INPUT_CONTROLLER_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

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

// Captures the local mouse/keyboard when the cursor leaves the screen towards
// the other computer, and injects input coming from it.
class InputController {
 public:
  InputController(flutter::BinaryMessenger* messenger, HWND window);
  ~InputController();

  // Forwarded from the top-level window procedure.
  void OnRawInput(LPARAM lparam);
  void OnDisplayChange();

  // Posted to the window when events from the hook thread are waiting;
  // the window procedure then calls DrainEvents() on the platform thread.
  static constexpr UINT kEmitMessage = WM_APP + 0x4F44;
  void DrainEvents();

 private:
  static LRESULT CALLBACK MouseProc(int code, WPARAM wparam, LPARAM lparam);
  static LRESULT CALLBACK KeyboardProc(int code, WPARAM wparam, LPARAM lparam);

  void HandleCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  bool Start();
  void HookThread(std::promise<bool>* ready);
  // Thread-safe: queued and delivered to Dart on the platform thread.
  void Emit(flutter::EncodableMap event);

  // Return true to swallow the event (it goes to the other computer).
  bool OnRemoteMouse(WPARAM msg, const MSLLHOOKSTRUCT* m);
  bool OnRemoteKey(WPARAM msg, const KBDLLHOOKSTRUCT* k);
  bool CheckEscapeHatch();

  void EnterRemote(POINT left_at);
  void StopRemote(POINT at);

  std::vector<RECT> Monitors() const;  // real ones (not the stand-in)
  bool IsVirtual(HMONITOR mon) const;
  bool VirtualRect(RECT* out) const;
  POINT ClampToMonitors(POINT p) const;
  bool OnScreen(POINT p) const;
  double ScaleAt(POINT p) const;
  bool InPeer(POINT p) const;
  bool EdgePush(POINT p, double dx, double dy, POINT* enter) const;
  POINT Inside(POINT p, int inset = 3) const;
  bool PlaceVirtual(LONG x, LONG y);
  bool SizeVirtual(DWORD w, DWORD h);
  std::wstring VirtualDeviceW() const;
  std::string VirtualDevice() const;
  // Extended screen: the virtual display driver's monitor, shown on another
  // device. Returns an error to show there, or empty on success.
  std::string ExtendStart(int w, int h, double dpr);
  void ExtendStop();
  bool ExtRect(RECT* out) const;

  void InjectMove(double dx, double dy);
  void InjectPoint(double x, double y);  // absolute (screen viewer)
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
  std::atomic<bool> cursor_hidden_{false};
  // The other computers' desktops placed on ours (physical pixels).
  std::vector<RECT> peer_rects_;
  POINT left_at_{0, 0};  // where the cursor left for the other computer
  // Device name (\\.\DISPLAYn) of the monitor standing in for the other
  // computer, e.g. from a virtual display driver. Empty = none.
  std::string virtual_device_;
  // Device name of the monitor used as extended screen. Empty = none.
  std::string ext_device_;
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
  std::unique_ptr<ScreenCapture> capture_;
  std::atomic<bool> capture_ext_{false};  // capture only the extended screen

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
