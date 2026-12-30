// Private ACNL iOS host: 3DS-style layout, touch controls, GameController, debug script. GPL-2.0-or-later.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <QuartzCore/CAMetalLayer.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <sstream>
#include <thread>
#include "common/file_util.h"
#include "common/logging/backend.h"
#include "common/logging/filter.h"
#include "common/param_package.h"
#include "core/core.h"
#include "core/frontend/emu_window.h"
#include "core/arm/recomp/os/os_host_input.h"
#include "core/arm/recomp/os/os_paths.h"
#include "acnl_settings/settings.h"
#include "acnl_video/gpu.h"
#include "acnl_video/renderer_base.h"
#include "acnl_video/rasterizer_interface.h"
#include "gpu_probe.h"

// ---------------------------------------------------------------- input state shared with the core
namespace IOSInput {
enum Source { Touch, Pad, Script, NumSources };
using NB = Settings::NativeButton::Values;
static std::array<std::array<std::atomic<bool>, Settings::NativeButton::NumButtons>, NumSources> buttons{};
struct Stick { std::atomic<float> x{0}, y{0}; };
static std::array<std::array<Stick, Settings::NativeAnalog::NumAnalogs>, NumSources> sticks{};

static bool Pressed(int code) {
    for (auto& s : buttons) if (s[code].load()) return true;
    return false;
}
class Button final : public HostInput::ButtonDevice {
public:
    explicit Button(int c) : code(c) {}
    bool GetStatus() const override { return code >= 0 && code < Settings::NativeButton::NumButtons && Pressed(code); }
private:
    int code;
};
class Analog final : public HostInput::AnalogDevice {
public:
    explicit Analog(int c) : code(c) {}
    std::tuple<float, float> GetStatus() const override {
        float x = 0, y = 0;
        for (auto& s : sticks) { // the strongest source wins
            const float sx = s[code].x.load(), sy = s[code].y.load();
            if (sx * sx + sy * sy > x * x + y * y) { x = sx; y = sy; }
        }
        return {x, y};
    }
private:
    int code;
};
struct ButtonFactory final : HostInput::Factory<HostInput::ButtonDevice> {
    std::unique_ptr<HostInput::ButtonDevice> Create(const Common::ParamPackage& p) override {
        return std::make_unique<Button>(p.Get("code", -1));
    }
};
struct AnalogFactory final : HostInput::Factory<HostInput::AnalogDevice> {
    std::unique_ptr<HostInput::AnalogDevice> Create(const Common::ParamPackage& p) override {
        return std::make_unique<Analog>(std::clamp(p.Get("code", 0), 0, Settings::NativeAnalog::NumAnalogs - 1));
    }
};
static void Register() {
    HostInput::RegisterFactory<HostInput::ButtonDevice>("ios", std::make_shared<ButtonFactory>());
    HostInput::RegisterFactory<HostInput::AnalogDevice>("ios", std::make_shared<AnalogFactory>());
    auto& profile = Settings::values.current_input_profile;
    for (int i = 0; i < Settings::NativeButton::NumButtons; ++i) profile.buttons[i] = "engine:ios,code:" + std::to_string(i);
    for (int i = 0; i < Settings::NativeAnalog::NumAnalogs; ++i) profile.analogs[i] = "engine:ios,code:" + std::to_string(i);
    profile.motion_device = "engine:null";
    profile.touch_device = "engine:emu_window";
}
} // namespace IOSInput

