#!/usr/bin/env python3
"""Apply the iOS build changes to a clean ACNLRecomp checkout: apply.py <checkout>. Safe to re-run."""
import pathlib, shutil, sys

root = pathlib.Path(sys.argv[1])
here = pathlib.Path(__file__).parent


def sub(rel, old, new):
    p = root / rel
    s = p.read_text()
    normalized = new.replace("defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__)",
                             "(defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))")
    simulator_variant = new.replace('#if defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__)', '#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n#if TARGET_OS_SIMULATOR')
    legacy_simulator_variant = simulator_variant.replace('#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif', '#include <TargetConditionals.h>')
    if new in s or normalized in s or simulator_variant in s or legacy_simulator_variant in s:
        return
    assert s.count(old) == 1, f"{rel}: expected exactly one {old!r}"
    p.write_text(s.replace(old, new))


# std::to_chars for floats needs iOS 16.3
sub("CMakeLists.txt", 'set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0")', 'set(CMAKE_OSX_DEPLOYMENT_TARGET "17.0")')
# audio: RemoteIO instead of cubeb on iOS
sub("src/acnl_audio/CMakeLists.txt", "if (NOT ENABLE_CUBEB)", "if (NOT ENABLE_CUBEB AND NOT IOS)")
sub("src/acnl_audio/CMakeLists.txt", "    output.cpp\n", "    $<IF:$<BOOL:${IOS}>,output_ios.mm,output.cpp>\n")
sub("src/acnl_audio/CMakeLists.txt", "target_link_libraries(acnl_audio PRIVATE SoundTouch cubeb)",
    "if (IOS)\n    target_link_libraries(acnl_audio PRIVATE SoundTouch \"-framework AudioToolbox\" "
    "\"-framework AVFoundation\")\nelse()\n    target_link_libraries(acnl_audio PRIVATE SoundTouch cubeb)\nendif()")
shutil.copy(here / "src/acnl_audio/output_ios.mm", root / "src/acnl_audio/output_ios.mm")
# the key blob header is private to the upstream developer but listed as a source unconditionally
(root / "src/core/arm/recomp/os/os_default_keys.h").touch()
# AppKit refresh-rate query -> UIKit
mm = root / "src/common/apple_utils.mm"
s = mm.read_text()
if "TARGET_OS_IPHONE" not in s:
    a, b = s.index("float GetRefreshRate()"), s.index("int IsLowPowerModeEnabled()")
    s = s[:a] + """float GetRefreshRate() {
#if TARGET_OS_IPHONE
    return static_cast<float>(UIScreen.mainScreen.maximumFramesPerSecond);
#else
""" + s[a:b].split("{ // TODO: How does this handle multi-monitor? -OS\n", 1)[1].rsplit("}", 1)[0] + """#endif
}

""" + s[b:]
    s = s.replace("#import <Cocoa/Cocoa.h>", "#include <TargetConditionals.h>\n#if TARGET_OS_IPHONE\n"
                  "#import <UIKit/UIKit.h>\n#else\n#import <Cocoa/Cocoa.h>\n#endif")
    mm.write_text(s)
# builds without precompiled headers need the include the PCH used to bring
sub("src/acnl_video/renderer_base.cpp", '#include "acnl_settings/settings.h"\n',
    '#include "acnl_settings/settings.h"\n#include "common/logging/log.h"\n')
# SDL-only controller lookups are referenced even when SDL is off (the host does controllers itself on iOS)
p = root / "src/acnl_input/main.cpp"
s = p.read_text()
for name in ("GetControllerButtonBinds", "GetControllerAnalogBinds"):
    head = s.index(f"Common::ParamPackage {name}(")
    a = s.index('    if (engine == "sdl") {', head)
    b = s.index("    return {};\n}", a)
    if not s[:a].endswith("#ifdef HAVE_SDL2\n"):
        s = s[:a] + "#ifdef HAVE_SDL2\n" + s[a:b] + "#endif\n" + s[b:]
