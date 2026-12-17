#ifndef RUNNER_RTMP_PUBLISHER_H_
#define RUNNER_RTMP_PUBLISHER_H_

#include <winsock2.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

// 最小可用的 RTMP 推流实现：完成握手、connect / createStream / publish，
// 然后把 H.264 数据封装成 FLV 视频 tag（AVCC 形式）推送出去。
class RtmpPublisher {
 public:
  RtmpPublisher();
  ~RtmpPublisher();

  RtmpPublisher(const RtmpPublisher&) = delete;
  RtmpPublisher& operator=(const RtmpPublisher&) = delete;

  // url 形如 rtmp://ip:port/app/stream。
  void Configure(const std::string& url, int width, int height, int fps);

  bool configured() const { return configured_; }
  const std::string& last_error() const { return last_error_; }
  void SetProgressCallback(std::function<void(const std::string&)> callback) {
    progress_callback_ = std::move(callback);
  }

  // 编码器给出的 AVCDecoderConfigurationRecord，用于 FLV 的 AVC sequence header。
  void SetSequenceHeader(const std::vector<uint8_t>& header);

  // 推送一帧 AVCC 形式的 H.264 数据；断线时内部按 3 秒退避重连。
  bool PublishVideo(const uint8_t* data, size_t size, uint32_t timestamp_ms,
                    bool keyframe);

  void Close();

 private:
  struct ChunkStream {
    uint32_t timestamp = 0;
    uint32_t timestamp_delta = 0;
    uint32_t length = 0;
    uint8_t type = 0;
    uint32_t stream_id = 0;
    size_t remaining = 0;
    bool has_extended_timestamp = false;
    std::vector<uint8_t> data;
  };

  bool EnsureConnected();
  bool Connect();
  bool Handshake();
  bool SendMessage(uint8_t message_type, uint32_t message_stream_id,
                   uint32_t timestamp, const uint8_t* payload, size_t size,
                   uint32_t chunk_stream_id);
  bool SendVideoTag(const uint8_t* data, size_t size, uint32_t timestamp,
                    bool keyframe, bool sequence_header);
  bool SendMetadata();
  bool ReadMessage(std::vector<uint8_t>* payload, uint8_t* message_type,
                   uint32_t* message_stream_id);
  void HandleControlMessage(uint8_t message_type,
                            const std::vector<uint8_t>& payload);
  bool ReadExact(void* buffer, size_t size);
  bool SendAll(const void* buffer, size_t size);
  void ReportProgress(const std::string& message);
  // 读取消息直到某个 AMF0 字符串等于 expected；命中返回 true。
  bool WaitFor(const std::string& expected, std::vector<double>* numbers);
  void StartReader();
  void StopReader();
  void ReaderLoop();
  void SendAcknowledgement();

  std::string url_;
  std::string host_;
  std::string app_;
  std::string stream_name_;
  std::string tc_url_;
  std::string last_error_;
  std::function<void(const std::string&)> progress_callback_;
  uint16_t port_ = 1935;
  bool configured_ = false;

  int width_ = 0;
  int height_ = 0;
  int fps_ = 25;

  SOCKET socket_ = INVALID_SOCKET;
  std::mutex send_mutex_;
  std::mutex connect_mutex_;

  std::map<uint32_t, ChunkStream> chunk_streams_;
  uint32_t chunk_size_ = 128;
  uint32_t incoming_chunk_size_ = 128;
  uint32_t stream_id_ = 1;
  uint32_t ack_window_ = 0;
  uint64_t bytes_received_ = 0;
  uint64_t last_ack_sent_ = 0;

  std::vector<uint8_t> sequence_header_;
  bool needs_metadata_ = true;
  bool connected_ = false;

  std::thread reader_;
  std::atomic<bool> reader_running_{false};
  std::chrono::steady_clock::time_point last_connect_attempt_{};
};

#endif  // RUNNER_RTMP_PUBLISHER_H_
