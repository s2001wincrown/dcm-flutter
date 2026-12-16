#include <winsock2.h>

#include "screen_capture_plugin.h"

#include <objidl.h>
#include <windows.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

#include <mfapi.h>
#include <mferror.h>

// GDI+ 在 NOMINMAX 下需要显式引入 min/max。
using std::max;
using std::min;
#include <gdiplus.h>

#include "h264_encoder.h"
#include "rtmp_publisher.h"

namespace {

constexpr int kMaxPreviewWidth = 960;
constexpr int kMinEncodeSize = 32;

void LogLine(const std::string& message) {
  OutputDebugStringA("[DesktopCapture] ");
  OutputDebugStringA(message.c_str());
  OutputDebugStringA("\n");
}

int GetInt(const flutter::EncodableMap& map, const char* key, int fallback) {
  const auto item = map.find(flutter::EncodableValue(key));
  if (item == map.end()) {
    return fallback;
  }
  if (const auto* value = std::get_if<int32_t>(&item->second)) {
    return *value;
  }
  if (const auto* value = std::get_if<int64_t>(&item->second)) {
    return static_cast<int>(*value);
  }
  if (const auto* value = std::get_if<double>(&item->second)) {
    return static_cast<int>(*value);
  }
  return fallback;
}

bool GetBool(const flutter::EncodableMap& map, const char* key, bool fallback) {
  const auto item = map.find(flutter::EncodableValue(key));
  if (item == map.end()) {
    return fallback;
  }
  if (const auto* value = std::get_if<bool>(&item->second)) {
    return *value;
  }
  return fallback;
}

std::string GetString(const flutter::EncodableMap& map, const char* key,
                      const std::string& fallback) {
  const auto item = map.find(flutter::EncodableValue(key));
  if (item == map.end()) {
    return fallback;
  }
  if (const auto* value = std::get_if<std::string>(&item->second)) {
    return *value;
  }
  return fallback;
}

std::string NarrowString(const std::wstring& value) {
  if (value.empty()) {
    return {};
  }
  const int length =
      WideCharToMultiByte(CP_UTF8, 0, value.data(),
                          static_cast<int>(value.size()), nullptr, 0, nullptr,
                          nullptr);
  if (length <= 0) {
    return {};
  }
  std::string result(static_cast<size_t>(length), '\0');
  WideCharToMultiByte(CP_UTF8, 0, value.data(), static_cast<int>(value.size()),
                      result.data(), length, nullptr, nullptr);
  return result;
}

struct DisplayEntry {
  int display_id = 0;
  std::wstring name;
  RECT bounds = {};
};

BOOL CALLBACK EnumMonitorProc(HMONITOR monitor, HDC, LPRECT, LPARAM parameter) {
  auto* entries = reinterpret_cast<std::vector<DisplayEntry>*>(parameter);
  MONITORINFOEXW info = {};
  info.cbSize = sizeof(info);
  if (GetMonitorInfoW(monitor, &info)) {
    DisplayEntry entry;
    entry.name = info.szDevice;
    entry.bounds = info.rcMonitor;
    entries->push_back(entry);
  }
  return TRUE;
}

// displayId 按 (left, top) 排序后的序号，保证配置与预览路径稳定。
std::vector<DisplayEntry> EnumerateDisplays() {
  std::vector<DisplayEntry> entries;
  EnumDisplayMonitors(nullptr, nullptr, EnumMonitorProc,
                      reinterpret_cast<LPARAM>(&entries));
  std::sort(entries.begin(), entries.end(),
            [](const DisplayEntry& left, const DisplayEntry& right) {
              if (left.bounds.left != right.bounds.left) {
                return left.bounds.left < right.bounds.left;
              }
              return left.bounds.top < right.bounds.top;
            });
  for (size_t index = 0; index < entries.size(); ++index) {
    entries[index].display_id = static_cast<int>(index);
  }
  return entries;
}

int GetEncoderClsid(const WCHAR* mime_type, CLSID* clsid) {
  UINT count = 0;
  UINT size = 0;
  if (Gdiplus::GetImageEncodersSize(&count, &size) != Gdiplus::Ok ||
      size == 0) {
    return -1;
  }
  std::vector<BYTE> buffer(size);
  auto* codecs = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buffer.data());
  if (Gdiplus::GetImageEncoders(count, size, codecs) != Gdiplus::Ok) {
    return -1;
  }
  for (UINT index = 0; index < count; ++index) {
    if (wcscmp(codecs[index].MimeType, mime_type) == 0) {
      *clsid = codecs[index].Clsid;
      return static_cast<int>(index);
    }
  }
  return -1;
}