// ---------------------------------------------------------------- layout (points, then pixels)
struct HostLayout {
    CGRect top, bottom, lButton, rButton, circlePad, dpad, abxy, start, select, home;
    bool threeDS = false; // hinge split (Duo style) rather than the flat fallback
};
static HostLayout ComputeWideLayout(CGSize size, UIEdgeInsets safe) {
    // Landscape / wide sizes: both screens stacked in a centre column, the controls in the side columns.
    HostLayout L{};
    const CGFloat W = size.width, H = size.height;
    const CGFloat left = safe.left + 8, right = W - safe.right - 8, top = safe.top + 6, bottom = H - safe.bottom - 6;
    const CGFloat colW = std::min<CGFloat>(150, std::max<CGFloat>(104, (right - left) * 0.2));
    const CGFloat cl = left + colW + 8, cr = right - colW - 8, avail_h = bottom - top - 8;
    // top 5:3 and bottom 4:3 at the same height scale as the 3DS (240 px tall each): heights th + bh = avail_h
    CGFloat th = avail_h * 0.5, bh = avail_h * 0.5;
    CGFloat tw = th * 5 / 3;
    if (tw > cr - cl) { tw = cr - cl; th = tw * 3 / 5; bh = th; }
    const CGFloat bw = bh * 4 / 3;
    const CGFloat y0 = top + (avail_h - th - bh) / 2;
    L.top = CGRectMake(std::round((cl + cr - tw) / 2), std::round(y0), std::round(tw), std::round(th));
    L.bottom = CGRectMake(std::round((cl + cr - bw) / 2), std::round(y0 + th + 8), std::round(bw), std::round(bh));
    const CGFloat d = std::min<CGFloat>({colW - 8, 112, (bottom - top - 34 - 40 - 24) / 2});
    const CGFloat cx = left + colW / 2, rx = right - colW / 2;
    L.lButton = CGRectMake(left, top, std::min<CGFloat>(88, colW), 34);
    L.rButton = CGRectMake(right - std::min<CGFloat>(88, colW), top, std::min<CGFloat>(88, colW), 34);
    const CGFloat mid = (top + 40 + bottom) / 2;
    L.circlePad = CGRectMake(cx - d / 2, mid - d - 6, d, d);
    L.dpad = CGRectMake(cx - d / 2, mid + 6, d, d);
    L.abxy = CGRectMake(rx - d / 2, mid - d - 6, d, d);
    L.start = CGRectMake(rx - 34, mid + 10, 68, 26);
    L.select = CGRectMake(rx - 34, mid + 42, 68, 26);
    L.home = CGRectMake(rx - 30, std::min(bottom - 32, mid + 76), 60, 32);
    return L;
}
static HostLayout ComputeLayout(CGSize size, UIEdgeInsets safe, bool hingeSplit) {
    if (!hingeSplit && size.width > size.height * 1.15) return ComputeWideLayout(size, safe);
    HostLayout L{};
    const CGFloat W = size.width, H = size.height;
    const CGFloat left = safe.left + 8, right = W - safe.right - 8, top = safe.top + 4, bottom = H - safe.bottom - 6;
    L.threeDS = hingeSplit;
    CGFloat split; // y where the lower half (touch screen and controls) begins
    if (hingeSplit) {
        split = H / 2; // the Duo's hinge runs across the middle of its inner screen
        // (next to the hinge the picture is far from the rounded corners the side insets account for)
        const CGFloat hl = std::max<CGFloat>(10, safe.left * 0.35), hr = W - std::max<CGFloat>(10, safe.right * 0.35);
        const CGFloat avail_h = split - 10 - top, avail_w = hr - hl;
        CGFloat tw = std::min(avail_w, avail_h * 5 / 3), th = tw * 3 / 5;
        L.top = CGRectMake(std::round((W - tw) / 2), std::round(split - 10 - th), std::round(tw), std::round(th));
        split += 10;
    } else {
        const CGFloat tw = right - left, th = tw * 3 / 5;
        L.top = CGRectMake(left, top, tw, std::round(th));
        split = top + th + 10;
    }
    const CGFloat lrH = 34, homeH = 40;
    // The lower half's sides: the side safe insets of these panels come from the rounded display corners, which
    // the middle of the lower half is clear of; only the very bottom (home) keeps the full safe inset.
    const CGFloat lleft = std::max<CGFloat>(10, safe.left * 0.35), lright = W - std::max<CGFloat>(10, safe.right * 0.35);
    L.lButton = CGRectMake(lleft, split, 88, lrH);
    L.rButton = CGRectMake(lright - 88, split, 88, lrH);
    const CGFloat region_top = split + lrH + 6, region_bottom = bottom - homeH - 6;
    const CGFloat colW = std::max<CGFloat>(100, (lright - lleft) * 0.2);
    CGFloat bw = std::min((lright - lleft) - 2 * colW - 12, (region_bottom - region_top) * 4 / 3);
    const bool columns = bw >= (lright - lleft) * 0.45;
    if (columns) { // 3DS: the touch screen between the two control columns
        const CGFloat bh = bw * 3 / 4;
        L.bottom = CGRectMake(std::round((W - bw) / 2), std::round(region_top + (region_bottom - region_top - bh) / 2),
                              std::round(bw), std::round(bh));
        const CGFloat cx = lleft + colW / 2, rx = lright - colW / 2;
        const CGFloat d = std::min<CGFloat>({colW - 10, 112, (region_bottom - region_top - 12) / 2});
        const CGFloat midY = (region_top + region_bottom) / 2;
        L.circlePad = CGRectMake(cx - d / 2, midY - d - 6, d, d);
        L.dpad = CGRectMake(cx - d / 2, midY + 6, d, d);
        L.abxy = CGRectMake(rx - d / 2, midY - d - 6, d, d);
        L.start = CGRectMake(rx - 34, midY + 14, 68, 26);
        L.select = CGRectMake(rx - 34, midY + 48, 68, 26);
    } else { // narrow flat phone: the touch screen, then the controls under it
        bw = std::min(lright - lleft - 40, (region_bottom - region_top) * 0.55 * 4 / 3);
        const CGFloat bh = bw * 3 / 4;
        L.bottom = CGRectMake(std::round((W - bw) / 2), region_top, std::round(bw), std::round(bh));
        const CGFloat ctop = CGRectGetMaxY(L.bottom) + 10, d = std::min<CGFloat>(112, (region_bottom - ctop) / 2 - 6);
        L.circlePad = CGRectMake(lleft + 6, ctop, d, d);
        L.dpad = CGRectMake(lleft + 6, ctop + d + 8, d, d);
        L.abxy = CGRectMake(lright - 6 - d, ctop, d, d);
        L.start = CGRectMake(lright - 6 - d / 2 - 34, ctop + d + 14, 68, 26);
        L.select = CGRectMake(lright - 6 - d / 2 - 34, ctop + d + 48, 68, 26);
    }
    L.home = CGRectMake(W / 2 - 30, bottom - homeH + 4, 60, homeH - 8);
    return L;
}

// ---------------------------------------------------------------- the core's window
class IOSWindow final : public Frontend::EmuWindow {
public:
    IOSWindow(CAMetalLayer* layer, unsigned w, unsigned h, const HostLayout& L, CGFloat scale) {
        window_info.type = Frontend::WindowSystemType::MacOS; // Metal WSI, also valid on iOS
        window_info.render_surface = (__bridge void*)layer;
        Apply(w, h, L, scale);
    }
    // Called by the renderer once a frame (core thread): a new size or layout from the main thread takes effect here;
    // the Vulkan renderer then sees the new framebuffer size and recreates its frame image and swapchain.
    void PollEvents() override {
        std::scoped_lock lock{mutex};
        if (pending) { pending = false; Apply(pw, ph, pl, ps); }
    }
    void Request(unsigned w, unsigned h, const HostLayout& L, CGFloat scale) {
        std::scoped_lock lock{mutex};
        pending = true; pw = w; ph = h; pl = L; ps = scale;
    }
    CGRect BottomPixels() {
        std::scoped_lock lock{mutex};
        return bottom_px;
    }
    std::unique_ptr<Frontend::GraphicsContext> CreateSharedContext() const override {
        return std::make_unique<Frontend::GraphicsContext>();
    }
private:
    void Apply(unsigned w, unsigned h, const HostLayout& L, CGFloat s) {
        auto& v = Settings::values;
        v.layout_option = Settings::LayoutOption::CustomLayout;
        v.custom_top_x = u16(L.top.origin.x * s); v.custom_top_y = u16(L.top.origin.y * s);
        v.custom_top_width = u16(L.top.size.width * s); v.custom_top_height = u16(L.top.size.height * s);
        v.custom_bottom_x = u16(L.bottom.origin.x * s); v.custom_bottom_y = u16(L.bottom.origin.y * s);
        v.custom_bottom_width = u16(L.bottom.size.width * s); v.custom_bottom_height = u16(L.bottom.size.height * s);
        bottom_px = CGRectMake(L.bottom.origin.x * s, L.bottom.origin.y * s, L.bottom.size.width * s, L.bottom.size.height * s);
        if (w != applied_w || h != applied_h) {
            fprintf(stderr, "HOST framebuffer %ux%u -> %ux%u\n", applied_w, applied_h, w, h);
            applied_w = w; applied_h = h;
        }
        UpdateCurrentFramebufferLayout(w, h, false);
    }
    std::mutex mutex;
    bool pending = false;
    unsigned pw = 0, ph = 0, applied_w = 0, applied_h = 0;
    HostLayout pl{};
    CGFloat ps = 1;
    CGRect bottom_px{};
};
static IOSWindow* g_window = nullptr;
static std::atomic<bool> stop{false};
static std::atomic<bool> running{false};