p.write_text(s)
# no JIT on iOS: the vertex-shader JIT is on by default and would fault; use the interpreter (the GPU path is unaffected)
sub("src/acnl_video/shader/shader.cpp", "#if CITRA_ARCH(x86_64) || CITRA_ARCH(arm64)\n    if (use_jit) {",
    "#if (CITRA_ARCH(x86_64) || CITRA_ARCH(arm64)) && !(defined(__APPLE__) && defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__))\n    if (use_jit) {")
# villager chat must not reach the network on iOS: no Anthropic HTTPS client, no loopback helper
IOS = "defined(__APPLE__) && defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__)"
NATIVE = "src/core/arm/recomp/native/"
api = root / NATIVE / "claude_api.cpp"
s = api.read_text()
if "villager chat is not part of the iOS build" not in s:
    api.write_text(f"""#if {IOS}
#include "core/arm/recomp/native/claude_api.h"
namespace Native {{
ApiReply ClaudeApiPost(const std::string&, const std::string&, const std::string&) {{
    ApiReply out;
    out.error = "villager chat is not part of the iOS build";
    return out;
}}
}} // namespace Native
#else
{s}#endif
""")
sub(NATIVE + "villager_chat.cpp", "int ConnectHelper() {\n",
    f"int ConnectHelper() {{\n#if {IOS}\n    return -1;\n#endif\n")
# This private build targets original New Leaf + update, NOT upstream's fixed addresses.
# ALL_OFF is insufficient: upstream still installs FtrLimitOnly and resets/allocates the mod arena.
sub(NATIVE + "native.cpp", "void InstallAll() {\n", "void InstallAll() {\n#if " + IOS + "\n    LOG_INFO(Core_ARM11, \"iOS: all address-specific native mods disabled\");\n    return;\n#endif\n")
# Simulator defines a different deployment macro; cover it as well for all iOS gates.
for rel in [NATIVE + "native.cpp", NATIVE + "claude_api.cpp", NATIVE + "villager_chat.cpp", "src/acnl_video/shader/shader.cpp"]:
    p = root / rel
    s = p.read_text().replace("defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__)",
                            "(defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))")
    # Avoid repeated nesting when the patch is run twice.
    s = s.replace("((defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__)) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))", "(defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))")
    p.write_text(s)
# Read only signed-in static MoltenVK, never search writable paths for a driver.
sub("src/acnl_video/renderer_vulkan/vk_platform.cpp", '#include <memory>', '#include <dlfcn.h>\n#include <memory>')
sub("src/acnl_video/renderer_vulkan/vk_platform.cpp", '    auto library = std::make_shared<Common::DynamicLibrary>();',
    '#if defined(__APPLE__) && (defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))\n    return std::make_shared<Common::DynamicLibrary>(dlopen(nullptr, RTLD_NOW));\n#endif\n    auto library = std::make_shared<Common::DynamicLibrary>();')
# The host stages a decrypted update beside the base card; keep the base identity for save paths.
sub("src/core/arm/recomp/os/os_parts.cpp", '    std::optional<Program> program = LoadProgram(rom_path, &why);', '''    std::string code_path = rom_path;
#if defined(__APPLE__) && (defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))
    if (g_title_id != 0x0004000000086300ull) {
        LOG_CRITICAL(Core_ARM11, "iOS: this private translation requires original USA New Leaf");
        return false;
    }
    code_path = rom_path + ".update.cia";
    if (ProgramIdOf(code_path) != 0x0004000e00086300ull) {
        LOG_CRITICAL(Core_ARM11, "iOS: required decrypted update is absent or wrong title");
        return false;
    }
#endif
    std::optional<Program> program = LoadProgram(code_path, &why);
    if (program) program->program_id = g_title_id;''')
