#include <winsock2.h>
#include <ws2tcpip.h>

#include "rtmp_publisher.h"

#include <windows.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {

constexpr uint32_t kChunkSize = 4096;
constexpr uint32_t kCommandChunkStream = 3;
constexpr uint32_t kStreamChunkStream = 4;
constexpr uint32_t kVideoChunkStream = 6;
constexpr uint32_t kDataChunkStream = 7;

void WriteUint24Be(std::vector<uint8_t>& out, uint32_t value) {
  out.push_back(static_cast<uint8_t>((value >> 16) & 0xFF));
  out.push_back(static_cast<uint8_t>((value >> 8) & 0xFF));
  out.push_back(static_cast<uint8_t>(value & 0xFF));
}

void WriteUint32Be(std::vector<uint8_t>& out, uint32_t value) {
  out.push_back(static_cast<uint8_t>((value >> 24) & 0xFF));
  out.push_back(static_cast<uint8_t>((value >> 16) & 0xFF));
  out.push_back(static_cast<uint8_t>((value >> 8) & 0xFF));
  out.push_back(static_cast<uint8_t>(value & 0xFF));
}

void AmfNumber(std::vector<uint8_t>& out, double value) {
  out.push_back(0x00);
  uint64_t bits = 0;
  std::memcpy(&bits, &value, sizeof(bits));
  for (int index = 7; index >= 0; --index) {
    out.push_back(static_cast<uint8_t>((bits >> (index * 8)) & 0xFF));
  }
}

void AmfString(std::vector<uint8_t>& out, const std::string& value) {
  out.push_back(0x02);
  out.push_back(static_cast<uint8_t>((value.size() >> 8) & 0xFF));
  out.push_back(static_cast<uint8_t>(value.size() & 0xFF));
  out.insert(out.end(), value.begin(), value.end());
}

// AMF0 对象的属性名是不带类型标记的 UTF-8 字符串（仅长度 + 数据）。
void AmfUString(std::vector<uint8_t>& out, const std::string& value) {
  out.push_back(static_cast<uint8_t>((value.size() >> 8) & 0xFF));
  out.push_back(static_cast<uint8_t>(value.size() & 0xFF));
  out.insert(out.end(), value.begin(), value.end());
}

void AmfNull(std::vector<uint8_t>& out) { out.push_back(0x05); }

void AmfObjectStart(std::vector<uint8_t>& out) { out.push_back(0x03); }

void AmfObjectEnd(std::vector<uint8_t>& out) {
  out.push_back(0x00);
  out.push_back(0x00);
  out.push_back(0x09);
}

bool SkipAmfValue(const uint8_t* data, size_t size, size_t* offset,
                  std::vector<std::string>* strings,
                  std::vector<double>* numbers, int depth);

bool SkipAmfProperties(const uint8_t* data, size_t size, size_t* offset,
                       std::vector<std::string>* strings,
                       std::vector<double>* numbers, int depth) {
  for (;;) {
    if (*offset + 2 > size) {
      return false;
    }
    const size_t name_length = (static_cast<size_t>(data[*offset]) << 8) |
                               static_cast<size_t>(data[*offset + 1]);
    *offset += 2;
    if (name_length == 0) {
      if (*offset + 1 > size) {
        return false;
      }
      *offset += 1;  // 丢弃 object end marker
      return true;
    }
    if (*offset + name_length > size) {
      return false;
    }
    *offset += name_length;
    if (!SkipAmfValue(data, size, offset, strings, numbers, depth + 1)) {
      return false;
    }
  }
}

