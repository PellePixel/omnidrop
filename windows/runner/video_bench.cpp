#include "video_bench.h"

#include <windows.h>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "video_codec.h"

namespace {

void Bench(FILE* f, int w, int h, int rate) {
  using Clock = std::chrono::steady_clock;
  H264Encoder e;
  const auto t0 = Clock::now();
  if (!e.Init(w, h, rate)) {
    fprintf(f, "%dx%d: ingen kodare\n", w, h);
    return;
  }
  const double init =
      std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
  H264Decoder dec;
  std::vector<uint8_t> px(static_cast<size_t>(w) * h * 4), out, back;
  std::vector<double> ms;
  size_t bytes = 0;
  int keys = 0, shown = 0;
  for (int n = 0; n < 120; n++) {
    // Lines of "text" scrolling by.
    for (int y = 0; y < h; y++) {
      auto* row = reinterpret_cast<uint32_t*>(px.data()) +
                  static_cast<size_t>(y) * w;
      const uint32_t yy = static_cast<uint32_t>(y + n * 7);
      for (int x = 0; x < w; x++) {
        const uint32_t v = (static_cast<uint32_t>(x / 3) * 2654435761u) ^
                           ((yy / 3) * 40503u);
        row[x] = (yy % 20) < 12 && ((v >> 13) & 3) == 0 ? 0xFF202020 : 0xFFF4F4F4;
      }
    }
    const auto t = Clock::now();
    bool whole = false;
    if (!e.Encode(px.data(), w * 4, n == 60, &out, &whole)) {
      fprintf(f, "%dx%d: gick sönder vid bild %d\n", w, h, n);
      return;
    }
    ms.push_back(std::chrono::duration<double, std::milli>(Clock::now() - t).count());
    bytes += out.size();
    keys += whole ? 1 : 0;
    int bw = 0, bh = 0;
    if (dec.Decode(out, w, h, &back, &bw, &bh) == H264Decoder::kPicture) shown++;
    Sleep(5);
  }
  // How close the last picture came back (0 = exactly).
  double diff = -1;
  if (back.size() == px.size()) {
    diff = 0;
    for (size_t i = 1; i < px.size(); i += 4) {
      diff += std::abs(static_cast<int>(px[i]) - static_cast<int>(back[i]));
    }
    diff /= static_cast<double>(w) * h;
  }
  std::sort(ms.begin(), ms.end());
  fprintf(f,
          "%dx%d: start %.0f ms, median %.1f ms, 95%% %.1f ms, max %.1f ms, "
          "%zu kB/bild, %d hela, %d visade, fel %.1f\n",
          w, h, init, ms[ms.size() / 2],
          ms[ms.size() * 95 / 100], ms.back(), bytes / ms.size() / 1024, keys,
          shown, diff);
  fflush(f);
}

// A big window that starts and stops moving: sharp, half size, sharp, all
// through one decoder like on the receiving side.
void Switching(FILE* f, int w, int h) {
  using Clock = std::chrono::steady_clock;
  H264Encoder sharp, quick;
  H264Decoder dec;
  std::vector<uint8_t> px(static_cast<size_t>(w) * h * 4), half, out, back;
  if (!sharp.Init(w, h, 20000000) ||
      !quick.Init((w / 2) & ~1, (h / 2) & ~1, 10000000)) {
    fprintf(f, "byte: ingen kodare\n");
    return;
  }
  std::vector<double> ms[2], dms[2];
  int right = 0;
  double diff[2] = {0, 0};
  for (int n = 0; n < 60; n++) {
    for (int y = 0; y < h; y++) {
      auto* row = reinterpret_cast<uint32_t*>(px.data()) +
                  static_cast<size_t>(y) * w;
      for (int x = 0; x < w; x++) {
        row[x] = ((y + n * 8) % 40) < 22 && (x / 14) % 3 ? 0xFF203040 : 0xFFF4F4F4;
      }
    }
    const int mode = (n / 10) % 2;  // ten of each
    const bool key = n % 10 == 0;
    const auto t = Clock::now();
    const uint8_t* src = px.data();
    int ew = w, eh = h;
    if (mode) {
      HalfSize(px.data(), w * 4, w, h, &half, &ew, &eh);
      src = half.data();
    }
    bool whole = false;
    if (!(mode ? quick : sharp).Encode(src, ew * 4, key, &out, &whole)) {
      fprintf(f, "byte: kodaren gick s\xC3\xB6nder vid %d\n", n);
      return;
    }
    const auto t2 = Clock::now();
    int bw = 0, bh = 0;
    const bool ok =
        dec.Decode(out, ew, eh, &back, &bw, &bh) == H264Decoder::kPicture &&
        bw == ew && bh == eh;
    const auto t3 = Clock::now();
    ms[mode].push_back(std::chrono::duration<double, std::milli>(t2 - t).count());
    dms[mode].push_back(std::chrono::duration<double, std::milli>(t3 - t2).count());
    right += ok ? 1 : 0;
    if (ok) {
      double d = 0;
      for (size_t i = 1; i < back.size(); i += 4) {
        d += std::abs(static_cast<int>(src[i]) - static_cast<int>(back[i]));
      }
      diff[mode] = d / (static_cast<double>(ew) * eh);
    }
    Sleep(5);
  }
  for (int m = 0; m < 2; m++) {
    std::sort(ms[m].begin(), ms[m].end());
    std::sort(dms[m].begin(), dms[m].end());
    fprintf(f, "%s: kodning median %.1f ms, max %.1f; avkodning %.1f ms, fel %.1f\n",
            m ? "halv" : "full", ms[m][ms[m].size() / 2], ms[m].back(),
            dms[m][dms[m].size() / 2], diff[m]);
  }
  fprintf(f, "byte: %d av 60 bilder r\xC3\xA4tt\n", right);
}

}  // namespace

bool RunVideoBench(const wchar_t* command_line) {
  const wchar_t* flag = L"--bench-video ";
  const wchar_t* at = wcsstr(command_line, flag);
  if (!at) return false;
  std::wstring path = at + wcslen(flag);
  path.erase(std::remove(path.begin(), path.end(), L'"'), path.end());
  FILE* f = nullptr;
  if (_wfopen_s(&f, path.c_str(), L"w") != 0 || !f) return true;
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  Bench(f, 1280, 800, 5000000);
  Bench(f, 1920, 1080, 10000000);
  Bench(f, 2560, 1440, 18000000);
  Switching(f, 2880, 1704);
  fclose(f);
  CoUninitialize();
  return true;
}
