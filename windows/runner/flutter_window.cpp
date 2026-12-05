#include "flutter_window.h"
#include "utils.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

namespace {

std::string WideToUtf8(const std::wstring& w) {
  if (w.empty()) return std::string();
  int len = WideCharToMultiByte(CP_UTF8, 0, w.c_str(),
                                static_cast<int>(w.size()), nullptr, 0,
                                nullptr, nullptr);
  std::string s(len, '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()),
                      s.data(), len, nullptr, nullptr);
  return s;
}

// Paths of files/folders copied in Explorer (CF_HDROP).
flutter::EncodableList ClipboardFilePaths() {
  flutter::EncodableList paths;
  if (!OpenClipboard(nullptr)) return paths;
  HANDLE handle = GetClipboardData(CF_HDROP);
  if (handle) {
    HDROP drop = static_cast<HDROP>(GlobalLock(handle));
    if (drop) {
      UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
      for (UINT i = 0; i < count; i++) {
        UINT len = DragQueryFileW(drop, i, nullptr, 0);
        std::wstring path(len + 1, L'\0');
        DragQueryFileW(drop, i, path.data(), len + 1);
        path.resize(len);
        paths.push_back(flutter::EncodableValue(WideToUtf8(path)));
      }
      GlobalUnlock(handle);
    }
  }
  CloseClipboard();
  return paths;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "omnidrop/window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        bool on = false;
        if (const auto* args =
                std::get_if<flutter::EncodableMap>(call.arguments())) {
          auto it = args->find(flutter::EncodableValue("on"));
          if (it != args->end()) {
            if (const auto* b = std::get_if<bool>(&it->second)) on = *b;
          }
        }
        if (call.method_name() == "pip") {
          SetPip(on);
          result->Success();
        } else if (call.method_name() == "fullscreen") {
          SetFullscreen(on);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });

  clipboard_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "omnidrop/clipboard",
          &flutter::StandardMethodCodec::GetInstance());
  clipboard_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "filePaths") {
          result->Success(flutter::EncodableValue(ClipboardFilePaths()));
        } else {
          result->NotImplemented();
        }
      });
  input_ = std::make_unique<InputController>(
      flutter_controller_->engine()->messenger(), GetHandle());

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  input_ = nullptr;
  window_channel_ = nullptr;
  clipboard_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (input_) {
    if (message == InputController::kEmitMessage) {
      input_->DrainEvents();
      return 0;
    }
    if (message == WM_INPUT) input_->OnRawInput(lparam);
    if (message == WM_DISPLAYCHANGE) input_->OnDisplayChange();
  }

  if (message == WM_CLOSE) ExitTrace("main window WM_CLOSE");
  if (message == WM_QUERYENDSESSION) ExitTrace("WM_QUERYENDSESSION");
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

// A small always-on-top window in the corner of the current monitor.
void FlutterWindow::SetPip(bool on) {
  HWND hwnd = GetHandle();
  if (!hwnd || on == pip_) return;
  if (on) {
    if (full_) SetFullscreen(false);
    GetWindowRect(hwnd, &saved_rect_);
    MONITORINFO mi{sizeof(mi)};
    GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi);
    const UINT dpi = GetDpiForWindow(hwnd);
    const int w = MulDiv(480, dpi, 96), h = MulDiv(300, dpi, 96);
    const int margin = MulDiv(16, dpi, 96);
    SetWindowPos(hwnd, HWND_TOPMOST, mi.rcWork.right - w - margin,
                 mi.rcWork.bottom - h - margin, w, h, SWP_SHOWWINDOW);
  } else {
    SetWindowPos(hwnd, HWND_NOTOPMOST, saved_rect_.left, saved_rect_.top,
                 saved_rect_.right - saved_rect_.left,
                 saved_rect_.bottom - saved_rect_.top, SWP_SHOWWINDOW);
  }
  pip_ = on;
}

// Borderless window covering the whole monitor.
void FlutterWindow::SetFullscreen(bool on) {
  HWND hwnd = GetHandle();
  if (!hwnd || on == full_) return;
  if (on) {
    if (pip_) SetPip(false);
    GetWindowRect(hwnd, &saved_rect_);
    saved_style_ = GetWindowLongPtrW(hwnd, GWL_STYLE);
    MONITORINFO mi{sizeof(mi)};
    GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi);
    SetWindowLongPtrW(hwnd, GWL_STYLE, saved_style_ & ~WS_OVERLAPPEDWINDOW);
    SetWindowPos(hwnd, HWND_TOP, mi.rcMonitor.left, mi.rcMonitor.top,
                 mi.rcMonitor.right - mi.rcMonitor.left,
                 mi.rcMonitor.bottom - mi.rcMonitor.top,
                 SWP_FRAMECHANGED | SWP_SHOWWINDOW);
  } else {
    SetWindowLongPtrW(hwnd, GWL_STYLE, saved_style_);
    SetWindowPos(hwnd, HWND_NOTOPMOST, saved_rect_.left, saved_rect_.top,
                 saved_rect_.right - saved_rect_.left,
                 saved_rect_.bottom - saved_rect_.top,
                 SWP_FRAMECHANGED | SWP_SHOWWINDOW);
  }
  full_ = on;
}
