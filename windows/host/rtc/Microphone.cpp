#include "Microphone.h"
#include "DefaultAudio.h"
#include <windows.h>
#include <audioclient.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <propsys.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstring>
#include <cwchar>

using Microsoft::WRL::ComPtr;

namespace tv {
namespace {
constexpr size_t kHeader = 3;
constexpr size_t kMaxPacketSamples = 960;
constexpr UINT32 kRate = 48000;
// Audio waiting in Windows, which covers the gaps between wake-ups and between packets.
constexpr UINT32 kDeviceSamples = kRate * 30 / 1000;
constexpr size_t kPrimeSamples = kRate * 20 / 1000;
// Beyond this the sender's clock or a network burst is ahead, and the oldest audio is dropped to stay live.
constexpr size_t kMaxQueued = kRate * 100 / 1000;
constexpr uint64_t kIdleMs = 3000;
constexpr uint64_t kRetryMs = 2000;
constexpr PROPERTYKEY kInterfaceName = {
    {0x026e516e, 0xb814, 0x414b, {0x83, 0xcd, 0x85, 0x6d, 0x6f, 0xef, 0x48, 0x22}}, 2};

struct ComInit {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~ComInit() { if (SUCCEEDED(hr)) CoUninitialize(); }
};

ComPtr<IMMDevice> findCable(EDataFlow flow = eRender) {
    ComPtr<IMMDeviceEnumerator> endpoints;
    ComPtr<IMMDeviceCollection> devices;
    UINT count = 0;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&endpoints))) ||
        FAILED(endpoints->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &devices)) ||
        FAILED(devices->GetCount(&count)))
        return nullptr;
    for (UINT i = 0; i < count; ++i) {
        ComPtr<IMMDevice> device;
        ComPtr<IPropertyStore> props;
        if (FAILED(devices->Item(i, &device)) || FAILED(device->OpenPropertyStore(STGM_READ, &props))) continue;
        PROPVARIANT name;
        PropVariantInit(&name);
        const bool match = SUCCEEDED(props->GetValue(kInterfaceName, &name)) && name.vt == VT_LPWSTR && name.pwszVal &&
            std::wcsstr(name.pwszVal, L"VB-Audio Virtual Cable");
        PropVariantClear(&name);
        if (match) return device;
    }
    return nullptr;
}

// While a viewer's microphone plays, the cable is the PC's default microphone, so apps hear it without any setup.
// The PC's own choice waits in the registry, where a crash cannot lose it.
constexpr wchar_t kSavedDefaults[] = L"Software\\TailRemote\\MicrophoneDefaults";
std::mutex defaultsMutex;
int defaultsUsers = 0;

std::wstring cableMicrophone() {
    const auto device = findCable(eCapture);
    LPWSTR id = nullptr;
    if (!device || FAILED(device->GetId(&id))) return {};
    std::wstring result = id;
    CoTaskMemFree(id);
    return result;
}

void restoreSavedDefaults() {
    const auto cable = cableMicrophone();
    for (int role = 0; role < ERole_enum_count; ++role) {
        const auto name = std::to_wstring(role);
        wchar_t saved[512]{};
        DWORD size = sizeof(saved);
        if (RegGetValueW(HKEY_CURRENT_USER, kSavedDefaults, name.c_str(), RRF_RT_REG_SZ, nullptr, saved, &size) != ERROR_SUCCESS)
            continue;
        // Another choice made in the meantime stays.
        if (!cable.empty() && default_audio::get(eCapture, ERole(role)) == cable) default_audio::set(saved, ERole(role));
        RegDeleteKeyValueW(HKEY_CURRENT_USER, kSavedDefaults, name.c_str());
    }
}

class CableAsDefault {
public:
    CableAsDefault() {
        std::lock_guard lock(defaultsMutex);
        if (defaultsUsers++ > 0) return;
        const auto cable = cableMicrophone();
        for (int role = 0; !cable.empty() && role < ERole_enum_count; ++role) {
            const auto own = default_audio::get(eCapture, ERole(role));
            if (own.empty() || own == cable) continue;
            if (RegSetKeyValueW(HKEY_CURRENT_USER, kSavedDefaults, std::to_wstring(role).c_str(), REG_SZ, own.c_str(),
                                static_cast<DWORD>((own.size() + 1) * sizeof(wchar_t))) == ERROR_SUCCESS)
                default_audio::set(cable, ERole(role));
        }
    }
    ~CableAsDefault() {
        std::lock_guard lock(defaultsMutex);
        if (--defaultsUsers == 0) restoreSavedDefaults();
    }
    CableAsDefault(const CableAsDefault&) = delete;
    CableAsDefault& operator=(const CableAsDefault&) = delete;
};
} // namespace

