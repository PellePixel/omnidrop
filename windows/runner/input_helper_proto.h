#ifndef RUNNER_INPUT_HELPER_PROTO_H_
#define RUNNER_INPUT_HELPER_PROTO_H_

#include <windows.h>

#include <cstdint>
#include <string>

// What OmniDrop and its elevated input helper (input_helper.cpp) say to
// each other over the pipe: a header, then [count] INPUT records; the helper
// answers with how many were sent (UINT).
namespace omnidrop_input {

constexpr uint32_t kMagic = 0x4F444931;  // "ODI1"
constexpr uint32_t kInput = 1;
constexpr uint32_t kQuit = 2;  // the app is updating: let go of the files

struct Header {
  uint32_t magic;
  uint32_t op;
  uint32_t count;
};

// One pipe per signed-in session.
inline std::wstring PipeName() {
  DWORD session = 0;
  ProcessIdToSessionId(GetCurrentProcessId(), &session);
  return L"\\\\.\\pipe\\se.omnidrop.input." + std::to_wstring(session);
}

}  // namespace omnidrop_input

#endif  // RUNNER_INPUT_HELPER_PROTO_H_
