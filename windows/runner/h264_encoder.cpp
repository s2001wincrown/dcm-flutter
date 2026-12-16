#include "h264_encoder.h"

#include <mferror.h>
#include <mfidl.h>

#include <cstring>
#include <utility>

using Microsoft::WRL::ComPtr;

namespace {

constexpr int kDefaultFps = 25;

// 扫描 AVCC 数据中是否存在 IDR（NAL type 5）。
bool HasIdrNalu(const uint8_t* data, size_t size) {
  size_t offset = 0;
  while (offset + 4 <= size) {
    const uint32_t length = (static_cast<uint32_t>(data[offset]) << 24) |
                            (static_cast<uint32_t>(data[offset + 1]) << 16) |
                            (static_cast<uint32_t>(data[offset + 2]) << 8) |
                            static_cast<uint32_t>(data[offset + 3]);
    offset += 4;
    if (length == 0 || offset + length > size) {
      return false;
    }
    if ((data[offset] & 0x1F) == 5) {
      return true;
    }
    offset += length;
  }
  return false;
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
  sequence_header_.resize(blob_size);
  if (FAILED(current->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER,
                              sequence_header_.data(), blob_size, nullptr))) {
    sequence_header_.clear();
    return false;
  }
  return true;
}

bool H264Encoder::Initialize(int width, int height, int fps,
                             int bitrate_kbps, int gop) {
  Close();

  width_ = width & ~1;
  height_ = height & ~1;
  if (width_ < 32 || height_ < 32) {
    return false;
  }
  fps_ = fps > 0 ? fps : kDefaultFps;

  ComPtr<IMFTransform> transform;
  HRESULT hr = CoCreateInstance(CLSID_CMSH264EncoderMFT, nullptr,
                                CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&transform));
  if (FAILED(hr) || !transform) {
    return false;
  }

  ComPtr<IMFAttributes> attributes;
  if (SUCCEEDED(transform->GetAttributes(&attributes)) && attributes) {
    // 以同步方式驱动异步 MFT。
    attributes->SetUINT32(MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
    attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
  }

  ComPtr<IMFMediaType> input_type;
  if (FAILED(MFCreateMediaType(input_type.GetAddressOf())) || !input_type) {
    return false;
  }
  input_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  input_type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
  input_type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  MFSetAttributeSize(input_type.Get(), MF_MT_FRAME_SIZE,
                     static_cast<UINT32>(width_), static_cast<UINT32>(height_));
  MFSetAttributeRatio(input_type.Get(), MF_MT_FRAME_RATE,
                      static_cast<UINT32>(fps_), 1);
  MFSetAttributeRatio(input_type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
  if (FAILED(transform->SetInputType(0, input_type.Get(), 0))) {
    return false;
  }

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
  if (FAILED(MFCreateMediaType(output_type.GetAddressOf())) || !output_type) {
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
  if (FAILED(transform->SetOutputType(0, output_type.Get(), 0))) {
    return false;
  }

  transform_ = transform;
  codec_api_ = codec_api;
  CaptureSequenceHeader();

  transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
  transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
  transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  return true;
}

bool H264Encoder::SubmitFrame(const uint8_t* nv12, uint32_t timestamp_ms) {
  const DWORD buffer_size = static_cast<DWORD>(
      static_cast<size_t>(width_) * static_cast<size_t>(height_) * 3 / 2);
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> buffer;
  if (FAILED(MFCreateSample(sample.GetAddressOf())) || !sample) {
    return false;
  }
  if (FAILED(MFCreateMemoryBuffer(buffer_size, buffer.GetAddressOf())) ||
      !buffer) {
    return false;
  }
  BYTE* target = nullptr;
  DWORD max_length = 0;
  if (FAILED(buffer->Lock(&target, &max_length, nullptr))) {
    return false;
  }
  std::memcpy(target, nv12, buffer_size);
  buffer->Unlock();
  buffer->SetCurrentLength(buffer_size);
  sample->AddBuffer(buffer.Get());
  sample->SetSampleTime(static_cast<LONGLONG>(timestamp_ms) * 10000);
  sample->SetSampleDuration(10000000 / fps_);
  return SUCCEEDED(transform_->ProcessInput(0, sample.Get(), 0));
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
    if (FAILED(transform_->GetOutputStreamInfo(0, &info))) {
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
      if (FAILED(MFCreateSample(provided_sample.GetAddressOf())) ||
          !provided_sample ||
          FAILED(MFCreateMemoryBuffer(size, buffer.GetAddressOf())) ||
          !buffer) {
        return false;
      }
      provided_sample->AddBuffer(buffer.Get());
      provided = provided_sample.Get();
    }

    MFT_OUTPUT_DATA_BUFFER output = {};
    output.dwStreamID = 0;
    output.pSample = provided;
    DWORD status = 0;
    const HRESULT hr = transform_->ProcessOutput(0, 1, &output, &status);
    if (output.pEvents != nullptr) {
      output.pEvents->Release();
      output.pEvents = nullptr;
    }

    if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) {
      return true;
    }
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      if (!Reconfigure()) {
        return false;
      }
      continue;
    }
    if (FAILED(hr)) {
      return false;
    }

    IMFSample* produced = output.pSample;
    if (produced != nullptr) {
      if (produced == provided) {
        provided_sample.Detach();
      }
      ComPtr<IMFMediaBuffer> contiguous;
      if (SUCCEEDED(produced->ConvertToContiguousBuffer(
              contiguous.GetAddressOf())) &&
          contiguous) {
        BYTE* data = nullptr;
        DWORD length = 0;
        if (SUCCEEDED(contiguous->Lock(&data, nullptr, &length)) &&
            length > 0) {
          std::vector<uint8_t> avcc(data, data + length);
          contiguous->Unlock();
          LONGLONG sample_time = 0;
          produced->GetSampleTime(&sample_time);
          UINT32 clean_point = 0;
          bool keyframe =
              SUCCEEDED(produced->GetUINT32(MFSampleExtension_CleanPoint,
                                            &clean_point)) &&
              clean_point != 0;
          if (!keyframe) {
            keyframe = HasIdrNalu(avcc.data(), avcc.size());
          }
          if (frame_callback_) {
            frame_callback_(avcc,
                            static_cast<uint32_t>(sample_time / 10000),
                            keyframe);
          }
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
    return false;
  }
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
