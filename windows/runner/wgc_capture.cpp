#include "wgc_capture.h"

#include <d3d11.h>
#include <dxgi.h>

#pragma warning(push, 0)
#include <windows.graphics.capture.interop.h>
#include <windows.graphics.directx.direct3d11.interop.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Metadata.h>
#include <winrt/Windows.Graphics.Capture.h>
#include <winrt/Windows.Graphics.DirectX.h>
#include <winrt/Windows.Graphics.DirectX.Direct3D11.h>
#pragma warning(pop)

#include <algorithm>
#include <cstring>

namespace wgc = winrt::Windows::Graphics::Capture;
namespace wd3d = winrt::Windows::Graphics::DirectX::Direct3D11;

struct WgcWindow::Impl {
  winrt::com_ptr<ID3D11Device> d3d;
  winrt::com_ptr<ID3D11DeviceContext> ctx;
  wd3d::IDirect3DDevice device{nullptr};
  wgc::GraphicsCaptureItem item{nullptr};
  wgc::Direct3D11CaptureFramePool pool{nullptr};
  wgc::GraphicsCaptureSession session{nullptr};
  winrt::com_ptr<ID3D11Texture2D> staging;
  winrt::Windows::Graphics::SizeInt32 size{0, 0};
  bool failed = false;
  winrt::event_token token{};

  ~Impl() {
    try {
      if (pool && token) pool.FrameArrived(token);
      if (session) session.Close();
      if (pool) pool.Close();
    } catch (...) {
    }
  }
};

WgcWindow::WgcWindow() = default;
WgcWindow::~WgcWindow() = default;

bool WgcWindow::failed() const { return !impl_ || impl_->failed; }

bool WgcWindow::Start(HWND hwnd, HANDLE arrived) {
  impl_.reset();
  try {
    if (!wgc::GraphicsCaptureSession::IsSupported()) return false;
    auto m = std::make_unique<Impl>();
    D3D_FEATURE_LEVEL level{};
    if (FAILED(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr,
                                 D3D11_CREATE_DEVICE_BGRA_SUPPORT, nullptr, 0,
                                 D3D11_SDK_VERSION, m->d3d.put(), &level,
                                 m->ctx.put()))) {
      return false;
    }
    auto dxgi = m->d3d.as<IDXGIDevice>();
    winrt::com_ptr<::IInspectable> inspectable;
    if (FAILED(CreateDirect3D11DeviceFromDXGIDevice(dxgi.get(),
                                                    inspectable.put()))) {
      return false;
    }
    m->device = inspectable.as<wd3d::IDirect3DDevice>();
    auto interop = winrt::get_activation_factory<wgc::GraphicsCaptureItem,
                                                 IGraphicsCaptureItemInterop>();
    if (FAILED(interop->CreateForWindow(
            hwnd, winrt::guid_of<wgc::GraphicsCaptureItem>(),
            winrt::put_abi(m->item)))) {
      return false;
    }
    m->size = m->item.Size();
    if (m->size.Width <= 0 || m->size.Height <= 0) return false;
    // Free-threaded: frames are taken from this (the capture) thread, no
    // dispatcher needed. Two buffers: newest wins.
    m->pool = wgc::Direct3D11CaptureFramePool::CreateFreeThreaded(
        m->device, winrt::Windows::Graphics::DirectX::DirectXPixelFormat::B8G8R8A8UIntNormalized, 2,
        m->size);
    if (arrived) {
      m->token = m->pool.FrameArrived(
          [arrived](const auto&, const auto&) { SetEvent(arrived); });
    }
    m->session = m->pool.CreateCaptureSession(m->item);
    using winrt::Windows::Foundation::Metadata::ApiInformation;
    const wchar_t* cls = L"Windows.Graphics.Capture.GraphicsCaptureSession";
    try {
      // The cursor is drawn by us where it should be (or not at all).
      if (ApiInformation::IsPropertyPresent(cls, L"IsCursorCaptureEnabled")) {
        m->session.IsCursorCaptureEnabled(false);
      }
      // No yellow frame round the window (where Windows allows it).
      if (ApiInformation::IsPropertyPresent(cls, L"IsBorderRequired")) {
        m->session.IsBorderRequired(false);
      }
    } catch (...) {
    }
    m->session.StartCapture();
    impl_ = std::move(m);
    return true;
  } catch (...) {
    impl_.reset();
    return false;
  }
}

bool WgcWindow::Latest(std::vector<uint8_t>* bgra, int* w, int* h) {
  if (!impl_ || impl_->failed) return false;
  Impl& m = *impl_;
  try {
    // Only the newest of what arrived since last time.
    wgc::Direct3D11CaptureFrame frame{nullptr};
    for (auto f = m.pool.TryGetNextFrame(); f; f = m.pool.TryGetNextFrame()) {
      if (frame) frame.Close();
      frame = f;
    }
    if (!frame) return false;
    const auto cs = frame.ContentSize();
    if (cs.Width != m.size.Width || cs.Height != m.size.Height) {
      // Resized: next frames come at the new size.
      m.size = cs;
      m.pool.Recreate(m.device,
                      winrt::Windows::Graphics::DirectX::DirectXPixelFormat::B8G8R8A8UIntNormalized, 2,
                      m.size);
      frame.Close();
      return false;
    }
    auto access = frame.Surface()
                      .as<::Windows::Graphics::DirectX::Direct3D11::
                              IDirect3DDxgiInterfaceAccess>();
    winrt::com_ptr<ID3D11Texture2D> tex;
    if (FAILED(access->GetInterface(IID_PPV_ARGS(tex.put())))) {
      frame.Close();
      return false;
    }
    D3D11_TEXTURE2D_DESC d{};
    tex->GetDesc(&d);
    const int fw = std::min<int>(static_cast<int>(d.Width), cs.Width);
    const int fh = std::min<int>(static_cast<int>(d.Height), cs.Height);
    if (fw <= 0 || fh <= 0) {
      frame.Close();
      return false;
    }
    D3D11_TEXTURE2D_DESC sd{};
    if (m.staging) m.staging->GetDesc(&sd);
    if (!m.staging || sd.Width != d.Width || sd.Height != d.Height) {
      D3D11_TEXTURE2D_DESC nd = d;
      nd.Usage = D3D11_USAGE_STAGING;
      nd.BindFlags = 0;
      nd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
      nd.MiscFlags = 0;
      nd.MipLevels = 1;
      nd.ArraySize = 1;
      nd.SampleDesc.Count = 1;
      m.staging = nullptr;
      if (FAILED(m.d3d->CreateTexture2D(&nd, nullptr, m.staging.put()))) {
        frame.Close();
        return false;
      }
    }
    m.ctx->CopyResource(m.staging.get(), tex.get());
    frame.Close();
    D3D11_MAPPED_SUBRESOURCE map{};
    if (FAILED(m.ctx->Map(m.staging.get(), 0, D3D11_MAP_READ, 0, &map))) {
      return false;
    }
    bgra->resize(static_cast<size_t>(fw) * fh * 4);
    const auto* src = static_cast<const uint8_t*>(map.pData);
    for (int y = 0; y < fh; y++) {
      std::memcpy(bgra->data() + static_cast<size_t>(y) * fw * 4,
                  src + static_cast<size_t>(y) * map.RowPitch,
                  static_cast<size_t>(fw) * 4);
    }
    m.ctx->Unmap(m.staging.get(), 0);
    *w = fw;
    *h = fh;
    return true;
  } catch (...) {
    m.failed = true;  // closed window, lost device: PrintWindow from now on
    return false;
  }
}
