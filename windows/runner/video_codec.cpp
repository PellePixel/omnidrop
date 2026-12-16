#include "video_codec.h"

#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mftransform.h>
#include <strmif.h>
#include <wmcodecdsp.h>

#include <initguid.h>

#include <codecapi.h>
#include <emmintrin.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>

namespace {

template <typename T>
void SafeRelease(T*& p) {
  if (p) {
    p->Release();
    p = nullptr;
  }
}

void StartMF() {
  static bool started = false;
  if (!started) {
    started = SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_LITE));
  }
}

void SetU32(ICodecAPI* api, const GUID& key, ULONG value) {
  if (!api) return;
  VARIANT v;
  VariantInit(&v);
  v.vt = VT_UI4;
  v.ulVal = value;
  api->SetValue(&key, &v);
}

void SetBool(ICodecAPI* api, const GUID& key, bool value) {
  if (!api) return;
  VARIANT v;
  VariantInit(&v);
  v.vt = VT_BOOL;
  v.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
  api->SetValue(&key, &v);
}

inline uint8_t Clamp(int v) {
  return static_cast<uint8_t>(v < 0 ? 0 : v > 255 ? 255 : v);
}

// BT.709, video range (16-235), both ways; chroma from 2x2 averages.
// Four pixels at a time (SSE2, every 64-bit PC has it): this runs for every
// picture of a window in use.
void BgraToNv12(const uint8_t* src, int stride, int w, int h, uint8_t* dst) {
  uint8_t* uv = dst + static_cast<size_t>(w) * h;
  const __m128i zero = _mm_setzero_si128();
  const __m128i ky = _mm_setr_epi16(16, 157, 47, 0, 16, 157, 47, 0);
  const __m128i round_y = _mm_set1_epi32(128 + (16 << 8));
  const auto add_pairs = [](__m128i a, __m128i b) {
    const __m128 x = _mm_castsi128_ps(a), y = _mm_castsi128_ps(b);
    return _mm_add_epi32(
        _mm_castps_si128(_mm_shuffle_ps(x, y, _MM_SHUFFLE(2, 0, 2, 0))),
        _mm_castps_si128(_mm_shuffle_ps(x, y, _MM_SHUFFLE(3, 1, 3, 1))));
  };
  for (int y = 0; y < h; y++) {
    const uint8_t* s = src + static_cast<size_t>(y) * stride;
    uint8_t* d = dst + static_cast<size_t>(y) * w;
    int x = 0;
    for (; x + 8 <= w; x += 8) {
      __m128i part[2];
      for (int k = 0; k < 2; k++) {
        const __m128i p = _mm_loadu_si128(
            reinterpret_cast<const __m128i*>(s + (x + k * 4) * 4));
        part[k] = _mm_srai_epi32(
            _mm_add_epi32(
                add_pairs(_mm_madd_epi16(_mm_unpacklo_epi8(p, zero), ky),
                          _mm_madd_epi16(_mm_unpackhi_epi8(p, zero), ky)),
                round_y),
            8);
      }
      const __m128i v = _mm_packs_epi32(part[0], part[1]);
      _mm_storel_epi64(reinterpret_cast<__m128i*>(d + x),
                       _mm_packus_epi16(v, v));
    }
    for (; x < w; x++) {
      const int b = s[x * 4], g = s[x * 4 + 1], r = s[x * 4 + 2];
      d[x] = static_cast<uint8_t>(((47 * r + 157 * g + 16 * b + 128) >> 8) + 16);
    }
  }
  const __m128i ku = _mm_setr_epi16(113, -87, -26, 0, 113, -87, -26, 0);
  const __m128i kv = _mm_setr_epi16(-10, -103, 113, 0, -10, -103, 113, 0);
  const __m128i round_c = _mm_set1_epi32(512 + (128 << 10));
  for (int y = 0; y < h / 2; y++) {
    const uint8_t* s0 = src + static_cast<size_t>(2 * y) * stride;
    const uint8_t* s1 = s0 + stride;
    uint8_t* d = uv + static_cast<size_t>(y) * w;
    int x = 0;
    for (; x + 2 <= w / 2; x += 2) {
      const __m128i a =
          _mm_loadu_si128(reinterpret_cast<const __m128i*>(s0 + x * 8));
      const __m128i b =
          _mm_loadu_si128(reinterpret_cast<const __m128i*>(s1 + x * 8));
      const __m128i lo = _mm_add_epi16(_mm_unpacklo_epi8(a, zero),
                                       _mm_unpacklo_epi8(b, zero));
      const __m128i hi = _mm_add_epi16(_mm_unpackhi_epi8(a, zero),
                                       _mm_unpackhi_epi8(b, zero));
      const __m128i sum =
          _mm_add_epi16(_mm_unpacklo_epi64(lo, hi), _mm_unpackhi_epi64(lo, hi));
      // u0 u1 v0 v1
      __m128i c =
          add_pairs(_mm_madd_epi16(sum, ku), _mm_madd_epi16(sum, kv));
      c = _mm_srai_epi32(_mm_add_epi32(c, round_c), 10);
      c = _mm_shuffle_epi32(c, _MM_SHUFFLE(3, 1, 2, 0));
      c = _mm_packs_epi32(c, c);
      c = _mm_packus_epi16(c, c);
      const int four = _mm_cvtsi128_si32(c);
      std::memcpy(d + x * 2, &four, 4);
    }
    for (; x < w / 2; x++) {
      const int i = x * 8;
      const int b = s0[i] + s0[i + 4] + s1[i] + s1[i + 4];
      const int g = s0[i + 1] + s0[i + 5] + s1[i + 1] + s1[i + 5];
      const int r = s0[i + 2] + s0[i + 6] + s1[i + 2] + s1[i + 6];
      // Sums of four: divide by 4 * 256.
      d[x * 2] = Clamp(((-26 * r - 87 * g + 113 * b + 512) >> 10) + 128);
      d[x * 2 + 1] = Clamp(((113 * r - 103 * g - 10 * b + 512) >> 10) + 128);
    }
  }
}

