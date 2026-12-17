#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace lancam {

class V4L2Output {
public:
    V4L2Output() = default;
    ~V4L2Output();

    V4L2Output(const V4L2Output&) = delete;
    V4L2Output& operator=(const V4L2Output&) = delete;

    // Opens one or more v4l2loopback devices and configures YUYV output format.
    bool open_devices(const std::vector<std::string>& paths, int width, int height);
    void close_all();

    // Writes a full YUYV422 frame (width * height * 2 bytes) to all opened devices.
    bool write_frame(const uint8_t* yuyv_data, size_t size_bytes);

    // Writes a clean dark charcoal standby frame so OBS/Discord see a valid feed.
    void write_standby_frame();

    int width() const { return width_; }
    int height() const { return height_; }
    size_t frame_bytes() const { return static_cast<size_t>(width_) * height_ * 2; }
    const std::vector<std::string>& active_paths() const { return active_paths_; }

private:
    struct Device {
        std::string path;
        int fd = -1;
    };

    std::vector<Device> devices_;
    std::vector<std::string> active_paths_;
    std::vector<uint8_t> standby_buf_;
    int width_ = 0;
    int height_ = 0;
};

} // namespace lancam
