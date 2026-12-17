#ifndef RUNNER_SCREEN_CAPTURE_PLUGIN_H_
#define RUNNER_SCREEN_CAPTURE_PLUGIN_H_

#include <flutter_plugin_registrar.h>
#include <flutter_messenger.h>
#include <windows.h>

#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

class ScreenCapturePlugin;

// 一路桌面采集任务：抓屏、H.264 编码、RTMP 推送与 MJPEG 预览。
class CaptureWorker {
 public:
  struct Config {
    int index = 0;
    int display_id = 0;
    bool all_displays = false;
    bool has_rect = false;
    RECT rect = {};
    std::string rtmp_url;
    int bitrate = 4000;
    int fps = 25;
    int gop = 50;
    int width = 0;
    int height = 0;
    // MJPEG 预览的初始编码参数，运行中可被 setPreviewParams 覆盖。
    int preview_width = 640;
    int preview_height = 360;
    int preview_quality = 70;
  };

  CaptureWorker(ScreenCapturePlugin* plugin, const Config& config,
                int preview_fps);
  ~CaptureWorker();

  CaptureWorker(const CaptureWorker&) = delete;
  CaptureWorker& operator=(const CaptureWorker&) = delete;

  bool Start(std::string* error);
  void Stop();

 private:
  void Run();
  void SignalStartup(bool success, const std::string& error = {});
  void UpdateStartupProgress(const std::string& message);
  bool ResolveSourceRect(RECT* source) const;

  ScreenCapturePlugin* plugin_ = nullptr;
  Config config_;
  int preview_fps_ = 10;
  std::thread thread_;
  std::atomic<bool> running_{false};
  std::mutex startup_mutex_;
  std::condition_variable startup_condition_;
  bool startup_complete_ = false;
  bool startup_success_ = false;
  std::string startup_error_;
};

class ScreenCapturePlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar);

  explicit ScreenCapturePlugin(flutter::PluginRegistrarWindows* registrar,
                               FlutterDesktopMessengerRef messenger_ref);
  ~ScreenCapturePlugin() override;

  // 编码器与推流需要串行执行，避免多个采集线程竞争 MP4/MFT 状态。
  std::mutex& encode_mutex() { return encode_mutex_; }

  /// 运行期覆盖某一路采集的 MJPEG 预览编码参数（宽高需大于 0）。
  void SetPreviewParams(int index, int width, int height, int quality);
  /// 读取某一路采集的预览参数；未设置时返回 false。
  bool GetPreviewParams(int index, int* width, int* height, int* quality);

  void EmitPreview(int index, int width, int height,
                   const std::vector<uint8_t>& jpeg);

  void AttachPreviewSink(
      std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink);
  void DetachPreviewSink();

 private:
  struct PreviewEvent {
    int index;
    int width;
    int height;
    std::vector<uint8_t> jpeg;
  };

  using MethodResult =
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>;

  void DispatchPreviewEvents();
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      MethodResult result);
  bool StartCapture(const flutter::EncodableMap& arguments,
                    std::string* error);
  void StopWorkers();

  flutter::PluginRegistrarWindows* registrar_ = nullptr;
  FlutterDesktopMessengerRef messenger_ref_ = nullptr;
  HWND preview_view_ = nullptr;
  int preview_window_proc_delegate_id_ = 0;
  std::mutex sink_mutex_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> preview_sink_;
  std::mutex preview_queue_mutex_;
  std::deque<PreviewEvent> preview_queue_;
  std::atomic<bool> preview_post_failure_logged_{false};
  std::mutex encode_mutex_;
  std::mutex preview_params_mutex_;
  struct PreviewParams {
    int width = 0;
    int height = 0;
    int quality = 70;
  };
  std::map<int, PreviewParams> preview_params_;
  std::mutex worker_mutex_;
  std::vector<std::unique_ptr<CaptureWorker>> workers_;
  ULONG_PTR gdiplus_token_ = 0;
  bool gdiplus_ready_ = false;
  bool media_foundation_ready_ = false;
  bool winsock_ready_ = false;
};

#endif  // RUNNER_SCREEN_CAPTURE_PLUGIN_H_
