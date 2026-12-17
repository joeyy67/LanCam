#pragma once

#include <cstdint>
#include <string>
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libswresample/swresample.h>
#include <pulse/simple.h>
}

namespace lancam {

class AudioOutput {
public:
    explicit AudioOutput(std::string sink_name = "lancam_mic");
    ~AudioOutput();

    AudioOutput(const AudioOutput&) = delete;
    AudioOutput& operator=(const AudioOutput&) = delete;

    // Initializes PulseAudio/PipeWire playback stream to virtual mic sink.
    bool init();
    void reset();
    void close();

    // Processes an incoming audio packet (either AAC-LC ADTS or raw PCM S16LE).
    bool handle_packet(const uint8_t* data, size_t size, bool is_pcm, bool is_stereo);

    bool is_active() const { return pa_ != nullptr; }
    const std::string& sink_name() const { return sink_name_; }

private:
    bool ensure_aac_decoder();
    bool ensure_resampler(int src_rate, const AVChannelLayout* src_layout, AVSampleFormat src_fmt);
    bool write_stereo_s16(const int16_t* samples, size_t frame_count);

    std::string sink_name_;
    pa_simple* pa_ = nullptr;

    AVCodecContext* aac_ctx_ = nullptr;
    AVFrame* frame_ = nullptr;
    AVPacket* pkt_ = nullptr;
    SwrContext* swr_ = nullptr;

    int last_rate_ = 0;
    int last_channels_ = 0;
    AVSampleFormat last_fmt_ = AV_SAMPLE_FMT_NONE;
    bool has_last_mode_ = false;
    bool last_was_pcm_ = false;

    std::vector<int16_t> out_pcm_;
};

} // namespace lancam
