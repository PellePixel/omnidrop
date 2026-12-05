#include "proxy_window.h"

#include <cstdlib>

#include <windowsx.h>

#include <algorithm>
#include <cstring>

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

const wchar_t kClass[] = L"OmniDropRemoteWindow";

void RegisterOnce(WNDPROC proc) {
  static bool done = false;
  if (done) return;
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = proc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  wc.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(101));
  wc.lpszClassName = kClass;
  RegisterClassExW(&wc);
  done = true;
}

}  // namespace

ProxyWindows::ProxyWindows(EmitFn emit, std::function<POINT(POINT)> inside,
                           ConvertFn to_layout, ConvertFn to_physical)
    : emit_(std::move(emit)),
      inside_(std::move(inside)),
      to_layout_(std::move(to_layout)),
      to_physical_(std::move(to_physical)) {
  CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER,
                   IID_PPV_ARGS(&wic_));
}

ProxyWindows::~ProxyWindows() {
  for (auto& kv : proxies_) {
    if (kv.second->hwnd) DestroyWindow(kv.second->hwnd);
  }
  proxies_.clear();
  if (wic_) wic_->Release();
}

void ProxyWindows::Show(const std::string& key, RECT r,
                        const std::wstring& title) {
  const int w = std::max<LONG>(r.right - r.left, 1);
  const int h = std::max<LONG>(r.bottom - r.top, 1);
  if (to_physical_) {
    double x = r.left, y = r.top;
    to_physical_(&x, &y);
    r.left = static_cast<LONG>(x);
    r.top = static_cast<LONG>(y);
  }
  auto it = proxies_.find(key);
  if (it != proxies_.end()) {
    if (!it->second->dragging) {
      SetWindowPos(it->second->hwnd, nullptr, r.left, r.top, w, h,
                   SWP_NOZORDER | SWP_NOACTIVATE);
    }
    SetWindowTextW(it->second->hwnd, title.c_str());
    return;
  }
  RegisterOnce(WndProc);
  auto p = std::make_unique<Proxy>();
  p->owner = this;
  p->key = key;
  p->hwnd = CreateWindowExW(WS_EX_APPWINDOW, kClass, title.c_str(), WS_POPUP,
                            r.left, r.top, w, h, nullptr, nullptr,
                            GetModuleHandleW(nullptr), p.get());
  if (!p->hwnd) return;
  ShowWindow(p->hwnd, SW_SHOWNOACTIVATE);
  proxies_[key] = std::move(p);
}

void ProxyWindows::Close(const std::string& key) {
  auto it = proxies_.find(key);
  if (it == proxies_.end()) return;
  if (it->second->hwnd) DestroyWindow(it->second->hwnd);
  proxies_.erase(it);
}

void ProxyWindows::AskWhole(Proxy* p) {
  emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                     {EncodableValue("key"), EncodableValue(p->key)},
                     {EncodableValue("k"), EncodableValue("whole")}});
}

void ProxyWindows::Frame(const std::string& key,
                         const std::vector<uint8_t>& jpeg, const int* patch,
                         int pw, int ph, bool video) {
  auto it = proxies_.find(key);
  if (it == proxies_.end() || jpeg.empty()) return;
  Proxy* p = it->second.get();
  if (video) {
    if (!p->decoder) p->decoder = std::make_unique<H264Decoder>();
    std::vector<uint8_t> pic;
    int w = 0, h = 0;
    switch (p->decoder->Decode(jpeg, pw, ph, &pic, &w, &h)) {
      case H264Decoder::kPicture:
        p->bgra.swap(pic);
        p->w = w;
        p->h = h;
        InvalidateRect(p->hwnd, nullptr, FALSE);
        break;
      case H264Decoder::kFailed: {
        // Broken, or it builds on a picture we don't have: ask for a whole
        // one (once, not for every piece until it comes).
        const ULONGLONG now = GetTickCount64();
        if (now - p->asked_at > 500) {
          p->asked_at = now;
          AskWhole(p);
        }
        break;
      }
      case H264Decoder::kNothing:
        break;
    }
    return;
  }
  if (!wic_) return;
  IWICStream* stream = nullptr;
  IWICBitmapDecoder* decoder = nullptr;
  IWICBitmapFrameDecode* frame = nullptr;
  IWICFormatConverter* conv = nullptr;
  do {
    if (FAILED(wic_->CreateStream(&stream))) break;
    if (FAILED(stream->InitializeFromMemory(const_cast<BYTE*>(jpeg.data()),
                                            static_cast<DWORD>(jpeg.size())))) {
      break;
    }
    if (FAILED(wic_->CreateDecoderFromStream(
            stream, nullptr, WICDecodeMetadataCacheOnDemand, &decoder))) {
      break;
    }
    if (FAILED(decoder->GetFrame(0, &frame))) break;
    if (FAILED(wic_->CreateFormatConverter(&conv))) break;
    if (FAILED(conv->Initialize(frame, GUID_WICPixelFormat32bppBGR,
                                WICBitmapDitherTypeNone, nullptr, 0,
                                WICBitmapPaletteTypeCustom))) {
      break;
    }
    UINT w = 0, h = 0;
    if (FAILED(conv->GetSize(&w, &h)) || w == 0 || h == 0) break;
    if (!patch) {
      p->bgra.resize(static_cast<size_t>(w) * h * 4);
      if (FAILED(conv->CopyPixels(nullptr, w * 4,
                                  static_cast<UINT>(p->bgra.size()),
                                  p->bgra.data()))) {
        break;
      }
      p->w = static_cast<int>(w);
      p->h = static_cast<int>(h);
    } else {
      // Only a part changed: paint it onto the picture we have.
      if (p->w != pw || p->h != ph || p->bgra.empty()) {
        // A part without the picture it belongs to: ask for a whole one.
        emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                           {EncodableValue("key"), EncodableValue(p->key)},
                           {EncodableValue("k"), EncodableValue("whole")}});
        break;
      }
      std::vector<uint8_t> part(static_cast<size_t>(w) * h * 4);
      if (FAILED(conv->CopyPixels(nullptr, w * 4,
                                  static_cast<UINT>(part.size()),
                                  part.data()))) {
        break;
      }
      const int x0 = std::max(0, patch[0]), y0 = std::max(0, patch[1]);
      const int cw = std::min<int>(static_cast<int>(w), p->w - x0);
      const int ch = std::min<int>(static_cast<int>(h), p->h - y0);
      for (int y = 0; y < ch; y++) {
        memcpy(p->bgra.data() + (static_cast<size_t>(y0 + y) * p->w + x0) * 4,
               part.data() + static_cast<size_t>(y) * w * 4,
               static_cast<size_t>(std::max(cw, 0)) * 4);
      }
    }
    InvalidateRect(p->hwnd, nullptr, FALSE);
  } while (false);
  if (conv) conv->Release();
  if (frame) frame->Release();
  if (decoder) decoder->Release();
  if (stream) stream->Release();
}

