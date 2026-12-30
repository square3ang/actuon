#include <vulkan/vulkan.h>
#include "render_backend.h"
#include <SDL3/SDL_vulkan.h>

#define RB_MAX_IMAGES 8

static VkInstance rb_inst;
static VkPhysicalDevice rb_phys;
static VkDevice rb_dev;
static VkQueue rb_queue;
static uint32_t rb_family;
static VkSurfaceKHR rb_surface;
static VkSwapchainKHR rb_chain;
static VkExtent2D rb_extent;
static uint32_t rb_image_count, rb_image, rb_acquire_next;
static VkImage rb_images[RB_MAX_IMAGES];
static VkImageView rb_views[RB_MAX_IMAGES];
static VkSemaphore rb_rendered[RB_MAX_IMAGES];
static VkSemaphore rb_acquired[RB_MAX_IMAGES + 1];
static VkPresentModeKHR rb_mode = VK_PRESENT_MODE_FIFO_KHR;
static bool rb_stale;

static bool rb_reflex;
static VkSemaphore rb_sleep_sem;
static int rb_reflex_mode;
static uint64_t rb_sleep_value, rb_present_id = 1;
static PFN_vkSetLatencySleepModeNV rb_set_sleep_mode;
static PFN_vkLatencySleepNV rb_latency_sleep;
static PFN_vkSetLatencyMarkerNV rb_set_marker;

static void rb_marker(VkLatencyMarkerNV marker) {
    if (!rb_reflex || !rb_reflex_mode || !rb_chain) return;
    rb_set_marker(rb_dev, rb_chain,
                  &(VkSetLatencyMarkerInfoNV){
                      .sType = VK_STRUCTURE_TYPE_SET_LATENCY_MARKER_INFO_NV, .presentID = rb_present_id, .marker = marker });
}

SDL_WindowFlags rb_window_flags(void) { return SDL_WINDOW_VULKAN; }

static bool rb_has_ext(const VkExtensionProperties *exts, uint32_t n, const char *name) {
    for (uint32_t i = 0; i < n; i++)
        if (SDL_strcmp(exts[i].extensionName, name) == 0) return true;
    return false;
}

static bool rb_device_exts(VkPhysicalDevice dev, bool *reflex) {
    uint32_t n = 0;
    vkEnumerateDeviceExtensionProperties(dev, NULL, &n, NULL);
    VkExtensionProperties *exts = SDL_malloc(n * sizeof *exts);
    if (!exts) return false;
    vkEnumerateDeviceExtensionProperties(dev, NULL, &n, exts);
    bool ok = rb_has_ext(exts, n, VK_KHR_SWAPCHAIN_EXTENSION_NAME) && rb_has_ext(exts, n, VK_KHR_PUSH_DESCRIPTOR_EXTENSION_NAME);
    *reflex = rb_has_ext(exts, n, VK_NV_LOW_LATENCY_2_EXTENSION_NAME) && rb_has_ext(exts, n, VK_KHR_PRESENT_ID_EXTENSION_NAME);
    SDL_free(exts);
    return ok;
}

// A discrete GPU if there is one: an integrated one can't keep this game's frame rate.
static bool rb_pick_device(void) {
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(rb_inst, &n, NULL);
    VkPhysicalDevice devs[16];
    if (n > 16) n = 16;
    vkEnumeratePhysicalDevices(rb_inst, &n, devs);
    int best = -1;
    for (uint32_t i = 0; i < n; i++) {
        VkPhysicalDeviceProperties props;
        vkGetPhysicalDeviceProperties(devs[i], &props);
        bool reflex;
        if (props.apiVersion < VK_API_VERSION_1_3 || !rb_device_exts(devs[i], &reflex)) continue;
        uint32_t qn = 0;
        vkGetPhysicalDeviceQueueFamilyProperties(devs[i], &qn, NULL);
        VkQueueFamilyProperties qs[32];
        if (qn > 32) qn = 32;
        vkGetPhysicalDeviceQueueFamilyProperties(devs[i], &qn, qs);
        for (uint32_t q = 0; q < qn; q++) {
            if (!(qs[q].queueFlags & VK_QUEUE_GRAPHICS_BIT) || !SDL_Vulkan_GetPresentationSupport(rb_inst, devs[i], q)) continue;
            int score = props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU ? 2 : 1;
            if (score > best) {
                best = score;
                rb_phys = devs[i];
                rb_family = q;
                rb_reflex = reflex;
            }
            break;
        }
    }
    return best > 0;
}

