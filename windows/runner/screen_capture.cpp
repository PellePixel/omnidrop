#include "screen_capture.h"

#include "video_codec.h"
#include "wgc_capture.h"

#include <objidl.h>
#include <timeapi.h>
#include <wincodec.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <memory>

#ifndef PW_RENDERFULLCONTENT
#define PW_RENDERFULLCONTENT 0x00000002
#endif

namespace {

template <typename T>
void SafeRelease(T*& p) {
  if (p) {
    p->Release();
    p = nullptr;
  }
}

// Encodes top-down 32-bit BGRX pixels as JPEG with WIC.
bool EncodeJpeg(IWICImagingFactory* factory, const uint8_t* bits, UINT w,
                UINT h, UINT stride, float quality, std::vector<uint8_t>* out) {
  IWICBitmap* bitmap = nullptr;
  IStream* stream = nullptr;
  IWICBitmapEncoder* encoder = nullptr;
  IWICBitmapFrameEncode* frame = nullptr;
  IPropertyBag2* props = nullptr;
  bool ok = false;
  do {
    if (FAILED(factory->CreateBitmapFromMemory(
            w, h, GUID_WICPixelFormat32bppBGR, stride, stride * (h - 1) + w * 4,
            const_cast<BYTE*>(bits), &bitmap))) {
      break;
    }
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream))) break;
    if (FAILED(factory->CreateEncoder(GUID_ContainerFormatJpeg, nullptr,
                                      &encoder))) {
      break;
    }
    if (FAILED(encoder->Initialize(stream, WICBitmapEncoderNoCache))) break;
    if (FAILED(encoder->CreateNewFrame(&frame, &props))) break;
    PROPBAG2 option{};
    option.pstrName = const_cast<LPOLESTR>(L"ImageQuality");
    VARIANT value;
    VariantInit(&value);
    value.vt = VT_R4;
    value.fltVal = quality;
    props->Write(1, &option, &value);
    // Full colour resolution at good quality: the default halves it, which
    // smears coloured text and thin coloured lines.
    if (quality >= 0.75f) {
      PROPBAG2 sub{};
      sub.pstrName = const_cast<LPOLESTR>(L"JpegYCrCbSubsampling");
      VARIANT sv;
      VariantInit(&sv);
      sv.vt = VT_UI1;
      sv.bVal = WICJpegYCrCbSubsampling444;
      props->Write(1, &sub, &sv);
    }
    if (FAILED(frame->Initialize(props))) break;
    if (FAILED(frame->SetSize(w, h))) break;
    WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
    if (FAILED(frame->SetPixelFormat(&format))) break;
    // WriteSource converts from the bitmap's 32-bit format as needed.
    if (FAILED(frame->WriteSource(bitmap, nullptr))) break;
    if (FAILED(frame->Commit()) || FAILED(encoder->Commit())) break;
    STATSTG stat{};
    if (FAILED(stream->Stat(&stat, STATFLAG_NONAME))) break;
    const ULONG size = stat.cbSize.LowPart;
    LARGE_INTEGER zero{};
    stream->Seek(zero, STREAM_SEEK_SET, nullptr);
    out->resize(size);
    ULONG read = 0;
    ok = SUCCEEDED(stream->Read(out->data(), size, &read)) && read == size;
  } while (false);
  SafeRelease(props);
  SafeRelease(frame);
  SafeRelease(encoder);
  SafeRelease(stream);
  SafeRelease(bitmap);
  return ok;
}

}  // namespace

ScreenCapture::ScreenCapture(FrameFn on_frame, std::function<RECT()> area)
    : on_frame_(std::move(on_frame)), area_(std::move(area)) {
  wake_ = CreateEventW(nullptr, FALSE, FALSE, nullptr);
}

ScreenCapture::~ScreenCapture() {
  Stop();
  if (wake_) CloseHandle(wake_);
}

// Pieces of video underway at once. Enough to keep going over a short gap
// on Wi-Fi; more would only be a queue, and a queue is delay.
static constexpr size_t kMaxInFlight = 3;

bool ScreenCapture::Room() {
  std::lock_guard<std::mutex> lock(flow_mu_);
  // No receipt for a second: lost (a broken connection), don't wait on.
  if (!sent_.empty() && std::chrono::steady_clock::now() - sent_.back() >
                            std::chrono::seconds(1)) {
    sent_.clear();
  }
  return sent_.size() < kMaxInFlight;
}