// ---------------------------------------------------------------- pause / resume (background, interruptions)
// The main thread asks for a pause and waits (bounded) until the core thread has stopped running the game and the
// GPU is idle: iOS does not allow GPU work from a background app. Resume lets the core loop continue.
namespace Pause {
static std::mutex mutex;
static std::condition_variable cv;
static bool requested = false; // guarded by mutex
static bool idle = false;      // the core thread is parked and the GPU drained (guarded by mutex)
static void Request(const char* why) {
    std::unique_lock lock{mutex};
    if (!requested) fprintf(stderr, "HOST pause requested (%s)\n", why);
    requested = true;
    if (!running || idle) return;
    cv.wait_for(lock, std::chrono::milliseconds(2500), [] { return idle || !running; });
    fprintf(stderr, "HOST pause %s\n", idle ? "reached: core parked, GPU idle" : "NOT confirmed within 2.5 s");
}
static void Resume(const char* why) {
    std::scoped_lock lock{mutex};
    if (requested) fprintf(stderr, "HOST resume (%s)\n", why);
    requested = false;
    cv.notify_all();
}
} // namespace Pause

// Audio: Simulator runs stay silent (so they do not make noise on the build Mac); a device plays sound except while paused.
#if TARGET_OS_SIMULATOR
static constexpr bool base_muted = true;
#else
static constexpr bool base_muted = false;
#endif

// ---------------------------------------------------------------- the save: backups, import, export
// The game's save archive (00000001) and its format record live in DataDir(); the recomp writes a file there whole
// when the game commits its save. The host never writes into it except for an explicit import.
namespace Saves {
namespace fs = std::filesystem;
static constexpr int keep_backups = 10;
static fs::path DataDir(const fs::path& docs) {
    return docs / "runtime/sdmc/Nintendo 3DS/00000000000000000000000000000000/00000000000000000000000000000000/"
                  "title/00040000/00086300/data";
}
static std::string Stamp() {
    char b[32];
    const std::time_t t = std::time(nullptr);
    std::strftime(b, sizeof b, "%Y%m%d-%H%M%S", std::localtime(&t));
    return b;
}
static std::string Digest(const fs::path& dir) { // content identity: names and bytes, FNV-1a
    std::uint64_t h = 1469598103934665603ull;
    std::vector<fs::path> files;
    std::error_code ec;
    for (auto it = fs::recursive_directory_iterator(dir, ec); !ec && it != fs::recursive_directory_iterator(); it.increment(ec))
        if (it->is_regular_file()) files.push_back(it->path());
    std::sort(files.begin(), files.end());
    static char buf[65536];
    for (auto& f : files) {
        for (char c : fs::relative(f, dir).string()) h = (h ^ u8(c)) * 1099511628211ull;
        std::ifstream in(f, std::ios::binary);
        while (in.read(buf, sizeof buf) || in.gcount())
            for (std::streamsize i = 0; i < in.gcount(); ++i) h = (h ^ u8(buf[i])) * 1099511628211ull;
    }
    char out[24];
    std::snprintf(out, sizeof out, "%016llx", (unsigned long long)h);
    return out;
}
// Copies the save folder to Documents/Save Backups/<time>-<why>/ unless the newest backup holds the same bytes;
// keeps the newest keep_backups.
static void Backup(const fs::path& docs, const char* why) {
    const fs::path data = DataDir(docs), root = docs / "Save Backups";
    std::error_code ec;
    if (!fs::exists(data / "00000001/garden_plus.dat", ec)) return;
    fs::create_directories(root, ec);
    std::vector<fs::path> old;
    for (auto& e : fs::directory_iterator(root, ec)) if (e.is_directory()) old.push_back(e.path());
    std::sort(old.begin(), old.end());
    if (!old.empty() && Digest(old.back()) == Digest(data)) {
        fprintf(stderr, "HOST save backup skipped (%s): unchanged since %s\n", why, old.back().filename().c_str());
        return;
    }
    const fs::path dest = root / (Stamp() + "-" + why);
    fs::copy(data, dest, fs::copy_options::recursive, ec);
    if (ec) { fprintf(stderr, "HOST save backup FAILED: %s\n", ec.message().c_str()); fs::remove_all(dest, ec); return; }
    old.push_back(dest);
    while (old.size() > size_t(keep_backups)) { fs::remove_all(old.front(), ec); old.erase(old.begin()); }
    fprintf(stderr, "HOST save backup %s (%zu kept)\n", dest.filename().c_str(), old.size());
}
// Documents/Import Save/ holding the exported files (garden_plus.dat ...): the current save is backed up first, then
// replaced, and the folder is renamed so it is imported once. Without that folder an existing save is never touched.
static void Import(const fs::path& docs) {
    const fs::path in = docs / "Import Save", data = DataDir(docs);
    std::error_code ec;
    if (!fs::exists(in / "garden_plus.dat", ec)) return;
    Backup(docs, "before-import");
    fs::create_directories(data, ec);
    const fs::path meta = data / "00000001.metadata";
    if (!fs::exists(meta, ec)) { // the archive's format record, as the game writes it when it formats its save
        static const char m[16] = {0, 0, 4, 0, 1, 0, 0, 0, 0x10, 0, 0, 0, 1, 0, 0, 0};
        std::ofstream(meta, std::ios::binary).write(m, sizeof m);
    }
    const fs::path tmp = data / "00000001.importing";
    fs::remove_all(tmp, ec);
    fs::create_directories(tmp, ec);
    for (auto& e : fs::directory_iterator(in, ec))
        if (e.is_regular_file() && e.path().filename().string()[0] != '.')
            fs::copy_file(e.path(), tmp / e.path().filename(), ec);
    if (ec) { fprintf(stderr, "HOST save import FAILED: %s\n", ec.message().c_str()); fs::remove_all(tmp, ec); return; }
    fs::remove_all(data / "00000001", ec);
    fs::rename(tmp, data / "00000001", ec);
    fs::rename(in, docs / ("Import Save (imported " + Stamp() + ")"), ec);
    fprintf(stderr, "HOST save imported\n");
}
static void WriteReadme(const fs::path& docs) {
    std::ofstream(docs / "README.txt") <<
        "ACNL (private iOS build)\n\n"
        "Game files (your own, decrypted; copy them here with Finder > iPhone > Files):\n"
        "  game.cci                  original New Leaf USA, 0004000000086300\n"
        "  game.cci.update.cia       its update v6.3.0, 0004000E00086300\n"
        "  game.cci.update-romfs/    the update's RomFS, extracted (port/stage_game.py)\n\n"
        "Save:\n"
        "  Live save: runtime/sdmc/Nintendo 3DS/<zeros>/<zeros>/title/00040000/00086300/data/00000001/\n"
        "  Backups:   Save Backups/<date-time>-<reason>/ (at each launch when the save changed; newest 10 kept)\n"
        "  Import:    put garden_plus.dat and the other exported files in a folder named \"Import Save\" here and\n"
        "             relaunch; the current save is backed up first.\n";
}
} // namespace Saves

