#pragma once
#include <windows.h>
#include <array>
#include <cstdint>
#include <functional>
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
    // Motor strengths a game asked for, 0-255. Set before the first receive(), which is also what calls it.
    std::function<void(uint8_t strong, uint8_t weak)> onRumble;
    // type(u8=0x0a), connected(u8), then a little-endian XINPUT_GAMEPAD (12 bytes).
    void receive(const uint8_t* data, size_t len);
    // Closing the bus handle makes the driver unplug the pad.
    void close();

private:
    struct Notification { ULONG size, serial; uint8_t strong, weak, led; };
    // One request the driver completes when a game changes the motors.
    struct PendingRumble {
        OVERLAPPED overlapped{};
        Notification body{};
        bool active = false;
    };

    bool plugIn();
    void closeLocked();
    void listen(PendingRumble& slot);
    void deliverRumble();

    std::mutex mutex_;
    HANDLE bus_ = INVALID_HANDLE_VALUE;
    ULONG serial_ = 0;
    // Several, so that changes between two viewer updates are not lost. The driver completes them in order.
    std::array<PendingRumble, 8> rumble_{};
    size_t nextRumble_ = 0;
    uint64_t retryAtMs_ = 0;
    bool closed_ = false;
};
} // namespace tv