void Nv12ToBgra(const uint8_t* yp, const uint8_t* uvp, int pitch, int w, int h,
                uint8_t* dst) {
  for (int y = 0; y < h; y++) {
    const uint8_t* ys = yp + static_cast<size_t>(y) * pitch;
    const uint8_t* uvs = uvp + static_cast<size_t>(y / 2) * pitch;
    uint8_t* d = dst + static_cast<size_t>(y) * w * 4;
    for (int x = 0; x < w; x++) {
      const int c = 298 * (ys[x] - 16);
      const int u = uvs[(x / 2) * 2] - 128;
      const int v = uvs[(x / 2) * 2 + 1] - 128;
      d[x * 4] = Clamp((c + 541 * u + 128) >> 8);
      d[x * 4 + 1] = Clamp((c - 55 * u - 136 * v + 128) >> 8);
      d[x * 4 + 2] = Clamp((c + 459 * v + 128) >> 8);
      d[x * 4 + 3] = 255;
    }
  }
}

// The NAL unit types in an Annex B stream.
std::vector<int> NalTypes(const uint8_t* b, size_t n) {
  std::vector<int> types;
  for (size_t i = 0; i + 3 < n; i++) {
    if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) {
      types.push_back(b[i + 3] & 0x1F);
      i += 2;
    }
  }
  return types;
}

bool Has(const std::vector<int>& types, int t) {
  return std::find(types.begin(), types.end(), t) != types.end();
}

IMFSample* MakeSample(DWORD size) {
  IMFSample* s = nullptr;
  IMFMediaBuffer* b = nullptr;
  if (FAILED(MFCreateSample(&s))) return nullptr;
  if (FAILED(MFCreateMemoryBuffer(size, &b))) {
    s->Release();
    return nullptr;
  }
  s->AddBuffer(b);
  b->Release();
  return s;
}

IMFSample* SampleOf(const uint8_t* data, size_t n) {
  IMFSample* s = MakeSample(static_cast<DWORD>(n));
  if (!s) return nullptr;
  IMFMediaBuffer* b = nullptr;
  BYTE* p = nullptr;
  if (SUCCEEDED(s->GetBufferByIndex(0, &b)) && SUCCEEDED(b->Lock(&p, nullptr, nullptr))) {
    memcpy(p, data, n);
    b->Unlock();
    b->SetCurrentLength(static_cast<DWORD>(n));
  }
  SafeRelease(b);
  return s;
}

}  // namespace