// ---------------------------------------------------------------- debug-only scripted input (Simulator only)
// Documents/input-script.txt, one step per line, seconds after the game loaded:
//   <t> <button> <hold>              Settings::NativeButton names: a b x y up down left right l r start select ... home
//   <t> touch <x> <y> <hold>         bottom-screen pixels (320x240) through the core's touch path
//   <t> stick <x> <y> <hold>         circle pad, -1..1
//   <t> orient portrait|landscape    asks the scene for that orientation (a real window size change)
static void RequestOrientation(bool landscape);
static void RunScript(std::string path) {
#if TARGET_OS_SIMULATOR
    std::ifstream in(path);
    if (!in) return;
    static const char* names[] = {"a", "b", "x", "y", "up", "down", "left", "right", "l", "r", "start", "select",
                                  "debug", "gpio14", "zl", "zr", "home", "power"};
    const auto t0 = std::chrono::steady_clock::now();
    std::string line;
    while (!stop && std::getline(in, line)) {
        std::istringstream ls(line);
        double at = 0, hold = 0.2;
        std::string what;
        if (!(ls >> at >> what) || line[0] == '#') continue;
        std::this_thread::sleep_until(t0 + std::chrono::milliseconds(long(at * 1000)));
        if (what == "orient") {
            std::string o;
            ls >> o;
            fprintf(stderr, "SCRIPT %.1f orient %s\n", at, o.c_str());
            RequestOrientation(o == "landscape");
            continue;
        }
        if (what == "stick") { // stick <x> <y> <hold>: the circle pad, -1..1
            double x = 0, y = 0;
            ls >> x >> y >> hold;
            fprintf(stderr, "SCRIPT %.1f stick %.2f,%.2f %.2f\n", at, x, y, hold);
            auto& s = IOSInput::sticks[IOSInput::Script][Settings::NativeAnalog::CirclePad];
            s.x = float(x); s.y = float(y);
            std::this_thread::sleep_for(std::chrono::milliseconds(long(hold * 1000)));
            s.x = 0; s.y = 0;
            continue;
        }
        if (what == "touch") {
            double x = 0, y = 0;
            ls >> x >> y >> hold;
            const CGRect bottom_px = g_window->BottomPixels();
            const unsigned fx = unsigned(bottom_px.origin.x + x * bottom_px.size.width / 320);
            const unsigned fy = unsigned(bottom_px.origin.y + y * bottom_px.size.height / 240);
            fprintf(stderr, "SCRIPT %.1f touch %.0f,%.0f\n", at, x, y);
            g_window->TouchPressed(fx, fy);
            std::this_thread::sleep_for(std::chrono::milliseconds(long(hold * 1000)));
            g_window->TouchReleased();
            continue;
        }
        ls >> hold;
        for (int i = 0; i < Settings::NativeButton::NumButtons; ++i) {
            if (what != names[i]) continue;
            fprintf(stderr, "SCRIPT %.1f %s %.2f\n", at, names[i], hold);
            IOSInput::buttons[IOSInput::Script][i] = true;
            std::this_thread::sleep_for(std::chrono::milliseconds(long(hold * 1000)));
            IOSInput::buttons[IOSInput::Script][i] = false;
        }
    }
#endif
}