LRESULT CALLBACK ProxyWindows::WndProc(HWND hwnd, UINT msg, WPARAM wp,
                                       LPARAM lp) {
  if (msg == WM_NCCREATE) {
    auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
    SetWindowLongPtrW(hwnd, GWLP_USERDATA,
                      reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
  }
  auto* p = reinterpret_cast<Proxy*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (p && p->owner) {
    if (!p->hwnd) p->hwnd = hwnd;
    return p->owner->Handle(p, msg, wp, lp);
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}

void ProxyWindows::Pointer(Proxy* p, LPARAM lp) {
  RECT c;
  GetClientRect(p->hwnd, &c);
  const double cw = std::max<LONG>(c.right, 1), ch = std::max<LONG>(c.bottom, 1);
  const double fx = std::clamp(GET_X_LPARAM(lp) / cw, 0.0, 1.0);
  const double fy = std::clamp(GET_Y_LPARAM(lp) / ch, 0.0, 1.0);
  emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                     {EncodableValue("key"), EncodableValue(p->key)},
                     {EncodableValue("k"), EncodableValue("ptr")},
                     {EncodableValue("fx"), EncodableValue(fx)},
                     {EncodableValue("fy"), EncodableValue(fy)}});
}

void ProxyWindows::Button(Proxy* p, LPARAM lp, int b, bool down) {
  if (down) {
    SetCapture(p->hwnd);
  } else {
    ReleaseCapture();
  }
  Pointer(p, lp);
  emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                     {EncodableValue("key"), EncodableValue(p->key)},
                     {EncodableValue("k"), EncodableValue("btn")},
                     {EncodableValue("b"), EncodableValue(b)},
                     {EncodableValue("d"), EncodableValue(down)}});
}

