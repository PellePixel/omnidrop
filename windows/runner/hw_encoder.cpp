#include "hw_encoder.h"

#include <d3d11.h>
#include <dxgi.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <strmif.h>
#include <wrl/client.h>

#include <codecapi.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <mutex>

using Microsoft::WRL::ComPtr;

namespace {

void Set(ICodecAPI* api, const GUID& key, ULONG value) {
  if (!api) return;
  VARIANT v;
  VariantInit(&v);
  v.vt = VT_UI4;
  v.ulVal = value;
  api->SetValue(&key, &v);
}

void SetOn(ICodecAPI* api, const GUID& key) {
  if (!api) return;
  VARIANT v;
  VariantInit(&v);
  v.vt = VT_BOOL;
  v.boolVal = VARIANT_TRUE;
  api->SetValue(&key, &v);
}

// Counts what the encoder asks for, as it happens (no polling: Windows'
// timers are far too coarse for that).
class Pump : public IMFAsyncCallback {
 public:
  explicit Pump(IMFMediaEventGenerator* gen) : gen_(gen) {}

  bool Start() { return SUCCEEDED(gen_->BeginGetEvent(this, nullptr)); }
  void Stop() {
    std::lock_guard<std::mutex> lock(mu_);
    stopped_ = true;
  }
  // Waits until it wants a picture / has a piece.
  bool WaitInput(int ms) { return Wait(&need_, ms); }
  bool WaitOutput(int ms) { return Wait(&have_, ms); }
  bool broken() {
    std::lock_guard<std::mutex> lock(mu_);
    return broken_;
  }

  STDMETHODIMP QueryInterface(REFIID iid, void** out) override {
    if (iid == __uuidof(IUnknown) || iid == __uuidof(IMFAsyncCallback)) {
      *out = static_cast<IMFAsyncCallback*>(this);
      AddRef();
      return S_OK;
    }
    *out = nullptr;
    return E_NOINTERFACE;
  }
  STDMETHODIMP_(ULONG) AddRef() override { return ++refs_; }
  STDMETHODIMP_(ULONG) Release() override {
    const ULONG n = --refs_;
    if (n == 0) delete this;
    return n;
  }
  STDMETHODIMP GetParameters(DWORD*, DWORD*) override { return E_NOTIMPL; }
  STDMETHODIMP Invoke(IMFAsyncResult* r) override {
    ComPtr<IMFMediaEvent> e;
    const HRESULT hr = gen_->EndGetEvent(r, &e);
    MediaEventType type = MEUnknown;
    if (SUCCEEDED(hr) && e) e->GetType(&type);
    bool more;
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (FAILED(hr) || type == MEError) broken_ = true;
      if (type == METransformNeedInput) need_++;
      if (type == METransformHaveOutput) have_++;
      more = !stopped_ && !broken_;
    }
    cv_.notify_all();
    if (more && FAILED(gen_->BeginGetEvent(this, nullptr))) {
      std::lock_guard<std::mutex> lock(mu_);
      broken_ = true;
    }
    return S_OK;
  }

 private:
  virtual ~Pump() = default;
  bool Wait(int* n, int ms) {
    std::unique_lock<std::mutex> lock(mu_);
    cv_.wait_for(lock, std::chrono::milliseconds(ms),
                 [&] { return *n > 0 || broken_; });
    if (*n <= 0 || broken_) return false;
    (*n)--;
    return true;
  }

  std::atomic<ULONG> refs_{1};
  ComPtr<IMFMediaEventGenerator> gen_;
  std::mutex mu_;
  std::condition_variable cv_;
  int need_ = 0;
  int have_ = 0;
  bool stopped_ = false;
  bool broken_ = false;
};

}  // namespace

struct HwEncoder::Impl {
  ComPtr<IMFActivate> activate;
  ComPtr<IMFTransform> mft;
  ComPtr<ICodecAPI> api;
  ComPtr<IMFDXGIDeviceManager> manager;
  Pump* pump = nullptr;
  std::vector<uint8_t> header;
  int w = 0, h = 0, fps = 60, rate = 0;
  int given = 0, got = 0;

  ~Impl() {
    if (pump) pump->Stop();
    if (mft) {
      mft->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
      mft->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
      ComPtr<IMFShutdown> off;
      if (SUCCEEDED(mft.As(&off))) off->Shutdown();
    }
    if (activate) activate->ShutdownObject();
    if (pump) pump->Release();
  }

