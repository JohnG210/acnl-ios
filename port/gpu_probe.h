// Targeted MoltenVK Simulator feature/clear test, no game code executed.
#include <vulkan/vulkan.h>
#include <cstdio>
#include <stdexcept>
static void CheckVk(VkResult r, const char* operation) {
    fprintf(stderr, "PROBE %s = %d\n", operation, r); fflush(stderr);
    if (r != VK_SUCCESS) throw std::runtime_error(operation);
}
static void GPUProbe() {
    VkInstance instance;
    VkApplicationInfo ai{VK_STRUCTURE_TYPE_APPLICATION_INFO}; ai.apiVersion = VK_API_VERSION_1_1;
    VkInstanceCreateInfo ici{VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO}; ici.pApplicationInfo = &ai;
    CheckVk(vkCreateInstance(&ici, nullptr, &instance), "instance");
    uint32_t count = 1; VkPhysicalDevice physical;
    CheckVk(vkEnumeratePhysicalDevices(instance, &count, &physical), "physical device");
    VkPhysicalDeviceProperties properties; vkGetPhysicalDeviceProperties(physical, &properties);
    VkPhysicalDeviceFeatures features; vkGetPhysicalDeviceFeatures(physical, &features);
    fprintf(stderr, "PROBE device=%s sampledArrayDynamicIndexing=%u\n", properties.deviceName, features.shaderSampledImageArrayDynamicIndexing);
    uint32_t queues = 0; vkGetPhysicalDeviceQueueFamilyProperties(physical, &queues, nullptr);
    std::vector<VkQueueFamilyProperties> families(queues); vkGetPhysicalDeviceQueueFamilyProperties(physical, &queues, families.data());
    uint32_t family = 0; while (!(families[family].queueFlags & VK_QUEUE_GRAPHICS_BIT)) ++family;
    float priority = 1; VkDeviceQueueCreateInfo qci{VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO};
    qci.queueFamilyIndex = family; qci.queueCount = 1; qci.pQueuePriorities = &priority;
    VkDeviceCreateInfo dci{VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO}; dci.queueCreateInfoCount = 1; dci.pQueueCreateInfos = &qci;
    VkDevice device; CheckVk(vkCreateDevice(physical, &dci, nullptr, &device), "device");
    VkQueue queue; vkGetDeviceQueue(device, family, 0, &queue);
    for (uint32_t descriptors : {1u, 4u}) {
        VkDescriptorSetLayoutBinding binding{0, VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, descriptors, VK_SHADER_STAGE_FRAGMENT_BIT, nullptr};
        VkDescriptorSetLayoutCreateInfo ci{VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO}; ci.bindingCount = 1; ci.pBindings = &binding;
        VkDescriptorSetLayout layout{}; VkResult r = vkCreateDescriptorSetLayout(device, &ci, nullptr, &layout);
        fprintf(stderr, "PROBE combined-sampler descriptors=%u rc=%d\n", descriptors, r); fflush(stderr);
        if (r == VK_SUCCESS) vkDestroyDescriptorSetLayout(device, layout, nullptr);
    }
    VkCommandPoolCreateInfo pci{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO}; pci.queueFamilyIndex = family;
    VkCommandPool pool; CheckVk(vkCreateCommandPool(device, &pci, nullptr, &pool), "command pool");
    VkPhysicalDeviceMemoryProperties memory; vkGetPhysicalDeviceMemoryProperties(physical, &memory);
    for (uint32_t layers : {1u, 6u}) {
        VkImageCreateInfo ii{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
        ii.flags = layers == 6 ? VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT : 0;
        ii.imageType = VK_IMAGE_TYPE_2D; ii.format = VK_FORMAT_R8G8B8A8_UNORM;
        ii.extent = {4,4,1}; ii.mipLevels = 1; ii.arrayLayers = layers; ii.samples = VK_SAMPLE_COUNT_1_BIT;
        ii.tiling = VK_IMAGE_TILING_OPTIMAL; ii.usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT;
        VkImage image; CheckVk(vkCreateImage(device, &ii, nullptr, &image), "image");
        VkMemoryRequirements requirements; vkGetImageMemoryRequirements(device, image, &requirements);
        uint32_t type = 0; while (!(requirements.memoryTypeBits & (1u << type))) ++type;
        VkMemoryAllocateInfo mi{VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO}; mi.allocationSize = requirements.size; mi.memoryTypeIndex = type;
        VkDeviceMemory allocation; CheckVk(vkAllocateMemory(device, &mi, nullptr, &allocation), "memory");
        CheckVk(vkBindImageMemory(device, image, allocation, 0), "bind image");
        VkCommandBufferAllocateInfo ca{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO}; ca.commandPool = pool; ca.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY; ca.commandBufferCount = 1;
        VkCommandBuffer cb; CheckVk(vkAllocateCommandBuffers(device, &ca, &cb), "command buffer");
        VkCommandBufferBeginInfo bi{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO}; CheckVk(vkBeginCommandBuffer(cb, &bi), "begin");
        VkImageMemoryBarrier barrier{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER}; barrier.oldLayout = VK_IMAGE_LAYOUT_UNDEFINED; barrier.newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        barrier.dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT; barrier.srcQueueFamilyIndex = barrier.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
        barrier.image = image; barrier.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,layers};
        vkCmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&barrier);
        for (uint32_t layer = 0; layer < layers; ++layer) {
            VkImageSubresourceRange range{VK_IMAGE_ASPECT_COLOR_BIT,0,1,layer,1}; VkClearColorValue color{{0.25f,0.5f,0.75f,1}};
            fprintf(stderr, "PROBE clear layers=%u face=%u\n", layers, layer); fflush(stderr);
            vkCmdClearColorImage(cb,image,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,&color,1,&range);
        }
        CheckVk(vkEndCommandBuffer(cb), "end");
        VkSubmitInfo submit{VK_STRUCTURE_TYPE_SUBMIT_INFO}; submit.commandBufferCount = 1; submit.pCommandBuffers = &cb;
        CheckVk(vkQueueSubmit(queue,1,&submit,VK_NULL_HANDLE), "submit"); CheckVk(vkQueueWaitIdle(queue), "wait");
        fprintf(stderr, "PROBE clear completed layers=%u\n", layers); fflush(stderr);
        vkFreeCommandBuffers(device,pool,1,&cb); vkDestroyImage(device,image,nullptr); vkFreeMemory(device,allocation,nullptr);
    }
    vkDestroyCommandPool(device,pool,nullptr); vkDestroyDevice(device,nullptr); vkDestroyInstance(instance,nullptr);
    fprintf(stderr, "PROBE COMPLETE\n"); fflush(stderr);
}
