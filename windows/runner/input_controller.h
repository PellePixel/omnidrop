#ifndef RUNNER_INPUT_CONTROLLER_H_
#define RUNNER_INPUT_CONTROLLER_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <map>
#include <memory>
#include <set>
#include <string>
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

 private:
  static LRESULT CALLBACK MouseProc(int code, WPARAM wparam, LPARAM lparam);
  static LRESULT CALLBACK KeyboardProc(int code, WPARAM wparam, LPARAM lparam);

  void HandleCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  bool Start();
  void Emit(flutter::EncodableMap event);

  void OnRemoteMouse(WPARAM msg, const MSLLHOOKSTRUCT* m);
  void OnRemoteKey(WPARAM msg, const KBDLLHOOKSTRUCT* k);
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

  void InjectMove(double dx, double dy);
  void InjectButton(int b, bool down);
  void InjectWheel(double dx, double dy);
  void InjectKey(int code, bool down);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_;
  HHOOK mouse_hook_ = nullptr;
  HHOOK keyboard_hook_ = nullptr;
  // The other computer's desktop placed on ours (physical pixels).
  bool armed_ = false;
  RECT peer_rect_{0, 0, 0, 0};
  POINT left_at_{0, 0};  // where the cursor left for the other computer
  // Device name (\\.\DISPLAYn) of the monitor standing in for the other
  // computer, e.g. from a virtual display driver. Empty = none.
  std::string virtual_device_;
  HANDLE vdd_process_ = nullptr;  // elevated driver install in progress
  bool remote_ = false;
  bool cursor_hidden_ = false;
  POINT park_{0, 0};
  double park_scale_ = 1.0;
  std::vector<ULONGLONG> esc_times_;
  double move_rest_x_ = 0, move_rest_y_ = 0;
  double wheel_rest_x_ = 0, wheel_rest_y_ = 0;
};

#endif  // RUNNER_INPUT_CONTROLLER_H_
