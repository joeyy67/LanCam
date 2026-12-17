#include "audio_output.hpp"

#include <cstring>
#include <iostream>

extern "C" {
#include <libavutil/channel_layout.h>
#include <libavutil/opt.h>
#include <pulse/error.h>
}

namespace lancam {

constexpr int OUT_SAMPLE_RATE = 48000;
constexpr int OUT_CHANNELS = 2;

AudioOutput::AudioOutput(std::string sink_name) : sink_name_(std::move(sink_name)) {
    frame_ = av_frame_alloc();
    pkt_ = av_packet_alloc();
}

AudioOutput::~AudioOutput() {
    close();
    if (frame_) av_frame_free(&frame_);
    if (pkt_) av_packet_free(&pkt_);
}

bool AudioOutput::init() {
    if (pa_) return true;

    pa_sample_spec ss{};
    ss.format = PA_SAMPLE_S16LE;
    ss.rate = OUT_SAMPLE_RATE;
    ss.channels = OUT_CHANNELS;

    // Smooth low-latency 40 ms target buffer on PipeWire with 10 ms prebuf.
    // Matches 10 ms Lossless PCM chunks and 21.33 ms AAC-LC frames cleanly without
    // triggering long 40 ms re-buffering pauses on minor Wi-Fi jitter.
    const uint32_t bytes_per_10ms = static_cast<uint32_t>(OUT_SAMPLE_RATE * OUT_CHANNELS * sizeof(int16_t) / 100);
    pa_buffer_attr attr{};
    attr.maxlength = bytes_per_10ms * 12; // 120 ms cap
    attr.tlength   = bytes_per_10ms * 4;  // 40 ms target
    attr.prebuf    = bytes_per_10ms;      // 10 ms prebuffer (fast recovery)
    attr.minreq    = bytes_per_10ms;      // 10 ms request quantum
    attr.fragsize  = static_cast<uint32_t>(-1);

    int error = 0;
    pa_ = pa_simple_new(
        nullptr,
        "LanCam Receiver",
        PA_STREAM_PLAYBACK,
        sink_name_.empty() ? nullptr : sink_name_.c_str(),
        "iPhone Microphone",
        &ss,
        nullptr,
        &attr,
        &error);

    if (!pa_) {
        std::cerr << "[audio] pa_simple_new(" << sink_name_ << ") failed: " << pa_strerror(error) << "\n";
        return false;
    }

    std::cout << "[audio] Connected to PipeWire/PulseAudio sink '" << sink_name_
              << "' (48000 Hz stereo S16LE, 40ms jitter buffer)\n";
    return true;
}

void AudioOutput::reset() {
    if (swr_) {
        swr_free(&swr_);
        swr_ = nullptr;
    }
    if (aac_ctx_) {
        avcodec_free_context(&aac_ctx_);
        aac_ctx_ = nullptr;
    }
    if (pa_) {
        int error = 0;
        pa_simple_flush(pa_, &error);
    }
    last_rate_ = 0;
    last_channels_ = 0;
    last_fmt_ = AV_SAMPLE_FMT_NONE;
    has_last_mode_ = false;
}

void AudioOutput::close() {
    if (swr_) {
        swr_free(&swr_);
        swr_ = nullptr;
    }
    if (aac_ctx_) {
        avcodec_free_context(&aac_ctx_);
        aac_ctx_ = nullptr;
    }
    if (pa_) {
        pa_simple_free(pa_);
        pa_ = nullptr;
    }
    last_rate_ = 0;
    last_channels_ = 0;
    last_fmt_ = AV_SAMPLE_FMT_NONE;
    has_last_mode_ = false;
}

bool AudioOutput::ensure_aac_decoder() {
    if (aac_ctx_) return true;

    const AVCodec* codec = avcodec_find_decoder(AV_CODEC_ID_AAC);
    if (!codec) {
        std::cerr << "[audio] AAC decoder not found in libavcodec\n";
        return false;
    }
    aac_ctx_ = avcodec_alloc_context3(codec);
    if (!aac_ctx_) return false;

    if (avcodec_open2(aac_ctx_, codec, nullptr) < 0) {
        std::cerr << "[audio] Failed to open AAC decoder\n";
        avcodec_free_context(&aac_ctx_);
        return false;
    }
    return true;
}

bool AudioOutput::ensure_resampler(int src_rate, const AVChannelLayout* src_layout, AVSampleFormat src_fmt) {
    int src_ch = src_layout->nb_channels;
    if (swr_ && src_rate == last_rate_ && src_ch == last_channels_ && src_fmt == last_fmt_) {
        return true;
    }
    if (swr_) {
        swr_free(&swr_);
    }

    AVChannelLayout out_layout = AV_CHANNEL_LAYOUT_STEREO;
    if (swr_alloc_set_opts2(&swr_,
                            &out_layout, AV_SAMPLE_FMT_S16, OUT_SAMPLE_RATE,
                            src_layout, src_fmt, src_rate,
                            0, nullptr) < 0) {
        return false;
    }

    // Explicitly upmix mono -> dual-mono stereo at 0 dB on BOTH channels (no -3dB or dead right channel)
    if (src_ch == 1) {
        const double matrix[2] = {1.0, 1.0}; // row 0 (L) = 1.0*M, row 1 (R) = 1.0*M
        swr_set_matrix(swr_, matrix, 1);
    }

    if (swr_init(swr_) < 0) {
        swr_free(&swr_);
        return false;
    }

    last_rate_ = src_rate;
    last_channels_ = src_ch;
    last_fmt_ = src_fmt;
    return true;
}

bool AudioOutput::write_stereo_s16(const int16_t* samples, size_t frame_count) {
    if (!pa_ && !init()) {
        return false;
    }
    int error = 0;
    size_t bytes = frame_count * OUT_CHANNELS * sizeof(int16_t);
    if (pa_simple_write(pa_, samples, bytes, &error) < 0) {
        std::cerr << "[audio] pa_simple_write failed: " << pa_strerror(error) << " — reconnecting...\n";
        pa_simple_free(pa_);
        pa_ = nullptr;
        return false;
    }
    return true;
}

bool AudioOutput::handle_packet(const uint8_t* data, size_t size, bool is_pcm, bool is_stereo) {
    if (!data || size == 0) return false;
    if (!pa_ && !init()) return false;

    if (has_last_mode_ && last_was_pcm_ != is_pcm) {
        if (aac_ctx_) {
            avcodec_free_context(&aac_ctx_);
            aac_ctx_ = nullptr;
        }
        if (swr_) {
            swr_free(&swr_);
            swr_ = nullptr;
        }
        last_rate_ = 0;
        last_channels_ = 0;
        last_fmt_ = AV_SAMPLE_FMT_NONE;
    }
    has_last_mode_ = true;
    last_was_pcm_ = is_pcm;

    if (is_pcm) {
        // Raw 48 kHz signed 16-bit little-endian PCM
        if (is_stereo) {
            size_t frames = size / (2 * sizeof(int16_t));
            if (frames == 0) return false;
            return write_stereo_s16(reinterpret_cast<const int16_t*>(data), frames);
        } else {
            // Mono S16LE -> Dual-Mono Stereo S16LE
            size_t frames = size / sizeof(int16_t);
            if (frames == 0) return false;
            out_pcm_.resize(frames * 2);
            const auto* src = reinterpret_cast<const int16_t*>(data);
            for (size_t i = 0; i < frames; ++i) {
                out_pcm_[i * 2 + 0] = src[i];
                out_pcm_[i * 2 + 1] = src[i];
            }
            return write_stereo_s16(out_pcm_.data(), frames);
        }
    }

    // AAC-LC ADTS frame
    if (!ensure_aac_decoder()) return false;

    av_packet_unref(pkt_);
    if (av_new_packet(pkt_, static_cast<int>(size)) < 0) return false;
    std::memcpy(pkt_->data, data, size);

    if (avcodec_send_packet(aac_ctx_, pkt_) < 0) {
        av_packet_unref(pkt_);
        return false;
    }
    av_packet_unref(pkt_);

    bool wrote_any = false;
    while (avcodec_receive_frame(aac_ctx_, frame_) == 0) {
        auto fmt = static_cast<AVSampleFormat>(frame_->format);
        if (!ensure_resampler(frame_->sample_rate, &frame_->ch_layout, fmt)) {
            continue;
        }

        int max_out = swr_get_out_samples(swr_, frame_->nb_samples);
        if (max_out <= 0) continue;
        out_pcm_.resize(static_cast<size_t>(max_out) * OUT_CHANNELS);

        uint8_t* out_planes[1] = {reinterpret_cast<uint8_t*>(out_pcm_.data())};
        int converted = swr_convert(swr_, out_planes, max_out,
                                    const_cast<const uint8_t**>(frame_->extended_data),
                                    frame_->nb_samples);
        if (converted > 0) {
            if (write_stereo_s16(out_pcm_.data(), static_cast<size_t>(converted))) {
                wrote_any = true;
            }
        }
    }
    return wrote_any;
}

} // namespace lancam
