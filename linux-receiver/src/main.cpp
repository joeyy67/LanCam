#include "audio_output.hpp"
#include "protocol.hpp"
#include "v4l2_output.hpp"
#include "video_decoder.hpp"

#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <iomanip>
#include <iostream>
#include <mutex>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>
#include <sstream>
#include <string>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

std::atomic<bool> g_running{true};
pid_t g_avahi_pid = -1;

void handle_signal(int) {
    g_running.store(false);
}

struct Stats {
    std::mutex mu;
    bool connected = false;
    std::string client_ip;
    std::string client_config = "{}";
    double rx_fps = 0.0;
    double rx_video_mbps = 0.0;
    double rx_audio_kbps = 0.0;
    double decode_ms = 0.0;
    uint64_t total_video_frames = 0;
    uint64_t total_audio_frames = 0;
    uint64_t dropped_frames = 0;
    bool audio_active = false;
    int src_width = 0;
    int src_height = 0;
    std::string video_codec = "h264";
    std::vector<std::string> v4l2_devices;
    std::string mic_name = "LanCam_Microphone";
};

bool read_exact(int fd, uint8_t* dst, size_t len) {
    size_t got = 0;
    while (got < len && g_running.load()) {
        ssize_t n = ::recv(fd, dst + got, len - got, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        got += static_cast<size_t>(n);
    }
    return got == len;
}

bool write_all(int fd, const uint8_t* src, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::send(fd, src + sent, len - sent, MSG_NOSIGNAL);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

void configure_low_latency_socket(int fd) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef TCP_QUICKACK
    setsockopt(fd, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof(one));
#endif
    int tos = 0xB8; // DSCP EF (Expedited Forwarding) -> WMM Voice/Video priority
    setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));

    int rcvbuf = 512 * 1024;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    int idle = 5, intvl = 2, cnt = 3;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof(idle));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));

    timeval tv{};
    tv.tv_sec = 5;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
}

std::string build_status_json(Stats& stats, uint64_t t_send_us = 0, bool include_pong_ts = false) {
    std::lock_guard<std::mutex> lk(stats.mu);
    std::ostringstream os;
    os << std::fixed << std::setprecision(2);
    os << "{";
    if (include_pong_ts) {
        os << "\"t_send_us\":" << t_send_us << ",";
    }
    os << "\"connected\":" << (stats.connected ? "true" : "false") << ","
       << "\"client_ip\":\"" << stats.client_ip << "\","
       << "\"rx_fps\":" << stats.rx_fps << ","
       << "\"rx_video_mbps\":" << stats.rx_video_mbps << ","
       << "\"rx_audio_kbps\":" << stats.rx_audio_kbps << ","
       << "\"decode_ms\":" << stats.decode_ms << ","
       << "\"dropped_frames\":" << stats.dropped_frames << ","
       << "\"total_video_frames\":" << stats.total_video_frames << ","
       << "\"total_audio_frames\":" << stats.total_audio_frames << ","
       << "\"audio_active\":" << (stats.audio_active ? "true" : "false") << ","
       << "\"src_width\":" << stats.src_width << ","
       << "\"src_height\":" << stats.src_height << ","
       << "\"video_codec\":\"" << stats.video_codec << "\","
       << "\"mic_name\":\"" << stats.mic_name << "\","
       << "\"v4l2_devices\":[";
    for (size_t i = 0; i < stats.v4l2_devices.size(); ++i) {
        if (i > 0) os << ",";
        os << "\"" << stats.v4l2_devices[i] << "\"";
    }
    os << "]}";
    return os.str();
}

void start_avahi_publisher(int port) {
    char hostname[128] = "Linux-PC";
    gethostname(hostname, sizeof(hostname) - 1);
    std::string svc_name = std::string("LanCam (") + hostname + ")";
    std::string port_str = std::to_string(port);

    pid_t pid = fork();
    if (pid == 0) {
        // Redirect avahi child stdout/stderr to /dev/null
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        execlp("avahi-publish-service",
               "avahi-publish-service",
               svc_name.c_str(),
               "_lancam._tcp",
               port_str.c_str(),
               "ver=1",
               "proto=lancam-v1",
               static_cast<char*>(nullptr));
        _exit(127);
    } else if (pid > 0) {
        g_avahi_pid = pid;
        std::cout << "[mdns] Advertising '" << svc_name << "' (_lancam._tcp) on port " << port << "\n";
    }
}

void stop_avahi_publisher() {
    if (g_avahi_pid > 0) {
        kill(g_avahi_pid, SIGTERM);
        waitpid(g_avahi_pid, nullptr, 0);
        g_avahi_pid = -1;
    }
}