bool EncodeJpeg(const void* bits, int width, int height, int quality,
                std::vector<uint8_t>* jpeg) {
  if (bits == nullptr || width <= 0 || height <= 0) {
    return false;
  }
  Gdiplus::Bitmap bitmap(width, height, width * 4, PixelFormat32bppRGB,
                         static_cast<BYTE*>(const_cast<void*>(bits)));
  if (bitmap.GetLastStatus() != Gdiplus::Ok) {
    return false;
  }
  CLSID clsid = {};
  if (GetEncoderClsid(L"image/jpeg", &clsid) < 0) {
    return false;
  }
  IStream* stream = nullptr;
  if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) ||
      stream == nullptr) {
    return false;
  }
  ULONG quality_value =
      static_cast<ULONG>(quality < 10 ? 10 : (quality > 95 ? 95 : quality));
  Gdiplus::EncoderParameters parameters = {};
  parameters.Count = 1;
  parameters.Parameter[0].Guid = Gdiplus::EncoderQuality;
  parameters.Parameter[0].Type = Gdiplus::EncoderParameterValueTypeLong;
  parameters.Parameter[0].NumberOfValues = 1;
  parameters.Parameter[0].Value = &quality_value;

  bool success = false;
  if (bitmap.Save(stream, &clsid, &parameters) == Gdiplus::Ok) {
    STATSTG stat = {};
    if (SUCCEEDED(stream->Stat(&stat, STATFLAG_NONAME))) {
      const ULONG size = static_cast<ULONG>(stat.cbSize.QuadPart);
      jpeg->resize(size);
      LARGE_INTEGER zero = {};
      stream->Seek(zero, STREAM_SEEK_SET, nullptr);
      ULONG read = 0;
      success = size > 0 &&
                SUCCEEDED(stream->Read(jpeg->data(), size, &read)) &&
                read == size;
    }
  }
  stream->Release();
  return success;
}

int ClampByte(int value, int low, int high) {
  return value < low ? low : (value > high ? high : value);
}

// 在 box 内等比缩放，避免预览变形；box 无效时按长边 kMaxPreviewWidth 缩放。
void FitPreviewSize(int source_width, int source_height, int box_width,
                    int box_height, int* out_width, int* out_height) {
  int width = source_width;
  int height = source_height;
  if (box_width > 0 && box_height > 0 && source_width > 0 &&
      source_height > 0) {
    const double scale = min(static_cast<double>(box_width) / source_width,
                             static_cast<double>(box_height) / source_height);
    const double clamped = scale > 1.0 ? 1.0 : scale;
    width = static_cast<int>(source_width * clamped);
    height = static_cast<int>(source_height * clamped);
  } else if (width > kMaxPreviewWidth) {
    height = static_cast<int>(static_cast<long long>(height) *
                              kMaxPreviewWidth / width);
    width = kMaxPreviewWidth;
  }
  width &= ~1;
  height &= ~1;
  if (width < 2) width = 2;
  if (height < 2) height = 2;
  *out_width = width;
  *out_height = height;
}

