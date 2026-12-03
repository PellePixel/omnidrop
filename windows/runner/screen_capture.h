#ifndef RUNNER_SCREEN_CAPTURE_H_
#define RUNNER_SCREEN_CAPTURE_H_

#include <windows.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <thread>
#include <vector>

// Captures the desktop on its own thread and hands out JPEG pictures
// (only when something changed), for showing this PC on another device.
class ScreenCapture {
 public:
  using FrameFn = std::function<void(std::vector<uint8_t> jpeg, RECT area)>;

  // [area] returns the desktop rectangle to capture (our real monitors).
  ScreenCapture(FrameFn on_frame, std::function<RECT()> area);
  ~ScreenCapture();

  void Start(int max_width, int fps);
  void Stop();

 private:
  void Run(int max_width, int fps);

  FrameFn on_frame_;
  std::function<RECT()> area_;
  std::thread thread_;
  std::atomic<bool> running_{false};
};

#endif  // RUNNER_SCREEN_CAPTURE_H_