sub("src/core/arm/recomp/os/os_parts.cpp", '        c.system_data = [](u32 title_high, u32 title_low)', '''#if defined(__APPLE__) && (defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))
        c.game_extdata_id = 0x863;
        c.update_title.clear();
        StorageConfig::Layer update_layer;
        update_layer.romfs = g_rom_path + ".update-romfs/";
        update_layer.data = true;
        c.layers.push_back(std::move(update_layer));
#endif
        c.system_data = [](u32 title_high, u32 title_low)''')
# Expose the update archive as well as the merged base RomFS (FS self archive selector 5).
sub("src/core/arm/recomp/os/os_storage.cpp", 'struct GameData {', 'struct GameData {\n    std::shared_ptr<Disk::RomFSReader> update_romfs;')
sub("src/core/arm/recomp/os/os_storage.cpp", '''        case 5: // (an installed update's data: there is none; with one, the whole archive is the fallback's)
            return Disk::ResultRomfsNotFound;''', '''        case 5:
            if (!game.update_romfs) return Disk::ResultRomfsNotFound;
            return std::make_unique<RomFsFile>(game.update_romfs);''')
sub("src/core/arm/recomp/os/os_storage.cpp", '    // The icon, banner and logo: a mod\'s file by that name, else the card\'s own', '''#if defined(__APPLE__) && (defined(__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__) || defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__))
    const std::string update_path = config.rom_path + ".update.cia";
    u64 update_base = 0;
    std::vector<u8> update_head;
    FileUtil::IOFile update_file(update_path, "rb");
    if (ProgramOffset(update_path, &update_base, why) && ReadAt(update_file, update_base, 0x200, update_head)) {
        const u64 offset = update_base + static_cast<u64>(U32(update_head, 0x1B0)) * kUnit + 0x1000;
        const u64 size = static_cast<u64>(U32(update_head, 0x1B4)) * kUnit;
        if (size > 0x1000) game.update_romfs = std::make_shared<Disk::FileRomFS>(update_path, offset, size - 0x1000);
    }
#endif
    // The icon, banner and logo: a mod's file by that name, else the card's own''')
# Durable diagnostics and bounded staging allocations for Simulator only.
sub("src/common/logging/backend.cpp", "        using namespace Common::Literals;\n", "#if defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__)\n        file->Flush();\n#endif\n        using namespace Common::Literals;\n")
sub("src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp", 'constexpr u64 UPLOAD_BUFFER_SIZE = 512_MiB;', '#if defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__)\nconstexpr u64 UPLOAD_BUFFER_SIZE = 64_MiB;\n#else\nconstexpr u64 UPLOAD_BUFFER_SIZE = 512_MiB;\n#endif')
for rel in ('src/common/logging/backend.cpp', 'src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp'):
    p = root / rel
    s = p.read_text().replace('#if defined(__ENVIRONMENT_IPHONE_SIMULATOR_VERSION_MIN_REQUIRED__)', '#include <TargetConditionals.h>\n#if TARGET_OS_SIMULATOR')
    s = s.replace('#include <TargetConditionals.h>\n#if TARGET_OS_SIMULATOR', '#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n#if TARGET_OS_SIMULATOR')
    p.write_text(s)
sub("src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp", '    const bool is_cube_map = type == TextureType::CubeMap && instance.IsLayeredRenderingSupported();', '#if TARGET_OS_SIMULATOR\n    // Cubemap sampling does not require a geometry shader to write Layer.\n    const bool is_cube_map = type == TextureType::CubeMap;\n#else\n    const bool is_cube_map = type == TextureType::CubeMap && instance.IsLayeredRenderingSupported();\n#endif')
sub("src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp", '    this->width = width;', '#if TARGET_OS_SIMULATOR\n    if (is_cube_map) usage &= ~(vk::ImageUsageFlagBits::eColorAttachment | vk::ImageUsageFlagBits::eDepthStencilAttachment);\n#endif\n    this->width = width;')
if 'iOS diagnostic: clear image' not in (root / 'src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp').read_text():
    sub("src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp", '    if (clear.texture_rect == surface.GetScaledRect()) {', '    LOG_ERROR(Render_Vulkan, "iOS diagnostic: clear image {} layer {} format {} scale {}", reinterpret_cast<uintptr_t>(static_cast<VkImage>(params.src_image)), clear.texture_layer, static_cast<u32>(surface.pixel_format), surface.res_scale);\n    if (clear.texture_rect == surface.GetScaledRect()) {')