// BGRA（自上而下）转 NV12，按 BT.709 有限范围计算。
void BgraToNv12(const void* bits, int width, int height, uint8_t* nv12) {
  const auto* bgra = static_cast<const uint8_t*>(bits);
  uint8_t* y_plane = nv12;
  uint8_t* uv_plane =
      nv12 + static_cast<size_t>(width) * static_cast<size_t>(height);
  for (int y = 0; y < height; ++y) {
    const uint8_t* row =
        bgra + static_cast<size_t>(y) * static_cast<size_t>(width) * 4;
    uint8_t* target = y_plane + static_cast<size_t>(y) * static_cast<size_t>(width);
    for (int x = 0; x < width; ++x) {
      const int b = row[static_cast<size_t>(x) * 4];
      const int g = row[static_cast<size_t>(x) * 4 + 1];
      const int r = row[static_cast<size_t>(x) * 4 + 2];
      const int luma = 16 + ((47 * r + 157 * g + 16 * b) >> 8);
      target[x] = static_cast<uint8_t>(ClampByte(luma, 16, 235));
    }
  }
  const int chroma_width = width / 2;
  const int chroma_height = height / 2;
  for (int y = 0; y < chroma_height; ++y) {
    for (int x = 0; x < chroma_width; ++x) {
      int sum_b = 0;
      int sum_g = 0;
      int sum_r = 0;
      for (int dy = 0; dy < 2; ++dy) {
        const uint8_t* row = bgra + static_cast<size_t>(y * 2 + dy) *
                                         static_cast<size_t>(width) * 4 +
                             static_cast<size_t>(x * 2) * 4;
        for (int dx = 0; dx < 2; ++dx) {
          sum_b += row[dx * 4];
          sum_g += row[dx * 4 + 1];
          sum_r += row[dx * 4 + 2];
        }
      }
      const int b = sum_b / 4;
      const int g = sum_g / 4;
      const int r = sum_r / 4;
      const int u = 128 + ((-26 * r - 87 * g + 112 * b) / 256);
      const int v = 128 + ((112 * r - 102 * g - 10 * b) / 256);
      uint8_t* target = uv_plane +
                        static_cast<size_t>(y) * static_cast<size_t>(width) +
                        static_cast<size_t>(x) * 2;
      target[0] = static_cast<uint8_t>(ClampByte(u, 16, 240));
      target[1] = static_cast<uint8_t>(ClampByte(v, 16, 240));
    }
  }
}

class ComInitializer {
 public:
  ComInitializer() : result_(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
  ~ComInitializer() {
    if (SUCCEEDED(result_)) {
      CoUninitialize();
    }
  }

 private:
  HRESULT result_;
};

// 抓屏相关的 GDI 资源。
class GdiCapture {
 public:
  ~GdiCapture() { Release(); }

  bool Initialize(const RECT& source, int out_width, int out_height,
                  int preview_width, int preview_height) {
    Release();
    source_ = source;
    out_width_ = out_width;
    out_height_ = out_height;
    preview_width_ = preview_width;
    preview_height_ = preview_height;

    screen_dc_ = GetDC(nullptr);
    if (screen_dc_ == nullptr) {
      return false;
    }
    if (!CreateTarget(&capture_dc_, &capture_bitmap_, &old_capture_, &bits_,
                      out_width_, out_height_) ||
        !CreateTarget(&preview_dc_, &preview_bitmap_, &old_preview_,
                      &preview_bits_, preview_width_, preview_height_)) {
      Release();
      return false;
    }
    return true;
  }

  // 把 source 区域拉伸到 out 尺寸。
  void Capture() {
    SetStretchBltMode(capture_dc_, HALFTONE);
    SetBrushOrgEx(capture_dc_, 0, 0, nullptr);
    StretchBlt(capture_dc_, 0, 0, out_width_, out_height_, screen_dc_,
               source_.left, source_.top, source_.right - source_.left,
               source_.bottom - source_.top, SRCCOPY | CAPTUREBLT);
  }

  // 把已采集画面缩放到预览尺寸。
  void CapturePreview() {
    if (preview_dc_ == nullptr) {
      return;
    }
    SetStretchBltMode(preview_dc_, HALFTONE);
    SetBrushOrgEx(preview_dc_, 0, 0, nullptr);
    StretchBlt(preview_dc_, 0, 0, preview_width_, preview_height_,
               capture_dc_, 0, 0, out_width_, out_height_, SRCCOPY);
  }

  // 运行期调整预览尺寸（MJPEG 流按请求参数重新编码）。
  bool ResizePreview(int width, int height) {
    if (width <= 0 || height <= 0) {
      return false;
    }
    if (preview_dc_ != nullptr && width == preview_width_ &&
        height == preview_height_) {
      return true;
    }
    if (preview_dc_ != nullptr) {
      if (old_preview_ != nullptr) {
        SelectObject(preview_dc_, old_preview_);
      }
      DeleteDC(preview_dc_);
      preview_dc_ = nullptr;
      old_preview_ = nullptr;
    }
    if (preview_bitmap_ != nullptr) {
      DeleteObject(preview_bitmap_);
      preview_bitmap_ = nullptr;
    }
    preview_bits_ = nullptr;
    if (!CreateTarget(&preview_dc_, &preview_bitmap_, &old_preview_,
                      &preview_bits_, width, height)) {
      preview_width_ = 0;
      preview_height_ = 0;
      return false;
    }
    preview_width_ = width;
    preview_height_ = height;
    return true;
  }

