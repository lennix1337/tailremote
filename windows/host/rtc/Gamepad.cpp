#include "Gamepad.h"
#include <cfgmgr32.h>
#include <winioctl.h>
#include <cstring>
#include <string>
#include <vector>

namespace tv {
namespace {
// Wire contract of ViGEmBus, from ViGEm/km/BusShared.h in ViGEmClient (MIT, Nefarius Software Solutions e.U.).
constexpr GUID kBusInterface{0x96E42B22, 0xF5E9, 0x42F8, {0xB0, 0x43, 0xED, 0x0F, 0x93, 0x2F, 0x01, 0x4F}};
constexpr DWORD busIoctl(DWORD index, DWORD access = FILE_WRITE_DATA) {
    return CTL_CODE(FILE_DEVICE_BUS_EXTENDER, 0x801 + index, METHOD_BUFFERED, access);
}
constexpr DWORD kPlugIn = busIoctl(0x000);
constexpr DWORD kCheckVersion = busIoctl(0x002);
constexpr DWORD kRumble = busIoctl(0x200, FILE_READ_DATA | FILE_WRITE_DATA);
constexpr DWORD kSubmitReport = busIoctl(0x201);
constexpr ULONG kMaxSerial = 16;
constexpr size_t kReportSize = 12;

struct CheckVersion { ULONG size, version; };
struct PlugIn { ULONG size, serial; int type; USHORT vendor, product; };
struct SubmitReport { ULONG size, serial; uint8_t report[kReportSize]; };
static_assert(sizeof(PlugIn) == 16 && sizeof(SubmitReport) == 20);

template <typename T> bool request(HANDLE bus, DWORD code, T& body) {
    body.size = sizeof(T);
    OVERLAPPED overlapped{};
    overlapped.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!overlapped.hEvent) return false;
    DWORD transferred = 0;
    const bool ok = (DeviceIoControl(bus, code, &body, sizeof(T), nullptr, 0, nullptr, &overlapped) ||
                     GetLastError() == ERROR_IO_PENDING) &&
                    GetOverlappedResult(bus, &overlapped, &transferred, TRUE);
    CloseHandle(overlapped.hEvent);
    return ok;
}

std::wstring busPath() {
    GUID guid = kBusInterface;
    ULONG size = 0;
    if (CM_Get_Device_Interface_List_SizeW(&size, &guid, nullptr, CM_GET_DEVICE_INTERFACE_LIST_PRESENT) != CR_SUCCESS || size < 2) return {};
    std::vector<wchar_t> list(size);
    if (CM_Get_Device_Interface_ListW(&guid, nullptr, list.data(), size, CM_GET_DEVICE_INTERFACE_LIST_PRESENT) != CR_SUCCESS) return {};
    return list.data();
}
} // namespace

bool Gamepad::available() { return !busPath().empty(); }

bool Gamepad::plugIn() {
    if (bus_ != INVALID_HANDLE_VALUE) return true;
    const uint64_t now = GetTickCount64();
    if (now < retryAtMs_) return false;
    retryAtMs_ = now + 5000;
    const std::wstring path = busPath();
    if (path.empty()) return false;
    bus_ = CreateFileW(path.c_str(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                       OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED, nullptr);
    if (bus_ == INVALID_HANDLE_VALUE) return false;
    CheckVersion version{0, 1};
    if (request(bus_, kCheckVersion, version)) {
        // A serial already used by another program is refused, so try the next one.
        for (ULONG serial = 1; serial <= kMaxSerial; ++serial) {
            PlugIn pad{0, serial, 0, 0x045E, 0x028E};
            if (request(bus_, kPlugIn, pad)) {
                serial_ = serial;
                nextRumble_ = 0;
                for (auto& slot : rumble_) listen(slot);
                return true;
            }
        }
    }
    closeLocked();
    return false;
}

void Gamepad::listen(PendingRumble& slot) {
    slot.overlapped = {};
    slot.body = {sizeof(Notification), serial_, 0, 0, 0};
    slot.active = DeviceIoControl(bus_, kRumble, &slot.body, sizeof(slot.body), &slot.body, sizeof(slot.body), nullptr,
                                  &slot.overlapped) || GetLastError() == ERROR_IO_PENDING;
}

void Gamepad::deliverRumble() {
    for (size_t checked = 0; checked < rumble_.size(); ++checked) {
        PendingRumble& slot = rumble_[nextRumble_];
        if (slot.active) {
            DWORD transferred = 0;
            const bool ok = GetOverlappedResult(bus_, &slot.overlapped, &transferred, FALSE) != FALSE;
            if (!ok && GetLastError() == ERROR_IO_INCOMPLETE) return;
            slot.active = false;
            if (ok && onRumble) onRumble(slot.body.strong, slot.body.weak);
        }
        listen(slot);
        nextRumble_ = (nextRumble_ + 1) % rumble_.size();
    }
}

void Gamepad::receive(const uint8_t* data, size_t len) {
    if (!data || len != 2 + kReportSize) return;
    std::lock_guard lock(mutex_);
    if (closed_) return;
    if (!data[1]) {
        closeLocked();
        retryAtMs_ = 0;
        return;
    }
    if (!plugIn()) return;
    // Refused until Windows finishes adding the pad. The viewer repeats its state, so nothing is lost.
    SubmitReport submit{0, serial_, {}};
    std::memcpy(submit.report, data + 2, kReportSize);
    request(bus_, kSubmitReport, submit);
    deliverRumble();
}

void Gamepad::closeLocked() {
    if (bus_ != INVALID_HANDLE_VALUE) {
        CancelIoEx(bus_, nullptr);
        for (auto& slot : rumble_) {
            DWORD transferred = 0;
            if (slot.active) GetOverlappedResult(bus_, &slot.overlapped, &transferred, TRUE);
            slot.active = false;
        }
        CloseHandle(bus_);
    }
    bus_ = INVALID_HANDLE_VALUE;
    serial_ = 0;
}

void Gamepad::close() {
    std::lock_guard lock(mutex_);
    closed_ = true;
    closeLocked();
}
} // namespace tv
