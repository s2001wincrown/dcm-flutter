#include "h264_encoder.h"

#include <mferror.h>
#include <mfidl.h>

#include <cstring>
#include <sstream>
#include <utility>

using Microsoft::WRL::ComPtr;

namespace {

constexpr int kDefaultFps = 25;

std::string FormatHresult(const char* operation, HRESULT result) {
  std::ostringstream message;
  message << operation << " failed (HRESULT 0x" << std::hex
          << static_cast<unsigned long>(result) << ")";
  return message.str();
}

using NaluRange = std::pair<size_t, size_t>;

bool FindStartCode(const uint8_t* data, size_t size, size_t from,
                   size_t* offset, size_t* length) {
  for (size_t index = from; index + 3 <= size; ++index) {
    if (data[index] != 0 || data[index + 1] != 0) {
      continue;
    }
    if (data[index + 2] == 1) {
      *offset = index;
      *length = 3;
      return true;
    }
    if (index + 4 <= size && data[index + 2] == 0 &&
        data[index + 3] == 1) {
      *offset = index;
      *length = 4;
      return true;
    }
  }
  return false;
}

bool ParseAnnexB(const uint8_t* data, size_t size,
                 std::vector<NaluRange>* nalus) {
  nalus->clear();
  size_t start = 0;
  size_t start_length = 0;
  if (!FindStartCode(data, size, 0, &start, &start_length)) {
    return false;
  }
  for (size_t index = 0; index < start; ++index) {
    if (data[index] != 0) {
      return false;
    }
  }

  while (true) {
    const size_t nalu_start = start + start_length;
    size_t next_start = 0;
    size_t next_length = 0;
    const bool has_next =
        FindStartCode(data, size, nalu_start, &next_start, &next_length);
    size_t nalu_end = has_next ? next_start : size;
    while (nalu_end > nalu_start && data[nalu_end - 1] == 0) {
      --nalu_end;
    }
    if (nalu_end > nalu_start) {
      nalus->emplace_back(nalu_start, nalu_end - nalu_start);
    }
    if (!has_next) {
      break;
    }
    start = next_start;
    start_length = next_length;
  }
  return !nalus->empty();
}

bool ParseAvcc(const uint8_t* data, size_t size,
               std::vector<NaluRange>* nalus) {
  nalus->clear();
  size_t offset = 0;
  while (offset + 4 <= size) {
    const size_t length = (static_cast<size_t>(data[offset]) << 24) |
                          (static_cast<size_t>(data[offset + 1]) << 16) |
                          (static_cast<size_t>(data[offset + 2]) << 8) |
                          static_cast<size_t>(data[offset + 3]);
    offset += 4;
    if (length == 0 || length > size - offset) {
      nalus->clear();
      return false;
    }
    nalus->emplace_back(offset, length);
    offset += length;
  }
  if (offset != size || nalus->empty()) {
    nalus->clear();
    return false;
  }
  return true;
}

bool BuildAvcConfigurationRecord(const uint8_t* data,
                                const std::vector<NaluRange>& nalus,
                                std::vector<uint8_t>* header) {
  std::vector<NaluRange> sps;
  std::vector<NaluRange> pps;
  for (const auto& nalu : nalus) {
    const uint8_t type = data[nalu.first] & 0x1F;
    if (type == 7) {
      sps.push_back(nalu);
    } else if (type == 8) {
      pps.push_back(nalu);
    }
  }
  if (sps.empty() || pps.empty() || sps.front().second < 4 ||
      sps.size() > 31 || pps.size() > 255) {
    return false;
  }
  for (const auto& nalu : sps) {
    if (nalu.second > 0xFFFF) return false;
  }
  for (const auto& nalu : pps) {
    if (nalu.second > 0xFFFF) return false;
  }

  header->clear();
  const auto& first_sps = sps.front();
  header->push_back(1);
  header->push_back(data[first_sps.first + 1]);
  header->push_back(data[first_sps.first + 2]);
  header->push_back(data[first_sps.first + 3]);
  header->push_back(0xFF);
  header->push_back(static_cast<uint8_t>(0xE0 | sps.size()));
  for (const auto& nalu : sps) {
    header->push_back(static_cast<uint8_t>((nalu.second >> 8) & 0xFF));
    header->push_back(static_cast<uint8_t>(nalu.second & 0xFF));
    header->insert(header->end(), data + nalu.first,
                   data + nalu.first + nalu.second);
  }
  header->push_back(static_cast<uint8_t>(pps.size()));
  for (const auto& nalu : pps) {
    header->push_back(static_cast<uint8_t>((nalu.second >> 8) & 0xFF));
    header->push_back(static_cast<uint8_t>(nalu.second & 0xFF));
    header->insert(header->end(), data + nalu.first,
                   data + nalu.first + nalu.second);
  }
  return true;
}

bool NormalizeH264Sample(const uint8_t* data, size_t size,
                         std::vector<uint8_t>* avcc, bool* keyframe,
                         std::vector<uint8_t>* sequence_header) {
  std::vector<NaluRange> nalus;
  const bool annex_b = ParseAnnexB(data, size, &nalus);
  if (!annex_b && !ParseAvcc(data, size, &nalus)) {
    return false;
  }

  *keyframe = false;
  for (const auto& nalu : nalus) {
    const uint8_t type = data[nalu.first] & 0x1F;
    *keyframe = *keyframe || type == 5;
  }
  if (sequence_header->empty()) {
    BuildAvcConfigurationRecord(data, nalus, sequence_header);
  }

  if (!annex_b) {
    avcc->assign(data, data + size);
    return true;
  }

  avcc->clear();
  avcc->reserve(size + nalus.size());
  for (const auto& nalu : nalus) {
    const uint32_t length = static_cast<uint32_t>(nalu.second);
    avcc->push_back(static_cast<uint8_t>((length >> 24) & 0xFF));
    avcc->push_back(static_cast<uint8_t>((length >> 16) & 0xFF));
    avcc->push_back(static_cast<uint8_t>((length >> 8) & 0xFF));
    avcc->push_back(static_cast<uint8_t>(length & 0xFF));
    avcc->insert(avcc->end(), data + nalu.first,
                 data + nalu.first + nalu.second);
  }
  return true;
}

void SetCodecUInt32(ICodecAPI* codec_api, const GUID& property, uint32_t value) {
  if (codec_api == nullptr) {
    return;
  }
  VARIANT variant;
  VariantInit(&variant);
  variant.vt = VT_UI4;
  variant.ulVal = value;
  codec_api->SetValue(&property, &variant);
}

}  // namespace