  bool Open(IMFActivate* a) {
    activate = a;
    if (FAILED(a->ActivateObject(IID_PPV_ARGS(&mft)))) return false;
    ComPtr<IMFAttributes> at;
    if (FAILED(mft->GetAttributes(&at)) || !at) return false;
    UINT32 async = 0;
    at->GetUINT32(MF_TRANSFORM_ASYNC, &async);
    if (!async) return false;
    at->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
    at->SetUINT32(CODECAPI_AVLowLatencyMode, TRUE);
    // A device on the card the encoder belongs to, where it wants one.
    UINT32 aware = 0;
    at->GetUINT32(MF_SA_D3D11_AWARE, &aware);
    if (aware) GiveDevice();
    mft.As(&api);
    SetOn(api.Get(), CODECAPI_AVLowLatencyMode);
    Set(api.Get(), CODECAPI_AVEncCommonRateControlMode,
        eAVEncCommonRateControlMode_CBR);
    Set(api.Get(), CODECAPI_AVEncCommonMeanBitRate, static_cast<ULONG>(rate));
    Set(api.Get(), CODECAPI_AVEncMPVDefaultBPictureCount, 0);
    Set(api.Get(), CODECAPI_AVEncMPVGOPSize, 36000);

    ComPtr<IMFMediaType> out, in;
    if (FAILED(MFCreateMediaType(&out)) || FAILED(MFCreateMediaType(&in))) {
      return false;
    }
    const auto common = [&](IMFMediaType* t) {
      t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
      MFSetAttributeSize(t, MF_MT_FRAME_SIZE, static_cast<UINT32>(w),
                         static_cast<UINT32>(h));
      MFSetAttributeRatio(t, MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1);
      MFSetAttributeRatio(t, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
      t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
      t->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
      t->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
      t->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
    };
    common(out.Get());
    out->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    out->SetUINT32(MF_MT_AVG_BITRATE, static_cast<UINT32>(rate));
    out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_High);
    if (FAILED(mft->SetOutputType(0, out.Get(), 0))) return false;
    common(in.Get());
    in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
    if (FAILED(mft->SetInputType(0, in.Get(), 0))) return false;

    ComPtr<IMFMediaEventGenerator> gen;
    if (FAILED(mft.As(&gen))) return false;
    pump = new Pump(gen.Get());
    if (!pump->Start()) return false;
    if (FAILED(mft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)) ||
        FAILED(mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0))) {
      return false;
    }
    return true;
  }

  void GiveDevice() {
    UINT32 vendor = 0;
    wchar_t id[32] = L"";
    UINT32 n = 0;
    if (SUCCEEDED(activate->GetString(MFT_ENUM_HARDWARE_VENDOR_ID_Attribute,
                                      id, 32, &n))) {
      // "VEN_1002"
      if (const wchar_t* u = wcschr(id, L'_')) {
        vendor = static_cast<UINT32>(wcstoul(u + 1, nullptr, 16));
      }
    }
    ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return;
    ComPtr<IDXGIAdapter1> ad;
    for (UINT i = 0; factory->EnumAdapters1(i, &ad) == S_OK; i++) {
      DXGI_ADAPTER_DESC1 d{};
      ad->GetDesc1(&d);
      if (d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) continue;
      if (vendor && d.VendorId != vendor) continue;
      ComPtr<ID3D11Device> dev;
      if (FAILED(D3D11CreateDevice(
              ad.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr,
              D3D11_CREATE_DEVICE_BGRA_SUPPORT |
                  D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
              nullptr, 0, D3D11_SDK_VERSION, &dev, nullptr, nullptr))) {
        continue;
      }
      ComPtr<ID3D10Multithread> mt;
      if (SUCCEEDED(dev.As(&mt))) mt->SetMultithreadProtected(TRUE);
      UINT token = 0;
      if (FAILED(MFCreateDXGIDeviceManager(&token, &manager)) ||
          FAILED(manager->ResetDevice(dev.Get(), token)) ||
          FAILED(mft->ProcessMessage(
              MFT_MESSAGE_SET_D3D_MANAGER,
              reinterpret_cast<ULONG_PTR>(manager.Get())))) {
        manager.Reset();
        continue;
      }
      return;
    }
  }

  bool Take(std::vector<uint8_t>* out, bool* whole) {
    MFT_OUTPUT_STREAM_INFO info{};
    if (FAILED(mft->GetOutputStreamInfo(0, &info))) return false;
    MFT_OUTPUT_DATA_BUFFER ob{};
    ComPtr<IMFSample> mine;
    if (!(info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES |
                          MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
      ComPtr<IMFMediaBuffer> b;
      if (FAILED(MFCreateSample(&mine)) ||
          FAILED(MFCreateMemoryBuffer(
              std::max<DWORD>(info.cbSize, static_cast<DWORD>(w * h * 2)),
              &b))) {
        return false;
      }
      mine->AddBuffer(b.Get());
      ob.pSample = mine.Get();
    }
    DWORD status = 0;
    const HRESULT hr = mft->ProcessOutput(0, 1, &ob, &status);
    if (ob.pEvents) ob.pEvents->Release();
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      ComPtr<IMFMediaType> t;
      return SUCCEEDED(mft->GetOutputAvailableType(0, 0, &t)) &&
             SUCCEEDED(mft->SetOutputType(0, t.Get(), 0));
    }
    if (FAILED(hr) || !ob.pSample) return false;
    ComPtr<IMFSample> s;
    if (mine) {
      s = mine;
    } else {
      s.Attach(ob.pSample);
    }
    got++;
    UINT32 clean = 0;
    if (SUCCEEDED(s->GetUINT32(MFSampleExtension_CleanPoint, &clean)) && clean) {
      *whole = true;
    }
    ComPtr<IMFMediaBuffer> b;
    if (FAILED(s->ConvertToContiguousBuffer(&b))) return false;
    BYTE* p = nullptr;
    DWORD len = 0;
    if (FAILED(b->Lock(&p, nullptr, &len))) return false;
    out->insert(out->end(), p, p + len);
    b->Unlock();
    return true;
  }
};