LRESULT ProxyWindows::Handle(Proxy* p, UINT msg, WPARAM wp, LPARAM lp) {
  HWND hwnd = p->hwnd;
  switch (msg) {
    case WM_ERASEBKGND:
      return 1;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      HDC dc = BeginPaint(hwnd, &ps);
      RECT c;
      GetClientRect(hwnd, &c);
      if (!p->bgra.empty()) {
        BITMAPINFO bi{};
        bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
        bi.bmiHeader.biWidth = p->w;
        bi.bmiHeader.biHeight = -p->h;  // top-down
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        SetStretchBltMode(dc, HALFTONE);
        SetBrushOrgEx(dc, 0, 0, nullptr);
        StretchDIBits(dc, 0, 0, c.right, c.bottom, 0, 0, p->w, p->h,
                      p->bgra.data(), &bi, DIB_RGB_COLORS, SRCCOPY);
      } else {
        FillRect(dc, &c, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
      }
      EndPaint(hwnd, &ps);
      return 0;
    }
    case WM_MOUSEACTIVATE:
      return MA_ACTIVATE;
    case WM_MOUSEMOVE:
      if (p->dragging) {
        POINT m;
        GetCursorPos(&m);
        if (std::abs(m.x - p->drag_from.x) > 3 ||
            std::abs(m.y - p->drag_from.y) > 3) {
          p->moved = true;
        }
        if (p->moved) {
          SetWindowPos(hwnd, nullptr, p->window_from.x + m.x - p->drag_from.x,
                       p->window_from.y + m.y - p->drag_from.y, 0, 0,
                       SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
          // The real window follows along (30 times a second), so it shows
          // on its own computer as soon as it gets there, not on release.
          const ULONGLONG now = GetTickCount64();
          if (now - p->live_at >= 33) {
            p->live_at = now;
            RECT wr;
            GetWindowRect(hwnd, &wr);
            double lx = wr.left, ly = wr.top;
            if (to_layout_) to_layout_(&lx, &ly);
            emit_(EncodableMap{
                {EncodableValue("t"), EncodableValue("wev")},
                {EncodableValue("key"), EncodableValue(p->key)},
                {EncodableValue("k"), EncodableValue("moved")},
                {EncodableValue("live"), EncodableValue(true)},
                {EncodableValue("rect"),
                 EncodableValue(EncodableList{
                     EncodableValue(lx), EncodableValue(ly),
                     EncodableValue(static_cast<double>(wr.right - wr.left)),
                     EncodableValue(
                         static_cast<double>(wr.bottom - wr.top))})}});
          }
        }
        return 0;
      }
      Pointer(p, lp);
      return 0;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONDBLCLK:
      if (GET_Y_LPARAM(lp) < 32) {  // the title bar strip
        // A drag moves the window (here, and the real one over there when
        // dropped); a click without moving still goes over (tabs).
        RECT wr;
        GetWindowRect(hwnd, &wr);
        GetCursorPos(&p->drag_from);
        p->window_from = POINT{wr.left, wr.top};
        p->dragging = true;
        p->moved = false;
        SetCapture(hwnd);
        return 0;
      }
      Button(p, lp, 0, true);
      return 0;
    case WM_LBUTTONUP:
      if (p->dragging) {
        p->dragging = false;
        ReleaseCapture();
        if (p->moved) {
          // Where it was dropped – maybe back on its own computer's
          // stand-in screen: that computer moves the real window there.
          RECT wr;
          GetWindowRect(hwnd, &wr);
          double lx = wr.left, ly = wr.top;
          if (to_layout_) to_layout_(&lx, &ly);
          emit_(EncodableMap{
              {EncodableValue("t"), EncodableValue("wev")},
              {EncodableValue("key"), EncodableValue(p->key)},
              {EncodableValue("k"), EncodableValue("moved")},
              {EncodableValue("rect"),
               EncodableValue(EncodableList{
                   EncodableValue(lx), EncodableValue(ly),
                   EncodableValue(static_cast<double>(wr.right - wr.left)),
                   EncodableValue(static_cast<double>(wr.bottom - wr.top))})}});
        } else {
          Button(p, lp, 0, true);
          Button(p, lp, 0, false);
        }
        return 0;
      }
      Button(p, lp, 0, false);
      return 0;
    case WM_RBUTTONDOWN:
      Button(p, lp, 1, true);
      return 0;
    case WM_RBUTTONUP:
      Button(p, lp, 1, false);
      return 0;
    case WM_MBUTTONDOWN:
      Button(p, lp, 2, true);
      return 0;
    case WM_MBUTTONUP:
      Button(p, lp, 2, false);
      return 0;
    case WM_XBUTTONDOWN:
    case WM_XBUTTONUP:
      Button(p, lp, GET_XBUTTON_WPARAM(wp) == XBUTTON1 ? 3 : 4,
             msg == WM_XBUTTONDOWN);
      return TRUE;
    case WM_MOUSEWHEEL:
    case WM_MOUSEHWHEEL: {
      // Same units as the mouse hook: 120 per notch ≈ 40 pixels.
      const double px = GET_WHEEL_DELTA_WPARAM(wp) / 3.0;
      const bool horizontal = msg == WM_MOUSEHWHEEL;
      emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                         {EncodableValue("key"), EncodableValue(p->key)},
                         {EncodableValue("k"), EncodableValue("wheel")},
                         {EncodableValue("dx"), EncodableValue(horizontal ? -px : 0.0)},
                         {EncodableValue("dy"), EncodableValue(horizontal ? 0.0 : px)}});
      return 0;
    }
    case WM_KEYDOWN:
    case WM_KEYUP:
    case WM_SYSKEYDOWN:
    case WM_SYSKEYUP: {
      int scan = static_cast<int>((lp >> 16) & 0xFF);
      if (wp == VK_NUMLOCK) {
        scan = 0x45;
      } else if (lp & (1 << 24)) {
        scan |= 0xE000;
      }
      if (scan == 0) return 0;
      const bool down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
      emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                         {EncodableValue("key"), EncodableValue(p->key)},
                         {EncodableValue("k"), EncodableValue("key")},
                         {EncodableValue("code"), EncodableValue(scan)},
                         {EncodableValue("d"), EncodableValue(down)}});
      return 0;
    }
    case WM_CLOSE:
      return 0;  // closed from the other computer, not here
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}
