#ifndef RUNNER_HW_ENCODER_H_
#define RUNNER_HW_ENCODER_H_

#include <windows.h>

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

// The graphics card's own H.264 encoder (AMD, NVIDIA, Intel), through Media
// Foundation. Such encoders work on their own and tell when they want a
// picture and when one is ready; here that is hidden: one picture in, its
// piece out. Used from one thread.
class HwEncoder {
 public:
  HwEncoder();
  ~HwEncoder();
  HwEncoder(const HwEncoder&) = delete;
  HwEncoder& operator=(const HwEncoder&) = delete;

  // False: no such encoder here, or not for this size.
  bool Init(int w, int h, int fps, int bitrate);
  void SetBitrate(int bitrate);
  // [nv12]: w*h*3/2 bytes. False: it broke (use the software one).
  bool Encode(const std::vector<uint8_t>& nv12, long long time, bool key,
              std::vector<uint8_t>* out, bool* whole);
  const std::string& name() const { return name_; }

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
  std::string name_;
};

#endif  // RUNNER_HW_ENCODER_H_
