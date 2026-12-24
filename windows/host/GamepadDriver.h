#pragma once
#include <string>

namespace tv::gamepad_driver {
// Downloads the pinned ViGEmBus installer, verifies it and runs it silently. Needs an elevated process,
// which the host is when it runs as the service. Returns true when the driver is ready.
bool install(std::string& error);
} // namespace tv::gamepad_driver