static bool rb_make_device(void) {
    VkPhysicalDevicePresentIdFeaturesKHR present_id = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRESENT_ID_FEATURES_KHR,
                                                        .presentId = VK_TRUE };
    VkPhysicalDeviceVulkan13Features v13 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
                                             .pNext = rb_reflex ? &present_id : NULL,
                                             .dynamicRendering = VK_TRUE };
    VkPhysicalDeviceVulkan12Features v12 = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
                                             .pNext = &v13,
                                             .timelineSemaphore = rb_reflex };
    VkPhysicalDeviceFeatures2 features = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &v12 };
    const char *exts[4] = { VK_KHR_SWAPCHAIN_EXTENSION_NAME, VK_KHR_PUSH_DESCRIPTOR_EXTENSION_NAME, VK_NV_LOW_LATENCY_2_EXTENSION_NAME,
                            VK_KHR_PRESENT_ID_EXTENSION_NAME };
    float priority = 1;
    VkDeviceQueueCreateInfo queue = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                                      .queueFamilyIndex = rb_family,
                                      .queueCount = 1,
                                      .pQueuePriorities = &priority };
    VkDeviceCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .pNext = &features,
        .queueCreateInfoCount = 1,
        .pQueueCreateInfos = &queue,
        .enabledExtensionCount = rb_reflex ? 4 : 2,
        .ppEnabledExtensionNames = exts,
    };
    if (vkCreateDevice(rb_phys, &info, NULL, &rb_dev) != VK_SUCCESS) return false;
    vkGetDeviceQueue(rb_dev, rb_family, 0, &rb_queue);
    if (rb_reflex) {
        rb_set_sleep_mode = (PFN_vkSetLatencySleepModeNV)vkGetDeviceProcAddr(rb_dev, "vkSetLatencySleepModeNV");
        rb_latency_sleep = (PFN_vkLatencySleepNV)vkGetDeviceProcAddr(rb_dev, "vkLatencySleepNV");
        rb_set_marker = (PFN_vkSetLatencyMarkerNV)vkGetDeviceProcAddr(rb_dev, "vkSetLatencyMarkerNV");
        VkSemaphoreTypeCreateInfo timeline = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
                                               .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE };
        if (!rb_set_sleep_mode || !rb_latency_sleep || !rb_set_marker ||
            vkCreateSemaphore(rb_dev, &(VkSemaphoreCreateInfo){ .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &timeline },
                              NULL, &rb_sleep_sem) != VK_SUCCESS) {
            if (rb_sleep_sem) {
                vkDestroySemaphore(rb_dev, rb_sleep_sem, NULL);
                rb_sleep_sem = VK_NULL_HANDLE;
            }
            rb_reflex = false;
        }
    }
    return true;
}

void rb_set_reflex(int mode) {
    rb_reflex_mode = mode;
    if (!rb_reflex || !rb_chain) return;
    // Boost holds the GPU's clocks up; no minimum interval, so it never caps the frame rate.
    VkLatencySleepModeInfoNV info = { .sType = VK_STRUCTURE_TYPE_LATENCY_SLEEP_MODE_INFO_NV,
                                      .lowLatencyMode = mode != 0,
                                      .lowLatencyBoost = mode != 0 && mode != 1 };
    rb_set_sleep_mode(rb_dev, rb_chain, &info);
}

static void rb_drop_chain_objects(void) {
    for (uint32_t i = 0; i < rb_image_count; i++) {
        vkDestroyImageView(rb_dev, rb_views[i], NULL);
        vkDestroySemaphore(rb_dev, rb_rendered[i], NULL);
    }
    for (uint32_t i = 0; rb_image_count && i <= rb_image_count; i++)
        vkDestroySemaphore(rb_dev, rb_acquired[i], NULL);
    SDL_zeroa(rb_views);
    SDL_zeroa(rb_rendered);
    SDL_zeroa(rb_acquired);
    rb_image_count = 0;
}

static VkPresentModeKHR rb_supported_mode(VkPresentModeKHR want) {
    VkPresentModeKHR modes[16];
    uint32_t n = 16;
    vkGetPhysicalDeviceSurfacePresentModesKHR(rb_phys, rb_surface, &n, modes);
    for (uint32_t i = 0; i < n; i++)
        if (modes[i] == want) return want;
    return VK_PRESENT_MODE_FIFO_KHR; // Every driver has it.
}

static bool rb_make_chain(int w, int h) {
    vkDeviceWaitIdle(rb_dev);
    VkSurfaceCapabilitiesKHR caps;
    vkGetPhysicalDeviceSurfaceCapabilitiesKHR(rb_phys, rb_surface, &caps);
    // Minimized: there is nothing to draw into until the window comes back.
    while (caps.currentExtent.width == 0 || caps.currentExtent.height == 0) {
        SDL_Delay(10);
        SDL_PumpEvents();
        if (SDL_HasEvent(SDL_EVENT_QUIT)) return false;
        vkGetPhysicalDeviceSurfaceCapabilitiesKHR(rb_phys, rb_surface, &caps);
    }
    VkExtent2D extent = caps.currentExtent;
    if (extent.width == UINT32_MAX) {
        extent.width = SDL_clamp((uint32_t)w, caps.minImageExtent.width, caps.maxImageExtent.width);
        extent.height = SDL_clamp((uint32_t)h, caps.minImageExtent.height, caps.maxImageExtent.height);
    }
    uint32_t count = caps.minImageCount + 1;
    if (count > RB_MAX_IMAGES) count = RB_MAX_IMAGES;
    if (caps.maxImageCount && count > caps.maxImageCount) count = caps.maxImageCount;
    VkSwapchainLatencyCreateInfoNV latency = { .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_LATENCY_CREATE_INFO_NV,
                                               .latencyModeEnable = VK_TRUE };
    VkSwapchainKHR old = rb_chain;
    VkSwapchainCreateInfoKHR info = {
        .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
        .pNext = rb_reflex ? &latency : NULL,
        .surface = rb_surface,
        .minImageCount = count,
        .imageFormat = VK_FORMAT_B8G8R8A8_UNORM,
        .imageColorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
        .imageExtent = extent,
        .imageArrayLayers = 1,
        .imageUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        .imageSharingMode = VK_SHARING_MODE_EXCLUSIVE,
        .preTransform = caps.currentTransform,
        .compositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR,
        .presentMode = rb_mode,
        .clipped = VK_TRUE,
        .oldSwapchain = old,
    };
    VkResult res = vkCreateSwapchainKHR(rb_dev, &info, NULL, &rb_chain);
    rb_drop_chain_objects();
    if (old) vkDestroySwapchainKHR(rb_dev, old, NULL);
    if (res != VK_SUCCESS) {
        rb_chain = VK_NULL_HANDLE;
        return false;
    }
    rb_extent = extent;
    uint32_t img_count = RB_MAX_IMAGES;
    if (vkGetSwapchainImagesKHR(rb_dev, rb_chain, &img_count, rb_images) != VK_SUCCESS) {
        vkDestroySwapchainKHR(rb_dev, rb_chain, NULL);
        rb_chain = VK_NULL_HANDLE;
        return false;
    }
    rb_image_count = img_count;
    VkSemaphoreCreateInfo sem = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
    for (uint32_t i = 0; i < rb_image_count; i++) {
        VkImageViewCreateInfo view = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = rb_images[i],
            .viewType = VK_IMAGE_VIEW_TYPE_2D,
            .format = VK_FORMAT_B8G8R8A8_UNORM,
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
        };
        if (vkCreateImageView(rb_dev, &view, NULL, &rb_views[i]) || vkCreateSemaphore(rb_dev, &sem, NULL, &rb_rendered[i]))
            return false;
    }
    // One spare: the next acquire needs a free semaphore while every image's may still be in use.
    for (uint32_t i = 0; i <= rb_image_count; i++)
        if (vkCreateSemaphore(rb_dev, &sem, NULL, &rb_acquired[i])) return false;
    rb_acquire_next = 0;
    rb_stale = false;
    rb_set_reflex(rb_reflex_mode);
    return true;
}