bool H264Available() {
  StartMF();
  IMFTransform* t = nullptr;
  if (FAILED(CoCreateInstance(CLSID_CMSH264DecoderMFT, nullptr,
                              CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&t)))) {
    return false;
  }
  t->Release();
  return true;
}

// ------------------------------------------------------------------ encoder

void HalfSize(const uint8_t* bgra, int stride, int w, int h,
              std::vector<uint8_t>* out, int* ow, int* oh) {
  const int hw = (w / 2) & ~1, hh = (h / 2) & ~1;
  *ow = hw;
  *oh = hh;
  out->resize(static_cast<size_t>(hw) * hh * 4);
  for (int y = 0; y < hh; y++) {
    const uint8_t* a = bgra + static_cast<size_t>(2 * y) * stride;
    const uint8_t* b = a + stride;
    uint8_t* d = out->data() + static_cast<size_t>(y) * hw * 4;
    int x = 0;
    for (; x + 4 <= hw; x += 4) {
      const auto row = [x](const uint8_t* p, int k) {
        return _mm_loadu_si128(
            reinterpret_cast<const __m128i*>(p + x * 8 + k * 16));
      };
      const __m128 l =
          _mm_castsi128_ps(_mm_avg_epu8(row(a, 0), row(b, 0)));
      const __m128 r =
          _mm_castsi128_ps(_mm_avg_epu8(row(a, 1), row(b, 1)));
      const __m128i even =
          _mm_castps_si128(_mm_shuffle_ps(l, r, _MM_SHUFFLE(2, 0, 2, 0)));
      const __m128i odd =
          _mm_castps_si128(_mm_shuffle_ps(l, r, _MM_SHUFFLE(3, 1, 3, 1)));
      _mm_storeu_si128(reinterpret_cast<__m128i*>(d + x * 4),
                       _mm_avg_epu8(even, odd));
    }
    for (; x < hw; x++) {
      for (int c = 0; c < 4; c++) {
        d[x * 4 + c] = static_cast<uint8_t>(
            (a[x * 8 + c] + a[x * 8 + 4 + c] + b[x * 8 + c] +
             b[x * 8 + 4 + c] + 2) >> 2);
      }
    }
  }
}

H264Encoder::~H264Encoder() { Release(); }

void H264Encoder::Release() {
  if (mft_) {
    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
  }
  SafeRelease(api_);
  SafeRelease(mft_);
  w_ = h_ = rate_ = 0;
  header_.clear();
}