sub("src/acnl_video/renderer_vulkan/vk_texture_runtime.cpp", '    LOG_ERROR(Render_Vulkan, "iOS diagnostic: clear image {} layer {} format {} scale {}", reinterpret_cast<uintptr_t>(static_cast<VkImage>(params.src_image)), clear.texture_layer, static_cast<u32>(surface.pixel_format), surface.res_scale);', '#if TARGET_OS_SIMULATOR\n    static unsigned diagnostic_clears = 0;\n    if (diagnostic_clears++ < 8) {\n        LOG_ERROR(Render_Vulkan, "iOS diagnostic: clear image {} layer {} format {} scale {}", reinterpret_cast<uintptr_t>(static_cast<VkImage>(params.src_image)), clear.texture_layer, static_cast<u32>(surface.pixel_format), surface.res_scale);\n    }\n#endif')
# Simulator MoltenVK advertises no sampler arrays (GPUFamily1/2 only). Its initial
# present-layout failure unwinds live textures while queued clears still use them.
# The clear operation itself passes the standalone gpu_probe.h test.
sub('src/acnl_video/renderer_vulkan/renderer_vulkan.cpp', '#include "common/assert.h"', '#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n#include "common/assert.h"')
sub('src/acnl_video/renderer_vulkan/renderer_vulkan.cpp', '''constexpr static std::array<vk::DescriptorSetLayoutBinding, 1> PRESENT_BINDINGS = {{
    {0, vk::DescriptorType::eCombinedImageSampler, 3, vk::ShaderStageFlagBits::eFragment},
}};''', '''#if TARGET_OS_SIMULATOR
constexpr static std::array<vk::DescriptorSetLayoutBinding, 3> PRESENT_BINDINGS = {{
    {0, vk::DescriptorType::eCombinedImageSampler, 1, vk::ShaderStageFlagBits::eFragment},
    {1, vk::DescriptorType::eCombinedImageSampler, 1, vk::ShaderStageFlagBits::eFragment},
    {2, vk::DescriptorType::eCombinedImageSampler, 1, vk::ShaderStageFlagBits::eFragment},
}};
#else
constexpr static std::array<vk::DescriptorSetLayoutBinding, 1> PRESENT_BINDINGS = {{
    {0, vk::DescriptorType::eCombinedImageSampler, 3, vk::ShaderStageFlagBits::eFragment},
}};
#endif''')
sub('src/acnl_video/renderer_vulkan/renderer_vulkan.cpp', '''        update_queue.AddImageSampler(present_set, 0, index, screen_infos[index].image_view,
                                     sampler);''', '''#if TARGET_OS_SIMULATOR
        update_queue.AddImageSampler(present_set, index, 0, screen_infos[index].image_view, sampler);
#else
        update_queue.AddImageSampler(present_set, 0, index, screen_infos[index].image_view,
                                     sampler);
#endif''')
sub('src/acnl_video/renderer_vulkan/renderer_vulkan.cpp', '''    const std::string_view preamble =
        instance.IsImageArrayDynamicIndexSupported() ? "#define ARRAY_DYNAMIC_INDEX" : "";''', '''#if TARGET_OS_SIMULATOR
    const std::string_view preamble = "#define SIM_SPLIT_PRESENT_SAMPLERS";
#else
    const std::string_view preamble =
        instance.IsImageArrayDynamicIndexSupported() ? "#define ARRAY_DYNAMIC_INDEX" : "";
#endif''')
for name in ('vulkan_present', 'vulkan_present_fxaa', 'vulkan_present_anaglyph', 'vulkan_present_interlaced'):
    rel = 'src/acnl_video/host_shaders/' + name + '.frag'
    declaration = 'layout (set = 0, binding = 0) uniform sampler2D screen_textures[3];'
    replacement = '#ifdef SIM_SPLIT_PRESENT_SAMPLERS\n'
    for i in range(3):
        replacement += f'layout (set = 0, binding = {i}) uniform sampler2D screen_texture_{i};\n#define SCREEN_{i} screen_texture_{i}\n'
    replacement += '#else\n' + declaration + '\n'
    for i in range(3): replacement += f'#define SCREEN_{i} screen_textures[{i}]\n'
    replacement += '#endif'
    sub(rel, declaration, replacement)
    p = root / rel
    s = p.read_text()
    for i in range(3): s = s.replace(f'texture(screen_textures[{i}],', f'texture(SCREEN_{i},')
    p.write_text(s)
