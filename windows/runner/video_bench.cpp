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

void Bench(FILE* f, bool hw, int w, int h, int rate) {
  using Clock = std::chrono::steady_clock;
  H264Encoder e;
  const auto t0 = Clock::now();
  if (!e.Init(w, h, rate, hw)) {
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
          "%dx%d %s: start %.0f ms, median %.1f ms, 95%% %.1f ms, max %.1f ms, "
          "%zu kB/bild, %d hela, %d visade, fel %.1f\n",
          w, h, e.name().c_str(), init, ms[ms.size() / 2],
          ms[ms.size() * 95 / 100], ms.back(), bytes / ms.size() / 1024, keys,
          shown, diff);
  fflush(f);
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
  for (const bool hw : {true, false}) {
    Bench(f, hw, 1280, 800, 8000000);
    Bench(f, hw, 1920, 1080, 15000000);
  }
  fclose(f);
  CoUninitialize();
  return true;
}