void ScreenCapture::Ack() {
  {
    std::lock_guard<std::mutex> lock(flow_mu_);
    if (!sent_.empty()) {
      const double ms = std::chrono::duration<double, std::milli>(
                            std::chrono::steady_clock::now() - sent_.front())
                            .count();
      trip_ms_ = trip_ms_ == 0 ? ms : trip_ms_ * 0.9 + ms * 0.1;
      sent_.pop_front();
    }
  }
  SetEvent(wake_);
}

void ScreenCapture::Send(std::vector<uint8_t> data, RECT area, int w, int h,
                         bool whole) {
  {
    std::lock_guard<std::mutex> lock(flow_mu_);
    sent_.push_back(std::chrono::steady_clock::now());
    pictures_++;
  }
  if (!on_frame_(std::move(data), area, RECT{0, 0, w, h}, w, h,
                 whole ? kVideoWhole : kVideo)) {
    std::lock_guard<std::mutex> lock(flow_mu_);
    if (!sent_.empty()) sent_.pop_back();
    key_ = true;
  }
}

std::string ScreenCapture::Summary() {
  std::lock_guard<std::mutex> lock(flow_mu_);
  char b[200];
  snprintf(b, sizeof(b),
           "%s, kodning %.1f ms (i r\xC3\xB6" "relse %.1f ms, %lld bilder), "
           "fram och visad %.0f ms, %lld bilder",
           how_.c_str(), encode_ms_, quick_ms_, quick_pictures_, trip_ms_,
           pictures_);
  return b;
}

