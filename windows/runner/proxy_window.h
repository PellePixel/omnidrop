#ifndef RUNNER_PROXY_WINDOW_H_
#define RUNNER_PROXY_WINDOW_H_

#include <flutter/encodable_value.h>
#include <wincodec.h>
#include <windows.h>

#include "video_codec.h"

#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

// Another computer's windows shown on this PC as windows of their own. The
// picture comes from there; mouse, wheel and keys are handed back through
// [emit] as {t: wev, key, k: ptr|btn|wheel|key, ...}. Platform thread only.
class ProxyWindows {
 public:
  using EmitFn = std::function<void(flutter::EncodableMap)>;
  // [inside]: the nearest point on our own (visible) screens.
  // [to_layout]/[to_physical]: a point between Dart's layout units and our
  // pixels (they differ on a 200 % stand-in monitor).
  using ConvertFn = std::function<void(double*, double*)>;
  ProxyWindows(EmitFn emit, std::function<POINT(POINT)> inside,
               ConvertFn to_layout, ConvertFn to_physical);
  ~ProxyWindows();

  // The cursor was put there by another computer, not by someone here.
  static void CursorPutAt(POINT p);

  // "min", "show" or "max": what happened to the real window.
  void Act(const std::string& key, const std::string& act);

  void Show(const std::string& key, RECT r, const std::wstring& title);
  // [patch] (x, y, w, h; may be null = whole picture): the part of a
  // [pw]x[ph] picture that [jpeg] shows. [video]: [jpeg] is a piece of
  // H.264 video of a [pw]x[ph] picture instead.
  void Frame(const std::string& key, const std::vector<uint8_t>& jpeg,
             const int* patch, int pw, int ph, bool video);
  void Close(const std::string& key);

 private:
  struct Proxy {
    ProxyWindows* owner = nullptr;
    std::string key;
    HWND hwnd = nullptr;
    std::vector<uint8_t> bgra;
    int w = 0;
    int h = 0;
    // Dragged by its title bar: it follows the mouse right here.
    bool dragging = false;
    // The mouse really moved (a drag, not a click on a tab up there).
    bool moved = false;
    POINT drag_from{0, 0};
    POINT window_from{0, 0};
    // Being moved or resized by Windows (dragged, snapped, maximized):
    // updates from the other computer wait, and the result goes there.
    bool sizing = false;
    // The real window's size here (from the other computer): the picture
    // is drawn at that size, never stretched to whatever size this one has
    // for the moment (snapped, being resized).
    int nat_w = 0;
    int nat_h = 0;
    // Placed by Windows (snapped, dragged, resized): it keeps that place
    // and size; the real window over there follows as far as it can, and
    // its picture is fitted into this one.
    bool pinned = false;
    bool away = false;  // minimized because the real window was
    bool applying = false;  // our own SetWindowPos (from the other side)
    RECT size_from{0, 0, 0, 0};
    std::unique_ptr<H264Decoder> decoder;
    ULONGLONG asked_at = 0;  // when it last asked for a whole picture
    ULONGLONG live_at = 0;   // when the real window was last told to follow
  };

  static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);
  LRESULT Handle(Proxy* p, UINT msg, WPARAM wp, LPARAM lp);
  // [real]: sent with a button; else only when the user moved the mouse.
  void Pointer(Proxy* p, LPARAM lp, bool real = false);
  void Button(Proxy* p, LPARAM lp, int b, bool down);
  void AskWhole(Proxy* p);
  void Tell(Proxy* p, const char* what);
  // The visible rect (client area) on screen, and telling the other
  // computer where it is now ([live]: still being dragged).
  static RECT Visible(HWND hwnd);
  // Where the picture is drawn in the client area (fitted, not stretched).
  static RECT Drawn(const Proxy* p, int cw, int ch);
  // Puts the window so its visible rect is [r] (the frame is outside it).
  static void Place(HWND hwnd, RECT r);
  void EmitMoved(Proxy* p, bool live);

  EmitFn emit_;
  std::function<POINT(POINT)> inside_;
  ConvertFn to_layout_;
  ConvertFn to_physical_;
  IWICImagingFactory* wic_ = nullptr;
  std::map<std::string, std::unique_ptr<Proxy>> proxies_;
};

#endif  // RUNNER_PROXY_WINDOW_H_
