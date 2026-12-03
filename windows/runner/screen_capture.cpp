#include "screen_capture.h"

#include <objidl.h>
#include <wincodec.h>

#include <algorithm>
#include <chrono>
#include <cstring>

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
                UINT h, std::vector<uint8_t>* out) {
  IWICBitmap* bitmap = nullptr;
  IStream* stream = nullptr;
  IWICBitmapEncoder* encoder = nullptr;
  IWICBitmapFrameEncode* frame = nullptr;
  IPropertyBag2* props = nullptr;
  bool ok = false;
  do {
    if (FAILED(factory->CreateBitmapFromMemory(
            w, h, GUID_WICPixelFormat32bppBGR, w * 4, w * h * 4,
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
    value.fltVal = 0.6f;
    props->Write(1, &option, &value);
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
    : on_frame_(std::move(on_frame)), area_(std::move(area)) {}

ScreenCapture::~ScreenCapture() { Stop(); }

void ScreenCapture::Start(int max_width, int fps) {
  Stop();
  running_ = true;
  thread_ = std::thread([this, max_width, fps] { Run(max_width, fps); });
}

void ScreenCapture::Stop() {
  running_ = false;
  if (thread_.joinable()) thread_.join();
}

void ScreenCapture::Run(int max_width, int fps) {
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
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
  std::vector<uint8_t> previous;
  std::vector<uint8_t> jpeg;

  while (running_ && factory) {
    const auto started = std::chrono::steady_clock::now();
    const RECT u = area_();
    const int uw = std::max<int>(u.right - u.left, 1);
    const int uh = std::max<int>(u.bottom - u.top, 1);
    const int w = std::min(uw, std::max(max_width, 320)) & ~1;
    const int h = std::max(static_cast<int>(static_cast<long long>(uh) * w / uw) & ~1, 2);

    if (w != dib_w || h != dib_h) {
      if (dib) DeleteObject(dib);
      BITMAPINFO bi{};
      bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
      bi.bmiHeader.biWidth = w;
      bi.bmiHeader.biHeight = -h;  // top-down
      bi.bmiHeader.biPlanes = 1;
      bi.bmiHeader.biBitCount = 32;
      bi.bmiHeader.biCompression = BI_RGB;
      dib = CreateDIBSection(mem, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
      SelectObject(mem, dib);
      dib_w = w;
      dib_h = h;
      previous.clear();
    }

    if (dib && bits) {
      SetStretchBltMode(mem, HALFTONE);
      SetBrushOrgEx(mem, 0, 0, nullptr);
      StretchBlt(mem, 0, 0, w, h, screen, u.left, u.top, uw, uh,
                 SRCCOPY | CAPTUREBLT);

      // The real cursor isn't part of a screen grab: draw it in.
      CURSORINFO ci{};
      ci.cbSize = sizeof(ci);
      if (GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING) && ci.hCursor) {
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

      const size_t bytes = static_cast<size_t>(w) * h * 4;
      const auto* px = static_cast<const uint8_t*>(bits);
      const bool changed =
          previous.size() != bytes || std::memcmp(previous.data(), px, bytes) != 0;
      if (changed) {
        previous.assign(px, px + bytes);
        if (EncodeJpeg(factory, px, static_cast<UINT>(w), static_cast<UINT>(h),
                       &jpeg)) {
          on_frame_(jpeg, u);
        }
      }
    }

    const auto spent = std::chrono::steady_clock::now() - started;
    if (spent < interval) std::this_thread::sleep_for(interval - spent);
  }

  if (dib) DeleteObject(dib);
  DeleteDC(mem);
  ReleaseDC(nullptr, screen);
  SafeRelease(factory);
  CoUninitialize();
}
