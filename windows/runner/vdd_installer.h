#ifndef RUNNER_VDD_INSTALLER_H_
#define RUNNER_VDD_INSTALLER_H_

#include <windows.h>

#include <string>

// Installs/removes the bundled, signed Virtual Display Driver (MIT licensed,
// github.com/VirtualDrivers/Virtual-Display-Driver), which gives Windows a
// display that stands in for the other computer.
//
// The install/uninstall functions need administrator rights. The app runs
// them by relaunching itself elevated (see RunElevated) with
// "--install-vdd W H [monitors [WxH ...]]" or "--uninstall-vdd".

namespace vdd {

// Exit codes of the elevated helper.
constexpr int kOk = 0;
constexpr int kFailed = 1;
constexpr int kRebootNeeded = 2;

// True if the virtual display device exists on this PC.
bool IsInstalled();

// The installed driver is set up with fewer than [count] monitors, or lacks
// one of [sizes] ("1560x720 ...").
bool Outdated(int count, const std::string& sizes);

// Handles "--install-vdd" / "--uninstall-vdd". Returns -1 if the command line
// is not one of ours, otherwise the exit code to return from wWinMain.
int HandleCommandLine(const wchar_t* command_line);

// Starts this exe elevated with [args] (shows the UAC prompt). Returns the
// process handle to wait on, or nullptr if the user declined.
HANDLE RunElevated(const std::wstring& args);

}  // namespace vdd

#endif  // RUNNER_VDD_INSTALLER_H_
