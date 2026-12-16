#ifndef RUNNER_WGC_CAPTURE_H_
#define RUNNER_WGC_CAPTURE_H_

#include <windows.h>

#include <cstdint>
#include <memory>
#include <vector>

// One window captured with Windows.Graphics.Capture: frames come from the
// compositor only when the window changed, without asking the app to draw
// itself (PrintWindow does, synchronously, and can stall both sides).
// Used from one thread (the capture thread).
class WgcWindow {
 public:
  WgcWindow();
  ~WgcWindow();
  WgcWindow(const WgcWindow&) = delete;
  WgcWindow& operator=(const WgcWindow&) = delete;

  // False: not available here (older Windows, no GPU…): use PrintWindow.
  // [arrived] (an event) is set for every new frame.
  bool Start(HWND hwnd, HANDLE arrived = nullptr);
  // The newest frame since the last call, as top-down BGRA ([w]x[h],
  // stride w*4). False: nothing new (the window didn't change).
  bool Latest(std::vector<uint8_t>* bgra, int* w, int* h);
  // Gave up (the window closed, the device was lost).
  bool failed() const;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_WGC_CAPTURE_H_