  const void* bits() const { return bits_; }
  const void* preview_bits() const { return preview_bits_; }

 private:
  bool CreateTarget(HDC* dc, HBITMAP* bitmap, HGDIOBJ* old_bitmap,
                    void** bits, int width, int height) {
    *dc = CreateCompatibleDC(screen_dc_);
    if (*dc == nullptr) {
      return false;
    }
    BITMAPINFO info = {};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;  // 自上而下
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    *bitmap = CreateDIBSection(*dc, &info, DIB_RGB_COLORS, bits, nullptr, 0);
    if (*bitmap == nullptr) {
      return false;
    }
    *old_bitmap = SelectObject(*dc, *bitmap);
    return true;
  }

  void Release() {
    if (capture_dc_ != nullptr) {
      if (old_capture_ != nullptr) {
        SelectObject(capture_dc_, old_capture_);
      }
      DeleteDC(capture_dc_);
      capture_dc_ = nullptr;
      old_capture_ = nullptr;
    }
    if (preview_dc_ != nullptr) {
      if (old_preview_ != nullptr) {
        SelectObject(preview_dc_, old_preview_);
      }
      DeleteDC(preview_dc_);
      preview_dc_ = nullptr;
      old_preview_ = nullptr;
    }
    if (capture_bitmap_ != nullptr) {
      DeleteObject(capture_bitmap_);
      capture_bitmap_ = nullptr;
    }
    if (preview_bitmap_ != nullptr) {
      DeleteObject(preview_bitmap_);
      preview_bitmap_ = nullptr;
    }
    if (screen_dc_ != nullptr) {
      ReleaseDC(nullptr, screen_dc_);
      screen_dc_ = nullptr;
    }
    bits_ = nullptr;
    preview_bits_ = nullptr;
  }

  HDC screen_dc_ = nullptr;
  HDC capture_dc_ = nullptr;
  HDC preview_dc_ = nullptr;
  HBITMAP capture_bitmap_ = nullptr;
  HBITMAP preview_bitmap_ = nullptr;
  HGDIOBJ old_capture_ = nullptr;
  HGDIOBJ old_preview_ = nullptr;
  RECT source_ = {};
  int out_width_ = 0;
  int out_height_ = 0;
  int preview_width_ = 0;
  int preview_height_ = 0;
  void* bits_ = nullptr;
  void* preview_bits_ = nullptr;
};

}  // namespace

CaptureWorker::CaptureWorker(ScreenCapturePlugin* plugin, const Config& config,
                             int preview_fps)
    : plugin_(plugin), config_(config), preview_fps_(preview_fps) {}

CaptureWorker::~CaptureWorker() { Stop(); }

void CaptureWorker::Start() {
  if (running_) {
    return;
  }
  running_ = true;
  thread_ = std::thread([this]() { Run(); });
}

void CaptureWorker::Stop() {
  running_ = false;
  if (thread_.joinable()) {
    thread_.join();
  }
}

bool CaptureWorker::ResolveSourceRect(RECT* source) const {
  if (config_.all_displays) {
    const int left = GetSystemMetrics(SM_XVIRTUALSCREEN);
    const int top = GetSystemMetrics(SM_YVIRTUALSCREEN);
    const int width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    const int height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (width <= 0 || height <= 0) {
      return false;
    }
    source->left = left;
    source->top = top;
    source->right = left + width;
    source->bottom = top + height;
    return true;
  }

  const auto displays = EnumerateDisplays();
  const DisplayEntry* target = nullptr;
  for (const auto& display : displays) {
    if (display.display_id == config_.display_id) {
      target = &display;
      break;
    }
  }
  if (target == nullptr) {
    return false;
  }
  source->left = target->bounds.left;
  source->top = target->bounds.top;
  source->right = target->bounds.right;
  source->bottom = target->bounds.bottom;

  if (config_.has_rect) {
    // 配置的 Rect 相对该显示器左上角。
    source->left = target->bounds.left + config_.rect.left;
    source->top = target->bounds.top + config_.rect.top;
    source->right = source->left + (config_.rect.right - config_.rect.left);
    source->bottom = source->top + (config_.rect.bottom - config_.rect.top);
  }
  return source->right > source->left && source->bottom > source->top;
}