# Record unique missing static entry points rather than consuming the diagnostic quota on one loop.
sub('src/core/arm/recomp/arm_nojit.h', '#include "common/logging/log.h"', '#include <unordered_set>\n#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n#include "common/logging/log.h"')
sub('src/core/arm/recomp/arm_nojit.h', '''        static int told = 0;
        if (told < 20) {
            told++;''', '''#if TARGET_OS_SIMULATOR
        static std::unordered_set<u32> told;
        if (told.size() < 512 && told.insert(ctx.cpu_registers[15]).second) {
#else
        static int told = 0;
        if (told < 20) {
            told++;
#endif''')
sub('src/core/arm/recomp/arm_nojit.h', '                         ctx.cpu_registers[15], ctx.cpu_registers[14]);', '''#if TARGET_OS_SIMULATOR
                         ctx.cpu_registers[15] | ((ctx.cpsr & 0x20) ? 1u : 0u), ctx.cpu_registers[14]);
#else
                         ctx.cpu_registers[15], ctx.cpu_registers[14]);
#endif''')
# Metal Simulator forbids shared-storage buffer-backed textures (MVKBuffer.mm:287-329).
# Stage only uniform texel buffers into private memory; device builds keep their original mapped buffers.
shutil.copy(here / 'src/acnl_video/sim_texel_buffer.h', root / 'src/acnl_video/renderer_vulkan/sim_texel_buffer.h')
sub('src/acnl_video/renderer_vulkan/vk_stream_buffer.h', '#include <optional>', '#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n#include <optional>')
sub('src/acnl_video/renderer_vulkan/vk_stream_buffer.h', '        return buffer;', '#if TARGET_OS_SIMULATOR\n        if (sim_texel_buffer) return sim_texel_buffer;\n#endif\n        return buffer;')
sub('src/acnl_video/renderer_vulkan/vk_stream_buffer.h', '    vk::Buffer buffer;        ///< Mapped buffer.', '''#if TARGET_OS_SIMULATOR
    vk::Buffer sim_texel_buffer{};
    vk::DeviceMemory sim_texel_memory{};
    void CreateSimTexelBuffer();
    void CommitSimTexelBuffer(u32 size);
#endif
    vk::Buffer buffer;        ///< Mapped buffer.''')
sub('src/acnl_video/renderer_vulkan/vk_stream_buffer.cpp', '    CreateBuffers(size);', '''#if TARGET_OS_SIMULATOR
    if (usage & vk::BufferUsageFlagBits::eUniformTexelBuffer) usage |= vk::BufferUsageFlagBits::eTransferSrc;
#endif
    CreateBuffers(size);
#if TARGET_OS_SIMULATOR
    CreateSimTexelBuffer();
#endif''')
sub('src/acnl_video/renderer_vulkan/vk_stream_buffer.cpp', '    device.unmapMemory(memory);', '''#if TARGET_OS_SIMULATOR
    if (sim_texel_buffer) device.destroyBuffer(sim_texel_buffer);
    if (sim_texel_memory) device.freeMemory(sim_texel_memory);
#endif
    device.unmapMemory(memory);''')
