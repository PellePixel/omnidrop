#include "proxy_window.h"

#include <atomic>
#include <climits>
#include <cstdlib>

#include <dwmapi.h>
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
    Proxy* q = it->second.get();
    if (q->nat_w != w || q->nat_h != h) {
      q->nat_w = w;
      q->nat_h = h;
      InvalidateRect(q->hwnd, nullptr, FALSE);
    }
    const RECT now = Visible(q->hwnd);
    const bool same = std::abs(now.left - r.left) <= 1 &&
                      std::abs(now.top - r.top) <= 1 &&
                      std::abs((now.right - now.left) - w) <= 1 &&
                      std::abs((now.bottom - now.top) - h) <= 1;
    // Not while Windows moves it, not out of a maximized state, and not
    // away from where Windows put it (snap layouts).
    if (!q->dragging && !q->sizing && !q->pinned && !same &&
        !IsZoomed(q->hwnd) && !IsIconic(q->hwnd)) {
      q->applying = true;
      Place(q->hwnd, RECT{r.left, r.top, r.left + w, r.top + h});
      q->applying = false;
    }
    SetWindowTextW(it->second->hwnd, title.c_str());
    return;
  }
  RegisterOnce(WndProc);
  auto p = std::make_unique<Proxy>();
  p->owner = this;
  p->key = key;
  p->nat_w = w;
  p->nat_h = h;
  // A normal sizable window whose frame is all picture (WM_NCCALCSIZE):
  // Windows then snaps, maximizes and arranges it like any other (drag to
  // an edge, Win+arrows, snap layouts), and the real window follows.
  p->hwnd = CreateWindowExW(
      WS_EX_APPWINDOW, kClass, title.c_str(),
      WS_POPUP | WS_THICKFRAME | WS_CAPTION | WS_SYSMENU | WS_MAXIMIZEBOX |
          WS_MINIMIZEBOX,
      r.left, r.top, w, h, nullptr, nullptr, GetModuleHandleW(nullptr),
      p.get());
  if (!p->hwnd) return;
  const MARGINS shadow{0, 0, 0, 1};
  DwmExtendFrameIntoClientArea(p->hwnd, &shadow);
  p->applying = true;
  SetWindowPos(p->hwnd, nullptr, 0, 0, 0, 0,
               SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE |
                   SWP_FRAMECHANGED);
  Place(p->hwnd, RECT{r.left, r.top, r.left + w, r.top + h});
  p->applying = false;
  ShowWindow(p->hwnd, SW_SHOWNOACTIVATE);
  proxies_[key] = std::move(p);
}

void ProxyWindows::Close(const std::string& key) {
  auto it = proxies_.find(key);
  if (it == proxies_.end()) return;
  if (it->second->hwnd) DestroyWindow(it->second->hwnd);
  proxies_.erase(it);
}

void ProxyWindows::AskWhole(Proxy* p) { Tell(p, "whole"); }

void ProxyWindows::Tell(Proxy* p, const char* what) {
  emit_(EncodableMap{{EncodableValue("t"), EncodableValue("wev")},
                     {EncodableValue("key"), EncodableValue(p->key)},
                     {EncodableValue("k"), EncodableValue(what)}});
}

void ProxyWindows::Act(const std::string& key, const std::string& act) {
  auto it = proxies_.find(key);
  if (it == proxies_.end() || !it->second->hwnd) return;
  Proxy* p = it->second.get();
  HWND hwnd = p->hwnd;
  if (act == "min") {
    p->away = true;
    p->applying = true;
    ShowWindow(hwnd, SW_MINIMIZE);
    p->applying = false;
  } else if (act == "show") {
    p->away = false;
    p->applying = true;
    if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
    p->applying = false;
  } else if (act == "max") {
    // Like its own maximize button: the real window follows (EmitMoved).
    ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
  }
}

RECT ProxyWindows::Visible(HWND hwnd) {
  RECT c{0, 0, 0, 0};
  GetClientRect(hwnd, &c);
  POINT tl{c.left, c.top}, br{c.right, c.bottom};
  ClientToScreen(hwnd, &tl);
  ClientToScreen(hwnd, &br);
  return RECT{tl.x, tl.y, br.x, br.y};
}