void CaptureWorker::Run() {
  ComInitializer com_initializer;

  RECT source = {};
  if (!ResolveSourceRect(&source)) {
    LogLine("capture " + std::to_string(config_.index) +
            ": no matching display for displayId " +
            std::to_string(config_.display_id));
    return;
  }

  const int source_width = source.right - source.left;
  const int source_height = source.bottom - source.top;
  int out_width = config_.width > 0 ? config_.width : source_width;
  int out_height = config_.height > 0 ? config_.height : source_height;
  out_width &= ~1;
  out_height &= ~1;
  if (out_width < kMinEncodeSize || out_height < kMinEncodeSize) {
    LogLine("capture " + std::to_string(config_.index) +
            ": invalid capture size " + std::to_string(out_width) + "x" +
            std::to_string(out_height));
    return;
  }

  int preview_width = 0;
  int preview_height = 0;
  FitPreviewSize(out_width, out_height, config_.preview_width,
                 config_.preview_height, &preview_width, &preview_height);
  int preview_quality =
      config_.preview_quality >= 10 && config_.preview_quality <= 95
          ? config_.preview_quality
          : 70;

  GdiCapture capture;
  if (!capture.Initialize(source, out_width, out_height, preview_width,
                          preview_height)) {
    LogLine("capture " + std::to_string(config_.index) +
            ": failed to initialize GDI capture");
    return;
  }

  const int fps = config_.fps > 0 ? config_.fps : 25;
  const int gop = config_.gop > 0 ? config_.gop : 50;

  H264Encoder encoder;
  RtmpPublisher publisher;
  bool encoding = false;
  if (!config_.rtmp_url.empty()) {
    publisher.Configure(config_.rtmp_url, out_width, out_height, fps);
    encoding = encoder.Initialize(out_width, out_height, fps, config_.bitrate,
                                 gop);
    if (encoding) {
      publisher.SetSequenceHeader(encoder.sequence_header());
      if (!encoder.has_sequence_header()) {
        LogLine("capture " + std::to_string(config_.index) +
                ": H.264 sequence header unavailable");
      }
      H264Encoder* encoder_pointer = &encoder;
      encoder.set_frame_callback(
          [encoder_pointer, &publisher](const std::vector<uint8_t>& avcc,
                                        uint32_t timestamp, bool keyframe) {
            if (keyframe) {
              publisher.SetSequenceHeader(encoder_pointer->sequence_header());
            }
            publisher.PublishVideo(avcc.data(), avcc.size(), timestamp,
                                   keyframe);
          });
    } else {
      LogLine("capture " + std::to_string(config_.index) +
              ": Media Foundation H.264 encoder unavailable, preview only");
    }
  }

  LogLine("capture " + std::to_string(config_.index) + ": " +
          std::to_string(out_width) + "x" + std::to_string(out_height) + "@" +
          std::to_string(fps) + " source " + std::to_string(source_width) + "x" +
          std::to_string(source_height) + " url " + config_.rtmp_url);

  const auto frame_interval =
      std::chrono::microseconds(1000000 / (fps > 0 ? fps : 25));
  const bool preview_enabled = preview_fps_ > 0;
  const auto preview_interval = std::chrono::microseconds(
      1000000 / (preview_fps_ > 0 ? preview_fps_ : 1));

  std::vector<uint8_t> nv12;
  if (encoding) {
    nv12.resize(static_cast<size_t>(out_width) *
                static_cast<size_t>(out_height) * 3 / 2);
  }
  std::vector<uint8_t> jpeg;

  auto next_frame = std::chrono::steady_clock::now();
  auto last_preview = std::chrono::steady_clock::now() - preview_interval;
  int64_t frame_index = 0;
  uint32_t timestamp_ms = 0;

  while (running_) {
    capture.Capture();

    const auto now = std::chrono::steady_clock::now();
    if (preview_enabled && now - last_preview >= preview_interval) {
      last_preview = now;
      // MJPEG 客户端请求的参数变化时，按需重配预览目标并更新 JPEG 质量。
      int requested_width = 0;
      int requested_height = 0;
      int requested_quality = 0;
      if (plugin_->GetPreviewParams(config_.index, &requested_width,
                                   &requested_height, &requested_quality)) {
        int fitted_width = 0;
        int fitted_height = 0;
        FitPreviewSize(out_width, out_height, requested_width, requested_height,
                       &fitted_width, &fitted_height);
        if ((fitted_width != preview_width ||
             fitted_height != preview_height) &&
            capture.ResizePreview(fitted_width, fitted_height)) {
          preview_width = fitted_width;
          preview_height = fitted_height;
        }
        preview_quality = requested_quality;
      }
      capture.CapturePreview();
      if (EncodeJpeg(capture.preview_bits(), preview_width, preview_height,
                     preview_quality, &jpeg)) {
        plugin_->EmitPreview(config_.index, preview_width, preview_height,
                             jpeg);
      }
    }

    if (encoding) {
      BgraToNv12(capture.bits(), out_width, out_height, nv12.data());
      const bool key_frame = frame_index == 0 || frame_index % gop == 0;
      {
        std::lock_guard<std::mutex> lock(plugin_->encode_mutex());
        encoder.Encode(nv12.data(), timestamp_ms, key_frame);
      }
    }

    ++frame_index;
    timestamp_ms += static_cast<uint32_t>(1000 / fps);

    next_frame += frame_interval;
    const auto after = std::chrono::steady_clock::now();
    if (after > next_frame + std::chrono::milliseconds(500)) {
      next_frame = after;
    }
    std::this_thread::sleep_until(next_frame);
  }

  LogLine("capture " + std::to_string(config_.index) + ": stopped");
}