void Microphone::restoreDefault() {
    ComInit com;
    std::lock_guard lock(defaultsMutex);
    if (defaultsUsers == 0) restoreSavedDefaults();
}

bool Microphone::available() {
    ComInit com;
    return findCable() != nullptr;
}

void Microphone::receive(const uint8_t* data, size_t len) {
    if (len <= kHeader || (len - kHeader) % 2 != 0) return;
    const size_t samples = (len - kHeader) / 2;
    if (samples > kMaxPacketSamples) return;
    const uint16_t seq = static_cast<uint16_t>(data[1] | (data[2] << 8));
    const uint64_t now = GetTickCount64();

    std::lock_guard lock(mutex_);
    if (closed_) return;
    if (now - lastPacketMs_ > kIdleMs) hasSeq_ = false;
    // Packets are neither ordered nor repeated, so one that arrives late is stale.
    if (hasSeq_ && static_cast<int16_t>(seq - lastSeq_) <= 0) return;
    hasSeq_ = true;
    lastSeq_ = seq;
    lastPacketMs_ = now;

    const size_t before = queue_.size();
    queue_.resize(before + samples);
    std::memcpy(queue_.data() + before, data + kHeader, samples * 2);
    if (queue_.size() > kMaxQueued) queue_.erase(queue_.begin(), queue_.end() - kPrimeSamples);

    if (running_ || now < retryAtMs_) return;
    if (thread_.joinable()) thread_.join();
    running_ = true;
    thread_ = std::jthread([this](std::stop_token stop) { play(stop); });
}

size_t Microphone::take(int16_t* out, size_t count) {
    std::lock_guard lock(mutex_);
    const size_t n = std::min(count, queue_.size());
    std::copy_n(queue_.begin(), n, out);
    queue_.erase(queue_.begin(), queue_.begin() + n);
    return n;
}

void Microphone::play(std::stop_token stop) {
    ComInit com;
    DWORD task = 0;
    HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task);
    bool failed = true;
    {
        WAVEFORMATEX fmt{WAVE_FORMAT_PCM, 1, kRate, kRate * 2, 2, 16, 0};
        ComPtr<IAudioClient> audio;
        ComPtr<IAudioRenderClient> render;
        UINT32 capacity = 0;
        const auto device = findCable();
        if (device &&
            SUCCEEDED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                       reinterpret_cast<void**>(audio.GetAddressOf()))) &&
            SUCCEEDED(audio->Initialize(AUDCLNT_SHAREMODE_SHARED,
                                        AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                                        1000000 /* 100 ms */, 0, &fmt, nullptr)) &&
            SUCCEEDED(audio->GetBufferSize(&capacity)) &&
            SUCCEEDED(audio->GetService(IID_PPV_ARGS(&render))) &&
            SUCCEEDED(audio->Start())) {
            const UINT32 target = std::min(capacity, kDeviceSamples);
            std::vector<int16_t> chunk(target);
            bool primed = false;
            const CableAsDefault asDefault;
            failed = false;
            while (!stop.stop_requested()) {
                {
                    std::lock_guard lock(mutex_);
                    if (GetTickCount64() - lastPacketMs_ > kIdleMs) break;
                    primed = primed || queue_.size() >= kPrimeSamples;
                }
                UINT32 padding = 0;
                if (FAILED(audio->GetCurrentPadding(&padding))) { failed = true; break; }
                if (primed && padding < target) {
                    const size_t n = take(chunk.data(), target - padding);
                    // Windows plays silence once it runs dry, so gather a little again before resuming.
                    if (n == 0 && padding == 0) primed = false;
                    BYTE* out = nullptr;
                    if (n > 0) {
                        if (FAILED(render->GetBuffer(static_cast<UINT32>(n), &out))) { failed = true; break; }
                        std::memcpy(out, chunk.data(), n * 2);
                        render->ReleaseBuffer(static_cast<UINT32>(n), 0);
                    }
                }
                Sleep(5);
            }
            audio->Stop();
        }
    }
    if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
    std::lock_guard lock(mutex_);
    queue_.clear();
    if (failed) retryAtMs_ = GetTickCount64() + kRetryMs;
    running_ = false;
}

void Microphone::close() {
    std::jthread thread;
    {
        std::lock_guard lock(mutex_);
        closed_ = true;
        thread = std::move(thread_);
    }
}
} // namespace tv
