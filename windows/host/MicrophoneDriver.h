#pragma once
#include <string>

namespace tv::microphone_driver {
// Downloads the pinned VB-CABLE package, verifies it and installs it silently, keeping the default audio devices.
// Needs an elevated process, which the host is when it runs as the service. Returns true when the driver is ready.
bool install(std::string& error);
} // namespace tv::microphone_driver