H264Encoder::~H264Encoder() { Close(); }

void H264Encoder::Close() {
  if (transform_) {
    transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
    transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
  }
  codec_api_.Reset();
  transform_.Reset();
  sequence_header_.clear();
}

bool H264Encoder::CaptureSequenceHeader() {
  sequence_header_.clear();
  if (!transform_) {
    return false;
  }
  ComPtr<IMFMediaType> current;
  if (FAILED(transform_->GetOutputCurrentType(0, current.GetAddressOf())) ||
      !current) {
    return false;
  }
  UINT32 blob_size = 0;
  if (FAILED(current->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &blob_size)) ||
      blob_size == 0) {
    return false;
  }
  std::vector<uint8_t> sequence(blob_size);
  if (FAILED(current->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, sequence.data(),
                              blob_size, nullptr))) {
    return false;
  }
  if (sequence.size() >= 7 && sequence[0] == 1) {
    sequence_header_ = std::move(sequence);
    return true;
  }
  std::vector<NaluRange> nalus;
  if (!ParseAnnexB(sequence.data(), sequence.size(), &nalus) ||
      !BuildAvcConfigurationRecord(sequence.data(), nalus,
                                   &sequence_header_)) {
    sequence_header_.clear();
    return false;
  }
  return true;
}