static bool init_renderer(void);
static void close_renderer(void);

bool rb_setup(SDL_Window *win) {
    Uint32 ext_count = 0;
    const char *const *exts = SDL_Vulkan_GetInstanceExtensions(&ext_count);
    if (!exts) return false;
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                              .pApplicationName = "actuon",
                              .apiVersion = VK_API_VERSION_1_3 };
    VkInstanceCreateInfo inst = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                                  .pApplicationInfo = &app,
                                  .enabledExtensionCount = ext_count,
                                  .ppEnabledExtensionNames = exts };
    if (vkCreateInstance(&inst, NULL, &rb_inst) != VK_SUCCESS) return false;
    if (!SDL_Vulkan_CreateSurface(win, rb_inst, NULL, &rb_surface) || !rb_pick_device() || !rb_make_device()) {
        if (rb_surface) SDL_Vulkan_DestroySurface(rb_inst, rb_surface, NULL);
        vkDestroyInstance(rb_inst, NULL);
        return false;
    }
    int w = 1, h = 1;
    SDL_GetWindowSizeInPixels(win, &w, &h);
    if (rb_make_chain(w, h) && init_renderer()) return true;
    rb_shutdown();
    return false;
}

void rb_shutdown(void) {
    close_renderer();
    rb_drop_chain_objects();
    vkDestroySwapchainKHR(rb_dev, rb_chain, NULL);
    if (rb_sleep_sem) vkDestroySemaphore(rb_dev, rb_sleep_sem, NULL);
    vkDestroyDevice(rb_dev, NULL);
    SDL_Vulkan_DestroySurface(rb_inst, rb_surface, NULL);
    vkDestroyInstance(rb_inst, NULL);
}

void rb_set_vsync(int mode) {
    VkPresentModeKHR want = mode == 1   ? VK_PRESENT_MODE_FIFO_KHR
                            : mode == 0 ? VK_PRESENT_MODE_IMMEDIATE_KHR
                                        : VK_PRESENT_MODE_FIFO_RELAXED_KHR;
    want = rb_supported_mode(want);
    if (want != rb_mode) rb_stale = true;
    rb_mode = want;
}

void rb_wait_frame(void) {
    if (!rb_reflex || !rb_reflex_mode || !rb_chain) return;
    rb_sleep_value++;
    VkLatencySleepInfoNV sleep = { .sType = VK_STRUCTURE_TYPE_LATENCY_SLEEP_INFO_NV,
                                   .signalSemaphore = rb_sleep_sem,
                                   .value = rb_sleep_value };
    if (rb_latency_sleep(rb_dev, rb_chain, &sleep) == VK_SUCCESS) {
        VkSemaphoreWaitInfo wait = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO,
                                     .semaphoreCount = 1,
                                     .pSemaphores = &rb_sleep_sem,
                                     .pValues = &rb_sleep_value };
        vkWaitSemaphores(rb_dev, &wait, UINT64_MAX);
    }
    rb_marker(VK_LATENCY_MARKER_SIMULATION_START_NV);
}

static bool acquire(int w, int h) {
    rb_marker(VK_LATENCY_MARKER_SIMULATION_END_NV);
    rb_marker(VK_LATENCY_MARKER_RENDERSUBMIT_START_NV);
    for (;;) {
        if (rb_stale || !rb_chain || (uint32_t)w != rb_extent.width || (uint32_t)h != rb_extent.height) {
            if (!rb_make_chain(w, h)) return false;
        }
        VkResult res = vkAcquireNextImageKHR(rb_dev, rb_chain, UINT64_MAX, rb_acquired[rb_acquire_next], VK_NULL_HANDLE, &rb_image);
        if (res == VK_ERROR_OUT_OF_DATE_KHR) {
            rb_stale = true;
            continue;
        }
        if (res == VK_SUBOPTIMAL_KHR)
            rb_stale = true;
        else if (res != VK_SUCCESS)
            return false;
        break;
    }
    return true;
}