static void Run(CAMetalLayer* layer, unsigned w, unsigned h, HostLayout L, CGFloat scale, std::string root) {
    @autoreleasepool {
        FileUtil::SetUserPath(root + "/runtime/");
        Common::Log::Initialize("runtime.log");
        Common::Log::Filter filter;
        filter.ParseFilterString("*:Info");
        Common::Log::SetGlobalFilter(filter);
        Common::Log::Start();
        {
            const std::filesystem::path docs(root);
            Saves::WriteReadme(docs);
            Saves::Import(docs);         // only with an "Import Save" folder present
            Saves::Backup(docs, "launch"); // a copy of the save as it was before this session
        }
        Settings::values.graphics_api = Settings::GraphicsAPI::Vulkan;
        Settings::values.async_presentation = false; // presentation on the core thread: parking it stops all GPU work
        Settings::values.use_vsync = false;
        Settings::values.resolution_factor = 1;
        Settings::values.is_new_3ds = true;
        Settings::values.use_shader_jit = false;
        Settings::values.audio_muted = base_muted;
        Settings::values.bg_red = 0.09f; Settings::values.bg_green = 0.10f; Settings::values.bg_blue = 0.12f;
        Os::Paths::SetMods(0x0004000000086300ull, {});
        IOSInput::Register();
        IOSWindow window(layer, w, h, L, scale);
        g_window = &window;
        auto& system = Core::System::GetInstance();
        try {
            if (std::getenv("ACNL_GPU_PROBE")) { GPUProbe(); Common::Log::Stop(); return; }
            const auto result = system.Load(window, root + "/game.cci");
            fprintf(stderr, "HOST load=%u layout=%s %ux%u muted=%d\n", unsigned(result), L.threeDS ? "3ds" : "flat", w, h,
                    int(base_muted));
            if (result == Core::System::ResultStatus::Success) {
                running = true;
#if TARGET_OS_SIMULATOR
                std::thread(RunScript, root + "/input-script.txt").detach(); // debug-only scripted input
#endif
                system.RegisterCoreLoopThreadId();
                system.GPU().Renderer().Rasterizer()->LoadDefaultDiskResources(stop, nullptr);
                unsigned long ticks = 0;
                while (!stop) {
                    {
                        std::unique_lock lock{Pause::mutex};
                        if (Pause::requested) {
                            Settings::values.audio_muted = true;
                            lock.unlock();
                            system.GPU().Renderer().WaitIdle(); // nothing of ours left on the GPU
                            lock.lock();
                            Pause::idle = true;
                            fprintf(stderr, "HOST core parked after %lu loops\n", ticks);
                            Pause::cv.notify_all();
                            Pause::cv.wait(lock, [] { return !Pause::requested || stop.load(); });
                            Pause::idle = false;
                            Settings::values.audio_muted = base_muted;
                            fprintf(stderr, "HOST core running again at %lu loops\n", ticks);
                            continue;
                        }
                    }
                    auto r = system.RunLoop();
                    if (r != Core::System::ResultStatus::Success) {
                        fprintf(stderr, "HOST loop=%u %s\n", unsigned(r), system.GetStatusDetails().c_str());
                        break;
                    }
                    if (++ticks % 100000 == 0) fprintf(stderr, "HOST loops=%lu\n", ticks);
                }
                {
                    std::scoped_lock lock{Pause::mutex};
                    running = false;
                    Pause::cv.notify_all();
                }
                system.Shutdown();
            }
        } catch (const std::exception& e) { fprintf(stderr, "HOST exception: %s\n", e.what()); }
        g_window = nullptr;
        Common::Log::Stop();
    }
}