bool H264Encoder::Initialize(int width, int height, int fps,
                             int bitrate_kbps, int gop) {
  Close();
  last_error_.clear();

  width_ = width & ~1;
  height_ = height & ~1;
  if (width_ < 32 || height_ < 32) {
    last_error_ = "invalid H.264 frame size";
    return false;
  }
  fps_ = fps > 0 ? fps : kDefaultFps;

  ComPtr<IMFTransform> transform;
  HRESULT hr = CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&transform));
  if (FAILED(hr) || !transform) {
    last_error_ = FormatHresult("activate Media Foundation H.264 encoder", hr);
    return false;
  }

  ComPtr<IMFAttributes> attributes;
  if (SUCCEEDED(transform->GetAttributes(&attributes)) && attributes) {
    // 以同步方式驱动异步 MFT。
    attributes->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
    attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
  }

  ComPtr<IMFMediaType> input_type;
  hr = MFCreateMediaType(input_type.GetAddressOf());
  if (FAILED(hr) || !input_type) {
    last_error_ = FormatHresult("create H.264 input media type", hr);
    return false;
  }
  input_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  input_type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
  input_type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  input_type->SetUINT32(MF_MT_FIXED_SIZE_SAMPLES, TRUE);
  input_type->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE);
  input_type->SetUINT32(MF_MT_DEFAULT_STRIDE,
                        static_cast<UINT32>(width_));
  input_type->SetUINT32(
      MF_MT_SAMPLE_SIZE,
      static_cast<UINT32>(static_cast<uint64_t>(width_) *
                          static_cast<uint64_t>(height_) * 3 / 2));
  MFSetAttributeSize(input_type.Get(), MF_MT_FRAME_SIZE,
                     static_cast<UINT32>(width_), static_cast<UINT32>(height_));
  MFSetAttributeRatio(input_type.Get(), MF_MT_FRAME_RATE,
                      static_cast<UINT32>(fps_), 1);
  MFSetAttributeRatio(input_type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
  ComPtr<ICodecAPI> codec_api;
  if (SUCCEEDED(transform.As(&codec_api))) {
    const uint32_t bitrate = static_cast<uint32_t>(
        (bitrate_kbps > 0 ? bitrate_kbps : 4000) * 1000);
    SetCodecUInt32(codec_api.Get(), CODECAPI_AVEncCommonRateControlMode,
                   eAVEncCommonRateControlMode_CBR);
    SetCodecUInt32(codec_api.Get(), CODECAPI_AVEncCommonMeanBitRate, bitrate);
    SetCodecUInt32(codec_api.Get(), CODECAPI_AVEncMPVGOPSize,
                   static_cast<uint32_t>(gop > 0 ? gop : 50));
    SetCodecUInt32(codec_api.Get(), CODECAPI_AVEncMPVDefaultBPictureCount, 0);
  }

  ComPtr<IMFMediaType> output_type;
  hr = MFCreateMediaType(output_type.GetAddressOf());
  if (FAILED(hr) || !output_type) {
    last_error_ = FormatHresult("create H.264 output media type", hr);
    return false;
  }
  output_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  output_type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
  output_type->SetUINT32(MF_MT_AVG_BITRATE,
                         static_cast<UINT32>((bitrate_kbps > 0 ? bitrate_kbps
                                                              : 4000) *
                                             1000));
  output_type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  MFSetAttributeSize(output_type.Get(), MF_MT_FRAME_SIZE,
                     static_cast<UINT32>(width_), static_cast<UINT32>(height_));
  MFSetAttributeRatio(output_type.Get(), MF_MT_FRAME_RATE,
                      static_cast<UINT32>(fps_), 1);
  MFSetAttributeRatio(output_type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
  output_type->SetUINT32(MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main);
  hr = transform->SetOutputType(0, output_type.Get(), 0);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("set H.264 encoder output type", hr);
    return false;
  }

  hr = transform->SetInputType(0, input_type.Get(), 0);
  if (FAILED(hr)) {
    HRESULT last_input_error = hr;
    bool accepted = false;
    for (DWORD index = 0;; ++index) {
      ComPtr<IMFMediaType> candidate;
      const HRESULT type_result =
          transform->GetInputAvailableType(0, index, candidate.GetAddressOf());
      if (FAILED(type_result) || !candidate) {
        break;
      }
      GUID subtype = {};
      if (FAILED(candidate->GetGUID(MF_MT_SUBTYPE, &subtype)) ||
          subtype != MFVideoFormat_NV12) {
        continue;
      }

      candidate->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
      candidate->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
      candidate->SetUINT32(MF_MT_FIXED_SIZE_SAMPLES, TRUE);
      candidate->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE);
      candidate->SetUINT32(MF_MT_DEFAULT_STRIDE,
                           static_cast<UINT32>(width_));
      candidate->SetUINT32(
          MF_MT_SAMPLE_SIZE,
          static_cast<UINT32>(static_cast<uint64_t>(width_) *
                              static_cast<uint64_t>(height_) * 3 / 2));
      MFSetAttributeSize(candidate.Get(), MF_MT_FRAME_SIZE,
                         static_cast<UINT32>(width_),
                         static_cast<UINT32>(height_));
      MFSetAttributeRatio(candidate.Get(), MF_MT_FRAME_RATE,
                          static_cast<UINT32>(fps_), 1);
      MFSetAttributeRatio(candidate.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);

      last_input_error = transform->SetInputType(0, candidate.Get(), 0);
      if (SUCCEEDED(last_input_error)) {
        accepted = true;
        break;
      }
    }
    if (!accepted) {
      last_error_ =
          FormatHresult("set H.264 encoder NV12 input type", last_input_error);
      return false;
    }
  }

  transform_ = transform;
  codec_api_ = codec_api;
  CaptureSequenceHeader();

  hr = transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("start H.264 encoder streaming", hr);
    Close();
    return false;
  }
  hr = transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("start H.264 encoder stream", hr);
    Close();
    return false;
  }
  return true;
}

