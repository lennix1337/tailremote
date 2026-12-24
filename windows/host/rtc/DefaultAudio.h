#pragma once
#include <windows.h>
#include <mmdeviceapi.h>
#include <string>

namespace tv::default_audio {
// Both need COM on the calling thread. An empty id means there is no such device.
std::wstring get(EDataFlow flow, ERole role);
bool set(const std::wstring& id, ERole role);
} // namespace tv::default_audio
