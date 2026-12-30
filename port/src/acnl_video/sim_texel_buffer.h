// Simulator-only private backing for mapped texel streams. GPL-2.0-or-later.
// MTLSimBuffer rejects a texture view backed by shared storage; stage through a private buffer.
namespace Vulkan {
void StreamBuffer::CreateSimTexelBuffer() {
    if (!(usage & vk::BufferUsageFlagBits::eUniformTexelBuffer)) return;
    sim_texel_buffer = device.createBuffer({.size = stream_buffer_size,
        .usage = vk::BufferUsageFlagBits::eUniformTexelBuffer | vk::BufferUsageFlagBits::eTransferDst});
    const auto requirements = device.getBufferMemoryRequirements(sim_texel_buffer);
    const auto properties = instance.GetPhysicalDevice().getMemoryProperties();
    std::optional<u32> index;
    for (u32 i = 0; i < properties.memoryTypeCount; ++i) {
        if ((requirements.memoryTypeBits & (1u << i)) &&
            (properties.memoryTypes[i].propertyFlags & vk::MemoryPropertyFlagBits::eDeviceLocal) &&
            !(properties.memoryTypes[i].propertyFlags & vk::MemoryPropertyFlagBits::eHostVisible)) {
            index = i; break;
        }
    }
    if (!index) throw std::runtime_error("Simulator has no private texel-buffer memory type");
    sim_texel_memory = device.allocateMemory({.allocationSize = requirements.size, .memoryTypeIndex = *index});
    device.bindBufferMemory(sim_texel_buffer, sim_texel_memory, 0);
    LOG_INFO(Render_Vulkan, "Simulator texel buffer uses private storage with staged uploads");
}
void StreamBuffer::CommitSimTexelBuffer(u32 size) {
    if (!sim_texel_buffer || !size) return;
    // The caller ends any open render pass before Commit; ring watches protect staging-buffer reuse.
    scheduler.Record([src = buffer, dst = sim_texel_buffer, at = offset, size](vk::CommandBuffer cb) {
        const vk::BufferMemoryBarrier before{
            .srcAccessMask = vk::AccessFlagBits::eShaderRead,
            .dstAccessMask = vk::AccessFlagBits::eTransferWrite,
            .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .buffer = dst, .offset = at, .size = size};
        cb.pipelineBarrier(vk::PipelineStageFlagBits::eFragmentShader, vk::PipelineStageFlagBits::eTransfer,
                           {}, {}, before, {});
        cb.copyBuffer(src, dst, vk::BufferCopy{.srcOffset = at, .dstOffset = at, .size = size});
        const vk::BufferMemoryBarrier after{
            .srcAccessMask = vk::AccessFlagBits::eTransferWrite,
            .dstAccessMask = vk::AccessFlagBits::eShaderRead,
            .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .buffer = dst, .offset = at, .size = size};
        cb.pipelineBarrier(vk::PipelineStageFlagBits::eTransfer, vk::PipelineStageFlagBits::eFragmentShader,
                           {}, {}, after, {});
    });
}
} // namespace Vulkan