void ScreenCapturePlugin::RegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  auto* registrar_windows = new flutter::PluginRegistrarWindows(registrar);
  auto* messenger_ref = FlutterDesktopPluginRegistrarGetMessenger(registrar);
  auto plugin =
      std::make_unique<ScreenCapturePlugin>(registrar_windows, messenger_ref);
  auto* plugin_pointer = plugin.get();

  auto method_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar_windows->messenger(), "dcm/desktop_capture",
          &flutter::StandardMethodCodec::GetInstance());
  method_channel->SetMethodCallHandler(
      [plugin_pointer](const auto& call, auto result) {
        plugin_pointer->HandleMethodCall(call, std::move(result));
      });

  auto event_channel =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          registrar_windows->messenger(), "dcm/desktop_capture/preview",
          &flutter::StandardMethodCodec::GetInstance());
  event_channel->SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
          [plugin_pointer](
              const flutter::EncodableValue*,
              std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&&
                  events)
              -> std::unique_ptr<
                  flutter::StreamHandlerError<flutter::EncodableValue>> {
            plugin_pointer->AttachPreviewSink(std::move(events));
            return nullptr;
          },
          [plugin_pointer](const flutter::EncodableValue*)
              -> std::unique_ptr<
                  flutter::StreamHandlerError<flutter::EncodableValue>> {
            plugin_pointer->DetachPreviewSink();
            return nullptr;
          }));

  registrar_windows->AddPlugin(std::move(plugin));
}

ScreenCapturePlugin::ScreenCapturePlugin(
    flutter::PluginRegistrarWindows* registrar,
    FlutterDesktopMessengerRef messenger_ref)
    : registrar_(registrar), messenger_ref_(messenger_ref) {
  WSADATA winsock_data = {};
  if (WSAStartup(MAKEWORD(2, 2), &winsock_data) == 0) {
    winsock_ready_ = true;
  }
  Gdiplus::GdiplusStartupInput input;
  if (Gdiplus::GdiplusStartup(&gdiplus_token_, &input, nullptr) ==
      Gdiplus::Ok) {
    gdiplus_ready_ = true;
  } else {
    gdiplus_token_ = 0;
  }
  if (SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_FULL))) {
    media_foundation_ready_ = true;
  }
}