// ---------------------------------------------------------------- drawn controls (own artwork)
using NB = Settings::NativeButton::Values;
@interface ControlsView : UIView
@property(nonatomic) HostLayout hostLayout;
@property(nonatomic) CGFloat pixelScale;
@end
@implementation ControlsView {
    NSMapTable<UITouch*, NSNumber*>* _owners; // touch -> control id (button code, 100 = circle pad, 200 = screen)
    CGPoint _stick;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.backgroundColor = UIColor.clearColor;
        self.multipleTouchEnabled = YES;
        _owners = [NSMapTable strongToStrongObjectsMapTable];
    }
    return self;
}
static UIColor* Hex(unsigned v, CGFloat a = 1) {
    return [UIColor colorWithRed:((v >> 16) & 255) / 255.0 green:((v >> 8) & 255) / 255.0 blue:(v & 255) / 255.0 alpha:a];
}
static void Label(NSString* s, CGRect r, UIColor* c, CGFloat size) {
    NSMutableParagraphStyle* p = [NSMutableParagraphStyle new];
    p.alignment = NSTextAlignmentCenter;
    NSDictionary* a = @{NSFontAttributeName : [UIFont systemFontOfSize:size weight:UIFontWeightBold],
                        NSForegroundColorAttributeName : c, NSParagraphStyleAttributeName : p};
    CGSize ts = [s sizeWithAttributes:a];
    [s drawInRect:CGRectMake(r.origin.x, CGRectGetMidY(r) - ts.height / 2, r.size.width, ts.height) withAttributes:a];
}
- (bool)down:(int)code { return IOSInput::buttons[IOSInput::Touch][code].load(); }
- (void)pill:(CGRect)r text:(NSString*)t code:(int)code {
    UIBezierPath* p = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:r.size.height / 2];
    [([self down:code] ? Hex(0x5a6170) : Hex(0x2b2f37)) setFill];
    [p fill];
    [Hex(0x41464f) setStroke];
    p.lineWidth = 1.5;
    [p stroke];
    Label(t, r, Hex(0xc9ccd2), 12);
}
- (void)drawRect:(CGRect)rect {
    const HostLayout& L = _hostLayout;
    // body: a dark 3DS-style shell around both screens (screens left clear for the Metal layer underneath)
    UIBezierPath* clip = [UIBezierPath bezierPathWithRect:self.bounds];
    [clip appendPath:[UIBezierPath bezierPathWithRect:L.top]];
    [clip appendPath:[UIBezierPath bezierPathWithRect:L.bottom]];
    clip.usesEvenOddFillRule = YES;
    [Hex(0x1f2228) setFill];
    [clip fill];
    if (L.threeDS) { // lower half a shade darker, like the 3DS base, plus the hinge
        const CGFloat mid = self.bounds.size.height / 2;
        UIBezierPath* base = [UIBezierPath bezierPathWithRect:CGRectMake(0, mid, self.bounds.size.width, mid)];
        [base appendPath:[UIBezierPath bezierPathWithRect:L.bottom]];
        base.usesEvenOddFillRule = YES;
        [Hex(0x191b20) setFill];
        [base fill];
        [Hex(0x0d0e11) setFill];
        UIRectFill(CGRectMake(0, mid - 2, self.bounds.size.width, 4));
    }
    for (CGRect s : {L.top, L.bottom}) { // screen bezels
        UIBezierPath* b = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(s, -6, -6) cornerRadius:8];
        [b appendPath:[UIBezierPath bezierPathWithRect:s]];
        b.usesEvenOddFillRule = YES;
        [Hex(0x0b0c0f) setFill];
        [b fill];
    }
    [self pill:L.lButton text:@"L" code:NB::L];
    [self pill:L.rButton text:@"R" code:NB::R];
    [self pill:L.start text:@"START" code:NB::Start];
    [self pill:L.select text:@"SELECT" code:NB::Select];
    // home
    UIBezierPath* hp = [UIBezierPath bezierPathWithRoundedRect:L.home cornerRadius:8];
    [([self down:NB::Home] ? Hex(0x5a6170) : Hex(0x2b2f37)) setFill];
    [hp fill];
    UIBezierPath* house = [UIBezierPath bezierPath];
    const CGFloat hx = CGRectGetMidX(L.home), hy = CGRectGetMidY(L.home);
    [house moveToPoint:CGPointMake(hx - 8, hy)];
    [house addLineToPoint:CGPointMake(hx, hy - 8)];
    [house addLineToPoint:CGPointMake(hx + 8, hy)];
    [house appendPath:[UIBezierPath bezierPathWithRect:CGRectMake(hx - 5, hy, 10, 7)]];
    [Hex(0xc9ccd2) setStroke];
    house.lineWidth = 1.6;
    [house stroke];
    // circle pad
    UIBezierPath* well = [UIBezierPath bezierPathWithOvalInRect:L.circlePad];
    [Hex(0x0f1013) setFill];
    [well fill];
    const CGFloat r = L.circlePad.size.width * 0.32;
    const CGPoint c = CGPointMake(CGRectGetMidX(L.circlePad) + _stick.x * r * 0.6,
                                  CGRectGetMidY(L.circlePad) - _stick.y * r * 0.6);
    UIBezierPath* knob = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(c.x - r, c.y - r, 2 * r, 2 * r)];
    [Hex(0x9aa0a8) setFill];
    [knob fill];
    [Hex(0x6c7179) setStroke];
    knob.lineWidth = 2;
    [knob stroke];
    // d-pad: a plus
    const CGRect d = L.dpad;
    const CGFloat a = d.size.width / 3;
    struct Arm { CGRect r; int code; } arms[] = {
        {CGRectMake(d.origin.x + a, d.origin.y, a, a), NB::Up},
        {CGRectMake(d.origin.x + a, d.origin.y + 2 * a, a, a), NB::Down},
        {CGRectMake(d.origin.x, d.origin.y + a, a, a), NB::Left},
        {CGRectMake(d.origin.x + 2 * a, d.origin.y + a, a, a), NB::Right}};
    [Hex(0x2b2f37) setFill];
    UIRectFill(CGRectMake(d.origin.x + a, d.origin.y + a, a, a));
    for (const Arm& arm : arms) {
        [([self down:arm.code] ? Hex(0x5a6170) : Hex(0x2b2f37)) setFill];
        [[UIBezierPath bezierPathWithRoundedRect:arm.r cornerRadius:4] fill];
    }
    // A B X Y: the 3DS's diamond, coloured letters
    const CGRect f = L.abxy;
    const CGFloat b = f.size.width / 3;
    struct Face { CGRect r; int code; NSString* t; unsigned col; } faces[] = {
        {CGRectMake(f.origin.x + b, f.origin.y, b, b), NB::X, @"X", 0x3c7be0},
        {CGRectMake(f.origin.x, f.origin.y + b, b, b), NB::Y, @"Y", 0x3fb36a},
        {CGRectMake(f.origin.x + 2 * b, f.origin.y + b, b, b), NB::A, @"A", 0xe0483c},
        {CGRectMake(f.origin.x + b, f.origin.y + 2 * b, b, b), NB::B, @"B", 0xe8c33a}};
    for (const Face& face : faces) {
        UIBezierPath* p = [UIBezierPath bezierPathWithOvalInRect:CGRectInset(face.r, 2, 2)];
        [([self down:face.code] ? Hex(0x4a505c) : Hex(0x24272e)) setFill];
        [p fill];
        [Hex(0x3a3e46) setStroke];
        [p stroke];
        Label(face.t, face.r, Hex(face.col), b * 0.42);
    }
}
- (int)controlAt:(CGPoint)p {
    const HostLayout& L = _hostLayout;
    auto in = [&](CGRect r, CGFloat pad = 8) { return CGRectContainsPoint(CGRectInset(r, -pad, -pad), p); };
    if (CGRectContainsPoint(L.bottom, p)) return 200;
    if (in(L.circlePad)) return 100;
    if (in(L.lButton)) return NB::L;
    if (in(L.rButton)) return NB::R;
    if (in(L.start, 4)) return NB::Start;
    if (in(L.select, 4)) return NB::Select;
    if (in(L.home)) return NB::Home;
    if (in(L.dpad)) { // nearest arm from the centre
        const CGFloat dx = p.x - CGRectGetMidX(L.dpad), dy = p.y - CGRectGetMidY(L.dpad);
        return std::fabs(dx) > std::fabs(dy) ? (dx < 0 ? NB::Left : NB::Right) : (dy < 0 ? NB::Up : NB::Down);
    }
    if (in(L.abxy)) {
        const CGFloat dx = p.x - CGRectGetMidX(L.abxy), dy = p.y - CGRectGetMidY(L.abxy);
        return std::fabs(dx) > std::fabs(dy) ? (dx < 0 ? NB::Y : NB::A) : (dy < 0 ? NB::X : NB::B);
    }
    return -1;
}
- (void)screenTouch:(CGPoint)p began:(bool)began {
    if (!g_window || !running) return;
    const CGFloat s = _pixelScale;
    if (began) g_window->TouchPressed(unsigned(p.x * s), unsigned(p.y * s));
    else g_window->TouchMoved(unsigned(p.x * s), unsigned(p.y * s));
}
- (void)stickTo:(CGPoint)p {
    const CGRect c = _hostLayout.circlePad;
    CGFloat x = (p.x - CGRectGetMidX(c)) / (c.size.width / 2), y = -(p.y - CGRectGetMidY(c)) / (c.size.height / 2);
    const CGFloat m = std::hypot(x, y);
    if (m > 1) { x /= m; y /= m; }
    _stick = CGPointMake(x, y);
    IOSInput::sticks[IOSInput::Touch][Settings::NativeAnalog::CirclePad].x = float(x);
    IOSInput::sticks[IOSInput::Touch][Settings::NativeAnalog::CirclePad].y = float(y);
}
- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t : touches) {
        const CGPoint p = [t locationInView:self];
        const int id = [self controlAt:p];
        if (id < 0) continue;
        [_owners setObject:@(id) forKey:t];
        if (id == 200) [self screenTouch:p began:true];
        else if (id == 100) [self stickTo:p];
        else IOSInput::buttons[IOSInput::Touch][id] = true;
    }
    [self setNeedsDisplay];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t : touches) {
        NSNumber* owner = [_owners objectForKey:t];
        if (!owner) continue;
        const CGPoint p = [t locationInView:self];
        const int id = owner.intValue;
        if (id == 200) { [self screenTouch:p began:false]; continue; }
        if (id == 100) { [self stickTo:p]; continue; }
        const int now = [self controlAt:p]; // slide between d-pad arms / face buttons
        if (now >= 0 && now < 100 && now != id) {
            IOSInput::buttons[IOSInput::Touch][id] = false;
            IOSInput::buttons[IOSInput::Touch][now] = true;
            [_owners setObject:@(now) forKey:t];
        }
    }
    [self setNeedsDisplay];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t : touches) {
        NSNumber* owner = [_owners objectForKey:t];
        if (!owner) continue;
        const int id = owner.intValue;
        if (id == 200) { if (g_window) g_window->TouchReleased(); }
        else if (id == 100) { [self stickTo:CGPointMake(CGRectGetMidX(_hostLayout.circlePad), CGRectGetMidY(_hostLayout.circlePad))]; }
        else IOSInput::buttons[IOSInput::Touch][id] = false;
        [_owners removeObjectForKey:t];
    }
    [self setNeedsDisplay];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event { [self touchesEnded:touches withEvent:event]; }
