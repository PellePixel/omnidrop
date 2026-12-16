#include "vdd_installer.h"

#include <algorithm>

// clang-format off
#include <setupapi.h>
#include <devguid.h>
#include <newdev.h>
#include <shellapi.h>
// clang-format on

#include <cwchar>
#include <fstream>
#include <sstream>
#include <vector>

namespace vdd {
namespace {

const wchar_t kHardwareId[] = L"Root\\MttVDD";
const wchar_t kSettingsDir[] = L"C:\\VirtualDisplayDriver";

std::wstring ExeDir() {
  wchar_t path[MAX_PATH];
  DWORD n = GetModuleFileNameW(nullptr, path, MAX_PATH);
  std::wstring p(path, n);
  return p.substr(0, p.find_last_of(L"\\/"));
}

// %TEMP%\omnidrop-vdd.log – the app shows its last line if install fails.
void Log(const char* step, bool ok) {
  const DWORD err = ok ? 0 : GetLastError();
  wchar_t tmp[MAX_PATH];
  GetTempPathW(MAX_PATH, tmp);
  std::ofstream f(std::wstring(tmp) + L"omnidrop-vdd.log",
                  std::ios::binary | std::ios::app);
  f << step << (ok ? ": ok" : ": FEL") << " (kod 0x" << std::hex << err
    << std::dec << ")\r\n";
}

bool HasOurHardwareId(HDEVINFO set, SP_DEVINFO_DATA* d) {
  wchar_t buf[2048];
  DWORD type = 0, size = 0;
  if (!SetupDiGetDeviceRegistryPropertyW(set, d, SPDRP_HARDWAREID, &type,
                                         reinterpret_cast<BYTE*>(buf),
                                         sizeof(buf) - 4, &size)) {
    return false;
  }
  buf[size / sizeof(wchar_t)] = L'\0';
  for (const wchar_t* p = buf; *p; p += wcslen(p) + 1) {
    if (_wcsicmp(p, kHardwareId) == 0) return true;
  }
  return false;
}

// The driver reads its modes from C:\VirtualDisplayDriver\vdd_settings.xml.
// [count] monitors (one stands in for a computer, one per phone; unused ones
// are kept off the desktop); the other computer's size first, then [extra]
// (the phones' shapes), then common sizes.
void WriteSettings(int width, int height, int count,
                   const std::vector<std::pair<int, int>>& extra) {
  CreateDirectoryW(kSettingsDir, nullptr);
  std::wstring path = std::wstring(kSettingsDir) + L"\\vdd_settings.xml";
  std::vector<std::pair<int, int>> sizes;
  if (width >= 640 && height >= 480) {
    sizes.push_back({width, height});
    // Twice that, run at 200 %: windows shown on a retina screen are sharp.
    sizes.push_back({width * 2, height * 2});
  }
  sizes.insert(sizes.end(), extra.begin(), extra.end());
  for (auto s : std::vector<std::pair<int, int>>{{1280, 800},
                                                 {1440, 900},
                                                 {1512, 982},
                                                 {1728, 1117},
                                                 {1920, 1080},
                                                 {2560, 1440},
                                                 {2560, 1600},
                                                 {2880, 1800},
                                                 {3024, 1964},
                                                 {3456, 2234}}) {
    if (std::find(sizes.begin(), sizes.end(), s) == sizes.end()) {
      sizes.push_back(s);
    }
  }
  std::ostringstream x;
  x << "<?xml version='1.0' encoding='utf-8'?>\n"
       "<vdd_settings>\n"
       "  <monitors><count>"
    << count
    << "</count></monitors>\n"
       "  <gpu><friendlyname>default</friendlyname></gpu>\n"
       "  <global><g_refresh_rate>60</g_refresh_rate></global>\n"
       "  <resolutions>\n";
  for (const auto& s : sizes) {
    x << "    <resolution><width>" << s.first << "</width><height>" << s.second
      << "</height><refresh_rate>60</refresh_rate></resolution>\n";
  }
  x << "  </resolutions>\n</vdd_settings>\n";
  std::ofstream f(path, std::ios::binary | std::ios::trunc);
  f << x.str();
}

// Finds MttVDD.inf anywhere under [dir] (layout of the zip may vary).
std::wstring FindInf(const std::wstring& dir, int depth = 0) {
  WIN32_FIND_DATAW fd;
  HANDLE h = FindFirstFileW((dir + L"\\*").c_str(), &fd);
  if (h == INVALID_HANDLE_VALUE) return std::wstring();
  std::wstring found;
  do {
    std::wstring name = fd.cFileName;
    if (name == L"." || name == L"..") continue;
    std::wstring full = dir + L"\\" + name;
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
      if (depth < 3) found = FindInf(full, depth + 1);
    } else if (_wcsicmp(name.c_str(), L"MttVDD.inf") == 0) {
      found = full;
    }
  } while (found.empty() && FindNextFileW(h, &fd));
  FindClose(h);
  return found;
}

int Install(int width, int height, int count,
            const std::vector<std::pair<int, int>>& extra) {
  const std::wstring inf = FindInf(ExeDir() + L"\\vdd");
  Log("Hittar drivrutinsfiler (vdd\\...\\MttVDD.inf)", !inf.empty());
  if (inf.empty()) return kFailed;
  WriteSettings(width, height, count, extra);
  Log("Skriver C:\\VirtualDisplayDriver\\vdd_settings.xml", true);

  if (!IsInstalled()) {
    // A root-enumerated device node for the driver to attach to (what
    // Device Manager's "Add legacy hardware" does).
    HDEVINFO set = SetupDiCreateDeviceInfoList(&GUID_DEVCLASS_DISPLAY, nullptr);
    if (set == INVALID_HANDLE_VALUE) return kFailed;
    SP_DEVINFO_DATA d{};
    d.cbSize = sizeof(d);
    bool ok = SetupDiCreateDeviceInfoW(set, L"Display", &GUID_DEVCLASS_DISPLAY,
                                       nullptr, nullptr, DICD_GENERATE_ID, &d);
    Log("Skapar enhet", ok);
    // REG_MULTI_SZ: the literal's own terminator plus this one.
    static const wchar_t ids[] = L"Root\\MttVDD\0";
    ok = ok && SetupDiSetDeviceRegistryPropertyW(
                   set, &d, SPDRP_HARDWAREID,
                   reinterpret_cast<const BYTE*>(ids), sizeof(ids));
    ok = ok && SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, &d);
    Log("Registrerar enhet", ok);
    SetupDiDestroyDeviceInfoList(set);
    if (!ok) return kFailed;
  }