void rb_present(void) {
    rb_marker(VK_LATENCY_MARKER_RENDERSUBMIT_END_NV);
    rb_marker(VK_LATENCY_MARKER_PRESENT_START_NV);
    VkPresentIdKHR id = { .sType = VK_STRUCTURE_TYPE_PRESENT_ID_KHR, .swapchainCount = 1, .pPresentIds = &rb_present_id };
    VkPresentInfoKHR info = {
        .sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
        .pNext = rb_reflex ? &id : NULL,
        .waitSemaphoreCount = 1,
        .pWaitSemaphores = &rb_rendered[rb_image],
        .swapchainCount = 1,
        .pSwapchains = &rb_chain,
        .pImageIndices = &rb_image,
    };
    VkResult res = vkQueuePresentKHR(rb_queue, &info);
    if (res == VK_ERROR_OUT_OF_DATE_KHR || res == VK_SUBOPTIMAL_KHR)
        rb_stale = true;
    else if (res != VK_SUCCESS)
        SDL_Log("Vulkan present failed: %d", res);
    rb_marker(VK_LATENCY_MARKER_PRESENT_END_NV);
    rb_present_id++;
}

static uint32_t rb_host_memory(uint32_t bits) {
    VkPhysicalDeviceMemoryProperties mem;
    vkGetPhysicalDeviceMemoryProperties(rb_phys, &mem);
    VkMemoryPropertyFlags want = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    for (uint32_t i = 0; i < mem.memoryTypeCount; i++)
        if ((bits & (1u << i)) && (mem.memoryTypes[i].propertyFlags & want) == want) return i;
    return UINT32_MAX;
}

static void rb_shot_barrier(VkCommandBuffer cmd, VkImageLayout from, VkImageLayout to) {
    VkImageMemoryBarrier b = {
        .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT,
        .dstAccessMask = VK_ACCESS_MEMORY_READ_BIT,
        .oldLayout = from,
        .newLayout = to,
        .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
        .image = rb_images[rb_image],
        .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
    };
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, NULL, 0, NULL, 1, &b);
}

void rb_frame_size(int *w, int *h) {
    *w = (int)rb_extent.width;
    *h = (int)rb_extent.height;
}

// Presents as well: the acquired image has to go back before the next frame takes one.
bool rb_read_pixels(int w, int h, void *rgba) {
    bool ok = false;
    VkDeviceSize size = (VkDeviceSize)w * h * 4;
    VkBuffer buf = VK_NULL_HANDLE;
    VkDeviceMemory mem = VK_NULL_HANDLE;
    VkCommandPool pool = VK_NULL_HANDLE;
    VkBufferCreateInfo bi = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
    VkCommandPoolCreateInfo pi = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = rb_family };
    if ((uint32_t)w == rb_extent.width && (uint32_t)h == rb_extent.height && vkCreateBuffer(rb_dev, &bi, NULL, &buf) == VK_SUCCESS &&
        vkCreateCommandPool(rb_dev, &pi, NULL, &pool) == VK_SUCCESS) {
        VkMemoryRequirements req;
        vkGetBufferMemoryRequirements(rb_dev, buf, &req);
        VkMemoryAllocateInfo ai = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                    .allocationSize = req.size,
                                    .memoryTypeIndex = rb_host_memory(req.memoryTypeBits) };
        VkCommandBuffer cmd = VK_NULL_HANDLE;
        VkCommandBufferAllocateInfo ci = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                           .commandPool = pool,
                                           .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                           .commandBufferCount = 1 };
        if (ai.memoryTypeIndex != UINT32_MAX && vkAllocateMemory(rb_dev, &ai, NULL, &mem) == VK_SUCCESS &&
            vkBindBufferMemory(rb_dev, buf, mem, 0) == VK_SUCCESS && vkAllocateCommandBuffers(rb_dev, &ci, &cmd) == VK_SUCCESS) {
            vkBeginCommandBuffer(cmd, &(VkCommandBufferBeginInfo){ .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                                                   .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT });
            rb_shot_barrier(cmd, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL);
            VkBufferImageCopy region = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
                                         .imageExtent = { (uint32_t)w, (uint32_t)h, 1 } };
            vkCmdCopyImageToBuffer(cmd, rb_images[rb_image], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &region);
            rb_shot_barrier(cmd, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
            vkEndCommandBuffer(cmd);
            VkPipelineStageFlags stage = VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
            VkSubmitInfo submit = {
                .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                .waitSemaphoreCount = 1,
                .pWaitSemaphores = &rb_rendered[rb_image],
                .pWaitDstStageMask = &stage,
                .commandBufferCount = 1,
                .pCommandBuffers = &cmd,
                .signalSemaphoreCount = 1,
                .pSignalSemaphores = &rb_rendered[rb_image],
            };
            Uint8 *mapped = NULL;
            if (vkQueueSubmit(rb_queue, 1, &submit, VK_NULL_HANDLE) == VK_SUCCESS && vkQueueWaitIdle(rb_queue) == VK_SUCCESS &&
                vkMapMemory(rb_dev, mem, 0, size, 0, (void **)&mapped) == VK_SUCCESS) {
                Uint8 *out = rgba;
                for (VkDeviceSize i = 0; i < size; i += 4) {
                    out[i] = mapped[i + 2];
                    out[i + 1] = mapped[i + 1];
                    out[i + 2] = mapped[i];
                    out[i + 3] = mapped[i + 3];
                }
                vkUnmapMemory(rb_dev, mem);
                ok = true;
            }
        }
    }
    if (pool) vkDestroyCommandPool(rb_dev, pool, NULL);
    if (mem) vkFreeMemory(rb_dev, mem, NULL);
    if (buf) vkDestroyBuffer(rb_dev, buf, NULL);
    rb_present();
    return ok;
}