bool SkipAmfValue(const uint8_t* data, size_t size, size_t* offset,
                  std::vector<std::string>* strings,
                  std::vector<double>* numbers, int depth) {
  if (depth > 8 || *offset >= size) {
    return false;
  }
  const uint8_t marker = data[(*offset)++];
  switch (marker) {
    case 0x00: {
      if (*offset + 8 > size) {
        return false;
      }
      uint64_t bits = 0;
      for (int index = 0; index < 8; ++index) {
        bits = (bits << 8) | data[*offset + index];
      }
      double value = 0;
      std::memcpy(&value, &bits, sizeof(value));
      if (numbers != nullptr) {
        numbers->push_back(value);
      }
      *offset += 8;
      return true;
    }
    case 0x01: {
      if (*offset + 1 > size) {
        return false;
      }
      *offset += 1;
      return true;
    }
    case 0x02: {
      if (*offset + 2 > size) {
        return false;
      }
      const size_t length = (static_cast<size_t>(data[*offset]) << 8) |
                            static_cast<size_t>(data[*offset + 1]);
      *offset += 2;
      if (*offset + length > size) {
        return false;
      }
      if (strings != nullptr) {
        strings->push_back(std::string(
            reinterpret_cast<const char*>(data + *offset), length));
      }
      *offset += length;
      return true;
    }
    case 0x03: {
      return SkipAmfProperties(data, size, offset, strings, numbers, depth);
    }
    case 0x05:
    case 0x06:
      return true;
    case 0x08: {
      if (*offset + 4 > size) {
        return false;
      }
      *offset += 4;
      return SkipAmfProperties(data, size, offset, strings, numbers, depth);
    }
    case 0x0A: {
      if (*offset + 4 > size) {
        return false;
      }
      uint32_t count = 0;
      for (int index = 0; index < 4; ++index) {
        count = (count << 8) | data[*offset + index];
      }
      *offset += 4;
      for (uint32_t index = 0; index < count; ++index) {
        if (!SkipAmfValue(data, size, offset, strings, numbers, depth + 1)) {
          return false;
        }
      }
      return true;
    }
    case 0x0B: {
      if (*offset + 10 > size) {
        return false;
      }
      *offset += 10;
      return true;
    }
    case 0x0C:
    case 0x0F: {
      if (*offset + 4 > size) {
        return false;
      }
      uint32_t length = 0;
      for (int index = 0; index < 4; ++index) {
        length = (length << 8) | data[*offset + index];
      }
      *offset += 4;
      if (*offset + length > size) {
        return false;
      }
      if (strings != nullptr) {
        strings->push_back(std::string(
            reinterpret_cast<const char*>(data + *offset), length));
      }
      *offset += length;
      return true;
    }
    default:
      return false;
  }
}

void CollectAmf(const std::vector<uint8_t>& payload,
                std::vector<std::string>* strings,
                std::vector<double>* numbers) {
  size_t offset = 0;
  while (offset < payload.size()) {
    if (!SkipAmfValue(payload.data(), payload.size(), &offset, strings, numbers,
                      0)) {
      break;
    }
  }
}

bool ContainsString(const std::vector<std::string>& strings,
                    const std::string& value) {
  return std::find(strings.begin(), strings.end(), value) != strings.end();
}

}  // namespace

RtmpPublisher::RtmpPublisher() = default;

RtmpPublisher::~RtmpPublisher() { Close(); }

void RtmpPublisher::Configure(const std::string& url, int width, int height,
                              int fps) {
  url_ = url;
  width_ = width;
  height_ = height;
  fps_ = fps > 0 ? fps : 25;
  configured_ = false;
  host_.clear();
  app_.clear();
  stream_name_.clear();
  tc_url_.clear();
  port_ = 1935;

  const std::string scheme = "rtmp://";
  if (url_.compare(0, scheme.size(), scheme) != 0) {
    return;
  }
  const std::string rest = url_.substr(scheme.size());
  const size_t slash = rest.find('/');
  if (slash == std::string::npos) {
    return;
  }
  const std::string authority = rest.substr(0, slash);
  const std::string path = rest.substr(slash + 1);

  const size_t colon = authority.find(':');
  if (colon != std::string::npos) {
    host_ = authority.substr(0, colon);
    const long parsed = std::strtol(authority.c_str() + colon + 1, nullptr, 10);
    if (parsed > 0 && parsed < 65536) {
      port_ = static_cast<uint16_t>(parsed);
    }
  } else {
    host_ = authority;
  }

  const size_t last_slash = path.find_last_of('/');
  if (last_slash == std::string::npos) {
    stream_name_ = path;
  } else {
    app_ = path.substr(0, last_slash);
    stream_name_ = path.substr(last_slash + 1);
  }
  if (host_.empty() || stream_name_.empty()) {
    return;
  }
  tc_url_ = "rtmp://" + authority + "/" + app_;
  configured_ = true;
}

