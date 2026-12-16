#ifndef RUNNER_VIDEO_CODEC_H_
#define RUNNER_VIDEO_CODEC_H_

#include <windows.h>

#include <chrono>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "hw_encoder.h"

struct IMFTransform;
struct ICodecAPI;
struct IMFSample;

// H.264 for shared windows (Media Foundation). The stream is an Annex B
// byte stream, BT.709 video range, with SPS/PPS before every whole picture,
// so the Mac (VideoToolbox) and this PC show it the same way.

// Whether this PC can decode H.264 (Windows "N" editions can't without
// the Media Feature Pack).
bool H264Available();

class H264Encoder {
 public:
  H264Encoder() = default;
  ~H264Encoder();
  H264Encoder(const H264Encoder&) = delete;
  H264Encoder& operator=(const H264Encoder&) = delete;

  // False: no H.264 encoder on this PC (then JPEG as before).
  // The graphics card's encoder when there is one, else the processor.
  bool Init(int w, int h, int bitrate, bool allow_hw = true);
  void SetBitrate(int bitrate);
  // Top-down 32-bit BGRX pixels in. [out]: one picture's pieces (may be
  // empty while the encoder holds it), [whole]: it is a whole picture.
  bool Encode(const uint8_t* bgra, int stride, bool key,
              std::vector<uint8_t>* out, bool* whole);
  int width() const { return w_; }
  int height() const { return h_; }
  bool ready() const { return hw_ || mft_ != nullptr; }
  bool hardware() const { return hw_ != nullptr; }
  std::string name() const { return hw_ ? hw_->name() : "processorn"; }

 private:
  void Release();
  bool Drain(std::vector<uint8_t>* out, bool* whole);

  std::unique_ptr<HwEncoder> hw_;
  IMFTransform* mft_ = nullptr;
  ICodecAPI* api_ = nullptr;
  int w_ = 0;
  int h_ = 0;
  int rate_ = 0;
  long long last_time_ = -1;
  std::chrono::steady_clock::time_point start_;
  std::vector<uint8_t> nv12_;
  std::vector<uint8_t> header_;  // SPS/PPS, for whole pictures without them
};

class H264Decoder {
 public:
  H264Decoder() = default;
  ~H264Decoder();
  H264Decoder(const H264Decoder&) = delete;
  H264Decoder& operator=(const H264Decoder&) = delete;

  enum Result { kFailed, kNothing, kPicture };
  // [pw]x[ph]: the real picture size (the decoder's is rounded up to 16).
  // kFailed: a whole picture is needed. kPicture: [bgra] is [w]x[h].
  Result Decode(const std::vector<uint8_t>& data, int pw, int ph,
                std::vector<uint8_t>* bgra, int* w, int* h);

 private:
  bool Init();
  void Release();
  bool PickOutput();
  bool Copy(IMFSample* s, int pw, int ph, std::vector<uint8_t>* bgra, int* w,
            int* h);

  IMFTransform* mft_ = nullptr;
  bool have_key_ = false;
  UINT32 fw_ = 0;
  UINT32 fh_ = 0;
  LONG stride_ = 0;
  long long time_ = 0;
};

#endif  // RUNNER_VIDEO_CODEC_H_