typedef struct {
    VkBuffer handle;
    VkDeviceMemory memory;
} Buffer;
#include "upload.h"

struct Image {
    VkImage handle;
    VkDeviceMemory memory;
    VkImageView view;
    VkImageLayout layout;
};
typedef struct {
    VkCommandPool pool;
    VkCommandBuffer cmd;
    VkFence fence;
    VkDescriptorSet uniform;
    Page *pages;
} Frame;

static Frame frames[RB_FRAMES], *frame;
static VkPipeline pipes[RB_MERGE + 1];
static VkSampler samplers[2];
static VkDescriptorPool uniforms;
static VkDescriptorSetLayout sets[4];
static VkPipelineLayout layouts[3];
static PFN_vkCmdPushDescriptorSetKHR push;
static VkPhysicalDeviceLimits limits;

int rb_limit(void) { return (int)limits.maxImageDimension2D; }

static bool map_page(Page *p) {
    VkBufferCreateInfo bi = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                              .size = p->size,
                              .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT | VK_BUFFER_USAGE_VERTEX_BUFFER_BIT |
                                       VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT };
    Buffer *b = &p->buffer;
    if (vkCreateBuffer(rb_dev, &bi, NULL, &b->handle)) return false;
    VkMemoryRequirements req;
    vkGetBufferMemoryRequirements(rb_dev, b->handle, &req);
    VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, req.size, rb_host_memory(req.memoryTypeBits) };
    return ai.memoryTypeIndex != UINT32_MAX && !vkAllocateMemory(rb_dev, &ai, NULL, &b->memory) &&
           !vkBindBufferMemory(rb_dev, b->handle, b->memory, 0) && !vkMapMemory(rb_dev, b->memory, 0, p->size, 0, (void **)&p->data);
}

static void free_buffer(Buffer b) {
    vkDestroyBuffer(rb_dev, b.handle, NULL);
    vkFreeMemory(rb_dev, b.memory, NULL);
}

static bool init_renderer(void) {
    VkPhysicalDeviceProperties props;
    vkGetPhysicalDeviceProperties(rb_phys, &props);
    limits = props.limits;
    push = (PFN_vkCmdPushDescriptorSetKHR)vkGetDeviceProcAddr(rb_dev, "vkCmdPushDescriptorSetKHR");
    if (!push) return false;
    for (int i = 0; i < 2; i++) {
        VkSamplerCreateInfo s = { .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
                                  .magFilter = i ? VK_FILTER_NEAREST : VK_FILTER_LINEAR,
                                  .minFilter = i ? VK_FILTER_NEAREST : VK_FILTER_LINEAR,
                                  .addressModeU = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
                                  .addressModeV = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE };
        if (vkCreateSampler(rb_dev, &s, NULL, &samplers[i])) return false;
    }
    VkDescriptorSetLayoutBinding uniform = { 0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1, VK_SHADER_STAGE_VERTEX_BIT, NULL };
    VkDescriptorSetLayoutCreateInfo set = { .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
                                            .bindingCount = 1,
                                            .pBindings = &uniform };
    if (vkCreateDescriptorSetLayout(rb_dev, &set, NULL, &sets[0])) return false;
    for (int i = 0; i < 3; i++) {
        // Sprites: texture + sampler. Model: up to three textures. Merge: two textures + sampler.
        VkDescriptorSetLayoutBinding bindings[3];
        set.flags = VK_DESCRIPTOR_SET_LAYOUT_CREATE_PUSH_DESCRIPTOR_BIT_KHR;
        set.bindingCount = i == 0 ? 2 : 3;
        set.pBindings = bindings;
        for (uint32_t j = 0; j < set.bindingCount; j++)
            bindings[j] = (VkDescriptorSetLayoutBinding){ j,
                                                          i != 1 && j == set.bindingCount - 1 ? VK_DESCRIPTOR_TYPE_SAMPLER
                                                                                              : VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
                                                          1, VK_SHADER_STAGE_FRAGMENT_BIT, NULL };
        if (vkCreateDescriptorSetLayout(rb_dev, &set, NULL, &sets[i + 1])) return false;
        VkDescriptorSetLayout pair[] = { sets[0], sets[i + 1] };
        VkPipelineLayoutCreateInfo li = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
                                          .setLayoutCount = 2,
                                          .pSetLayouts = pair };
        if (vkCreatePipelineLayout(rb_dev, &li, NULL, &layouts[i])) return false;
    }
    VkDescriptorPoolSize size = { VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, RB_FRAMES };
    VkDescriptorPoolCreateInfo di = {
        .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO, .maxSets = RB_FRAMES, .poolSizeCount = 1, .pPoolSizes = &size
    };
    if (vkCreateDescriptorPool(rb_dev, &di, NULL, &uniforms)) return false;
    for (int i = 0; i < RB_FRAMES; i++) {
        Frame *f = &frames[i];
        VkCommandPoolCreateInfo pi = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = rb_family };
        VkFenceCreateInfo fi = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .flags = VK_FENCE_CREATE_SIGNALED_BIT };
        if (vkCreateCommandPool(rb_dev, &pi, NULL, &f->pool) || vkCreateFence(rb_dev, &fi, NULL, &f->fence)) return false;
        VkCommandBufferAllocateInfo ci = { VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, NULL, f->pool,
                                           VK_COMMAND_BUFFER_LEVEL_PRIMARY, 1 };
        VkDescriptorSetAllocateInfo ai = { VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, NULL, uniforms, 1, sets };
        if (vkAllocateCommandBuffers(rb_dev, &ci, &f->cmd) || vkAllocateDescriptorSets(rb_dev, &ai, &f->uniform)) return false;
    }
    return true;
}

