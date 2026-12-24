#include "DefaultAudio.h"
#include <wrl/client.h>

using Microsoft::WRL::ComPtr;

namespace tv::default_audio {
namespace {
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

} // namespace

std::wstring get(EDataFlow flow, ERole role) {
    ComPtr<IMMDeviceEnumerator> endpoints;
    ComPtr<IMMDevice> device;
    LPWSTR id = nullptr;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&endpoints))) ||
        FAILED(endpoints->GetDefaultAudioEndpoint(flow, role, &device)) || FAILED(device->GetId(&id)))
        return {};
    std::wstring result = id;
    CoTaskMemFree(id);
    return result;
}

bool set(const std::wstring& id, ERole role) {
    ComPtr<IPolicyConfig> policy;
    return SUCCEEDED(CoCreateInstance(kPolicyConfigClient, nullptr, CLSCTX_ALL, IID_PPV_ARGS(&policy))) &&
           SUCCEEDED(policy->SetDefaultEndpoint(id.c_str(), role));
}
} // namespace tv::default_audio