void RtmpPublisher::SetSequenceHeader(const std::vector<uint8_t>& header) {
  sequence_header_ = header;
}

bool RtmpPublisher::PublishVideo(const uint8_t* data, size_t size,
                                 uint32_t timestamp_ms, bool keyframe) {
  ReportProgress("RTMP publish worker is processing a video frame");
  if (!configured_) {
    last_error_ = "RTMP URL is not configured";
    return false;
  }
  if (data == nullptr || size == 0) {
    last_error_ = "H.264 video frame is empty";
    return false;
  }
  if (sequence_header_.size() < 7 || sequence_header_[0] != 1) {
    last_error_ = "valid AVCDecoderConfigurationRecord is not available";
    return false;
  }
  if (!EnsureConnected()) {
    return false;
  }
  if (needs_metadata_) {
    if (!sequence_header_.empty()) {
      ReportProgress("RTMP sending AVC sequence header");
      if (!SendVideoTag(sequence_header_.data(), sequence_header_.size(), 0,
                        true, true)) {
        last_error_ = "failed to send AVC sequence header";
        Close();
        return false;
      }
      ReportProgress("RTMP sending metadata");
      if (!SendMetadata()) {
        last_error_ = "failed to send RTMP metadata";
        Close();
        return false;
      }
      needs_metadata_ = false;
    }
  }
  ReportProgress("RTMP sending H.264 video frame");
  if (!SendVideoTag(data, size, timestamp_ms, keyframe, false)) {
    last_error_ = "failed to send H.264 video frame";
    Close();
    return false;
  }
  last_error_.clear();
  return true;
}

void RtmpPublisher::Close() {
  StopReader();
  if (socket_ != INVALID_SOCKET) {
    closesocket(socket_);
    socket_ = INVALID_SOCKET;
  }
  chunk_streams_.clear();
  chunk_size_ = 128;
  incoming_chunk_size_ = 128;
  connected_ = false;
  needs_metadata_ = true;
}

bool RtmpPublisher::EnsureConnected() {
  if (connected_) {
    return true;
  }
  if (!configured_) {
    return false;
  }
  const auto now = std::chrono::steady_clock::now();
  if (last_connect_attempt_.time_since_epoch().count() != 0 &&
      now - last_connect_attempt_ < std::chrono::seconds(3)) {
    ReportProgress("RTMP reconnect backoff");
    return false;
  }
  last_connect_attempt_ = now;
  return Connect();
}