void rb_idle(void) { vkDeviceWaitIdle(rb_dev); }

static void close_renderer(void) {
    for (int i = 0; i < RB_FRAMES; i++) {
        Frame *f = &frames[i];
        vkDestroyCommandPool(rb_dev, f->pool, NULL);
        vkDestroyFence(rb_dev, f->fence, NULL);
        reset_pages(&f->pages, true);
    }
    for (int i = 0; i <= RB_MERGE; i++)
        vkDestroyPipeline(rb_dev, pipes[i], NULL);
    for (int i = 0; i < 3; i++)
        vkDestroyPipelineLayout(rb_dev, layouts[i], NULL);
    vkDestroyDescriptorPool(rb_dev, uniforms, NULL);
    for (int i = 0; i < 4; i++)
        vkDestroyDescriptorSetLayout(rb_dev, sets[i], NULL);
    for (int i = 0; i < 2; i++)
        vkDestroySampler(rb_dev, samplers[i], NULL);
}

static int layout_index(int i) { return i < RB_FIRST_PASS ? 0 : i == RB_MERGE ? 2 : 1; }

bool rb_pipeline(int i, Shader vs, Shader fs) {
    bool sprite = i < RB_FIRST_PASS, add = i == RB_ADD;
    VkPipelineShaderStageCreateInfo stages[2] = { 0 };
    bool ok = false;
    for (int j = 0; j < 2; j++) {
        Shader s = j ? fs : vs;
        VkShaderModuleCreateInfo mi = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
                                        .codeSize = s.size,
                                        .pCode = (const uint32_t *)s.data };
        stages[j] = (VkPipelineShaderStageCreateInfo){ .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
                                                       .stage = j ? VK_SHADER_STAGE_FRAGMENT_BIT : VK_SHADER_STAGE_VERTEX_BIT,
                                                       .pName = "main" };
        if (vkCreateShaderModule(rb_dev, &mi, NULL, &stages[j].module)) goto done;
    }
    VkVertexInputBindingDescription bind = { 0, sizeof(Vertex), VK_VERTEX_INPUT_RATE_VERTEX };
    VkVertexInputAttributeDescription attr[] = { { 0, 0, VK_FORMAT_R32G32_SFLOAT, 0 },
                                                 { 1, 0, VK_FORMAT_R32G32_SFLOAT, 8 },
                                                 { 2, 0, VK_FORMAT_R8G8B8A8_UNORM, 16 } };
    VkPipelineVertexInputStateCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
                                                .vertexBindingDescriptionCount = sprite,
                                                .pVertexBindingDescriptions = &bind,
                                                .vertexAttributeDescriptionCount = sprite ? 3 : 0,
                                                .pVertexAttributeDescriptions = attr };
    VkPipelineInputAssemblyStateCreateInfo ia = { .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
                                                  .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
    VkPipelineViewportStateCreateInfo viewport = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
                                                   .viewportCount = 1,
                                                   .scissorCount = 1 };
    VkPipelineRasterizationStateCreateInfo raster = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
                                                      .lineWidth = 1 };
    VkPipelineMultisampleStateCreateInfo ms = { .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
                                                .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
    VkPipelineColorBlendAttachmentState blend = { .blendEnable = sprite,
                                                  .srcColorBlendFactor = VK_BLEND_FACTOR_SRC_ALPHA,
                                                  .dstColorBlendFactor =
                                                      add ? VK_BLEND_FACTOR_ONE : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                                  .srcAlphaBlendFactor = add ? VK_BLEND_FACTOR_ZERO : VK_BLEND_FACTOR_ONE,
                                                  .dstAlphaBlendFactor =
                                                      add ? VK_BLEND_FACTOR_ONE : VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                                                  .colorWriteMask = 15 };
    VkPipelineColorBlendStateCreateInfo cb = { .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
                                               .attachmentCount = 1,
                                               .pAttachments = &blend };
    VkDynamicState dyn[] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
    VkPipelineDynamicStateCreateInfo ds = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
                                            .dynamicStateCount = 2,
                                            .pDynamicStates = dyn };
    VkFormat fmt = sprite ? VK_FORMAT_B8G8R8A8_UNORM : i == RB_MERGE ? VK_FORMAT_R8G8B8A8_UNORM : VK_FORMAT_R16G16B16A16_SFLOAT;
    VkPipelineRenderingCreateInfo render = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
                                             .colorAttachmentCount = 1,
                                             .pColorAttachmentFormats = &fmt };
    VkGraphicsPipelineCreateInfo info = { .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                                          .pNext = &render,
                                          .stageCount = 2,
                                          .pStages = stages,
                                          .pVertexInputState = &vi,
                                          .pInputAssemblyState = &ia,
                                          .pViewportState = &viewport,
                                          .pRasterizationState = &raster,
                                          .pMultisampleState = &ms,
                                          .pColorBlendState = &cb,
                                          .pDynamicState = &ds,
                                          .layout = layouts[layout_index(i)] };
    ok = vkCreateGraphicsPipelines(rb_dev, VK_NULL_HANDLE, 1, &info, NULL, &pipes[i]) == VK_SUCCESS;
