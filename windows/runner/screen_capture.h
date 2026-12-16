#ifndef RUNNER_SCREEN_CAPTURE_H_
#define RUNNER_SCREEN_CAPTURE_H_

#include <windows.h>

#include <atomic>
#include <string>
#include <mutex>
#include <deque>
#include <chrono>
#include <cstdint>
#include <functional>
#include <thread>
#include <vector>

// Captures the desktop on its own thread and hands out JPEG pictures
// (only when something changed), for showing this PC on another device.
class WgcWindow;

class ScreenCapture {
 public:
  // [patch]: the changed part, in picture pixels, of a picture [pw]x[ph];
  // a whole picture (key frame) has patch == {0, 0, pw, ph}.
  // Returns false when the picture couldn't be taken (the receiver is
  // behind): the next one is then sent whole.
  // [kind]: kJpeg, or H.264 video (kVideo, kVideoWhole: a whole picture,
  // [patch] then always the whole picture).
  enum Kind { kJpeg = 0, kVideo = 1, kVideoWhole = 2 };
  using FrameFn = std::function<bool(std::vector<uint8_t> data, RECT area,
                                     RECT patch, int pw, int ph, int kind)>;

  // [area] returns the desktop rectangle to capture (our real monitors).
  ScreenCapture(FrameFn on_frame, std::function<RECT()> area);
  ~ScreenCapture();

  void Start(int max_width, int fps);
  void Stop();
  // The next picture is sent whole (a viewer missed a patch).
  void RequestKeyFrame() {
    key_ = true;
    SetEvent(wake_);
  }
  // Video: the viewer shows a piece (or it was dropped on the way): room
  // for the next one.
  void Ack();
  // For troubleshooting: encoder, size, how long things take.
  std::string Summary();
  // JPEG quality 0.2-0.9, lowered on slow connections.
  void SetQuality(float q) { quality_ = q; }
  // Capture this window itself (PrintWindow) instead of the screen area:
  // windows on top of it then don't show in its picture. Before Start.
  void SetWindow(HWND w) { window_ = w; }
  // H.264 video instead of JPEG (when this PC can encode it). Before Start.
  void SetVideo(bool on) { video_ = on; }

 private:
  void Run(int max_width, int fps);
  // A window as video, picture by picture as it changes. True: stopped;
  // false: not possible (any more), the general way takes over.
  bool RunWindowVideo(WgcWindow* wgc, int max_width);
  bool Room();
  // Hands a piece of video on; keeps count of what is underway.
  void Send(std::vector<uint8_t> data, RECT area, int w, int h, bool whole);

  FrameFn on_frame_;
  std::function<RECT()> area_;
  std::thread thread_;
  std::atomic<bool> running_{false};
  std::atomic<bool> key_{true};
  std::atomic<float> quality_{0.8f};
  HWND window_ = nullptr;
  bool video_ = false;

  // Something happened (new frame, receipt, stop): look right away.
  HANDLE wake_ = nullptr;
  std::mutex flow_mu_;
  std::deque<std::chrono::steady_clock::time_point> sent_;
  double trip_ms_ = 0;
  double encode_ms_ = 0;
  double quick_ms_ = 0;
  long long quick_pictures_ = 0;
  long long pictures_ = 0;
  std::string how_;
};

#endif  // RUNNER_SCREEN_CAPTURE_H_