ScreenCapturePlugin::~ScreenCapturePlugin() {
  StopWorkers();
  DetachPreviewSink();
  if (media_foundation_ready_) {
    MFShutdown();
    media_foundation_ready_ = false;
  }
  if (gdiplus_ready_) {
    Gdiplus::GdiplusShutdown(gdiplus_token_);
    gdiplus_ready_ = false;
    gdiplus_token_ = 0;
  }
  if (winsock_ready_) {
    WSACleanup();
    winsock_ready_ = false;
  }
}

void ScreenCapturePlugin::AttachPreviewSink(
    std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink) {
  std::lock_guard<std::mutex> lock(sink_mutex_);
  preview_sink_ = std::move(sink);
}

void ScreenCapturePlugin::DetachPreviewSink() {
  std::lock_guard<std::mutex> lock(sink_mutex_);
  preview_sink_.reset();
}

void ScreenCapturePlugin::EmitPreview(int index, int width, int height,
                                      const std::vector<uint8_t>& jpeg) {
  std::lock_guard<std::mutex> lock(sink_mutex_);
  if (!preview_sink_ || jpeg.empty()) {
    return;
  }
  // CaptureWorker 在独立线程里调用本函数，必须用 MessengerLock 保护
  // EventSink，否则 FlutterEngine 关闭或切换时会发生 use-after-free。
  FlutterDesktopMessengerLock(messenger_ref_);
  if (!FlutterDesktopMessengerIsAvailable(messenger_ref_)) {
    FlutterDesktopMessengerUnlock(messenger_ref_);
    return;
  }
  flutter::EncodableMap event;
  event[flutter::EncodableValue("index")] = flutter::EncodableValue(index);
  event[flutter::EncodableValue("width")] = flutter::EncodableValue(width);
  event[flutter::EncodableValue("height")] = flutter::EncodableValue(height);
  event[flutter::EncodableValue("jpeg")] = flutter::EncodableValue(jpeg);
  preview_sink_->Success(flutter::EncodableValue(event));
  FlutterDesktopMessengerUnlock(messenger_ref_);
}

void ScreenCapturePlugin::SetPreviewParams(int index, int width, int height,
                                           int quality) {
  PreviewParams params;
  params.width = width > 0 ? (width & ~1) : 0;
  params.height = height > 0 ? (height & ~1) : 0;
  params.quality = quality < 10 ? 10 : (quality > 95 ? 95 : quality);
  std::lock_guard<std::mutex> lock(preview_params_mutex_);
  preview_params_[index] = params;
}

bool ScreenCapturePlugin::GetPreviewParams(int index, int* width, int* height,
                                           int* quality) {
  std::lock_guard<std::mutex> lock(preview_params_mutex_);
  const auto item = preview_params_.find(index);
  if (item == preview_params_.end()) {
    return false;
  }
  const PreviewParams& params = item->second;
  if (params.width <= 0 || params.height <= 0) {
    return false;
  }
  *width = params.width;
  *height = params.height;
  *quality = params.quality;
  return true;
}

void ScreenCapturePlugin::StopWorkers() {
  std::vector<std::unique_ptr<CaptureWorker>> workers;
  {
    std::lock_guard<std::mutex> lock(worker_mutex_);
    workers.swap(workers_);
  }
  for (auto& worker : workers) {
    if (worker) {
      worker->Stop();
    }
  }
  workers.clear();
}

void ScreenCapturePlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    MethodResult result) {
  const std::string& method = call.method_name();

  if (method == "start") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("invalid_arguments", "Expected a map of arguments.");
      return;
    }
    std::string error;
    if (!StartCapture(*arguments, &error)) {
      result->Error("start_failed", error);
      return;
    }
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "stop") {
    StopWorkers();
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "setPreviewParams") {
    const auto* arguments =
        std::get_if<flutter::EncodableMap>(call.arguments());
    if (arguments == nullptr) {
      result->Error("invalid_arguments", "Expected a map of arguments.");
      return;
    }
    SetPreviewParams(GetInt(*arguments, "index", 0),
                     GetInt(*arguments, "width", 0),
                     GetInt(*arguments, "height", 0),
                     GetInt(*arguments, "quality", 70));
    result->Success(flutter::EncodableValue(true));
    return;
  }

  if (method == "listDisplays") {
    flutter::EncodableList displays;
    for (const auto& display : EnumerateDisplays()) {
      flutter::EncodableMap item;
      item[flutter::EncodableValue("displayId")] =
          flutter::EncodableValue(display.display_id);
      item[flutter::EncodableValue("name")] =
          flutter::EncodableValue(NarrowString(display.name));
      item[flutter::EncodableValue("left")] =
          flutter::EncodableValue(display.bounds.left);
      item[flutter::EncodableValue("top")] =
          flutter::EncodableValue(display.bounds.top);
      item[flutter::EncodableValue("width")] =
          flutter::EncodableValue(display.bounds.right - display.bounds.left);
      item[flutter::EncodableValue("height")] =
          flutter::EncodableValue(display.bounds.bottom - display.bounds.top);
      displays.push_back(flutter::EncodableValue(item));
    }
    result->Success(flutter::EncodableValue(displays));
    return;
  }

  result->NotImplemented();
}