done:
    for (int j = 0; j < 2; j++)
        vkDestroyShaderModule(rb_dev, stages[j].module, NULL);
    return ok;
}

void rb_destroy(Image *img) {
    vkDestroyImageView(rb_dev, img->view, NULL);
    vkDestroyImage(rb_dev, img->handle, NULL);
    vkFreeMemory(rb_dev, img->memory, NULL);
    SDL_free(img);
}

Image *rb_new_image(int w, int h, bool target, bool half) {
    Image *img = SDL_calloc(1, sizeof *img);
    if (!img) return NULL;
    VkImageCreateInfo ci = { .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
                             .imageType = VK_IMAGE_TYPE_2D,
                             .format = half ? VK_FORMAT_R16G16B16A16_SFLOAT : VK_FORMAT_R8G8B8A8_UNORM,
                             .extent = { w, h, 1 },
                             .mipLevels = 1,
                             .arrayLayers = 1,
                             .samples = VK_SAMPLE_COUNT_1_BIT,
                             .usage = VK_IMAGE_USAGE_SAMPLED_BIT |
                                      (target ? VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT : VK_IMAGE_USAGE_TRANSFER_DST_BIT) };
    if (vkCreateImage(rb_dev, &ci, NULL, &img->handle)) goto fail;
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(rb_dev, img->handle, &req);
    VkPhysicalDeviceMemoryProperties mem;
    vkGetPhysicalDeviceMemoryProperties(rb_phys, &mem);
    uint32_t type = 0;
    while (type < mem.memoryTypeCount &&
           (!(req.memoryTypeBits & (1u << type)) || !(mem.memoryTypes[type].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)))
        type++;
    VkMemoryAllocateInfo ai = { VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, NULL, req.size, type };
    if (type == mem.memoryTypeCount || vkAllocateMemory(rb_dev, &ai, NULL, &img->memory) ||
        vkBindImageMemory(rb_dev, img->handle, img->memory, 0))
        goto fail;
    VkImageViewCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
                                 .image = img->handle,
                                 .viewType = VK_IMAGE_VIEW_TYPE_2D,
                                 .format = ci.format,
                                 .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
    if (!vkCreateImageView(rb_dev, &vi, NULL, &img->view)) return img;
fail:
    rb_destroy(img);
    return NULL;
}

bool rb_start(int slot) {
    frame = &frames[slot];
    if (vkWaitForFences(rb_dev, 1, &frame->fence, VK_TRUE, UINT64_MAX) || vkResetCommandPool(rb_dev, frame->pool, 0)) return false;
    reset_pages(&frame->pages, false);
    VkCommandBufferBeginInfo bi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
                                    .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
    return !vkBeginCommandBuffer(frame->cmd, &bi);
}

static VkPipelineStageFlags access_for(VkImageLayout layout, VkAccessFlags *access) {
    switch (layout) {
    case VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL:
        *access = VK_ACCESS_TRANSFER_WRITE_BIT;
        return VK_PIPELINE_STAGE_TRANSFER_BIT;
    case VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL:
        *access = VK_ACCESS_SHADER_READ_BIT;
        return VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT;
    case VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL:
        *access = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT;
        return VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    default:
        *access = 0;
        return VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    }
}

static void transition(Image *img, VkImageLayout layout) {
    VkImageMemoryBarrier b = { .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
                               .oldLayout = img->layout,
                               .newLayout = layout,
                               .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                               .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
                               .image = img->handle,
                               .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 } };
    VkPipelineStageFlags src = access_for(img->layout, &b.srcAccessMask), dst = access_for(layout, &b.dstAccessMask);
    vkCmdPipelineBarrier(frame->cmd, src, dst, 0, 0, NULL, 0, NULL, 1, &b);
    img->layout = layout;
}

