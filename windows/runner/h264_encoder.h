#ifndef RUNNER_H264_ENCODER_H_
#define RUNNER_H264_ENCODER_H_

#include <windows.h>

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#include <codecapi.h>
#include <mfapi.h>
#include <mftransform.h>
#include <wmcodecdsp.h>
#include <wrl/client.h>

// 基于 Media Foundation H.264 编码器 MFT 的编码封装。
// 输入为 NV12，输出为 AVCC（4 字节长度前缀）形式的 H.264 数据。
class H264Encoder {
 public:
  using FrameCallback =
      std::function<void(const std::vector<uint8_t>& avcc,
                         uint32_t timestamp_ms, bool keyframe)>;

  H264Encoder() = default;
  ~H264Encoder();

  H264Encoder(const H264Encoder&) = delete;
  H264Encoder& operator=(const H264Encoder&) = delete;

  bool Initialize(int width, int height, int fps, int bitrate_kbps, int gop);
  bool Encode(const uint8_t* nv12, uint32_t timestamp_ms, bool key_frame);

  void set_frame_callback(FrameCallback callback) {
    frame_callback_ = std::move(callback);
  }

  bool valid() const { return transform_ != nullptr; }
  bool has_sequence_header() const { return !sequence_header_.empty(); }
  const std::vector<uint8_t>& sequence_header() const {
    return sequence_header_;
  }
  int width() const { return width_; }
  int height() const { return height_; }
  const std::string& last_error() const { return last_error_; }
  void Close();

 private:
  bool SubmitFrame(const uint8_t* nv12, uint32_t timestamp_ms);
  bool DrainOutput();
  bool Reconfigure();
  bool CaptureSequenceHeader();

  Microsoft::WRL::ComPtr<IMFTransform> transform_;
  Microsoft::WRL::ComPtr<ICodecAPI> codec_api_;
  std::vector<uint8_t> sequence_header_;
  std::string last_error_;
  FrameCallback frame_callback_;
  int width_ = 0;
  int height_ = 0;
  int fps_ = 25;
};

#endif  // RUNNER_H264_ENCODER_H_
