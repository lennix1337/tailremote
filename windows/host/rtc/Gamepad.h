#pragma once
#include <windows.h>
#include <cstdint>
#include <mutex>

namespace tv {
// Presents the viewer's controller to Windows as an Xbox 360 pad through the ViGEmBus driver, when it is installed.
class Gamepad {
public:
    Gamepad() = default;
    ~Gamepad() { close(); }
    Gamepad(const Gamepad&) = delete;
    Gamepad& operator=(const Gamepad&) = delete;

    static bool available();
    // type(u8=0x0a), connected(u8), then a little-endian XINPUT_GAMEPAD (12 bytes).
    void receive(const uint8_t* data, size_t len);
    // Closing the bus handle makes the driver unplug the pad.
    void close();

private:
    bool plugIn();
    void closeLocked();

    std::mutex mutex_;
    HANDLE bus_ = INVALID_HANDLE_VALUE;
    ULONG serial_ = 0;
    uint64_t retryAtMs_ = 0;
    bool closed_ = false;
};
} // namespace tv