HwEncoder::HwEncoder() = default;
HwEncoder::~HwEncoder() = default;

bool HwEncoder::Init(int w, int h, int fps, int bitrate) {
  impl_.reset();
  MFT_REGISTER_TYPE_INFO in{MFMediaType_Video, MFVideoFormat_NV12};
  MFT_REGISTER_TYPE_INFO out{MFMediaType_Video, MFVideoFormat_H264};
  IMFActivate** list = nullptr;
  UINT32 count = 0;
  if (FAILED(MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER,
                       MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
                       &in, &out, &list, &count))) {
    return false;
  }
  for (UINT32 i = 0; i < count && !impl_; i++) {
    auto m = std::make_unique<Impl>();
    m->w = w;
    m->h = h;
    m->fps = fps;
    m->rate = bitrate;
    if (!m->Open(list[i])) continue;
    wchar_t n[128] = L"";
    UINT32 len = 0;
    list[i]->GetString(MFT_FRIENDLY_NAME_Attribute, n, 128, &len);
    name_.clear();
    for (const wchar_t* c = n; *c; c++) {
      name_.push_back(*c < 128 ? static_cast<char>(*c) : '?');
    }
    impl_ = std::move(m);
  }
  for (UINT32 i = 0; i < count; i++) list[i]->Release();
  CoTaskMemFree(list);
  return impl_ != nullptr;
}

void HwEncoder::SetBitrate(int bitrate) {
  if (!impl_) return;
  impl_->rate = bitrate;
  Set(impl_->api.Get(), CODECAPI_AVEncCommonMeanBitRate,
      static_cast<ULONG>(bitrate));
}

bool HwEncoder::Encode(const std::vector<uint8_t>& nv12, long long time,
                       bool key, std::vector<uint8_t>* out, bool* whole) {
  if (!impl_) return false;
  Impl& m = *impl_;
  if (!m.pump->WaitInput(500)) return false;
  ComPtr<IMFSample> s;
  ComPtr<IMFMediaBuffer> b;
  BYTE* p = nullptr;
  const DWORD n = static_cast<DWORD>(nv12.size());
  if (FAILED(MFCreateSample(&s)) || FAILED(MFCreateMemoryBuffer(n, &b)) ||
      FAILED(b->Lock(&p, nullptr, nullptr))) {
    return false;
  }
  std::memcpy(p, nv12.data(), n);
  b->Unlock();
  b->SetCurrentLength(n);
  s->AddBuffer(b.Get());
  s->SetSampleTime(time);
  s->SetSampleDuration(10000000 / std::max(1, m.fps));
  if (key) Set(m.api.Get(), CODECAPI_AVEncVideoForceKeyFrame, 1);
  if (FAILED(m.mft->ProcessInput(0, s.Get(), 0))) return false;
  m.given++;
  // Its piece: normally within a few ms. One that keeps pictures back even
  // in low-latency mode is of no use here.
  while (m.got < m.given) {
    if (!m.pump->WaitOutput(m.given == 1 ? 1000 : 250)) return false;
    if (!m.Take(out, whole)) return false;
  }
  if (*whole && m.header.empty()) {
    ComPtr<IMFMediaType> cur;
    UINT32 len = 0;
    if (SUCCEEDED(m.mft->GetOutputCurrentType(0, &cur)) &&
        SUCCEEDED(cur->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &len)) && len) {
      m.header.resize(len);
      if (FAILED(cur->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, m.header.data(), len,
                              nullptr))) {
        m.header.clear();
      }
    }
  }
  if (*whole && !m.header.empty()) {
    bool has = false;  // SPS already in it?
    for (size_t i = 0; i + 3 < out->size() && i < 256 && !has; i++) {
      const uint8_t* q = out->data() + i;
      has = q[0] == 0 && q[1] == 0 && q[2] == 1 && (q[3] & 0x1F) == 7;
    }
    if (!has) out->insert(out->begin(), m.header.begin(), m.header.end());
  }
  return true;
}
