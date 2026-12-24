#pragma once
#include <atomic>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

namespace tv {
// Plays the viewer's microphone into VB-CABLE, a virtual cable whose other end Windows offers as a microphone.
class Microphone {
public:
    Microphone() = default;
    ~Microphone() { close(); }
    Microphone(const Microphone&) = delete;
    Microphone& operator=(const Microphone&) = delete;

    static bool available();
    // Puts back the PC's own default microphone if a previous run ended before it could.
    static void restoreDefault();
    // type(u8=0x0b), seq(u16), then 16-bit mono samples at 48 kHz, all little-endian.
    void receive(const uint8_t* data, size_t len);
    void close();

private:
    void play(std::stop_token stop);
    // Moves up to count samples out of the queue.
    size_t take(int16_t* out, size_t count);

    std::mutex mutex_;
    std::vector<int16_t> queue_;
    std::jthread thread_;
    bool running_ = false;
    bool closed_ = false;
    bool hasSeq_ = false;
    uint16_t lastSeq_ = 0;
    uint64_t lastPacketMs_ = 0;
    uint64_t retryAtMs_ = 0;
};
} // namespace tv
