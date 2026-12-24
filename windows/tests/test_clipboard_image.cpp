#include "transfer/Transfer.h"
#include "transfer/TransferInternal.h"
#include <objbase.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

namespace {
using Microsoft::WRL::ComPtr;
using Status = tv::transfer_detail::ClipboardImageStatus;

int gFailures = 0;

void check(bool cond, const char* expr, int line) {
    if (!cond) {
        std::fprintf(stderr, "FAIL line %d: %s\n", line, expr);
        ++gFailures;
    }
}

#define CHECK(expr) check((expr), #expr, __LINE__)

constexpr int kWidth = 5;
constexpr int kHeight = 3;

// 32-bit pixels with a zero alpha byte, as screenshots have; the first row is red and the others blue.
HBITMAP makeScreenshotBitmap() {
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = kWidth;
    info.bmiHeader.biHeight = -kHeight;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    HBITMAP bitmap = CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!bitmap) return nullptr;
    auto* pixels = static_cast<uint32_t*>(bits);
    for (int i = 0; i < kWidth * kHeight; ++i) pixels[i] = i < kWidth ? 0x00FF0000u : 0x000000FFu;
    return bitmap;
}

void checkScreenshotPng(std::string png) {
    CHECK(tv::transfer_detail::isPng(png.data(), png.size()));
    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICStream> stream;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICBitmapSource> pixels;
    const bool decoded =
        SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) &&
        SUCCEEDED(factory->CreateStream(&stream)) &&
        SUCCEEDED(stream->InitializeFromMemory(reinterpret_cast<BYTE*>(png.data()), static_cast<DWORD>(png.size()))) &&
        SUCCEEDED(factory->CreateDecoderFromStream(stream.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &decoder)) &&
        SUCCEEDED(decoder->GetFrame(0, &frame)) &&
        SUCCEEDED(WICConvertBitmapSource(GUID_WICPixelFormat32bppBGRA, frame.Get(), &pixels));
    CHECK(decoded);
    if (!decoded) return;
    UINT width = 0, height = 0;
    CHECK(SUCCEEDED(pixels->GetSize(&width, &height)));
    CHECK(width == kWidth && height == kHeight);
    if (width != kWidth || height != kHeight) return;
    std::vector<uint32_t> out(kWidth * kHeight);
    CHECK(SUCCEEDED(pixels->CopyPixels(nullptr, kWidth * 4, static_cast<UINT>(out.size() * 4),
                                       reinterpret_cast<BYTE*>(out.data()))));
    CHECK(out.front() == 0xFFFF0000u);
    CHECK(out.back() == 0xFF0000FFu);
}

void testEncodesOpaquePng() {
    HBITMAP bitmap = makeScreenshotBitmap();
    CHECK(bitmap != nullptr);
    std::string png;
    CHECK(tv::transfer_detail::encodeBitmapPng(bitmap, png) == Status::Ok);
    checkScreenshotPng(png);
    CHECK(tv::transfer_detail::encodeBitmapPng(bitmap, png, png.size() - 1) == Status::TooLarge);
    CHECK(png.empty());
    CHECK(tv::transfer_detail::encodeBitmapPng(nullptr, png) == Status::Failed);
    DeleteObject(bitmap);
}

void testSizeLimits() {
    using tv::transfer_detail::isClipboardImageSizeAllowed;
    CHECK(isClipboardImageSizeAllowed(6016, 3384));
    CHECK(isClipboardImageSizeAllowed(3 * 3840, 2160));
    CHECK(!isClipboardImageSizeAllowed(16384, 2049));
    CHECK(!isClipboardImageSizeAllowed(16385, 1));
    CHECK(!isClipboardImageSizeAllowed(0, 1));
    CHECK(!isClipboardImageSizeAllowed(1, -1));
}

bool publish(HWND owner, HBITMAP bitmap, bool withText) {
    if (!OpenClipboard(owner)) return false;
    bool ok = EmptyClipboard() && SetClipboardData(CF_BITMAP, bitmap) != nullptr;
    if (ok && withText) {
        HGLOBAL text = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, 2 * sizeof(wchar_t));
        if (auto* chars = static_cast<wchar_t*>(GlobalLock(text))) {
            chars[0] = L'x';
            GlobalUnlock(text);
        }
        ok = SetClipboardData(CF_UNICODETEXT, text) != nullptr;
    }
    CloseClipboard();
    return ok;
}

void testClipboardRoundTrip() {
    HWND owner = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, nullptr, nullptr);
    CHECK(owner != nullptr);
    tv::Transfer transfer(L".");
    std::string png;

    CHECK(publish(owner, makeScreenshotBitmap(), false));
    auto frame = transfer.pollClipboard();
    CHECK(frame && *frame == (std::vector<uint8_t>{0x15u, 0x01u}));
    CHECK(transfer.clipboardImagePng(png) == Status::Ok);
    checkScreenshotPng(png);

    CHECK(publish(owner, makeScreenshotBitmap(), true));
    frame = transfer.pollClipboard();
    CHECK(frame && *frame == std::vector<uint8_t>{0x15u});
    CHECK(transfer.clipboardImagePng(png) == Status::None);
    DestroyWindow(owner);
}

} // namespace

int main() {
    CHECK(SUCCEEDED(CoInitializeEx(nullptr, COINIT_MULTITHREADED)));
    testEncodesOpaquePng();
    testSizeLimits();
    // Replaces the clipboard, so it runs only on disposable CI machines.
    if (std::getenv("CI")) testClipboardRoundTrip();
    else std::printf("Skipped the clipboard round trip: CI is not set.\n");
    CoUninitialize();
    if (gFailures > 0) {
        std::fprintf(stderr, "%d test(s) failed.\n", gFailures);
        return 1;
    }
    std::printf("All ClipboardImage tests passed.\n");
    return 0;
}