  // Windows shows its own "install this device software?" prompt here,
  // naming the publisher (SignPath Foundation).
  BOOL reboot = FALSE;
  const bool installed = UpdateDriverForPlugAndPlayDevicesW(
                             nullptr, kHardwareId, inf.c_str(),
                             INSTALLFLAG_FORCE, &reboot) != FALSE;
  Log("Installerar drivrutin", installed);
  if (!installed) return kFailed;
  // A new display can make Windows show only that one ("second screen
  // only"): the laptop's own screen goes black. Always extend instead.
  Sleep(1500);
  SetDisplayConfig(0, nullptr, 0, nullptr, SDC_TOPOLOGY_EXTEND | SDC_APPLY);
  return reboot ? kRebootNeeded : kOk;
}

int Uninstall() {
  HDEVINFO set =
      SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr, 0);
  if (set == INVALID_HANDLE_VALUE) return kFailed;
  SP_DEVINFO_DATA d{};
  d.cbSize = sizeof(d);
  BOOL any_reboot = FALSE;
  for (DWORD i = 0; SetupDiEnumDeviceInfo(set, i, &d); i++) {
    if (!HasOurHardwareId(set, &d)) continue;
    BOOL reboot = FALSE;
    DiUninstallDevice(nullptr, set, &d, 0, &reboot);
    any_reboot = any_reboot || reboot;
  }
  SetupDiDestroyDeviceInfoList(set);
  return any_reboot ? kRebootNeeded : kOk;
}

}  // namespace

bool IsInstalled() {
  HDEVINFO set =
      SetupDiGetClassDevsW(&GUID_DEVCLASS_DISPLAY, nullptr, nullptr, 0);
  if (set == INVALID_HANDLE_VALUE) return false;
  SP_DEVINFO_DATA d{};
  d.cbSize = sizeof(d);
  bool found = false;
  for (DWORD i = 0; !found && SetupDiEnumDeviceInfo(set, i, &d); i++) {
    found = HasOurHardwareId(set, &d);
  }
  SetupDiDestroyDeviceInfoList(set);
  return found;
}

bool Outdated(int count, const std::string& sizes) {
  if (!IsInstalled()) return false;
  std::ifstream f(std::wstring(kSettingsDir) + L"\\vdd_settings.xml",
                  std::ios::binary);
  std::stringstream all;
  all << f.rdbuf();
  const std::string x = all.str();
  const size_t at = x.find("<count>");
  if (at == std::string::npos || std::atoi(x.c_str() + at + 7) < count) {
    return true;
  }
  std::istringstream want(sizes);
  std::string one;
  while (want >> one) {
    const size_t k = one.find('x');
    if (k == std::string::npos) continue;
    if (x.find("<width>" + one.substr(0, k) + "</width><height>" +
               one.substr(k + 1) + "</height>") == std::string::npos) {
      return true;
    }
  }
  return false;
}

int HandleCommandLine(const wchar_t* command_line) {
  if (!command_line) return -1;
  int argc = 0;
  LPWSTR* argv = CommandLineToArgvW(command_line, &argc);
  if (!argv) return -1;
  int result = -1;
  if (argc >= 1 && wcscmp(argv[0], L"--install-vdd") == 0) {
    const int w = argc >= 2 ? _wtoi(argv[1]) : 0;
    const int h = argc >= 3 ? _wtoi(argv[2]) : 0;
    const int n = argc >= 4 ? std::clamp(_wtoi(argv[3]), 1, 6) : 1;
    std::vector<std::pair<int, int>> extra;
    for (int i = 4; i < argc && extra.size() < 16; i++) {
      int ew = 0, eh = 0;
      if (swscanf_s(argv[i], L"%dx%d", &ew, &eh) == 2 && ew >= 320 &&
          eh >= 320 && ew <= 7680 && eh <= 7680) {
        extra.push_back({ew, eh});
      }
    }
    result = Install(w, h, n, extra);
  } else if (argc >= 1 && wcscmp(argv[0], L"--uninstall-vdd") == 0) {
    result = Uninstall();
  }
  LocalFree(argv);
  return result;
}

HANDLE RunElevated(const std::wstring& args) {
  wchar_t exe[MAX_PATH];
  GetModuleFileNameW(nullptr, exe, MAX_PATH);
  SHELLEXECUTEINFOW sei{};
  sei.cbSize = sizeof(sei);
  sei.fMask = SEE_MASK_NOCLOSEPROCESS;
  sei.lpVerb = L"runas";
  sei.lpFile = exe;
  sei.lpParameters = args.c_str();
  sei.nShow = SW_HIDE;
  if (!ShellExecuteExW(&sei)) return nullptr;
  return sei.hProcess;
}

}  // namespace vdd