bool rb_upload(Image *img, const void *pixels, int w, int y, int h) {
    size_t offset, size = (size_t)w * h * 4;
    Page *p = reserve(&frame->pages, size, 4, &offset);
    if (!p) return false;
    SDL_memcpy(p->data + offset, pixels, size);
    transition(img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
    VkBufferImageCopy copy = { .bufferOffset = offset,
                               .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
                               .imageOffset = { 0, y, 0 },
                               .imageExtent = { w, h, 1 } };
    vkCmdCopyBufferToImage(frame->cmd, p->buffer.handle, img->handle, img->layout, 1, &copy);
    transition(img, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    return true;
}

static void target_begin(Image *img, int w, int h, const float *clear) {
    transition(img, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);
    VkRenderingAttachmentInfo color = { .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
                                        .imageView = img->view,
                                        .imageLayout = img->layout,
                                        .loadOp = clear ? VK_ATTACHMENT_LOAD_OP_CLEAR : VK_ATTACHMENT_LOAD_OP_DONT_CARE,
                                        .storeOp = VK_ATTACHMENT_STORE_OP_STORE };
    if (clear) SDL_memcpy(color.clearValue.color.float32, clear, 16);
    VkRenderingInfo ri = { .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
                           .renderArea.extent = { w, h },
                           .layerCount = 1,
                           .colorAttachmentCount = 1,
                           .pColorAttachments = &color };
    vkCmdBeginRendering(frame->cmd, &ri);
    vkCmdSetViewport(frame->cmd, 0, 1, &(VkViewport){ 0, h, w, -h, 0, 1 });
    vkCmdSetScissor(frame->cmd, 0, 1, &ri.renderArea);
}

static void bind_inputs(int layout, Image **images, int count, int nearest) {
    VkDescriptorImageInfo info[3];
    VkWriteDescriptorSet writes[3];
    int n = count + (layout != 1);
    for (int i = 0; i < n; i++) {
        info[i] = i < count ? (VkDescriptorImageInfo){ .imageView = images[i]->view,
                                                       .imageLayout = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL }
                            : (VkDescriptorImageInfo){ .sampler = samplers[nearest] };
        writes[i] =
            (VkWriteDescriptorSet){ .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                    .dstBinding = i,
                                    .descriptorCount = 1,
                                    .descriptorType = i < count ? VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE : VK_DESCRIPTOR_TYPE_SAMPLER,
                                    .pImageInfo = &info[i] };
    }
    push(frame->cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layouts[layout], 1, n, writes);
}

void rb_pass(int i, Image *dst, int w, int h, Image **inputs, int count) {
    target_begin(dst, w, h, NULL);
    vkCmdBindPipeline(frame->cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[i]);
    bind_inputs(layout_index(i), inputs, count, 0);
    vkCmdDraw(frame->cmd, 3, 1, 0, 0);
    vkCmdEndRendering(frame->cmd);
    transition(dst, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
}

static Image screen;
static int last_pipe, last_filter;
static Image *last_image;

bool rb_begin(int w, int h, const float size[4], const float clear[4], const Vertex *verts, size_t vb, const uint32_t *indices,
              size_t ib) {
    size_t offset;
    Page *p = reserve(&frame->pages, 16 + vb + ib, limits.minUniformBufferOffsetAlignment, &offset);
    if (!p || !acquire(w, h)) return false;
    SDL_memcpy(p->data + offset, size, 16);
    VkDescriptorBufferInfo ubo = { p->buffer.handle, offset, 16 };
    VkWriteDescriptorSet write = { .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
                                   .dstSet = frame->uniform,
                                   .descriptorCount = 1,
                                   .descriptorType = VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER,
                                   .pBufferInfo = &ubo };
    vkUpdateDescriptorSets(rb_dev, 1, &write, 0, NULL);
    vkCmdBindDescriptorSets(frame->cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, layouts[0], 0, 1, &frame->uniform, 0, NULL);
    if (vb && ib) {
        VkDeviceSize v = offset + 16;
        SDL_memcpy(p->data + v, verts, vb);
        SDL_memcpy(p->data + v + vb, indices, ib);
        vkCmdBindVertexBuffers(frame->cmd, 0, 1, &p->buffer.handle, &v);
        vkCmdBindIndexBuffer(frame->cmd, p->buffer.handle, v + vb, VK_INDEX_TYPE_UINT32);
    }
    screen = (Image){ .handle = rb_images[rb_image], .view = rb_views[rb_image] };
    target_begin(&screen, rb_extent.width, rb_extent.height, clear);
    last_pipe = -1;
    last_image = NULL;
    return true;
}

void rb_draw(int i, Image *img, int nearest, SDL_Rect box, uint32_t first, uint32_t count) {
    if (last_pipe != i) {
        vkCmdBindPipeline(frame->cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipes[i]);
        last_pipe = i;
    }
    if (last_image != img || last_filter != nearest) {
        bind_inputs(0, &img, 1, nearest);
        last_image = img;
        last_filter = nearest;
    }
    vkCmdSetScissor(frame->cmd, 0, 1, &(VkRect2D){ { box.x, box.y }, { box.w, box.h } });
    vkCmdDrawIndexed(frame->cmd, count, 1, first, 0, 0);
}

bool rb_end(bool hold) {
    (void)hold;
    vkCmdEndRendering(frame->cmd);
    transition(&screen, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR);
    if (vkEndCommandBuffer(frame->cmd) || vkResetFences(rb_dev, 1, &frame->fence)) return false;
    VkLatencySubmissionPresentIdNV id = { .sType = VK_STRUCTURE_TYPE_LATENCY_SUBMISSION_PRESENT_ID_NV, .presentID = rb_present_id };
    VkPipelineStageFlags wait = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
    VkSubmitInfo info = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                          .pNext = rb_reflex && rb_reflex_mode ? &id : NULL,
                          .waitSemaphoreCount = 1,
                          .pWaitSemaphores = &rb_acquired[rb_acquire_next],
                          .pWaitDstStageMask = &wait,
                          .commandBufferCount = 1,
                          .pCommandBuffers = &frame->cmd,
                          .signalSemaphoreCount = 1,
                          .pSignalSemaphores = &rb_rendered[rb_image] };
    rb_acquire_next = (rb_acquire_next + 1) % (rb_image_count + 1);
    return vkQueueSubmit(rb_queue, 1, &info, frame->fence) == VK_SUCCESS;
}