bool H264Encoder::SubmitFrame(const uint8_t* nv12, uint32_t timestamp_ms) {
  const DWORD buffer_size = static_cast<DWORD>(
      static_cast<size_t>(width_) * static_cast<size_t>(height_) * 3 / 2);
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> buffer;
  HRESULT hr = MFCreateSample(sample.GetAddressOf());
  if (FAILED(hr) || !sample) {
    last_error_ = FormatHresult("create H.264 input sample", hr);
    return false;
  }
  hr = MFCreateMemoryBuffer(buffer_size, buffer.GetAddressOf());
  if (FAILED(hr) || !buffer) {
    last_error_ = FormatHresult("create H.264 input buffer", hr);
    return false;
  }
  BYTE* target = nullptr;
  DWORD max_length = 0;
  hr = buffer->Lock(&target, &max_length, nullptr);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("lock H.264 input buffer", hr);
    return false;
  }
  std::memcpy(target, nv12, buffer_size);
  hr = buffer->Unlock();
  if (FAILED(hr)) {
    last_error_ = FormatHresult("unlock H.264 input buffer", hr);
    return false;
  }
  hr = buffer->SetCurrentLength(buffer_size);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("set H.264 input buffer length", hr);
    return false;
  }
  hr = sample->AddBuffer(buffer.Get());
  if (FAILED(hr)) {
    last_error_ = FormatHresult("attach H.264 input buffer", hr);
    return false;
  }
  hr = sample->SetSampleTime(static_cast<LONGLONG>(timestamp_ms) * 10000);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("set H.264 input timestamp", hr);
    return false;
  }
  hr = sample->SetSampleDuration(10000000 / fps_);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("set H.264 input duration", hr);
    return false;
  }
  hr = transform_->ProcessInput(0, sample.Get(), 0);
  if (FAILED(hr)) {
    last_error_ = FormatHresult("submit H.264 input frame", hr);
    return false;
  }
  return true;
}

bool H264Encoder::Reconfigure() {
  if (!transform_) {
    return false;
  }
  for (DWORD index = 0;; ++index) {
    ComPtr<IMFMediaType> candidate;
    if (FAILED(transform_->GetOutputAvailableType(0, index,
                                                 candidate.GetAddressOf())) ||
        !candidate) {
      break;
    }
    GUID subtype = {};
    if (FAILED(candidate->GetGUID(MF_MT_SUBTYPE, &subtype)) ||
        subtype != MFVideoFormat_H264) {
      continue;
    }
    if (SUCCEEDED(transform_->SetOutputType(0, candidate.Get(), 0))) {
      CaptureSequenceHeader();
      return true;
    }
  }
  return false;
}