bool RtmpPublisher::Connect() {
  last_error_.clear();
  Close();

  ReportProgress("RTMP resolving " + host_ + ":" + std::to_string(port_));
  addrinfoW hints{};
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  hints.ai_protocol = IPPROTO_TCP;
  const std::wstring wide_host(host_.begin(), host_.end());
  const std::wstring wide_port = std::to_wstring(port_);
  addrinfoW* result = nullptr;
  const int resolve_result =
      GetAddrInfoW(wide_host.c_str(), wide_port.c_str(), &hints, &result);
  if (resolve_result != 0 || result == nullptr) {
    last_error_ = "RTMP host resolution failed (" +
                  std::to_string(resolve_result) + ")";
    return false;
  }

  ReportProgress("RTMP opening TCP connection to " + host_ + ":" +
                 std::to_string(port_));
  SOCKET sock = INVALID_SOCKET;
  for (addrinfoW* entry = result; entry != nullptr; entry = entry->ai_next) {
    sock = socket(entry->ai_family, entry->ai_socktype, entry->ai_protocol);
    if (sock == INVALID_SOCKET) {
      continue;
    }
    u_long non_blocking = 1;
    if (ioctlsocket(sock, FIONBIO, &non_blocking) == SOCKET_ERROR) {
      closesocket(sock);
      sock = INVALID_SOCKET;
      continue;
    }
    const int connect_result =
        ::connect(sock, entry->ai_addr, static_cast<int>(entry->ai_addrlen));
    if (connect_result == SOCKET_ERROR) {
      const int connect_error = WSAGetLastError();
      if (connect_error != WSAEWOULDBLOCK &&
          connect_error != WSAEINPROGRESS) {
        closesocket(sock);
        sock = INVALID_SOCKET;
        continue;
      }
    }
    fd_set write_set;
    fd_set error_set;
    FD_ZERO(&write_set);
    FD_ZERO(&error_set);
    FD_SET(sock, &write_set);
    FD_SET(sock, &error_set);
    timeval timeout{};
    timeout.tv_sec = 3;
    const int selected =
        select(0, nullptr, &write_set, &error_set, &timeout);
    int socket_error = 0;
    int socket_error_length = sizeof(socket_error);
    if (selected > 0 && FD_ISSET(sock, &write_set) &&
        getsockopt(sock, SOL_SOCKET, SO_ERROR,
                   reinterpret_cast<char*>(&socket_error),
                   &socket_error_length) == 0 &&
        socket_error == 0) {
      break;
    }
    closesocket(sock);
    sock = INVALID_SOCKET;
  }
  FreeAddrInfoW(result);
  if (sock == INVALID_SOCKET) {
    last_error_ = "TCP connection to RTMP server failed";
    return false;
  }

  u_long blocking = 0;
  ioctlsocket(sock, FIONBIO, &blocking);
  int no_delay = 1;
  setsockopt(sock, IPPROTO_TCP, TCP_NODELAY,
             reinterpret_cast<const char*>(&no_delay), sizeof(no_delay));
  DWORD receive_timeout = 5000;
  setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO,
             reinterpret_cast<const char*>(&receive_timeout),
             sizeof(receive_timeout));
  DWORD send_timeout = 5000;
  setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO,
             reinterpret_cast<const char*>(&send_timeout), sizeof(send_timeout));

  socket_ = sock;
  ReportProgress("RTMP performing protocol handshake");
  if (!Handshake()) {
    last_error_ = "RTMP handshake failed";
    Close();
    return false;
  }

  // Set Chunk Size
  std::vector<uint8_t> chunk_size_payload;
  WriteUint32Be(chunk_size_payload, kChunkSize);
  chunk_size_ = kChunkSize;
  if (!SendMessage(1, 0, 0, chunk_size_payload.data(),
                   chunk_size_payload.size(), 2)) {
    last_error_ = "failed to set RTMP chunk size";
    Close();
    return false;
  }

  // connect
  ReportProgress("RTMP sending connect command");
  std::vector<uint8_t> connect_payload;
  AmfString(connect_payload, "connect");
  AmfNumber(connect_payload, 1);
  AmfObjectStart(connect_payload);
  AmfUString(connect_payload, "app");
  AmfString(connect_payload, app_);
  AmfUString(connect_payload, "type");
  AmfString(connect_payload, "nonprivate");
  AmfUString(connect_payload, "tcUrl");
  AmfString(connect_payload, tc_url_);
  AmfUString(connect_payload, "flashVer");
  AmfString(connect_payload, "FMLE/3.0 (compatible; dcmplayer)");
  AmfObjectEnd(connect_payload);
  if (!SendMessage(20, 0, 0, connect_payload.data(), connect_payload.size(),
                   kCommandChunkStream)) {
    last_error_ = "failed to send RTMP connect command";
    Close();
    return false;
  }
  std::vector<double> numbers;
  ReportProgress("RTMP waiting for connect response");
  if (!WaitFor("_result", &numbers)) {
    if (last_error_.empty()) {
      last_error_ = "RTMP connect command was not accepted";
    }
    Close();
    return false;
  }

  // createStream
  ReportProgress("RTMP sending createStream command");
  std::vector<uint8_t> create_stream_payload;
  AmfString(create_stream_payload, "createStream");
  AmfNumber(create_stream_payload, 2);
  AmfNull(create_stream_payload);
  if (!SendMessage(20, 0, 0, create_stream_payload.data(),
                   create_stream_payload.size(), kCommandChunkStream)) {
    last_error_ = "failed to send RTMP createStream command";
    Close();
    return false;
  }
  numbers.clear();
  ReportProgress("RTMP waiting for createStream response");
  if (!WaitFor("_result", &numbers)) {
    if (last_error_.empty()) {
      last_error_ = "RTMP createStream command was not accepted";
    }
    Close();
    return false;
  }
  stream_id_ = numbers.size() >= 2
                   ? static_cast<uint32_t>(numbers.back())
                   : 1;
  if (stream_id_ == 0) {
    stream_id_ = 1;
  }

  // publish
  ReportProgress("RTMP sending publish command");
  std::vector<uint8_t> publish_payload;
  AmfString(publish_payload, "publish");
  AmfNumber(publish_payload, 3);
  AmfNull(publish_payload);
  AmfString(publish_payload, stream_name_);
  AmfString(publish_payload, "live");
  if (!SendMessage(20, stream_id_, 0, publish_payload.data(),
                   publish_payload.size(), kStreamChunkStream)) {
    last_error_ = "failed to send RTMP publish command";
    Close();
    return false;
  }
  std::vector<double> publish_numbers;
  ReportProgress("RTMP waiting for NetStream.Publish.Start");
  if (!WaitFor("NetStream.Publish.Start", &publish_numbers)) {
    if (last_error_.empty()) {
      last_error_ = "RTMP server did not confirm NetStream.Publish.Start";
    }
    Close();
    return false;
  }

  DWORD no_receive_timeout = 0;
  setsockopt(socket_, SOL_SOCKET, SO_RCVTIMEO,
             reinterpret_cast<const char*>(&no_receive_timeout),
             sizeof(no_receive_timeout));
  connected_ = true;
  needs_metadata_ = true;
  StartReader();
  ReportProgress("RTMP publish accepted; sending AVC configuration and video");
  return true;
}