bool ScreenCapture::RunWindowVideo(WgcWindow* wgc, int max_width) {
  using Clock = std::chrono::steady_clock;
  // Someone uses this window right now: not behind everything else.
  SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
  // Windows' timers tick every 15.6 ms unless asked for better.
  timeBeginPeriod(1);
  struct Restore {
    ~Restore() { timeEndPeriod(1); }
  } restore;
  // [encoder]: every pixel. [quick]: half the size, while much of a big
  // window moves (scrolling, dragging): a quarter of the work and data, so
  // it follows the hand. Sharp again as soon as it calms down.
  H264Encoder encoder, quick;
  std::vector<uint8_t> frame, shown, piece, half;
  bool moving = false;
  double sharp_ms = 0, quick_ms = 0;
  auto last_big = Clock::time_point{};
  int fw = 0, fh = 0, sw = 0, sh = 0;
  int sharpened = 0;
  auto last_change = Clock::now();
  auto last_start = Clock::time_point{};
  while (running_) {
    if (wgc->failed() || !IsWindow(window_)) return false;
    if (!Room()) {
      WaitForSingleObject(wake_, 100);
      continue;
    }
    // At most 60 pictures a second, and as much rest as work for a window
    // that takes long to encode, so the PC stays usable.
    const auto gap = std::chrono::microseconds(
        std::max(15000, static_cast<int>((moving ? quick_ms : sharp_ms) * 2000)));
    const auto since = Clock::now() - last_start;
    if (since < gap) std::this_thread::sleep_for(gap - since);

    // The newest picture, now that there is room for it.
    const bool fresh = wgc->Latest(&frame, &fw, &fh);
    const bool key = key_.exchange(false);
    if (fresh && (fw > max_width || fw < 16 || fh < 16)) {
      key_ = true;
      return false;
    }
    bool changed = false;
    bool quick_key = false;  // the first small picture must be whole
    if (fresh) {
      changed = key || fw != sw || fh != sh || shown.size() != frame.size() ||
                std::memcmp(frame.data(), shown.data(), frame.size()) != 0;
      // How much of it: lines that are not as before.
      if (changed && fw == sw && fh == sh && shown.size() == frame.size()) {
        const size_t line = static_cast<size_t>(sw) * 4;
        int lines = 0;
        for (int y = 0; y < sh; y += 4) {
          lines += std::memcmp(frame.data() + y * line, shown.data() + y * line,
                               line) != 0;
        }
        if (lines * 4 > sh / 6) {
          const auto now = Clock::now();
          // The second in a row: a movement, not just something new.
          if (now - last_big < std::chrono::milliseconds(200) &&
              sharp_ms > 8) {
            if (!moving) quick_key = true;
            moving = true;
          }
          last_big = now;
        }
      }
      if (changed) {
        std::swap(frame, shown);
        sw = fw;
        sh = fh;
      }
    }
    // Calm again: the whole picture at once with every pixel.
    const bool settle =
        moving && Clock::now() - last_big > std::chrono::milliseconds(180);
    if (settle) moving = false;
    const int passes = 5;
    const bool sharpen =
        !changed && !key && !shown.empty() && sharpened < passes &&
        Clock::now() - last_change >
            std::chrono::milliseconds(200 + 100 * sharpened);
    if (shown.empty() || !(changed || key || sharpen || settle)) {
      if (key) key_ = true;  // nothing to send yet
      WaitForSingleObject(wake_, sharpened < passes ? 50 : 250);
      continue;
    }
    last_start = Clock::now();
    int w = sw & ~1, h = sh & ~1;
    const uint8_t* pixels = shown.data();
    int stride = sw * 4;
    if (moving) {
      HalfSize(shown.data(), stride, sw, sh, &half, &w, &h);
      pixels = half.data();
      stride = w * 4;
    }
    H264Encoder& enc = moving ? quick : encoder;
    const double px =
        static_cast<double>(w) * h * quality_ / 0.8 * (moving ? 2 : 1);
    // Room must stay on a 100 Mbit/s port and on Wi-Fi; a still picture is
    // sharpened afterwards.
    const int rate =
        static_cast<int>(std::min(20e6, std::max(4e6, px * 60 * 0.08)));
    bool whole = key || settle || quick_key;
    if (!enc.ready() || enc.width() != w || enc.height() != h) {
      if (!enc.Init(w, h, rate)) {
        key_ = true;
        return false;
      }
      whole = true;
    }
    enc.SetBitrate(rate);
    bool is_whole = false;
    if (!enc.Encode(pixels, stride, whole, &piece, &is_whole)) {
      key_ = true;
      return false;
    }
    const double ms =
        std::chrono::duration<double, std::milli>(Clock::now() - last_start)
            .count();
    double& mean = moving ? quick_ms : sharp_ms;
    mean = mean == 0 ? ms : mean * 0.9 + ms * 0.1;
    {
      std::lock_guard<std::mutex> lock(flow_mu_);
      encode_ms_ = sharp_ms;
      quick_ms_ = quick_ms;
      if (moving) quick_pictures_++;
      how_ = std::to_string(sw) + "x" + std::to_string(sh);
    }
    if (changed || key || settle) {
      sharpened = 0;
      last_change = last_start;
    } else {
      sharpened++;
    }
    if (!piece.empty()) Send(std::move(piece), area_(), w, h, is_whole);
    piece.clear();
  }
  return true;
}

void ScreenCapture::Start(int max_width, int fps) {
  Stop();
  running_ = true;
  thread_ = std::thread([this, max_width, fps] { Run(max_width, fps); });
}

void ScreenCapture::Stop() {
  running_ = false;
  if (wake_) SetEvent(wake_);
  if (thread_.joinable()) thread_.join();
}