bool ScreenCapturePlugin::StartCapture(
    const flutter::EncodableMap& arguments, std::string* error) {
  const auto tasks_item = arguments.find(flutter::EncodableValue("tasks"));
  if (tasks_item == arguments.end()) {
    *error = "missing tasks";
    return false;
  }
  const auto* tasks = std::get_if<flutter::EncodableList>(&tasks_item->second);
  if (tasks == nullptr) {
    *error = "tasks must be a list";
    return false;
  }

  const int preview_fps = GetInt(arguments, "previewFps", 15);
  const int preview_width = GetInt(arguments, "previewWidth", 640);
  const int preview_height = GetInt(arguments, "previewHeight", 360);
  const int preview_quality = GetInt(arguments, "previewQuality", 70);

  StopWorkers();
  {
    // 新一次采集以 dcm.dat 的预览参数为基线，客户端请求会重新下发覆盖值。
    std::lock_guard<std::mutex> lock(preview_params_mutex_);
    preview_params_.clear();
  }

  std::vector<std::unique_ptr<CaptureWorker>> workers;
  for (const auto& item : *tasks) {
    const auto* task = std::get_if<flutter::EncodableMap>(&item);
    if (task == nullptr) {
      continue;
    }
    CaptureWorker::Config config;
    config.index = GetInt(*task, "index", static_cast<int>(workers.size()));
    config.display_id = GetInt(*task, "displayId", 0);
    config.all_displays = GetBool(*task, "allDisplays", false);
    config.bitrate = GetInt(*task, "bitrate", 4000);
    config.fps = GetInt(*task, "fps", 25);
    config.gop = GetInt(*task, "gop", 50);
    config.width = GetInt(*task, "width", 0);
    config.height = GetInt(*task, "height", 0);
    config.rtmp_url = GetString(*task, "rtmpUrl", "");
    config.preview_width = preview_width;
    config.preview_height = preview_height;
    config.preview_quality = preview_quality;

    const auto rect_item = task->find(flutter::EncodableValue("rect"));
    if (rect_item != task->end()) {
      const auto* rect = std::get_if<flutter::EncodableList>(&rect_item->second);
      if (rect != nullptr && rect->size() == 4) {
        double values[4] = {0, 0, 0, 0};
        bool valid = true;
        for (size_t index = 0; index < 4; ++index) {
          const auto& element = (*rect)[index];
          if (const auto* number = std::get_if<double>(&element)) {
            values[index] = *number;
          } else if (const auto* integer = std::get_if<int32_t>(&element)) {
            values[index] = *integer;
          } else {
            valid = false;
            break;
          }
        }
        if (valid && values[2] > 0 && values[3] > 0) {
          config.has_rect = true;
          config.rect.left = static_cast<LONG>(values[0]);
          config.rect.top = static_cast<LONG>(values[1]);
          config.rect.right = static_cast<LONG>(values[0] + values[2]);
          config.rect.bottom = static_cast<LONG>(values[1] + values[3]);
        }
      }
    }

    workers.push_back(std::make_unique<CaptureWorker>(this, config, preview_fps));
  }

  {
    std::lock_guard<std::mutex> lock(worker_mutex_);
    workers_ = std::move(workers);
  }
  for (auto& worker : workers_) {
    worker->Start();
  }
  LogLine("started " + std::to_string(workers_.size()) + " capture task(s)");
  return true;
}
