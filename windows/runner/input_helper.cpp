// omnidrop_input.exe: OmniDrop's helper for windows that run as
// administrator. Windows doesn't let a normal program's simulated mouse and
// keys reach them (UIPI), so OmniDrop couldn't be used there from the other
// computer. This helper runs with administrator rights (a scheduled task at
// sign-in, set up once with the user's consent) and does nothing but send
// the input OmniDrop gives it: INPUT records over a named pipe that only
// this user can open, and only from the OmniDrop program it was installed
// for (its path is stored next to the helper, in a folder only
// administrators can change).
#include <windows.h>
#include <sddl.h>

#include <cstdint>
#include <cwchar>
#include <string>
#include <vector>

#include "input_helper_proto.h"

namespace {

std::wstring OwnDir() {
  wchar_t p[MAX_PATH];
  const DWORD n = GetModuleFileNameW(nullptr, p, MAX_PATH);
  std::wstring s(p, n);
  return s.substr(0, s.find_last_of(L'\\'));
}

// The OmniDrop program allowed to use us (written by the installer).
std::wstring AllowedClient() {
  HANDLE f = CreateFileW((OwnDir() + L"\\client.txt").c_str(), GENERIC_READ,
                         FILE_SHARE_READ, nullptr, OPEN_EXISTING, 0, nullptr);
  if (f == INVALID_HANDLE_VALUE) return std::wstring();
  char buf[2048];
  DWORD got = 0;
  ReadFile(f, buf, sizeof(buf) - 1, &got, nullptr);
  CloseHandle(f);
  std::string u(buf, got);
  while (!u.empty() && (u.back() == '\n' || u.back() == '\r' || u.back() == ' ')) {
    u.pop_back();
  }
  const int n = MultiByteToWideChar(CP_UTF8, 0, u.c_str(),
                                    static_cast<int>(u.size()), nullptr, 0);
  std::wstring w(static_cast<size_t>(n), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, u.c_str(), static_cast<int>(u.size()),
                      w.data(), n);
  return w;
}

std::wstring ProcessPath(DWORD pid) {
  HANDLE p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!p) return std::wstring();
  wchar_t buf[MAX_PATH * 2];
  DWORD n = MAX_PATH * 2;
  std::wstring out;
  if (QueryFullProcessImageNameW(p, 0, buf, &n)) out.assign(buf, n);
  CloseHandle(p);
  return out;
}

// Only this user (and the system/admins), writable from a normal
// (medium-integrity) program although we run elevated.
bool PipeSecurity(SECURITY_ATTRIBUTES* sa, PSECURITY_DESCRIPTOR* sd) {
  HANDLE tok = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &tok)) return false;
  BYTE buf[256];
  DWORD len = 0;
  const bool ok = GetTokenInformation(tok, TokenUser, buf, sizeof(buf), &len);
  CloseHandle(tok);
  if (!ok) return false;
  LPWSTR sid = nullptr;
  if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(buf)->User.Sid,
                              &sid)) {
    return false;
  }
  const std::wstring sddl = std::wstring(L"D:(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;") +
                            sid + L")S:(ML;;NW;;;ME)";
  LocalFree(sid);
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          sddl.c_str(), SDDL_REVISION_1, sd, nullptr)) {
    return false;
  }
  sa->nLength = sizeof(*sa);
  sa->lpSecurityDescriptor = *sd;
  sa->bInheritHandle = FALSE;
  return true;
}

bool ReadAll(HANDLE h, void* p, DWORD n) {
  auto* b = static_cast<BYTE*>(p);
  while (n > 0) {
    DWORD got = 0;
    if (!ReadFile(h, b, n, &got, nullptr) || got == 0) return false;
    b += got;
    n -= got;
  }
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE, _In_opt_ HINSTANCE, _In_ wchar_t*, _In_ int) {
  // Positions come in real pixels. Without this Windows takes them for
  // points of a desktop it has scaled for us, and with a 200 % monitor the
  // cursor lands somewhere else entirely.
  SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  HANDLE once = CreateMutexW(nullptr, TRUE, L"Local\\se.omnidrop.input-helper");
  if (once && GetLastError() == ERROR_ALREADY_EXISTS) return 0;
  const std::wstring allowed = AllowedClient();
  if (allowed.empty()) return 1;
  SECURITY_ATTRIBUTES sa{};
  PSECURITY_DESCRIPTOR sd = nullptr;
  if (!PipeSecurity(&sa, &sd)) return 1;
  const std::wstring name = omnidrop_input::PipeName();
  for (;;) {
    HANDLE pipe = CreateNamedPipeW(
        name.c_str(), PIPE_ACCESS_DUPLEX,
        PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT |
            PIPE_REJECT_REMOTE_CLIENTS,
        1, 4096, 64 * 1024, 0, &sa);
    if (pipe == INVALID_HANDLE_VALUE) return 1;
    const bool connected = ConnectNamedPipe(pipe, nullptr)
                               ? true
                               : GetLastError() == ERROR_PIPE_CONNECTED;
    ULONG pid = 0;
    if (connected && GetNamedPipeClientProcessId(pipe, &pid) &&
        _wcsicmp(ProcessPath(pid).c_str(), allowed.c_str()) == 0) {
      for (;;) {
        omnidrop_input::Header h{};
        if (!ReadAll(pipe, &h, sizeof(h))) break;
        if (h.magic != omnidrop_input::kMagic) break;
        if (h.op == omnidrop_input::kQuit) {
          DisconnectNamedPipe(pipe);
          CloseHandle(pipe);
          LocalFree(sd);
          return 0;
        }
        if (h.op != omnidrop_input::kInput || h.count == 0 || h.count > 4096) {
          break;
        }
        std::vector<INPUT> in(h.count);
        if (!ReadAll(pipe, in.data(), static_cast<DWORD>(in.size() * sizeof(INPUT)))) {
          break;
        }
        const UINT sent =
            SendInput(static_cast<UINT>(in.size()), in.data(), sizeof(INPUT));
        DWORD wrote = 0;
        WriteFile(pipe, &sent, sizeof(sent), &wrote, nullptr);
      }
    }
    DisconnectNamedPipe(pipe);
    CloseHandle(pipe);
  }
}