void RtmpPublisher::ReportProgress(const std::string& message) {
  if (progress_callback_) {
    progress_callback_(message);
  }
}

bool RtmpPublisher::Handshake() {
  uint8_t request[1537] = {};
  request[0] = 0x03;
  for (size_t index = 9; index < sizeof(request); ++index) {
    request[index] = static_cast<uint8_t>(rand() & 0xFF);
  }
  if (!SendAll(request, sizeof(request))) {
    return false;
  }
  uint8_t response[3073] = {};
  if (!ReadExact(response, sizeof(response))) {
    return false;
  }
  if (response[0] != 0x03) {
    return false;
  }
  return SendAll(response + 1, 1536);
}

bool RtmpPublisher::SendAll(const void* buffer, size_t size) {
  const char* cursor = static_cast<const char*>(buffer);
  size_t offset = 0;
  while (offset < size) {
    const int sent = send(socket_, cursor + offset,
                          static_cast<int>(size - offset), 0);
    if (sent <= 0) {
      return false;
    }
    offset += static_cast<size_t>(sent);
  }
  return true;
}

bool RtmpPublisher::ReadExact(void* buffer, size_t size) {
  char* cursor = static_cast<char*>(buffer);
  size_t offset = 0;
  while (offset < size) {
    const int received =
        recv(socket_, cursor + offset, static_cast<int>(size - offset), 0);
    if (received <= 0) {
      return false;
    }
    offset += static_cast<size_t>(received);
    bytes_received_ += static_cast<uint64_t>(received);
  }
  return true;
}