bool H264Encoder::DrainOutput() {
  for (;;) {
    MFT_OUTPUT_STREAM_INFO info = {};
    HRESULT hr = transform_->GetOutputStreamInfo(0, &info);
    if (FAILED(hr)) {
      last_error_ = FormatHresult("get H.264 output stream info", hr);
      return false;
    }

    ComPtr<IMFSample> provided_sample;
    IMFSample* provided = nullptr;
    if ((info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) == 0) {
      const DWORD size =
          info.cbSize > 0
              ? info.cbSize
              : static_cast<DWORD>(static_cast<size_t>(width_) *
                                   static_cast<size_t>(height_) * 2);
      ComPtr<IMFMediaBuffer> buffer;
      hr = MFCreateSample(provided_sample.GetAddressOf());
      if (FAILED(hr) || !provided_sample) {
        last_error_ = FormatHresult("create H.264 output sample", hr);
        return false;
      }
      hr = MFCreateMemoryBuffer(size, buffer.GetAddressOf());
      if (FAILED(hr) || !buffer) {
        last_error_ = FormatHresult("create H.264 output buffer", hr);
        return false;
      }
      hr = provided_sample->AddBuffer(buffer.Get());
      if (FAILED(hr)) {
        last_error_ = FormatHresult("attach H.264 output buffer", hr);
        return false;
      }
      provided = provided_sample.Get();
    }

    MFT_OUTPUT_DATA_BUFFER output = {};
    output.dwStreamID = 0;
    output.pSample = provided;
    DWORD status = 0;
    hr = transform_->ProcessOutput(0, 1, &output, &status);
    if (output.pEvents != nullptr) {
      output.pEvents->Release();
      output.pEvents = nullptr;
    }

    if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
      return true;
    }
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      if (!Reconfigure()) {
        last_error_ = "H.264 output stream changed and could not be reconfigured";
        return false;
      }
      continue;
    }
    if (FAILED(hr)) {
      last_error_ = FormatHresult("get H.264 output frame", hr);
      return false;
    }

    IMFSample* produced = output.pSample;
    if (produced != nullptr) {
      if (produced == provided) {
        provided_sample.Detach();
      }
      ComPtr<IMFMediaBuffer> contiguous;
      hr = produced->ConvertToContiguousBuffer(contiguous.GetAddressOf());
      if (FAILED(hr) || !contiguous) {
        last_error_ = FormatHresult("read H.264 output buffer", hr);
        produced->Release();
        return false;
      }
      {
        BYTE* data = nullptr;
        DWORD length = 0;
        hr = contiguous->Lock(&data, nullptr, &length);
        if (SUCCEEDED(hr)) {
          std::vector<uint8_t> avcc;
          bool has_idr = false;
          const bool normalized =
              length > 0 &&
              NormalizeH264Sample(data, length, &avcc, &has_idr,
                                  &sequence_header_);
          contiguous->Unlock();
          if (normalized) {
            LONGLONG sample_time = 0;
            produced->GetSampleTime(&sample_time);
            UINT32 clean_point = 0;
            const bool keyframe =
                (SUCCEEDED(produced->GetUINT32(MFSampleExtension_CleanPoint,
                                               &clean_point)) &&
                 clean_point != 0) ||
                has_idr;
            if (frame_callback_) {
              frame_callback_(avcc,
                              static_cast<uint32_t>(sample_time / 10000),
                              keyframe);
            }
          } else {
            last_error_ = "H.264 encoder output could not be parsed";
          }
        } else {
          last_error_ = FormatHresult("lock H.264 output buffer", hr);
          produced->Release();
          return false;
        }
      }
      produced->Release();
    }
    if (produced == nullptr) {
      return true;
    }
  }
}

bool H264Encoder::Encode(const uint8_t* nv12, uint32_t timestamp_ms,
                         bool key_frame) {
  if (!transform_) {
    last_error_ = "H.264 encoder is not initialized";
    return false;
  }
  last_error_.clear();
  if (key_frame) {
    SetCodecUInt32(codec_api_.Get(), CODECAPI_AVEncVideoForceKeyFrame, 1);
  }
  if (!SubmitFrame(nv12, timestamp_ms)) {
    if (!DrainOutput()) {
      return false;
    }
    if (!SubmitFrame(nv12, timestamp_ms)) {
      return false;
    }
  }
  return DrainOutput();
}
