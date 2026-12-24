#include "MicrophoneDriver.h"
#include "HttpClient.h"
#include "ProtectedFs.h"
#include "VirtualDisplay.h"
#include "VirtualDisplayInternal.h"
#include "WinFs.h"
#include "rtc/Microphone.h"
#include "updater/Updater.h"
#include <windows.h>
#include <mmdeviceapi.h>
#include <wrl/client.h>
#include <mutex>

using Microsoft::WRL::ComPtr;

namespace tv::microphone_driver {
namespace {
constexpr wchar_t kUrl[] = L"https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack45.zip";
constexpr char kSha256[] = "b950e39f01af1d04ea623c8f6d8eb9b6ea5c477c637295fabf20631c85116bfb";

// Undocumented, but it is what the Windows sound settings call to change a default device.
struct __declspec(uuid("f8679f50-850a-41cf-9c72-430f290290c8")) IPolicyConfig : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE GetMixFormat() = 0;
    virtual HRESULT STDMETHODCALLTYPE GetDeviceFormat() = 0;
    virtual HRESULT STDMETHODCALLTYPE ResetDeviceFormat() = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDeviceFormat() = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProcessingPeriod() = 0;
    virtual HRESULT STDMETHODCALLTYPE SetProcessingPeriod() = 0;
    virtual HRESULT STDMETHODCALLTYPE GetShareMode() = 0;
    virtual HRESULT STDMETHODCALLTYPE SetShareMode() = 0;
    virtual HRESULT STDMETHODCALLTYPE GetPropertyValue() = 0;
    virtual HRESULT STDMETHODCALLTYPE SetPropertyValue() = 0;
    virtual HRESULT STDMETHODCALLTYPE SetDefaultEndpoint(LPCWSTR id, ERole role) = 0;
};
constexpr CLSID kPolicyConfigClient = {
    0x870af99c, 0x171d, 0x4f9e, {0xaf, 0x0d, 0xe6, 0x3d, 0xf4, 0x0c, 0x2b, 0xc9}};

// A new sound device can make itself the default, which would send the PC's sound into the cable.
class DefaultDevices {
public:
    DefaultDevices() { each([](std::wstring& saved, const std::wstring& now, ERole) { saved = now; }); }
    void restore() {
        ComPtr<IPolicyConfig> policy;
        if (FAILED(CoCreateInstance(kPolicyConfigClient, nullptr, CLSCTX_ALL, IID_PPV_ARGS(&policy)))) return;
        each([&](std::wstring& saved, const std::wstring& now, ERole role) {
            if (!saved.empty() && saved != now) policy->SetDefaultEndpoint(saved.c_str(), role);
        });
    }

private:
    template <typename F> void each(F&& apply) {
        ComPtr<IMMDeviceEnumerator> endpoints;
        if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&endpoints)))) return;
        for (int flow = 0; flow < 2; ++flow) {
            for (int role = 0; role < ERole_enum_count; ++role) {
                ComPtr<IMMDevice> device;
                LPWSTR id = nullptr;
                std::wstring now;
                if (SUCCEEDED(endpoints->GetDefaultAudioEndpoint(EDataFlow(flow), ERole(role), &device)) &&
                    SUCCEEDED(device->GetId(&id))) {
                    now = id;
                    CoTaskMemFree(id);
                }
                apply(ids_[flow][role], now, ERole(role));
            }
        }
    }
    std::wstring ids_[2][ERole_enum_count];
};

std::wstring systemTar() {
    wchar_t dir[MAX_PATH]{};
    GetSystemDirectoryW(dir, MAX_PATH);
    return fs::join(dir, L"tar.exe");
}

bool runVerifiedInstaller(const std::wstring& dir, std::string& error) {
    const auto zip = fs::join(dir, L"cable.zip");
    if (!http::downloadFile(kUrl, zip, error, L"TailRemote/1.0", 16ULL * 1024 * 1024, 10000, 15000)) {
        if (error.empty()) error = "Could not download the microphone driver.";
        return false;
    }
    const auto tar = systemTar();
    const auto setup = fs::join(dir, L"VBCABLE_Setup_x64.exe");
    DWORD code = 1;
    if (_stricmp(updater::computeFileSha256(zip).c_str(), kSha256) != 0 ||
        !vdd::detail::runHiddenProcess(tar, L"\"" + tar + L"\" -xf \"" + zip + L"\" -C \"" + dir + L"\"", 30000, &code) ||
        code != 0 || updater::verifyAuthenticodeSignature(setup) != ERROR_SUCCESS) {
        error = "Could not verify the microphone driver.";
        return false;
    }
    // Its exit code is not documented; whether the device appears is what counts.
    if (!vdd::detail::runHiddenProcess(setup, L"\"" + setup + L"\" -i -h", 120000, &code)) {
        error = "Could not install the microphone driver.";
        return false;
    }
    return true;
}
} // namespace

bool install(std::string& error) {
    static std::mutex mutex;
    std::lock_guard lock(mutex);
    if (Microphone::available()) return true;
    if (!vdd::isProcessElevated()) {
        error = "Administrator privileges required.";
        return false;
    }
    struct ComInit {
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        ~ComInit() { if (SUCCEEDED(hr)) CoUninitialize(); }
    } com;
    const auto dir = fs::createProtectedStagingDir(L"TailRemoteMicrophone", true);
    if (dir.empty()) {
        error = "Could not prepare the microphone driver folder.";
        return false;
    }
    DefaultDevices defaults;
    const bool ran = runVerifiedInstaller(dir, error);
    fs::removeAll(dir);
    if (!ran) return false;
    for (int i = 0; i < 20; ++i) {
        const bool ready = Microphone::available();
        // Windows may pick the new device a moment after it appears.
        if (ready) Sleep(1500);
        defaults.restore();
        if (ready) return true;
        Sleep(500);
    }
    error = "The microphone driver was installed. Restart Windows to finish.";
    return false;
}
} // namespace tv::microphone_driver