bool RtmpPublisher::SendMessage(uint8_t message_type,
                                uint32_t message_stream_id, uint32_t timestamp,
                                const uint8_t* payload, size_t size,
                                uint32_t chunk_stream_id) {
  std::lock_guard<std::mutex> lock(send_mutex_);
  if (socket_ == INVALID_SOCKET) {
    return false;
  }
  std::vector<uint8_t> packet;
  packet.reserve(size + 32);
  packet.push_back(static_cast<uint8_t>(chunk_stream_id & 0x3F));
  const bool extended_timestamp = timestamp >= 0xFFFFFF;
  if (extended_timestamp) {
    WriteUint24Be(packet, 0xFFFFFF);
  } else {
    WriteUint24Be(packet, timestamp);
  }
  WriteUint24Be(packet, static_cast<uint32_t>(size));
  packet.push_back(message_type);
  packet.push_back(static_cast<uint8_t>(message_stream_id & 0xFF));
  packet.push_back(static_cast<uint8_t>((message_stream_id >> 8) & 0xFF));
  packet.push_back(static_cast<uint8_t>((message_stream_id >> 16) & 0xFF));
  packet.push_back(static_cast<uint8_t>((message_stream_id >> 24) & 0xFF));
  if (extended_timestamp) {
    WriteUint32Be(packet, timestamp);
  }

  size_t offset = 0;
  bool first = true;
  do {
    const size_t remaining = size - offset;
    const size_t chunk = std::min<size_t>(remaining, chunk_size_);
    if (!first) {
      packet.push_back(static_cast<uint8_t>(0xC0 | (chunk_stream_id & 0x3F)));
      if (extended_timestamp) {
        WriteUint32Be(packet, timestamp);
      }
    }
    packet.insert(packet.end(), payload + offset, payload + offset + chunk);
    offset += chunk;
    first = false;
  } while (offset < size);
  return SendAll(packet.data(), packet.size());
}

bool RtmpPublisher::SendVideoTag(const uint8_t* data, size_t size,
                                 uint32_t timestamp, bool keyframe,
                                 bool sequence_header) {
  std::vector<uint8_t> payload;
  payload.reserve(size + 5);
  payload.push_back(static_cast<uint8_t>(keyframe ? 0x17 : 0x27));
  payload.push_back(sequence_header ? 0 : 1);
  payload.push_back(0);
  payload.push_back(0);
  payload.push_back(0);
  payload.insert(payload.end(), data, data + size);
  return SendMessage(9, stream_id_, timestamp, payload.data(), payload.size(),
                     kVideoChunkStream);
}

bool RtmpPublisher::SendMetadata() {
  std::vector<uint8_t> payload;
  AmfString(payload, "@setDataFrame");
  AmfString(payload, "onMetaData");
  AmfObjectStart(payload);
  AmfUString(payload, "width");
  AmfNumber(payload, static_cast<double>(width_));
  AmfUString(payload, "height");
  AmfNumber(payload, static_cast<double>(height_));
  AmfUString(payload, "framerate");
  AmfNumber(payload, static_cast<double>(fps_));
  AmfUString(payload, "videocodecid");
  AmfNumber(payload, 7);
  AmfUString(payload, "encoder");
  AmfString(payload, "dcmplayer");
  AmfObjectEnd(payload);
  return SendMessage(18, stream_id_, 0, payload.data(), payload.size(),
                     kDataChunkStream);
}