sub('src/acnl_video/renderer_vulkan/vk_stream_buffer.cpp', '    offset += size;', '''#if TARGET_OS_SIMULATOR
    CommitSimTexelBuffer(size);
#endif
    offset += size;''')
p = root / 'src/acnl_video/renderer_vulkan/vk_stream_buffer.cpp'
s = p.read_text()
if '#include "sim_texel_buffer.h"' not in s:
    p.write_text(s + '\n#if TARGET_OS_SIMULATOR\n#include "sim_texel_buffer.h"\n#endif\n')
for stream in ('texture_lf_buffer', 'texture_buffer'):
    rel = 'src/acnl_video/renderer_vulkan/vk_rasterizer.cpp'
    sub(rel, f'    {stream}.Commit(static_cast<u32>(bytes_used));', f'#if TARGET_OS_SIMULATOR\n    renderpass_cache.EndRendering();\n#endif\n    {stream}.Commit(static_cast<u32>(bytes_used));')
# Simulator GPU family 2 has no base-vertex draws (MVKDevice.mm: baseVertexInstanceDrawing needs iOS GPUFamily3_v1;
# vkCmdDrawIndexed with vertexOffset != 0 then fails the command buffer). Rebase the indices on the CPU, which copies
# them into the stream buffer anyway, and draw with offset 0. Device builds keep the base-vertex draw.
sub('src/acnl_video/renderer_vulkan/vk_rasterizer.cpp', '#include "common/alignment.h"', '#ifdef __APPLE__\n#include <TargetConditionals.h>\n#endif\n#include "common/alignment.h"')
sub('src/acnl_video/renderer_vulkan/vk_rasterizer.cpp', '''    if (index_u8 && !native_u8) {
        u16* index_ptr_u16 = reinterpret_cast<u16*>(index_ptr);
        for (u32 i = 0; i < regs.pipeline.num_vertices; i++) {
            index_ptr_u16[i] = index_data[i];
        }
    } else {''', '''#if TARGET_OS_SIMULATOR
    if (!native_u8) {
        const u16 base = static_cast<u16>(vertex_info.vs_input_index_min);
        u16* index_ptr_u16 = reinterpret_cast<u16*>(index_ptr);
        for (u32 i = 0; i < regs.pipeline.num_vertices; i++) {
            u16 index;
            if (index_u8) {
                index = index_data[i];
            } else {
                std::memcpy(&index, index_data + 2 * i, 2);
            }
            index_ptr_u16[i] = static_cast<u16>(index - base);
        }
    } else
#endif
    if (index_u8 && !native_u8) {
        u16* index_ptr_u16 = reinterpret_cast<u16*>(index_ptr);
        for (u32 i = 0; i < regs.pipeline.num_vertices; i++) {
            index_ptr_u16[i] = index_data[i];
        }
    } else {''')
sub('src/acnl_video/renderer_vulkan/vk_rasterizer.cpp', '        .vertex_offset = -static_cast<s32>(vertex_info.vs_input_index_min),',
    '#if TARGET_OS_SIMULATOR\n        .vertex_offset = 0, // (indices rebased in SetupIndexArray)\n#else\n        .vertex_offset = -static_cast<s32>(vertex_info.vs_input_index_min),\n#endif')
# Host pause (iOS backgrounding): the core thread drains all GPU work before the app may be suspended.
sub('src/acnl_video/renderer_base.h', '    virtual void NotifySurfaceChanged(bool second) {}',
    '    virtual void NotifySurfaceChanged(bool second) {}\n\n    /// Waits until the GPU has finished all submitted work (the host is pausing). Core thread only.\n    virtual void WaitIdle() {}')
sub('src/acnl_video/renderer_vulkan/renderer_vulkan.h', '    void SwapBuffers() override;',
    '    void SwapBuffers() override;\n    void WaitIdle() override {\n        main_present_window.WaitPresent();\n        scheduler.Finish();\n        instance.GetDevice().waitIdle();\n    }')
print("applied")