void ScreenCapture::Run(int max_width, int fps) {
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  // The PC's own programs and the mouse come first.
  SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
  IWICImagingFactory* factory = nullptr;
  CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                   IID_PPV_ARGS(&factory));
  const auto interval =
      std::chrono::milliseconds(1000 / std::max(1, std::min(fps, 60)));

  HDC screen = GetDC(nullptr);
  HDC mem = CreateCompatibleDC(screen);
  HBITMAP dib = nullptr;
  void* bits = nullptr;
  int dib_w = 0, dib_h = 0;
  HGDIOBJ original = nullptr;
  // Window mode: Windows.Graphics.Capture (frames from the compositor, only
  // when the window changed; the app is never asked to draw itself), else
  // PrintWindow as before.
  // (Released before COM is, at the end.)
  auto wgc = std::make_unique<WgcWindow>();
  const bool use_wgc = window_ && wgc->Start(window_, wake_);
  if (use_wgc && video_ && RunWindowVideo(wgc.get(), max_width)) {
    running_ = false;
  }
  std::vector<uint8_t> wgc_frame;
  int wgc_w = 0, wgc_h = 0;
  // The whole window as PrintWindow draws it (window mode only).
  HDC full = window_ ? CreateCompatibleDC(screen) : nullptr;
  HBITMAP full_bmp = nullptr;
  HGDIOBJ full_original = nullptr;
  int full_w = 0, full_h = 0;
  int still_frames = 0;
  // What was sent at normal quality since the picture was last made exact:
  // once it stands still for a moment it goes again near-losslessly, so
  // text is sharp while reading and moving stays fast.
  RECT refine{0, 0, 0, 0};
  auto last_lossy = std::chrono::steady_clock::now();
  std::vector<uint8_t> previous;
  auto last_key = std::chrono::steady_clock::now();
  std::vector<uint8_t> jpeg;
  // Video: an encoder for the current size, and how often the still
  // picture was encoded again (each time sharper).
  bool video = video_;
  H264Encoder encoder;
  int sharpened = 0;
  auto encode = [&](const uint8_t* px, int w, int h, int stride, bool key,
                    RECT area) -> bool {
    const float q = quality_;
    // About 0.08 bit per pixel at 30 pictures a second, 3-16 Mbit/s: the
    // network must keep room; a still picture is sharpened afterwards.
    const int rate = static_cast<int>(std::min(
        16e6, std::max(3e6, static_cast<double>(w) * h * 30 * 0.08 * q / 0.8)));
    if (!encoder.ready() || encoder.width() != w || encoder.height() != h) {
      if (!encoder.Init(w, h, rate)) return false;
      key = true;
    }
    encoder.SetBitrate(rate);
    bool whole = false;
    if (!encoder.Encode(px, stride, key, &jpeg, &whole)) return false;
    if (jpeg.empty()) return true;  // held back by the encoder for now
    Send(std::move(jpeg), area, w, h, whole);
    jpeg.clear();
    return true;
  };

  while (running_ && factory) {
    if (video && !Room()) {
      WaitForSingleObject(wake_, 100);
      continue;
    }
    const auto started = std::chrono::steady_clock::now();
    const RECT u = area_();
    if (u.right - u.left < 2 || u.bottom - u.top < 2) {
      std::this_thread::sleep_for(interval);  // nothing to capture (yet)
      continue;
    }
    const int uw = std::max<int>(u.right - u.left, 1);
    const int uh = std::max<int>(u.bottom - u.top, 1);
    const int w = std::min(uw, std::max(max_width, 320)) & ~1;
    const int h = std::max(static_cast<int>(static_cast<long long>(uh) * w / uw) & ~1, 2);

    if (w != dib_w || h != dib_h) {
      // A bitmap selected into a DC can't be deleted: put the original back
      // first, or every new size leaks one.
      if (dib) {
        SelectObject(mem, original);
        DeleteObject(dib);
        dib = nullptr;
        bits = nullptr;
      }
      BITMAPINFO bi{};
      bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
      bi.bmiHeader.biWidth = w;
      bi.bmiHeader.biHeight = -h;  // top-down
      bi.bmiHeader.biPlanes = 1;
      bi.bmiHeader.biBitCount = 32;
      bi.bmiHeader.biCompression = BI_RGB;
      dib = CreateDIBSection(mem, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
      if (dib) {
        HGDIOBJ was = SelectObject(mem, dib);
        if (!original) original = was;
        dib_w = w;
        dib_h = h;
      }
      previous.clear();
    }

    if (dib && bits) {
      SetStretchBltMode(mem, HALFTONE);
      SetBrushOrgEx(mem, 0, 0, nullptr);
      // No CAPTUREBLT: with the compositor on (Windows 8+) the screen DC
      // already includes layered windows, and CAPTUREBLT makes the cursor
      // flicker and the grab much slower.
      bool drawn = false;
      RECT wr{};
      if (use_wgc && !wgc->failed() && IsWindow(window_) &&
          !IsIconic(window_)) {
        int fw = 0, fh = 0;
        if (wgc->Latest(&wgc_frame, &fw, &fh)) {
          wgc_w = fw;
          wgc_h = fh;
        }
        // The newest picture, again every time (the cursor is drawn on top
        // of it below and must not stay behind where it was).
        if (wgc_w > 0 && wgc_h > 0 &&
            wgc_frame.size() == static_cast<size_t>(wgc_w) * wgc_h * 4) {
          BITMAPINFO fbi{};
          fbi.bmiHeader.biSize = sizeof(fbi.bmiHeader);
          fbi.bmiHeader.biWidth = wgc_w;
          fbi.bmiHeader.biHeight = -wgc_h;  // top-down
          fbi.bmiHeader.biPlanes = 1;
          fbi.bmiHeader.biBitCount = 32;
          fbi.bmiHeader.biCompression = BI_RGB;
          if (wgc_w == w && wgc_h == h) SetStretchBltMode(mem, COLORONCOLOR);
          StretchDIBits(mem, 0, 0, w, h, 0, 0, wgc_w, wgc_h,
                        wgc_frame.data(), &fbi, DIB_RGB_COLORS, SRCCOPY);
          drawn = true;
        }
      }
      if (!drawn && full && IsWindow(window_) && !IsIconic(window_) &&
          GetWindowRect(window_, &wr)) {
        const int fw = wr.right - wr.left, fh = wr.bottom - wr.top;
        if (fw > 0 && fh > 0) {
          if (fw != full_w || fh != full_h) {
            if (full_bmp) {
              SelectObject(full, full_original);
              DeleteObject(full_bmp);
            }
            full_bmp = CreateCompatibleBitmap(screen, fw, fh);
            HGDIOBJ was = full_bmp ? SelectObject(full, full_bmp) : nullptr;
            if (!full_original) full_original = was;
            full_w = full_bmp ? fw : 0;
            full_h = full_bmp ? fh : 0;
          }
          // The window itself, also where others cover it (the visible
          // frame [u] lies inside the window rect, which has the shadow).
          if (full_bmp && PrintWindow(window_, full, PW_RENDERFULLCONTENT)) {
            StretchBlt(mem, 0, 0, w, h, full, u.left - wr.left,
                       u.top - wr.top, uw, uh, SRCCOPY);
            drawn = true;
          }
        }
      }
      if (!drawn) {
        StretchBlt(mem, 0, 0, w, h, screen, u.left, u.top, uw, uh, SRCCOPY);
      }

      // The real cursor isn't part of a screen grab: draw it in. Not for a
      // single window: that is used with the other computer's own cursor,
      // and this one would trail behind it.
      CURSORINFO ci{};
      ci.cbSize = sizeof(ci);
      if (!window_ && GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING) && ci.hCursor) {
        ICONINFO ii{};
        if (GetIconInfo(ci.hCursor, &ii)) {
          const int x = static_cast<int>(
              static_cast<long long>(ci.ptScreenPos.x - u.left) * w / uw) -
                        static_cast<int>(ii.xHotspot);
          const int y = static_cast<int>(
              static_cast<long long>(ci.ptScreenPos.y - u.top) * h / uh) -
                        static_cast<int>(ii.yHotspot);
          DrawIconEx(mem, x, y, ci.hCursor, 0, 0, 0, nullptr, DI_NORMAL);
          if (ii.hbmMask) DeleteObject(ii.hbmMask);
          if (ii.hbmColor) DeleteObject(ii.hbmColor);
        }
      }
      GdiFlush();

      const size_t row = static_cast<size_t>(w) * 4;
      const size_t bytes = row * h;
      const auto* px = static_cast<const uint8_t*>(bits);
      // Only the changed part is sent (moving the mouse or typing changes
      // a few kB, not the whole screen), unless a whole picture is due.
      const auto now = std::chrono::steady_clock::now();
      // (Video: whole pictures only when asked for, they are big.)
      bool key = key_.exchange(false) || previous.size() != bytes ||
                 (!video && now - last_key > std::chrono::seconds(10));
      int x0 = w, y0 = h, x1 = 0, y1 = 0;
      if (!key) {
        const auto* a = reinterpret_cast<const uint32_t*>(px);
        const auto* b = reinterpret_cast<const uint32_t*>(previous.data());
        for (int y = 0; y < h; y++) {
          if (std::memcmp(px + y * row, previous.data() + y * row, row) == 0) {
            continue;
          }
          if (y < y0) y0 = y;
          y1 = y + 1;
          const uint32_t* ra = a + static_cast<size_t>(y) * w;
          const uint32_t* rb = b + static_cast<size_t>(y) * w;
          int l = 0;
          while (l < x0 && ra[l] == rb[l]) l++;
          int r = w;
          while (r > x1 && ra[r - 1] == rb[r - 1]) r--;
          if (l < x0) x0 = l;
          if (r > x1) x1 = r;
        }
      }
      const bool changed = key || y1 > y0;
      still_frames = changed ? 0 : still_frames + 1;
      if (changed && video) {
        previous.assign(px, px + bytes);
        if (encode(px, w, h, static_cast<int>(row), key, u)) {
          sharpened = 0;
          last_lossy = now;
        } else {
          video = false;  // no encoder after all: JPEG from now on
          key_ = true;
        }
      } else if (video) {
        // Still: the same picture again a few times, each one sharper.
        if (sharpened < 5 && previous.size() == bytes &&
            now - last_lossy >
                std::chrono::milliseconds(250 + 120 * sharpened)) {
          sharpened++;
          if (!encode(px, w, h, static_cast<int>(row), false, u)) {
            video = false;
            key_ = true;
          }
        }
      } else if (changed) {
        if (!key) {
          // JPEG works in 16-pixel blocks: align so patches fit seamlessly.
          x0 = (x0 / 16) * 16;
          y0 = (y0 / 16) * 16;
          x1 = std::min(w, ((x1 + 15) / 16) * 16);
          y1 = std::min(h, ((y1 + 15) / 16) * 16);
          if (static_cast<long long>(x1 - x0) * (y1 - y0) * 10 >
              static_cast<long long>(w) * h * 6) {
            key = true;  // most of it changed anyway
          }
        }
        if (key) {
          x0 = 0;
          y0 = 0;
          x1 = w;
          y1 = h;
          last_key = now;
        }
        previous.assign(px, px + bytes);
        if (EncodeJpeg(factory, px + y0 * row + x0 * 4,
                       static_cast<UINT>(x1 - x0), static_cast<UINT>(y1 - y0),
                       static_cast<UINT>(row), quality_, &jpeg)) {
          if (!on_frame_(jpeg, u, RECT{x0, y0, x1, y1}, w, h, kJpeg)) {
            key_ = true;
          }
        }
        if (key || refine.right <= refine.left) {
          refine = RECT{x0, y0, x1, y1};
        } else {
          refine = RECT{std::min<LONG>(refine.left, x0),
                        std::min<LONG>(refine.top, y0),
                        std::max<LONG>(refine.right, x1),
                        std::max<LONG>(refine.bottom, y1)};
        }
        last_lossy = now;
      } else if (refine.right > refine.left &&
                 now - last_lossy > std::chrono::milliseconds(250) &&
                 previous.size() == bytes) {
        const RECT r = refine;
        refine = RECT{0, 0, 0, 0};
        // Near-lossless (with full colour resolution): as sharp as PNG to
        // the eye at a fraction of the size.
        if (EncodeJpeg(factory, px + r.top * row + r.left * 4,
                       static_cast<UINT>(r.right - r.left),
                       static_cast<UINT>(r.bottom - r.top),
                       static_cast<UINT>(row), 0.97f, &jpeg)) {
          if (!on_frame_(jpeg, u, r, w, h, kJpeg)) key_ = true;
        }
      }
    }

    // A still screen: look less often (5 times a second) until it changes,
    // instead of copying the whole desktop 20-30 times a second for nothing.
    const auto pace = still_frames > 30 ? std::max(interval,
                                                   std::chrono::milliseconds(200))
                                        : interval;
    const auto spent = std::chrono::steady_clock::now() - started;
    // Rest at least as long as the work took: a huge window that always
    // moves gets fewer pictures instead of taking the whole processor.
    const auto rest = std::max<std::chrono::steady_clock::duration>(
        pace - spent, spent);
    std::this_thread::sleep_for(rest);
  }

  if (dib) {
    SelectObject(mem, original);
    DeleteObject(dib);
  }
  if (full_bmp) {
    SelectObject(full, full_original);
    DeleteObject(full_bmp);
  }
  if (full) DeleteDC(full);
  DeleteDC(mem);
  ReleaseDC(nullptr, screen);
  wgc.reset();
  SafeRelease(factory);
  CoUninitialize();
}