void ProxyWindows::Place(HWND hwnd, RECT r) {
  RECT wr{};
  GetWindowRect(hwnd, &wr);
  const RECT v = Visible(hwnd);
  const LONG dl = v.left - wr.left, dt = v.top - wr.top;
  const LONG dr = wr.right - v.right, db = wr.bottom - v.bottom;
  SetWindowPos(hwnd, nullptr, r.left - dl, r.top - dt,
               (r.right - r.left) + dl + dr, (r.bottom - r.top) + dt + db,
               SWP_NOZORDER | SWP_NOACTIVATE);
}

RECT ProxyWindows::Drawn(const Proxy* p, int cw, int ch) {
  const double nw = p->nat_w > 0 ? p->nat_w : cw;
  const double nh = p->nat_h > 0 ? p->nat_h : ch;
  double k = std::min(cw / nw, ch / nh);
  if (std::abs(k - 1.0) < 0.03) k = 1.0;  // as is: no blur for a few pixels
  const int dw = std::max(1, static_cast<int>(nw * k + 0.5));
  const int dh = std::max(1, static_cast<int>(nh * k + 0.5));
  return RECT{0, 0, dw, dh};
}

void ProxyWindows::EmitMoved(Proxy* p, bool live) {
  if (!live) p->pinned = true;
  const RECT wr = Visible(p->hwnd);
  double lx = wr.left, ly = wr.top;
  if (to_layout_) to_layout_(&lx, &ly);
  EncodableMap e{
      {EncodableValue("t"), EncodableValue("wev")},
      {EncodableValue("key"), EncodableValue(p->key)},
      {EncodableValue("k"), EncodableValue("moved")},
      {EncodableValue("rect"),
       EncodableValue(EncodableList{
           EncodableValue(lx), EncodableValue(ly),
           EncodableValue(static_cast<double>(wr.right - wr.left)),
           EncodableValue(static_cast<double>(wr.bottom - wr.top))})}};
  if (live) e[EncodableValue("live")] = EncodableValue(true);
  emit_(std::move(e));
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

namespace {
// Where the cursor was when a copy last said so, or when another computer
// put it somewhere.
std::atomic<LONG> g_seen_x{LONG_MIN}, g_seen_y{LONG_MIN};
}  // namespace

void ProxyWindows::CursorPutAt(POINT p) {
  g_seen_x = p.x;
  g_seen_y = p.y;
}

void ProxyWindows::Pointer(Proxy* p, LPARAM lp, bool real) {
  // Windows also says "the mouse moved" when a window moves, opens or
  // closes under a cursor that lies still. Sent on, that would pull the
  // other computer's cursor back here again and again.
  POINT at;
  if (!GetCursorPos(&at)) return;
  const bool same = at.x == g_seen_x && at.y == g_seen_y;
  g_seen_x = at.x;
  g_seen_y = at.y;
  if (!real) {
    LASTINPUTINFO li{sizeof(li)};
    const bool quiet =
        GetLastInputInfo(&li) && GetTickCount() - li.dwTime > 250;
    if (same || quiet) return;
  }
  RECT c;
  GetClientRect(p->hwnd, &c);
  // Relative to the picture as drawn (fitted into this window).
  const RECT d = Drawn(p, c.right, c.bottom);
  const double cw = std::max<LONG>(d.right, 1), ch = std::max<LONG>(d.bottom, 1);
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
  Pointer(p, lp, true);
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
        // At the real window's size (the picture may have twice the pixels
        // of a retina screen): never stretched out of shape. Space around
        // it (snapped bigger than the app allows) stays dark.
        const RECT d = Drawn(p, c.right, c.bottom);
        const int dw = d.right, dh = d.bottom;
        StretchDIBits(dc, 0, 0, dw, dh, 0, 0, p->w, p->h, p->bgra.data(), &bi,
                      DIB_RGB_COLORS, SRCCOPY);
        HBRUSH dark = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
        if (dw < c.right) {
          RECT r{dw, 0, c.right, c.bottom};
          FillRect(dc, &r, dark);
        }
        if (dh < c.bottom) {
          RECT r{0, dh, std::min<LONG>(dw, c.right), c.bottom};
          FillRect(dc, &r, dark);
        }
      } else {
        FillRect(dc, &c, static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)));
      }
      EndPaint(hwnd, &ps);
      return 0;
    }
    case WM_MOUSEACTIVATE:
      return MA_ACTIVATE;
    case WM_MOUSEMOVE:
      Pointer(p, lp);
      return 0;
    case WM_LBUTTONDOWN:
    case WM_LBUTTONDBLCLK:
      Button(p, lp, 0, true);
      return 0;
    case WM_LBUTTONUP:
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
    // ---- a window like any other for Windows (snap, maximize, resize)
    case WM_NCCALCSIZE:
      if (wp) {
        // The picture covers the top too (no title bar of ours); the side
        // and bottom frame stays, invisible, for resizing.
        auto* nc = reinterpret_cast<NCCALCSIZE_PARAMS*>(lp);
        const LONG top = nc->rgrc[0].top;
        DefWindowProcW(hwnd, msg, wp, lp);
        nc->rgrc[0].top = top;
        if (IsZoomed(hwnd)) {
          // Maximized, it hangs over the screen edge by its frame.
          const UINT dpi = GetDpiForWindow(hwnd);
          nc->rgrc[0].top += GetSystemMetricsForDpi(SM_CYFRAME, dpi) +
                             GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
        }
        return 0;
      }
      break;
    case WM_NCACTIVATE:
      return DefWindowProcW(hwnd, msg, wp, -1);  // no frame painting
    case WM_NCHITTEST: {
      const LRESULT hit = DefWindowProcW(hwnd, msg, wp, lp);
      if (hit != HTCLIENT) return hit;  // the invisible side/bottom frame
      const POINT pt{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
      const RECT v = Visible(hwnd);
      if (!IsZoomed(hwnd) && pt.y < v.top + 5) {
        return pt.x < v.left + 16    ? HTTOPLEFT
               : pt.x >= v.right - 16 ? HTTOPRIGHT
                                      : HTTOP;
      }
      // Its title bar strip: dragged by Windows (with snapping).
      if (pt.y < v.top + 32) return HTCAPTION;
      return HTCLIENT;
    }
    case WM_NCMOUSEMOVE: {
      POINT pt{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
      ScreenToClient(hwnd, &pt);
      Pointer(p, MAKELPARAM(pt.x, pt.y));
      break;
    }
    case WM_NCLBUTTONDOWN:
      if (wp == HTCAPTION) {
        // Windows' own move loop (returns on release). Nothing moved: it
        // was a click on the title bar (a tab): that goes over.
        const RECT before = Visible(hwnd);
        POINT pt{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
        DefWindowProcW(hwnd, msg, wp, lp);
        const RECT after = Visible(hwnd);
        if (EqualRect(&before, &after) && !IsIconic(hwnd)) {
          ScreenToClient(hwnd, &pt);
          const LPARAM cl = MAKELPARAM(pt.x, pt.y);
          Button(p, cl, 0, true);
          Button(p, cl, 0, false);
        }
        return 0;
      }
      break;
    case WM_ENTERSIZEMOVE:
      p->sizing = true;
      p->size_from = Visible(hwnd);
      return 0;
    case WM_EXITSIZEMOVE: {
      p->sizing = false;
      KillTimer(hwnd, 1);
      const RECT v = Visible(hwnd);
      // Where it was dropped (maybe back on its own computer's stand-in)
      // and its size: the real window gets the same.
      if (!EqualRect(&v, &p->size_from)) EmitMoved(p, false);
      return 0;
    }
    case WM_WINDOWPOSCHANGED: {
      const auto* pos = reinterpret_cast<const WINDOWPOS*>(lp);
      const bool changed = (pos->flags & (SWP_NOMOVE | SWP_NOSIZE)) !=
                           (SWP_NOMOVE | SWP_NOSIZE);
      if (changed && !p->applying && !p->away && !IsIconic(hwnd)) {
        if (p->sizing) {
          // Being dragged: the real window follows (30 times a second).
          const ULONGLONG now = GetTickCount64();
          if (now - p->live_at >= 33) {
            p->live_at = now;
            EmitMoved(p, true);
          }
        } else {
          // Snapped, maximized or arranged by Windows: once it settles.
          SetTimer(hwnd, 1, 150, nullptr);
        }
      }
      if (changed) InvalidateRect(hwnd, nullptr, FALSE);
      break;
    }
    case WM_TIMER:
      if (wp == 1) {
        KillTimer(hwnd, 1);
        if (!p->sizing) EmitMoved(p, false);
        return 0;
      }
      break;
    case WM_CLOSE:
      // The real window closes (it may ask about saving first); this copy
      // goes when that one is gone.
      Tell(p, "close");
      return 0;
    case WM_SIZE:
      if (wp != SIZE_MINIMIZED && p->away && !p->applying) {
        p->away = false;
        Tell(p, "restored");
      }
      break;
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}