bool RtmpPublisher::ReadMessage(std::vector<uint8_t>* payload,
                                uint8_t* message_type,
                                uint32_t* message_stream_id) {
  for (;;) {
    uint8_t basic = 0;
    if (!ReadExact(&basic, 1)) {
      return false;
    }
    const uint32_t format = (basic >> 6) & 0x03;
    uint32_t chunk_stream_id = basic & 0x3F;
    if (chunk_stream_id == 0) {
      uint8_t extended = 0;
      if (!ReadExact(&extended, 1)) {
        return false;
      }
      chunk_stream_id = 64u + extended;
    } else if (chunk_stream_id == 1) {
      uint8_t extended[2] = {};
      if (!ReadExact(extended, 2)) {
        return false;
      }
      chunk_stream_id = 64u + extended[0] +
                        (static_cast<uint32_t>(extended[1]) << 8);
    }

    ChunkStream& state = chunk_streams_[chunk_stream_id];
    if (format == 0) {
      uint8_t header[11] = {};
      if (!ReadExact(header, sizeof(header))) {
        return false;
      }
      state.timestamp = (static_cast<uint32_t>(header[0]) << 16) |
                        (static_cast<uint32_t>(header[1]) << 8) | header[2];
      state.length = (static_cast<uint32_t>(header[3]) << 16) |
                     (static_cast<uint32_t>(header[4]) << 8) | header[5];
      state.type = header[6];
      state.stream_id = static_cast<uint32_t>(header[7]) |
                        (static_cast<uint32_t>(header[8]) << 8) |
                        (static_cast<uint32_t>(header[9]) << 16) |
                        (static_cast<uint32_t>(header[10]) << 24);
      state.timestamp_delta = 0;
      state.has_extended_timestamp = state.timestamp == 0xFFFFFF;
      if (state.has_extended_timestamp) {
        uint8_t extended[4] = {};
        if (!ReadExact(extended, sizeof(extended))) {
          return false;
        }
        state.timestamp = (static_cast<uint32_t>(extended[0]) << 24) |
                          (static_cast<uint32_t>(extended[1]) << 16) |
                          (static_cast<uint32_t>(extended[2]) << 8) |
                          extended[3];
      }
      state.remaining = state.length;
      state.data.clear();
    } else if (format == 1) {
      uint8_t header[7] = {};
      if (!ReadExact(header, sizeof(header))) {
        return false;
      }
      state.timestamp_delta = (static_cast<uint32_t>(header[0]) << 16) |
                              (static_cast<uint32_t>(header[1]) << 8) |
                              header[2];
      state.length = (static_cast<uint32_t>(header[3]) << 16) |
                     (static_cast<uint32_t>(header[4]) << 8) | header[5];
      state.type = header[6];
      state.has_extended_timestamp = state.timestamp_delta == 0xFFFFFF;
      if (state.has_extended_timestamp) {
        uint8_t extended[4] = {};
        if (!ReadExact(extended, sizeof(extended))) {
          return false;
        }
        state.timestamp_delta = (static_cast<uint32_t>(extended[0]) << 24) |
                                (static_cast<uint32_t>(extended[1]) << 16) |
                                (static_cast<uint32_t>(extended[2]) << 8) |
                                extended[3];
      }
      state.timestamp += state.timestamp_delta;
      state.remaining = state.length;
      state.data.clear();
    } else if (format == 2) {
      uint8_t header[3] = {};
      if (!ReadExact(header, sizeof(header))) {
        return false;
      }
      state.timestamp_delta = (static_cast<uint32_t>(header[0]) << 16) |
                              (static_cast<uint32_t>(header[1]) << 8) |
                              header[2];
      state.has_extended_timestamp = state.timestamp_delta == 0xFFFFFF;
      if (state.has_extended_timestamp) {
        uint8_t extended[4] = {};
        if (!ReadExact(extended, sizeof(extended))) {
          return false;
        }
        state.timestamp_delta = (static_cast<uint32_t>(extended[0]) << 24) |
                                (static_cast<uint32_t>(extended[1]) << 16) |
                                (static_cast<uint32_t>(extended[2]) << 8) |
                                extended[3];
      }
      state.timestamp += state.timestamp_delta;
      state.remaining = state.length;
      state.data.clear();
    } else {
      if (state.remaining == 0) {
        state.timestamp += state.timestamp_delta;
        state.remaining = state.length;
        state.data.clear();
      }
      if (state.has_extended_timestamp) {
        uint8_t extended[4] = {};
        if (!ReadExact(extended, sizeof(extended))) {
          return false;
        }
      }
    }

    if (state.remaining == 0) {
      *payload = state.data;
      *message_type = state.type;
      *message_stream_id = state.stream_id;
      state.data.clear();
      return true;
    }

    const size_t chunk = std::min<size_t>(state.remaining, incoming_chunk_size_);
    const size_t previous = state.data.size();
    state.data.resize(previous + chunk);
    if (!ReadExact(state.data.data() + previous, chunk)) {
      return false;
    }
    state.remaining -= chunk;
    if (state.remaining == 0) {
      *payload = state.data;
      *message_type = state.type;
      *message_stream_id = state.stream_id;
      state.data.clear();
      return true;
    }
  }
}