@end

// ---------------------------------------------------------------- physical controllers (GameController)
static void BindController(GCController* controller) {
    GCExtendedGamepad* pad = controller.extendedGamepad;
    if (!pad) return;
    NSLog(@"ACNL controller connected: %@", controller.vendorName);
    // Positional mapping (3DS layout): east = A, south = B, north = X, west = Y
    pad.valueChangedHandler = ^(GCExtendedGamepad* g, GCControllerElement* element) {
        auto& b = IOSInput::buttons[IOSInput::Pad];
        b[NB::A] = g.buttonB.pressed;  b[NB::B] = g.buttonA.pressed;
        b[NB::X] = g.buttonY.pressed;  b[NB::Y] = g.buttonX.pressed;
        b[NB::Up] = g.dpad.up.pressed; b[NB::Down] = g.dpad.down.pressed;
        b[NB::Left] = g.dpad.left.pressed; b[NB::Right] = g.dpad.right.pressed;
        b[NB::L] = g.leftShoulder.pressed; b[NB::R] = g.rightShoulder.pressed;
        b[NB::ZL] = g.leftTrigger.pressed; b[NB::ZR] = g.rightTrigger.pressed;
        b[NB::Start] = g.buttonMenu.pressed; b[NB::Select] = g.buttonOptions ? g.buttonOptions.pressed : false;
        b[NB::Home] = g.buttonHome ? g.buttonHome.pressed : false;
        auto& s = IOSInput::sticks[IOSInput::Pad];
        s[Settings::NativeAnalog::CirclePad].x = g.leftThumbstick.xAxis.value;
        s[Settings::NativeAnalog::CirclePad].y = g.leftThumbstick.yAxis.value;
        s[Settings::NativeAnalog::CStick].x = g.rightThumbstick.xAxis.value;
        s[Settings::NativeAnalog::CStick].y = g.rightThumbstick.yAxis.value;
    };
}

