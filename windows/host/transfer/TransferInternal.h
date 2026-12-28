#pragma once
#include <windows.h>
#include <shellapi.h>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace tv::transfer_detail {

bool isLocalSystemProcess(bool& out, std::string* err = nullptr);
HANDLE querySessionUserToken();

struct SessionUserImpersonation {
    bool impersonating = false;
    bool ok = true;
    std::string error;
    explicit SessionUserImpersonation(bool requireInService = true);
    ~SessionUserImpersonation();
    SessionUserImpersonation(const SessionUserImpersonation&) = delete;
    SessionUserImpersonation& operator=(const SessionUserImpersonation&) = delete;
};

enum class ClipboardTextStatus { Empty, Ok, TooLarge };
ClipboardTextStatus decodeBoundedUtf16ToUtf8(const wchar_t* wptr, size_t maxWchars,
                                             size_t maxUtf8Bytes, std::string& out);
// Decoded room for a 6016x3384 display's screenshot, or three 4K monitors side by side.
constexpr size_t kMaxEncodedClipboardImageBytes = 32u * 1024u * 1024u;
constexpr uint64_t kMaxDecodedClipboardImageBytes = 128u * 1024u * 1024u;
enum class ClipboardImageStatus { None, Ok, TooLarge, Failed };
bool isPng(const void* data, size_t size);
bool isClipboardImageSizeAllowed(int64_t width, int64_t height);
ClipboardImageStatus encodeBitmapPng(HBITMAP bitmap, std::string& out,
                                     size_t maxBytes = kMaxEncodedClipboardImageBytes);

void extractDropPaths(HDROP drop, std::vector<std::wstring>& out, UINT maxEntries = 64);
std::vector<std::wstring> parseClipboardFileLines(std::string_view utf8Payload, size_t maxEntries = 64);

struct UserClipboardProbeResult {
    std::vector<std::wstring> paths;
    bool hasRichFormats = false;
};
UserClipboardProbeResult readUserSessionClipboardFiles();

bool clipboardTempDir(std::wstring& out, std::string* err = nullptr);
bool isReparsePoint(const std::wstring& p);
bool normalizeCanonicalDirectoryPath(std::wstring_view finalPath, std::wstring& outCanonical);
std::string randomToken();

} // namespace tv::transfer_detail