bool H264Encoder::Init(int w, int h, int bitrate) {
  Release();
  StartMF();
  if (w < 16 || h < 16 || (w & 1) || (h & 1)) return false;
  if (FAILED(CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr,
                              CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&mft_)))) {
    return false;
  }
  mft_->QueryInterface(IID_PPV_ARGS(&api_));
  // Every picture out as soon as it's in, no reordering, and whole
  // pictures only when a viewer asks for one.
  SetBool(api_, CODECAPI_AVLowLatencyMode, true);
  SetU32(api_, CODECAPI_AVEncCommonRateControlMode,
         eAVEncCommonRateControlMode_UnconstrainedVBR);
  SetU32(api_, CODECAPI_AVEncCommonMeanBitRate, static_cast<ULONG>(bitrate));
  SetU32(api_, CODECAPI_AVEncMPVDefaultBPictureCount, 0);
  SetU32(api_, CODECAPI_AVEncMPVGOPSize, 3600);
  // The encoder runs on the processor: fast settings and two threads, not
  // all of them, or a big moving window makes the whole PC slow.
  SetU32(api_, CODECAPI_AVEncCommonQualityVsSpeed, 0);
  SetU32(api_, CODECAPI_AVEncNumWorkerThreads, 2);

  bool ok = false;
  IMFMediaType* out = nullptr;
  IMFMediaType* in = nullptr;
  do {
    if (FAILED(MFCreateMediaType(&out))) break;
    out->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    out->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    out->SetUINT32(MF_MT_AVG_BITRATE, static_cast<UINT32>(bitrate));
    MFSetAttributeSize(out, MF_MT_FRAME_SIZE, static_cast<UINT32>(w),
                       static_cast<UINT32>(h));
    MFSetAttributeRatio(out, MF_MT_FRAME_RATE, 30, 1);
    MFSetAttributeRatio(out, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    out->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    out->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_High);
    out->SetUINT32(MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
    out->SetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
    out->SetUINT32(MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
    if (FAILED(mft_->SetOutputType(0, out, 0))) break;
    if (FAILED(MFCreateMediaType(&in))) break;
    in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
    MFSetAttributeSize(in, MF_MT_FRAME_SIZE, static_cast<UINT32>(w),
                       static_cast<UINT32>(h));
    MFSetAttributeRatio(in, MF_MT_FRAME_RATE, 30, 1);
    MFSetAttributeRatio(in, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    if (FAILED(mft_->SetInputType(0, in, 0))) break;
    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    ok = true;
  } while (false);
  SafeRelease(in);
  SafeRelease(out);
  if (!ok) {
    Release();
    return false;
  }
  w_ = w;
  h_ = h;
  rate_ = bitrate;
  nv12_.resize(static_cast<size_t>(w) * h * 3 / 2);
  start_ = std::chrono::steady_clock::now();
  last_time_ = -1;
  return true;
}

void H264Encoder::SetBitrate(int bitrate) {
  if (std::abs(bitrate - rate_) <= rate_ / 20) return;
  rate_ = bitrate;
  SetU32(api_, CODECAPI_AVEncCommonMeanBitRate, static_cast<ULONG>(bitrate));
}

bool H264Encoder::Encode(const uint8_t* bgra, int stride, bool key,
                         std::vector<uint8_t>* out, bool* whole) {
  out->clear();
  *whole = false;
  if (!mft_) return false;
  BgraToNv12(bgra, stride, w_, h_, nv12_.data());
  // Real time stamps (100 ns), so the bit rate is spread over real time.
  long long t = std::chrono::duration_cast<std::chrono::microseconds>(
                    std::chrono::steady_clock::now() - start_)
                    .count() *
                10;
  if (t <= last_time_) t = last_time_ + 1;
  last_time_ = t;
  if (key) SetU32(api_, CODECAPI_AVEncVideoForceKeyFrame, 1);
  IMFSample* s = SampleOf(nv12_.data(), nv12_.size());
  if (!s) return false;
  s->SetSampleTime(t);
  s->SetSampleDuration(333333);
  HRESULT hr = mft_->ProcessInput(0, s, 0);
  if (hr == MF_E_NOTACCEPTING) {
    Drain(out, whole);
    hr = mft_->ProcessInput(0, s, 0);
  }
  s->Release();
  if (FAILED(hr)) return false;
  if (!Drain(out, whole)) return false;
  if (*whole && !out->empty()) {
    const auto types = NalTypes(out->data(), out->size());
    if (!Has(types, 7)) {
      if (header_.empty()) {
        IMFMediaType* cur = nullptr;
        if (SUCCEEDED(mft_->GetOutputCurrentType(0, &cur))) {
          UINT32 n = 0;
          if (SUCCEEDED(cur->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &n)) &&
              n > 0) {
            header_.resize(n);
            if (FAILED(cur->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER,
                                    header_.data(), n, nullptr))) {
              header_.clear();
            }
          }
          cur->Release();
        }
      }
      out->insert(out->begin(), header_.begin(), header_.end());
    }
  }
  return true;
}