void run_http_status_server(int http_port, Stats* stats) {
    int srv = ::socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) return;

    int one = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(static_cast<uint16_t>(http_port));

    if (::bind(srv, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0 || ::listen(srv, 8) < 0) {
        ::close(srv);
        return;
    }

    timeval tv{};
    tv.tv_sec = 1;
    setsockopt(srv, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    while (g_running.load()) {
        int cfd = ::accept(srv, nullptr, nullptr);
        if (cfd < 0) continue;

        char req[512];
        ssize_t n = ::recv(cfd, req, sizeof(req) - 1, 0);
        (void)n;

        std::string body = build_status_json(*stats) + "\n";
        std::ostringstream resp;
        resp << "HTTP/1.1 200 OK\r\n"
             << "Content-Type: application/json\r\n"
             << "Content-Length: " << body.size() << "\r\n"
             << "Connection: close\r\n\r\n"
             << body;
        std::string r = resp.str();
        write_all(cfd, reinterpret_cast<const uint8_t*>(r.data()), r.size());
        ::close(cfd);
    }

    ::close(srv);
}

struct AudioJob {
    std::vector<uint8_t> data;
    bool is_pcm;
    bool is_stereo;
};

class AudioWorker {
public:
    AudioWorker(lancam::AudioOutput& out, Stats& stats) : out_(out), stats_(stats) {
        thread_ = std::thread([this] { run(); });
    }

    ~AudioWorker() {
        {
            std::lock_guard<std::mutex> lk(mu_);
            stop_ = true;
        }
        cv_.notify_all();
        if (thread_.joinable()) thread_.join();
    }

    void push(std::vector<uint8_t>&& payload, bool is_pcm, bool is_stereo) {
        std::lock_guard<std::mutex> lk(mu_);
        // Cap audio queue at 12 packets (~250 ms max) so latency never drifts
        if (queue_.size() >= 12) {
            queue_.pop_front();
            std::lock_guard<std::mutex> slk(stats_.mu);
            stats_.dropped_frames++;
        }
        queue_.push_back(AudioJob{std::move(payload), is_pcm, is_stereo});
        cv_.notify_one();
    }

private:
    void run() {
        while (true) {
            AudioJob job;
            {
                std::unique_lock<std::mutex> lk(mu_);
                cv_.wait(lk, [this] { return stop_ || !queue_.empty(); });
                if (stop_ && queue_.empty()) break;
                job = std::move(queue_.front());
                queue_.pop_front();
            }
            bool ok = out_.handle_packet(job.data.data(), job.data.size(), job.is_pcm, job.is_stereo);
            std::lock_guard<std::mutex> slk(stats_.mu);
            stats_.audio_active = ok;
            if (ok) stats_.total_audio_frames++;
        }
    }

    lancam::AudioOutput& out_;
    Stats& stats_;
    std::mutex mu_;
    std::condition_variable cv_;
    std::deque<AudioJob> queue_;
    bool stop_ = false;
    std::thread thread_;
};

void print_usage(const char* argv0) {
    std::cout << "Usage: " << argv0 << " [options]\n"
              << "  --port <port>          TCP listen port (default: 5942)\n"
              << "  --http-port <port>     Local HTTP /status port (default: 5943)\n"
              << "  --device <path>        V4L2 loopback device (repeatable, default: /dev/video10 /dev/video11)\n"
              << "  --width <px>           Output canvas width (default: 1920)\n"
              << "  --height <px>          Output canvas height (default: 1080)\n"
              << "  --fit <contain|cover>  Aspect ratio fitting mode (default: contain)\n"
              << "  --audio-sink <name>    PulseAudio/PipeWire sink name (default: lancam_mic)\n"
              << "  --no-mdns              Disable Avahi _lancam._tcp service announcement\n";
}

} // namespace