void RtmpPublisher::HandleControlMessage(
    uint8_t message_type, const std::vector<uint8_t>& payload) {
  if (message_type == 1 && payload.size() >= 4) {
    const uint32_t size =
        ((static_cast<uint32_t>(payload[0]) << 24) |
         (static_cast<uint32_t>(payload[1]) << 16) |
         (static_cast<uint32_t>(payload[2]) << 8) | payload[3]) &
        0x7FFFFFFF;
    if (size > 0) {
      incoming_chunk_size_ = size;
      ReportProgress("RTMP server set incoming chunk size to " +
                     std::to_string(size));
    }
  } else if (message_type == 5 && payload.size() >= 4) {
    ack_window_ = (static_cast<uint32_t>(payload[0]) << 24) |
                  (static_cast<uint32_t>(payload[1]) << 16) |
                  (static_cast<uint32_t>(payload[2]) << 8) | payload[3];
  }
}

bool RtmpPublisher::WaitFor(const std::string& expected,
                            std::vector<double>* numbers) {
  const auto deadline = std::chrono::steady_clock::now() +
                        std::chrono::seconds(10);
  for (int attempt = 0; attempt < 32; ++attempt) {
    if (std::chrono::steady_clock::now() >= deadline) {
      last_error_ = "timed out waiting for RTMP " + expected;
      return false;
    }
    std::vector<uint8_t> payload;
    uint8_t type = 0;
    uint32_t stream = 0;
    if (!ReadMessage(&payload, &type, &stream)) {
      last_error_ = "failed while waiting for RTMP " + expected +
                    " (Winsock " + std::to_string(WSAGetLastError()) + ")";
      return false;
    }
    HandleControlMessage(type, payload);
    if (type != 20 && type != 17) {
      continue;
    }
    if (type == 17) {
      if (payload.empty() || payload.front() != 0) {
        continue;
      }
      payload.erase(payload.begin());
    }
    std::vector<std::string> strings;
    std::vector<double> found;
    CollectAmf(payload, &strings, &found);
    if (numbers != nullptr) {
      *numbers = found;
    }
    if (ContainsString(strings, expected)) {
      return true;
    }
    if (ContainsString(strings, "_error")) {
      last_error_ = "RTMP server returned _error while waiting for " +
                    expected;
      if (strings.size() > 2) {
        last_error_ += ": " + strings.back();
      }
      return false;
    }
  }
  last_error_ = "received too many RTMP messages while waiting for " +
                expected;
  return false;
}

void RtmpPublisher::StartReader() {
  StopReader();
  reader_running_ = true;
  reader_ = std::thread([this]() { ReaderLoop(); });
}

void RtmpPublisher::StopReader() {
  reader_running_ = false;
  if (reader_.joinable()) {
    // 关闭 socket 让阻塞中的 recv 立即返回。
    if (socket_ != INVALID_SOCKET) {
      shutdown(socket_, SD_BOTH);
    }
    reader_.join();
  }
}

void RtmpPublisher::ReaderLoop() {
  while (reader_running_) {
    std::vector<uint8_t> payload;
    uint8_t type = 0;
    uint32_t stream = 0;
    if (!ReadMessage(&payload, &type, &stream)) {
      break;
    }
    HandleControlMessage(type, payload);
    if (ack_window_ > 0 && bytes_received_ - last_ack_sent_ >= ack_window_) {
      SendAcknowledgement();
    }
  }
  connected_ = false;
}

void RtmpPublisher::SendAcknowledgement() {
  const uint32_t value = static_cast<uint32_t>(bytes_received_ & 0xFFFFFFFF);
  uint8_t payload[4] = {
      static_cast<uint8_t>((value >> 24) & 0xFF),
      static_cast<uint8_t>((value >> 16) & 0xFF),
      static_cast<uint8_t>((value >> 8) & 0xFF),
      static_cast<uint8_t>(value & 0xFF)};
  if (SendMessage(3, 0, 0, payload, sizeof(payload), 2)) {
    last_ack_sent_ = bytes_received_;
  }
}
