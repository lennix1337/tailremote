#include "TransferInternal.h"
#include <objbase.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <cstring>

namespace tv::transfer_detail {
using Microsoft::WRL::ComPtr;

namespace {
bool readStream(IStream* stream, size_t maxBytes, std::string& out, ClipboardImageStatus& status) {
    STATSTG stat{};
    if (FAILED(stream->Stat(&stat, STATFLAG_NONAME)) || stat.cbSize.QuadPart == 0) return false;
    if (stat.cbSize.QuadPart > maxBytes) {
        status = ClipboardImageStatus::TooLarge;
        return false;
    }
    if (FAILED(stream->Seek(LARGE_INTEGER{}, STREAM_SEEK_SET, nullptr))) return false;
    out.resize(static_cast<size_t>(stat.cbSize.QuadPart));
    ULONG got = 0;
    if (FAILED(stream->Read(out.data(), static_cast<ULONG>(out.size()), &got)) || got != out.size()) {
        out.clear();
        return false;
    }
    return true;
}
} // namespace

bool isPng(const void* data, size_t size) {
    static constexpr unsigned char kSignature[] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n'};
    return data && size > sizeof(kSignature) && std::memcmp(data, kSignature, sizeof(kSignature)) == 0;
}

bool isClipboardImageSizeAllowed(int64_t width, int64_t height) {
    return width > 0 && height > 0 && width <= 16384 && height <= 16384 &&
           static_cast<uint64_t>(width) * static_cast<uint64_t>(height) * 4u <= kMaxDecodedClipboardImageBytes;
}

ClipboardImageStatus encodeBitmapPng(HBITMAP bitmap, std::string& out, size_t maxBytes) {
    out.clear();
    BITMAP info{};
    if (!bitmap || GetObjectW(bitmap, sizeof(info), &info) == 0) return ClipboardImageStatus::Failed;
    if (!isClipboardImageSizeAllowed(info.bmWidth, info.bmHeight)) return ClipboardImageStatus::TooLarge;

    const HRESULT coHr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(coHr) && coHr != RPC_E_CHANGED_MODE) return ClipboardImageStatus::Failed;
    struct CoGuard { bool active; ~CoGuard() { if (active) CoUninitialize(); } } coGuard{SUCCEEDED(coHr)};

    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICBitmap> source;
    ComPtr<IWICBitmapSource> converted;
    ComPtr<IStream> stream;
    ComPtr<IWICBitmapEncoder> encoder;
    ComPtr<IWICBitmapFrameEncode> frame;
    WICPixelFormatGUID format = GUID_WICPixelFormat24bppBGR;
    const UINT width = static_cast<UINT>(info.bmWidth);
    const UINT height = static_cast<UINT>(info.bmHeight);
    // Alpha is ignored because screenshots leave it at zero, which would make the PNG invisible.
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) ||
        FAILED(factory->CreateBitmapFromHBITMAP(bitmap, nullptr, WICBitmapIgnoreAlpha, &source)) ||
        FAILED(WICConvertBitmapSource(format, source.Get(), &converted)) ||
        FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) ||
        FAILED(factory->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) ||
        FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) ||
        FAILED(encoder->CreateNewFrame(&frame, nullptr)) ||
        FAILED(frame->Initialize(nullptr)) ||
        FAILED(frame->SetSize(width, height)) ||
        FAILED(frame->SetPixelFormat(&format)) ||
        FAILED(frame->WriteSource(converted.Get(), nullptr)) ||
        FAILED(frame->Commit()) ||
        FAILED(encoder->Commit()))
        return ClipboardImageStatus::Failed;

    ClipboardImageStatus status = ClipboardImageStatus::Failed;
    return readStream(stream.Get(), maxBytes, out, status) ? ClipboardImageStatus::Ok : status;
}

} // namespace tv::transfer_detail
