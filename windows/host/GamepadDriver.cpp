#include "GamepadDriver.h"
#include "HttpClient.h"
#include "ProtectedFs.h"
#include "VirtualDisplay.h"
#include "VirtualDisplayInternal.h"
#include "WinFs.h"
#include "rtc/Gamepad.h"
#include "updater/Updater.h"
#include <windows.h>
#include <mutex>

namespace tv::gamepad_driver {
namespace {
// The last ViGEmBus release: the project is archived, so the version and its hash never change.
constexpr wchar_t kUrl[] =
    L"https://github.com/nefarius/ViGEmBus/releases/download/v1.22.0/ViGEmBus_1.22.0_x64_x86_arm64.exe";
constexpr char kSha256[] = "89220a7865076b342892f98865f3499fb7c4cfd673159e89d352c360fd014c6a";

bool runVerifiedInstaller(const std::wstring& dir, std::string& error) {
    const auto setup = fs::join(dir, L"ViGEmBus.exe");
    if (!http::downloadFile(kUrl, setup, error, L"TailRemote/1.0", 64ULL * 1024 * 1024, 10000, 15000)) {
        if (error.empty()) error = "Could not download the controller driver.";
        return false;
    }
    if (_stricmp(updater::computeFileSha256(setup).c_str(), kSha256) != 0 ||
        updater::verifyAuthenticodeSignature(setup) != ERROR_SUCCESS) {
        error = "Could not verify the controller driver.";
        return false;
    }
    DWORD code = 1;
    if (!vdd::detail::runHiddenProcess(setup, L"\"" + setup + L"\" /exenoui /qn /norestart", 180000, &code) ||
        (code != ERROR_SUCCESS && code != ERROR_SUCCESS_REBOOT_REQUIRED)) {
        error = "Could not install the controller driver.";
        return false;
    }
    return true;
}
} // namespace

bool install(std::string& error) {
    static std::mutex mutex;
    std::lock_guard lock(mutex);
    if (Gamepad::available()) return true;
    if (!vdd::isProcessElevated()) {
        error = "Administrator privileges required.";
        return false;
    }
    const auto dir = fs::createProtectedStagingDir(L"TailRemoteGamepad", true);
    if (dir.empty()) {
        error = "Could not prepare the controller driver folder.";
        return false;
    }
    const bool ran = runVerifiedInstaller(dir, error);
    fs::removeAll(dir);
    if (!ran) return false;
    for (int i = 0; i < 20; ++i) {
        if (Gamepad::available()) return true;
        Sleep(500);
    }
    error = "The controller driver was installed. Restart Windows to finish.";
    return false;
}
} // namespace tv::gamepad_driver