// ---------------------------------------------------------------- view controller
@interface MetalView : UIView
@end
@implementation MetalView
+ (Class)layerClass { return CAMetalLayer.class; }
@end
@interface HostController : UIViewController
@end
@implementation HostController {
    MetalView* _metal;
    ControlsView* _controls;
    NSInteger _hinge; // UIHingeStatus (iOS 27.1+)
    bool _started;
}
- (void)loadView {
    UIView* root = [[UIView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    root.backgroundColor = Hex(0x17191e);
    _metal = [[MetalView alloc] initWithFrame:root.bounds];
    _metal.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _controls = [[ControlsView alloc] initWithFrame:root.bounds];
    _controls.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root addSubview:_metal];
    [root addSubview:_controls];
    self.view = root;
    if (@available(iOS 27.1, *)) {
        __weak HostController* weak = self;
        UIHingeInteraction* hinge = [[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction*, UIHingeInteractionUpdate* u) {
            HostController* me = weak;
            if (!me) return;
            me->_hinge = u.hinge ? NSInteger(u.hinge.status) : 0;
            NSLog(@"ACNL hinge status %ld", (long)me->_hinge);
            [me.view setNeedsLayout];
        }];
        [root addInteraction:hinge];
    }
    [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil queue:nil
                                                usingBlock:^(NSNotification* n) { BindController(n.object); }];
    for (GCController* c in GCController.controllers) BindController(c);
}
- (bool)hingeSplit {
    if (const char* forced = std::getenv("ACNL_LAYOUT")) return std::string(forced) == "3ds";
    // The 3DS layout whenever the Duo reports a hinge that is open at all; flat phones get the stacked fallback
    // unless the screen is wide enough for the 3DS proportions (aspect ratio of the Duo's panels).
    const CGSize s = self.view.bounds.size;
    if (s.width > s.height) return false; // landscape: the wide layout (screens in a centre column)
    if (_hinge == 2 /* partially open */ || _hinge == 3 /* fully open */) return true;
    return s.width / s.height > 0.6;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    const CGFloat scale = self.view.window.screen.scale ?: UIScreen.mainScreen.scale;
    const HostLayout L = ComputeLayout(self.view.bounds.size, self.view.safeAreaInsets, [self hingeSplit]);
    _controls.hostLayout = L;
    _controls.pixelScale = scale;
    [_controls setNeedsDisplay];
    CAMetalLayer* layer = (CAMetalLayer*)_metal.layer;
    layer.contentsScale = scale;
    const unsigned w = unsigned(self.view.bounds.size.width * scale), h = unsigned(self.view.bounds.size.height * scale);
    // The core picks this up on its next frame; the renderer then recreates its frame image and swapchain at w x h.
    if (g_window) g_window->Request(w, h, L, scale);
    if (_started) fprintf(stderr, "HOST relayout bounds=%.0fx%.0f layout=%s top=%s bottom=%s\n", self.view.bounds.size.width,
                          self.view.bounds.size.height, L.threeDS ? "3ds" : (w > h ? "wide" : "flat"),
                          NSStringFromCGRect(L.top).UTF8String, NSStringFromCGRect(L.bottom).UTF8String);
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_started) return;
    _started = true;
    NSString* root = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    std::string path(root.UTF8String);
    std::error_code ec;
    if (!std::filesystem::exists(path + "/game.cci", ec) || !std::filesystem::exists(path + "/game.cci.update.cia", ec) ||
        !std::filesystem::exists(path + "/game.cci.update-romfs", ec)) {
        Saves::WriteReadme(path);
        UILabel* note = [[UILabel alloc] initWithFrame:CGRectInset(self.view.bounds, 24, 120)];
        note.numberOfLines = 0;
        note.textAlignment = NSTextAlignmentCenter;
        note.textColor = Hex(0xc9ccd2);
        note.text = @"Game files missing.\n\nWith Finder (iPhone > Files > this app) copy in your own decrypted\n"
                    @"game.cci, game.cci.update.cia and the game.cci.update-romfs folder, then reopen the app.\n\n"
                    @"See README.txt there.";
        [self.view addSubview:note];
        fprintf(stderr, "HOST game files missing\n");
        return;
    }
    [self.view layoutIfNeeded];
    const CGFloat scale = self.view.window.screen.scale ?: UIScreen.mainScreen.scale;
    CAMetalLayer* layer = (CAMetalLayer*)_metal.layer;
    layer.contentsScale = scale;
    layer.drawableSize = CGSizeMake(self.view.bounds.size.width * scale, self.view.bounds.size.height * scale);
    const HostLayout L = _controls.hostLayout;
    fprintf(stderr, "HOST layout=%s bounds=%.0fx%.0f scale=%.0f safe=%.0f,%.0f top=%s bottom=%s\n", L.threeDS ? "3ds" : "flat",
            self.view.bounds.size.width, self.view.bounds.size.height, scale, self.view.safeAreaInsets.top,
            self.view.safeAreaInsets.bottom, NSStringFromCGRect(L.top).UTF8String, NSStringFromCGRect(L.bottom).UTF8String);
    const unsigned w = unsigned(layer.drawableSize.width), h = unsigned(layer.drawableSize.height);
    std::thread([layer, w, h, L, scale, path] { Run(layer, w, h, L, scale, path); }).detach();
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }
@end
static __weak UIWindowScene* g_scene = nil;
static void RequestOrientation(bool landscape) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindowScene* scene = g_scene;
        if (!scene) return;
        UIWindowSceneGeometryPreferencesIOS* prefs = [[UIWindowSceneGeometryPreferencesIOS alloc]
            initWithInterfaceOrientations:landscape ? UIInterfaceOrientationMaskLandscapeRight : UIInterfaceOrientationMaskPortrait];
        [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError* e) {
            fprintf(stderr, "HOST orientation request failed: %s\n", e.localizedDescription.UTF8String);
        }];
    });
}
@interface HostScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow* window;
@end
@implementation HostScene
- (void)scene:(UIScene*)scene willConnectToSession:(UISceneSession*)session options:(UISceneConnectionOptions*)options {
    g_scene = (UIWindowScene*)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene*)scene];
    self.window.rootViewController = [HostController new];
    [self.window makeKeyAndVisible];
}
// Pause on anything that takes the app out of the foreground (app switcher, Control Center, a call, background);
// the core is parked with the GPU idle before this returns. The save stays as the game last committed it.
- (void)sceneWillResignActive:(UIScene*)scene { Pause::Request("resign active"); }
- (void)sceneDidEnterBackground:(UIScene*)scene { Pause::Request("background"); }
- (void)sceneDidBecomeActive:(UIScene*)scene { Pause::Resume("active"); }
@end
@interface HostDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation HostDelegate
- (BOOL)application:(UIApplication*)app didFinishLaunchingWithOptions:(NSDictionary*)options { return YES; }
@end
int main(int argc, char** argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(HostDelegate.class)); }
}