bool H264Encoder::Drain(std::vector<uint8_t>* out, bool* whole) {
  for (int guard = 0; guard < 8; guard++) {
    MFT_OUTPUT_STREAM_INFO info{};
    if (FAILED(mft_->GetOutputStreamInfo(0, &info))) return false;
    const bool provides =
        (info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES |
                         MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
    IMFSample* mine = nullptr;
    if (!provides) {
      mine = MakeSample(std::max<DWORD>(info.cbSize,
                                        static_cast<DWORD>(w_ * h_ * 2)));
      if (!mine) return false;
    }
    MFT_OUTPUT_DATA_BUFFER ob{};
    ob.dwStreamID = 0;
    ob.pSample = mine;
    DWORD status = 0;
    const HRESULT hr = mft_->ProcessOutput(0, 1, &ob, &status);
    if (ob.pEvents) ob.pEvents->Release();
    if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
      SafeRelease(mine);
      return true;
    }
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      SafeRelease(mine);
      IMFMediaType* t = nullptr;
      if (SUCCEEDED(mft_->GetOutputAvailableType(0, 0, &t))) {
        mft_->SetOutputType(0, t, 0);
        t->Release();
      }
      header_.clear();
      continue;
    }
    if (FAILED(hr) || !ob.pSample) {
      if (ob.pSample && ob.pSample != mine) ob.pSample->Release();
      SafeRelease(mine);
      return false;
    }
    IMFSample* got = ob.pSample;
    UINT32 clean = 0;
    if (SUCCEEDED(got->GetUINT32(MFSampleExtension_CleanPoint, &clean)) &&
        clean) {
      *whole = true;
    }
    IMFMediaBuffer* b = nullptr;
    if (SUCCEEDED(got->ConvertToContiguousBuffer(&b))) {
      BYTE* p = nullptr;
      DWORD len = 0;
      if (SUCCEEDED(b->Lock(&p, nullptr, &len))) {
        out->insert(out->end(), p, p + len);
        b->Unlock();
      }
      b->Release();
    }
    got->Release();  // ours or the encoder's: one reference either way
  }
  return true;
}

// ------------------------------------------------------------------ decoder

H264Decoder::~H264Decoder() { Release(); }

void H264Decoder::Release() {
  SafeRelease(mft_);
  have_key_ = false;
  fw_ = fh_ = 0;
  stride_ = 0;
}

bool H264Decoder::Init() {
  Release();
  StartMF();
  if (FAILED(CoCreateInstance(CLSID_CMSH264DecoderMFT, nullptr,
                              CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&mft_)))) {
    return false;
  }
  // Each picture out as soon as it's in (not after a few more).
  IMFAttributes* attrs = nullptr;
  if (SUCCEEDED(mft_->GetAttributes(&attrs)) && attrs) {
    attrs->SetUINT32(CODECAPI_AVLowLatencyMode, TRUE);
    attrs->Release();
  }
  ICodecAPI* api = nullptr;
  if (SUCCEEDED(mft_->QueryInterface(IID_PPV_ARGS(&api)))) {
    SetBool(api, CODECAPI_AVLowLatencyMode, true);
    api->Release();
  }
  IMFMediaType* in = nullptr;
  bool ok = false;
  if (SUCCEEDED(MFCreateMediaType(&in))) {
    in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeRatio(in, MF_MT_FRAME_RATE, 30, 1);
    ok = SUCCEEDED(mft_->SetInputType(0, in, 0));
    in->Release();
  }
  if (!ok) {
    Release();
    return false;
  }
  // Known for sure only once the first picture is in (stream change).
  PickOutput();
  mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
  mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  return true;
}

bool H264Decoder::PickOutput() {
  for (DWORD i = 0;; i++) {
    IMFMediaType* t = nullptr;
    if (FAILED(mft_->GetOutputAvailableType(0, i, &t))) return false;
    GUID sub{};
    t->GetGUID(MF_MT_SUBTYPE, &sub);
    if (sub == MFVideoFormat_NV12 && SUCCEEDED(mft_->SetOutputType(0, t, 0))) {
      MFGetAttributeSize(t, MF_MT_FRAME_SIZE, &fw_, &fh_);
      UINT32 s = 0;
      stride_ = SUCCEEDED(t->GetUINT32(MF_MT_DEFAULT_STRIDE, &s))
                    ? static_cast<LONG>(s)
                    : static_cast<LONG>(fw_);
      if (stride_ <= 0) stride_ = static_cast<LONG>(fw_);
      t->Release();
      return true;
    }
    t->Release();
  }
}