int main(int argc, char** argv) {
    int port = 5942;
    int http_port = 5943;
    int width = 1920;
    int height = 1080;
    lancam::FitMode fit_mode = lancam::FitMode::Contain;
    std::vector<std::string> devices;
    std::string audio_sink = "lancam_mic";
    bool enable_mdns = true;

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--port" && i + 1 < argc) {
            port = std::stoi(argv[++i]);
        } else if (arg == "--http-port" && i + 1 < argc) {
            http_port = std::stoi(argv[++i]);
        } else if (arg == "--device" && i + 1 < argc) {
            devices.emplace_back(argv[++i]);
        } else if (arg == "--width" && i + 1 < argc) {
            width = std::stoi(argv[++i]);
        } else if (arg == "--height" && i + 1 < argc) {
            height = std::stoi(argv[++i]);
        } else if (arg == "--fit" && i + 1 < argc) {
            std::string f = argv[++i];
            fit_mode = (f == "cover") ? lancam::FitMode::Cover : lancam::FitMode::Contain;
        } else if (arg == "--audio-sink" && i + 1 < argc) {
            audio_sink = argv[++i];
        } else if (arg == "--no-mdns") {
            enable_mdns = false;
        } else if (arg == "-h" || arg == "--help") {
            print_usage(argv[0]);
            return 0;
        }
    }

    if (devices.empty()) {
        devices = {"/dev/video10", "/dev/video11"};
    }

    std::signal(SIGINT, handle_signal);
    std::signal(SIGTERM, handle_signal);
    std::signal(SIGPIPE, SIG_IGN);

    lancam::V4L2Output v4l2;
    if (!v4l2.open_devices(devices, width, height)) {
        std::cerr << "[fatal] No V4L2 loopback devices could be opened. Is v4l2loopback loaded?\n";
        return 1;
    }

    lancam::AudioOutput audio_out(audio_sink);
    audio_out.init();

    Stats stats;
    stats.v4l2_devices = v4l2.active_paths();
    stats.audio_active = audio_out.is_active();

    AudioWorker audio_worker(audio_out, stats);

    int listen_fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        std::cerr << "[fatal] socket() failed\n";
        return 1;
    }

    int one = 1;
    setsockopt(listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = INADDR_ANY;
    addr.sin_port = htons(static_cast<uint16_t>(port));

    if (::bind(listen_fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        std::cerr << "[fatal] bind(:" << port << ") failed: " << std::strerror(errno) << "\n";
        ::close(listen_fd);
        return 1;
    }

    if (::listen(listen_fd, 4) < 0) {
        std::cerr << "[fatal] listen() failed\n";
        ::close(listen_fd);
        return 1;
    }

    timeval accept_tv{};
    accept_tv.tv_sec = 1;
    setsockopt(listen_fd, SOL_SOCKET, SO_RCVTIMEO, &accept_tv, sizeof(accept_tv));

    if (enable_mdns) {
        start_avahi_publisher(port);
    }

    std::thread http_thread(run_http_status_server, http_port, &stats);

    std::cout << "[lancam] Listening on 0.0.0.0:" << port
              << " (status HTTP: http://127.0.0.1:" << http_port << "/status)\n";

    lancam::VideoDecoder decoder(width, height, fit_mode);
    std::vector<uint8_t> yuyv_frame(static_cast<size_t>(width) * height * 2);
    std::vector<uint8_t> payload;
    payload.reserve(512 * 1024);

    while (g_running.load()) {
        sockaddr_in cli_addr{};
        socklen_t cli_len = sizeof(cli_addr);
        int client_fd = ::accept(listen_fd, reinterpret_cast<sockaddr*>(&cli_addr), &cli_len);
        if (client_fd < 0) {
            continue;
        }

        char ip_buf[INET_ADDRSTRLEN] = {};
        inet_ntop(AF_INET, &cli_addr.sin_addr, ip_buf, sizeof(ip_buf));
        std::cout << "[lancam] Client connected from " << ip_buf << "\n";

        configure_low_latency_socket(client_fd);
        decoder.reset();

        {
            std::lock_guard<std::mutex> lk(stats.mu);
            stats.connected = true;
            stats.client_ip = ip_buf;
            stats.rx_fps = 0.0;
            stats.rx_video_mbps = 0.0;
            stats.rx_audio_kbps = 0.0;
            stats.decode_ms = 0.0;
            stats.dropped_frames = 0;
        }

        auto win_start = std::chrono::steady_clock::now();
        uint64_t win_video_frames = 0;
        uint64_t win_video_bytes = 0;
        uint64_t win_audio_bytes = 0;
        double ema_decode_ms = 0.0;

        uint8_t hdr_buf[lancam::HEADER_SIZE];
        while (g_running.load()) {
            if (!read_exact(client_fd, hdr_buf, lancam::HEADER_SIZE)) {
                break;
            }
#ifdef TCP_QUICKACK
            int qa = 1;
            setsockopt(client_fd, IPPROTO_TCP, TCP_QUICKACK, &qa, sizeof(qa));
#endif
            lancam::PacketHeader hdr{};
            if (!lancam::parse_header(hdr_buf, hdr)) {
                std::cerr << "[lancam] Invalid packet header from " << ip_buf << ", closing.\n";
                break;
            }

            payload.resize(hdr.payload_len);
            if (hdr.payload_len > 0 && !read_exact(client_fd, payload.data(), hdr.payload_len)) {
                break;
            }

            switch (hdr.type) {
                case lancam::PacketType::HelloConfig: {
                    std::string cfg(reinterpret_cast<const char*>(payload.data()), payload.size());
                    std::cout << "[lancam] Client config: " << cfg << "\n";
                    std::lock_guard<std::mutex> lk(stats.mu);
                    stats.client_config = std::move(cfg);
                    break;
                }

                case lancam::PacketType::VideoFrame: {
                    bool is_hevc = (hdr.flags & lancam::VIDEO_FLAG_HEVC) != 0;
                    double dec_ms = 0.0;
                    win_video_bytes += hdr.payload_len + lancam::HEADER_SIZE;

                    if (decoder.decode_and_convert(payload.data(), payload.size(), is_hevc, yuyv_frame, dec_ms)) {
                        v4l2.write_frame(yuyv_frame.data(), yuyv_frame.size());
                        win_video_frames++;
                        ema_decode_ms = (ema_decode_ms <= 0.001) ? dec_ms : (ema_decode_ms * 0.85 + dec_ms * 0.15);

                        std::lock_guard<std::mutex> lk(stats.mu);
                        stats.total_video_frames++;
                        stats.decode_ms = ema_decode_ms;
                        stats.src_width = decoder.src_width();
                        stats.src_height = decoder.src_height();
                        stats.video_codec = is_hevc ? "hevc" : "h264";
                    }
                    break;
                }

                case lancam::PacketType::AudioFrame: {
                    bool is_pcm = (hdr.flags & lancam::AUDIO_FLAG_PCM_S16LE) != 0;
                    bool is_stereo = (hdr.flags & lancam::AUDIO_FLAG_STEREO) != 0;
                    win_audio_bytes += hdr.payload_len + lancam::HEADER_SIZE;

                    std::vector<uint8_t> audio_copy(payload.begin(), payload.end());
                    audio_worker.push(std::move(audio_copy), is_pcm, is_stereo);
                    break;
                }

                case lancam::PacketType::Ping: {
                    if (payload.size() >= 8) {
                        uint64_t t_send_us = lancam::read_be64(payload.data());
                        std::string pong_json = build_status_json(stats, t_send_us, true);
                        uint8_t out_hdr[lancam::HEADER_SIZE];
                        lancam::encode_header(out_hdr,
                                              lancam::PacketType::PongStats,
                                              0,
                                              hdr.seq,
                                              hdr.timestamp_ms,
                                              static_cast<uint32_t>(pong_json.size()));
                        std::vector<uint8_t> pkt_out(lancam::HEADER_SIZE + pong_json.size());
                        std::memcpy(pkt_out.data(), out_hdr, lancam::HEADER_SIZE);
                        std::memcpy(pkt_out.data() + lancam::HEADER_SIZE, pong_json.data(), pong_json.size());
                        write_all(client_fd, pkt_out.data(), pkt_out.size());
                    }
                    break;
                }

                default:
                    break;
            }

            auto now = std::chrono::steady_clock::now();
            double elapsed = std::chrono::duration<double>(now - win_start).count();
            if (elapsed >= 0.5) {
                double fps = win_video_frames / elapsed;
                double v_mbps = (win_video_bytes * 8.0) / (elapsed * 1e6);
                double a_kbps = (win_audio_bytes * 8.0) / (elapsed * 1e3);
                {
                    std::lock_guard<std::mutex> lk(stats.mu);
                    stats.rx_fps = fps;
                    stats.rx_video_mbps = v_mbps;
                    stats.rx_audio_kbps = a_kbps;
                }
                win_start = now;
                win_video_frames = 0;
                win_video_bytes = 0;
                win_audio_bytes = 0;
            }
        }

        ::close(client_fd);
        std::cout << "[lancam] Client disconnected (" << ip_buf << ")\n";
        v4l2.write_standby_frame();

        {
            std::lock_guard<std::mutex> lk(stats.mu);
            stats.connected = false;
            stats.client_ip.clear();
            stats.rx_fps = 0.0;
            stats.rx_video_mbps = 0.0;
            stats.rx_audio_kbps = 0.0;
            stats.decode_ms = 0.0;
        }
    }

    ::close(listen_fd);
    stop_avahi_publisher();
    if (http_thread.joinable()) http_thread.join();
    v4l2.close_all();
    audio_out.close();
    std::cout << "[lancam] Shutdown complete.\n";
    return 0;
}
