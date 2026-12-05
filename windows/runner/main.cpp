#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"
#include "vdd_installer.h"

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <exception>

namespace {

// A crash closes the app without a trace: write what and where to
// %LOCALAPPDATA%\omnidrop-crash.log. The app shows it in its diagnostics
// at the next start.
LONG WINAPI OnCrash(EXCEPTION_POINTERS* info) {
  wchar_t path[MAX_PATH];
  DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", path, MAX_PATH);
  if (n == 0 || n > MAX_PATH - 40) return EXCEPTION_CONTINUE_SEARCH;
  wcscat_s(path, L"\\omnidrop-crash.log");
  FILE* f = nullptr;
  if (_wfopen_s(&f, path, L"w") != 0 || !f) return EXCEPTION_CONTINUE_SEARCH;
  SYSTEMTIME t;
  GetLocalTime(&t);
  const void* addr = info->ExceptionRecord->ExceptionAddress;
  HMODULE mod = nullptr;
  char name[MAX_PATH] = "?";
  if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                             GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                         static_cast<LPCSTR>(addr), &mod)) {
    GetModuleFileNameA(mod, name, MAX_PATH);
  }
  const char* base = strrchr(name, '\\');
  fprintf(f, "%04d-%02d-%02d %02d:%02d:%02d krasch 0x%08lX i %s+0x%llX\n",
          t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond,
          static_cast<unsigned long>(info->ExceptionRecord->ExceptionCode),
          base ? base + 1 : name,
          static_cast<unsigned long long>(
              reinterpret_cast<const char*>(addr) -
              reinterpret_cast<const char*>(mod)));
  fclose(f);
  return EXCEPTION_CONTINUE_SEARCH;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Elevated helper mode: install/remove the virtual display driver.
  const int vdd_result = vdd::HandleCommandLine(command_line);
  if (vdd_result >= 0) return vdd_result;
  SetUnhandledExceptionFilter(OnCrash);
  // One OmniDrop per user: two would install two mouse hooks fighting over
  // the cursor (choppy, jumping) and over the ports and settings file.
  // Starting it again shows the one already running.
  HANDLE single = CreateMutexW(nullptr, TRUE, L"Local\\se.omnidrop.omnidrop");
  if (single && GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND other = FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"OmniDrop");
    if (other) {
      if (IsIconic(other)) ShowWindow(other, SW_RESTORE);
      ShowWindow(other, SW_SHOW);
      SetForegroundWindow(other);
    }
    CloseHandle(single);
    return EXIT_SUCCESS;
  }
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"OmniDrop", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  std::atexit([] { ExitTrace("atexit (exit() called)"); });
  std::set_terminate([] {
    ExitTrace("std::terminate");
    std::abort();
  });
  signal(SIGABRT, [](int) { ExitTrace("abort"); });
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  ExitTrace("message loop ended (WM_QUIT)");
  return EXIT_SUCCESS;
}