bool H264Decoder::Copy(IMFSample* s, int pw, int ph, std::vector<uint8_t>* bgra,
                       int* w, int* h) {
  if (fw_ == 0 || fh_ == 0) return false;
  const int fw = static_cast<int>(fw_), fh = static_cast<int>(fh_);
  const int cw = pw > 0 ? std::min(pw, fw) : fw;
  const int ch = ph > 0 ? std::min(ph, fh) : fh;
  IMFMediaBuffer* b = nullptr;
  if (FAILED(s->GetBufferByIndex(0, &b))) return false;
  bool ok = false;
  IMF2DBuffer* b2 = nullptr;
  BYTE* p = nullptr;
  LONG pitch = 0;
  if (SUCCEEDED(b->QueryInterface(IID_PPV_ARGS(&b2))) &&
      SUCCEEDED(b2->Lock2D(&p, &pitch))) {
    bgra->resize(static_cast<size_t>(cw) * ch * 4);
    Nv12ToBgra(p, p + static_cast<size_t>(pitch) * fh_, pitch, cw, ch,
               bgra->data());
    b2->Unlock2D();
    ok = true;
  } else {
    DWORD len = 0;
    if (SUCCEEDED(b->Lock(&p, nullptr, &len))) {
      const size_t need = static_cast<size_t>(stride_) * fh_ * 3 / 2;
      if (len >= need) {
        bgra->resize(static_cast<size_t>(cw) * ch * 4);
        Nv12ToBgra(p, p + static_cast<size_t>(stride_) * fh_, stride_, cw, ch,
                   bgra->data());
        ok = true;
      }
      b->Unlock();
    }
  }
  SafeRelease(b2);
  b->Release();
  if (ok) {
    *w = cw;
    *h = ch;
  }
  return ok;
}

H264Decoder::Result H264Decoder::Decode(const std::vector<uint8_t>& data,
                                        int pw, int ph,
                                        std::vector<uint8_t>* bgra, int* w,
                                        int* h) {
  if (data.empty()) return kNothing;
  const auto types = NalTypes(data.data(), data.size());
  const bool key = Has(types, 5);
  if (!mft_ && !Init()) return kFailed;
  // A part that builds on a picture we don't have: wait for a whole one.
  if (!have_key_ && !key) return kFailed;
  if (key) have_key_ = true;
  IMFSample* s = SampleOf(data.data(), data.size());
  if (!s) return kFailed;
  s->SetSampleTime(time_);
  s->SetSampleDuration(333333);
  time_ += 333333;
  HRESULT hr = mft_->ProcessInput(0, s, 0);
  Result result = kNothing;
  bool broken = false;
  auto drain = [&]() {
    for (int guard = 0; guard < 8; guard++) {
      MFT_OUTPUT_STREAM_INFO info{};
      if (FAILED(mft_->GetOutputStreamInfo(0, &info))) {
        broken = true;
        return;
      }
      const bool provides =
          (info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES |
                           MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
      IMFSample* mine = nullptr;
      if (!provides) {
        mine = MakeSample(std::max<DWORD>(info.cbSize, fw_ * fh_ * 3 / 2));
        if (!mine) {
          broken = true;
          return;
        }
      }
      MFT_OUTPUT_DATA_BUFFER ob{};
      ob.dwStreamID = 0;
      ob.pSample = mine;
      DWORD status = 0;
      const HRESULT r = mft_->ProcessOutput(0, 1, &ob, &status);
      if (ob.pEvents) ob.pEvents->Release();
      if (r == MF_E_TRANSFORM_NEED_MORE_INPUT) {
        SafeRelease(mine);
        return;
      }
      if (r == MF_E_TRANSFORM_STREAM_CHANGE) {
        SafeRelease(mine);
        if (!PickOutput()) {
          broken = true;
          return;
        }
        continue;
      }
      if (FAILED(r) || !ob.pSample) {
        if (ob.pSample && ob.pSample != mine) ob.pSample->Release();
        SafeRelease(mine);
        broken = true;
        return;
      }
      if (Copy(ob.pSample, pw, ph, bgra, w, h)) result = kPicture;
      ob.pSample->Release();
    }
  };
  if (hr == MF_E_NOTACCEPTING) {
    drain();
    hr = mft_->ProcessInput(0, s, 0);
  }
  s->Release();
  if (FAILED(hr)) {
    Release();
    return kFailed;
  }
  drain();
  if (broken) {
    Release();
    return kFailed;
  }
  return result;
}
