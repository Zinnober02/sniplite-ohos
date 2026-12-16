//
// compositor.zig
//
// 鸿蒙 Vulkan 合成器：ArkTS 交出 NodeContent 之后，本侧在这里建 XComponent 节点、
// 从 SurfaceHolder 拿 OHNativeWindow，用 VK_OHOS_surface 建交换链，把核心的 25 个
// 语义层合成到每屏一个的 surface 上；不画层的窗口（对话框、录屏条、贴图）走整帧纹理。
//

const std = @import("std");
const types = @import("sniplite_types");
const state = @import("state.zig");
const platform = @import("platform.zig");
const capture = @import("capture.zig");
const input = @import("input.zig");
const ui_thread = @import("ui_thread.zig");

const gpa = std.heap.c_allocator;

// ---- Vulkan 常量 ----------------------------------------------------------

const vk_success: c_int = 0;
const vk_error_out_of_date: c_int = -1000001004;
const vk_suboptimal: c_int = 1000001003;

const st_application_info: u32 = 0;
const st_instance_create_info: u32 = 1;
const st_device_queue_create_info: u32 = 2;
const st_device_create_info: u32 = 3;
const st_submit_info: u32 = 4;
const st_memory_allocate_info: u32 = 5;
const st_fence_create_info: u32 = 8;
const st_semaphore_create_info: u32 = 9;
const st_buffer_create_info: u32 = 12;
const st_image_create_info: u32 = 14;
const st_image_view_create_info: u32 = 15;
const st_shader_module_create_info: u32 = 16;
const st_pipeline_shader_stage_create_info: u32 = 18;
const st_pipeline_vertex_input_state_create_info: u32 = 19;
const st_pipeline_input_assembly_state_create_info: u32 = 20;
const st_pipeline_viewport_state_create_info: u32 = 22;
const st_pipeline_rasterization_state_create_info: u32 = 23;
const st_pipeline_multisample_state_create_info: u32 = 24;
const st_pipeline_color_blend_state_create_info: u32 = 26;
const st_graphics_pipeline_create_info: u32 = 28;
const st_pipeline_layout_create_info: u32 = 30;
const st_sampler_create_info: u32 = 31;
const st_descriptor_set_layout_create_info: u32 = 32;
const st_descriptor_pool_create_info: u32 = 33;
const st_descriptor_set_allocate_info: u32 = 34;
const st_write_descriptor_set: u32 = 35;
const st_framebuffer_create_info: u32 = 37;
const st_render_pass_create_info: u32 = 38;
const st_command_pool_create_info: u32 = 39;
const st_command_buffer_allocate_info: u32 = 40;
const st_command_buffer_begin_info: u32 = 42;
const st_render_pass_begin_info: u32 = 43;
const st_swapchain_create_info_khr: u32 = 1000001000;
const st_present_info_khr: u32 = 1000001001;
const st_surface_create_info_ohos: u32 = 1000685000;
const st_image_memory_barrier: u32 = 46;

const format_b8g8r8a8_unorm: u32 = 44;
const format_r8g8b8a8_unorm: u32 = 37;
const format_r32g32_sfloat: u32 = 103;
const format_r32_sfloat: u32 = 100;
const color_space_srgb_nonlinear: u32 = 0;

const image_usage_transfer_dst: u32 = 0x2;
const image_usage_sampled: u32 = 0x4;
const image_usage_color_attachment: u32 = 0x10;
const image_type_2d: u32 = 1;
const image_tiling_optimal: u32 = 0;
const sample_count_1: u32 = 1;
const sharing_mode_exclusive: u32 = 0;

const layout_undefined: u32 = 0;
const layout_color_attachment_optimal: u32 = 2;
const layout_shader_read_only_optimal: u32 = 5;
const layout_transfer_dst_optimal: u32 = 7;
const layout_present_src: u32 = 1000001002;

const access_shader_read: u32 = 0x20;
const access_color_attachment_write: u32 = 0x400;
const access_transfer_write: u32 = 0x1000;

const stage_top_of_pipe: u32 = 0x1;
const stage_fragment_shader: u32 = 0x80;
const stage_color_attachment_output: u32 = 0x400;
const stage_transfer: u32 = 0x1000;

const queue_graphics: u32 = 0x1;
const composite_alpha_opaque: u32 = 0x1;
const composite_alpha_inherit: u32 = 0x8;
const present_mode_mailbox: u32 = 1;
const present_mode_fifo: u32 = 2;

const load_op_clear: u32 = 1;
const store_op_store: u32 = 0;
const aspect_color: u32 = 0x1;
const image_view_type_2d: u32 = 1;
const shader_stage_vertex: u32 = 0x1;
const shader_stage_fragment: u32 = 0x10;
const topology_triangle_list: u32 = 3;
const polygon_mode_fill: u32 = 0;
const cull_mode_none: u32 = 0;
const front_face_ccw: u32 = 0;
const blend_factor_one: u32 = 1;
const blend_factor_one_minus_src_alpha: u32 = 7;
const blend_op_add: u32 = 0;
const color_component_all: u32 = 0xF;
const descriptor_sampler: u32 = 0;
const descriptor_sampled_image: u32 = 2;
const descriptor_stage_all_graphics: u32 = 0x1F;
const filter_nearest: u32 = 0;
const sampler_mipmap_mode_nearest: u32 = 0;
const sampler_address_clamp_to_edge: u32 = 2;
const border_color_float_opaque_black: u32 = 0;
const compare_op_never: u32 = 0;

const memory_device_local: u32 = 0x1;
const memory_host_visible: u32 = 0x2;
const memory_host_coherent: u32 = 0x4;
const buffer_usage_transfer_src: u32 = 0x1;
const buffer_usage_vertex: u32 = 0x20;
const command_pool_create_reset: u32 = 0x2;
const command_buffer_level_primary: u32 = 0;
const command_buffer_usage_one_time_submit: u32 = 0x1;
const descriptor_pool_free_set: u32 = 0x2;
const fence_create_signaled: u32 = 0x1;
const vertex_input_rate_vertex: u32 = 0;
const api_version_1_0: u32 = 4194304;

const max_swapchain_images = 8;
const max_surfaces = 8;
const layer_slots = 32;
const layer_kind_count: usize = @intFromEnum(types.LayerKind.count);
const max_layers = @as(usize, types.MAX_DISPLAYS) * layer_slots;

// ---- Vulkan 结构 ----------------------------------------------------------

const ApplicationInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    application_name: ?[*:0]const u8,
    application_version: u32,
    engine_name: ?[*:0]const u8,
    engine_version: u32,
    api_version: u32,
};

const InstanceCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    application_info: *const ApplicationInfo,
    layer_count: u32,
    layer_names: ?[*]const [*:0]const u8,
    extension_count: u32,
    extension_names: [*]const [*:0]const u8,
};

const DeviceQueueCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    family_index: u32,
    queue_count: u32,
    priorities: [*]const f32,
};

const DeviceCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    queue_count: u32,
    queues: [*]const DeviceQueueCreateInfo,
    layer_count: u32,
    layer_names: ?[*]const [*:0]const u8,
    extension_count: u32,
    extension_names: [*]const [*:0]const u8,
    enabled_features: ?*anyopaque,
};

const Extent2D = extern struct { width: u32, height: u32 };
const Extent3D = extern struct { width: u32, height: u32, depth: u32 };
const Offset2D = extern struct { x: i32, y: i32 };
const Offset3D = extern struct { x: i32, y: i32, z: i32 };
const Rect2D = extern struct { offset: Offset2D, extent: Extent2D };

const QueueFamilyProperties = extern struct {
    queue_flags: u32,
    queue_count: u32,
    timestamp_valid_bits: u32,
    granularity: Extent3D,
};

const SurfaceCreateInfoOHOS = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    window: *anyopaque,
};

const SurfaceCapabilities = extern struct {
    min_image_count: u32,
    max_image_count: u32,
    current_extent: Extent2D,
    min_image_extent: Extent2D,
    max_image_extent: Extent2D,
    max_image_array_layers: u32,
    supported_transforms: u32,
    current_transform: u32,
    supported_composite_alpha: u32,
    supported_usage_flags: u32,
};

const SurfaceFormat = extern struct { format: u32, color_space: u32 };

const SwapchainCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    surface: u64,
    min_image_count: u32,
    image_format: u32,
    image_color_space: u32,
    image_extent: Extent2D,
    image_array_layers: u32,
    image_usage: u32,
    image_sharing_mode: u32,
    queue_family_index_count: u32,
    queue_family_indices: ?[*]const u32,
    pre_transform: u32,
    composite_alpha: u32,
    present_mode: u32,
    clipped: u32,
    old_swapchain: u64,
};

const ComponentMapping = extern struct { r: u32, g: u32, b: u32, a: u32 };
const ImageSubresourceRange = extern struct {
    aspect_mask: u32,
    base_mip_level: u32,
    level_count: u32,
    base_array_layer: u32,
    layer_count: u32,
};

const ImageViewCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    image: u64,
    view_type: u32,
    format: u32,
    components: ComponentMapping,
    subresource_range: ImageSubresourceRange,
};

const AttachmentDescription = extern struct {
    flags: u32,
    format: u32,
    samples: u32,
    load_op: u32,
    store_op: u32,
    stencil_load_op: u32,
    stencil_store_op: u32,
    initial_layout: u32,
    final_layout: u32,
};

const AttachmentReference = extern struct { attachment: u32, layout: u32 };

const SubpassDescription = extern struct {
    flags: u32,
    bind_point: u32,
    input_count: u32,
    inputs: ?[*]const AttachmentReference,
    color_count: u32,
    colors: [*]const AttachmentReference,
    resolves: ?[*]const AttachmentReference,
    depth: ?*const AttachmentReference,
    preserve_count: u32,
    preserves: ?[*]const u32,
};

const SubpassDependency = extern struct {
    src_subpass: u32,
    dst_subpass: u32,
    src_stage_mask: u32,
    dst_stage_mask: u32,
    src_access_mask: u32,
    dst_access_mask: u32,
    flags: u32,
};

const RenderPassCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    attachment_count: u32,
    attachments: [*]const AttachmentDescription,
    subpass_count: u32,
    subpasses: [*]const SubpassDescription,
    dependency_count: u32,
    dependencies: ?*const SubpassDependency,
};

const FramebufferCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    render_pass: u64,
    attachment_count: u32,
    attachments: [*]const u64,
    width: u32,
    height: u32,
    layers: u32,
};

const CommandPoolCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    family_index: u32,
};

const CommandBufferAllocateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    pool: u64,
    level: u32,
    count: u32,
};

const CommandBufferBeginInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    inheritance: ?*const anyopaque,
};

const ClearColorValue = extern union { float32: [4]f32, int32: [4]i32, uint32: [4]u32 };
const ClearValue = extern struct { color: ClearColorValue };

const RenderPassBeginInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    render_pass: u64,
    framebuffer: u64,
    render_area: Rect2D,
    clear_count: u32,
    clears: ?[*]const ClearValue,
};

const Viewport = extern struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    min_depth: f32,
    max_depth: f32,
};

const ShaderModuleCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    code_size: usize,
    code: [*]const u32,
};

const PipelineShaderStageCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    stage: u32,
    module: u64,
    entry: [*:0]const u8,
    specialization: ?*const anyopaque,
};

const VertexInputBindingDescription = extern struct { binding: u32, stride: u32, input_rate: u32 };
const VertexInputAttributeDescription = extern struct {
    location: u32,
    binding: u32,
    format: u32,
    offset: u32,
};

const PipelineVertexInputStateCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    binding_count: u32,
    bindings: [*]const VertexInputBindingDescription,
    attribute_count: u32,
    attributes: [*]const VertexInputAttributeDescription,
};

const PipelineInputAssemblyStateCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    topology: u32,
    primitive_restart: u32,
};

const PipelineViewportStateCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    viewport_count: u32,
    viewports: [*]const Viewport,
    scissor_count: u32,
    scissors: [*]const Rect2D,
};

const PipelineRasterizationStateCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    depth_clamp: u32,
    rasterizer_discard: u32,
    polygon_mode: u32,
    cull_mode: u32,
    front_face: u32,
    depth_bias: u32,
    depth_bias_constant: f32,
    depth_bias_clamp: f32,
    depth_bias_slope: f32,
    line_width: f32,
};

const PipelineMultisampleStateCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    rasterization_samples: u32,
    sample_shading: u32,
    min_sample_shading: f32,
    sample_mask: ?*const u32,
    alpha_to_coverage: u32,
    alpha_to_one: u32,
};

const PipelineColorBlendAttachmentState = extern struct {
    blend_enable: u32,
    src_color: u32,
    dst_color: u32,
    color_op: u32,
    src_alpha: u32,
    dst_alpha: u32,
    alpha_op: u32,
    color_write_mask: u32,
};

const PipelineColorBlendStateCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    logic_op_enable: u32,
    logic_op: u32,
    attachment_count: u32,
    attachments: [*]const PipelineColorBlendAttachmentState,
    blend_constants: [4]f32,
};

const PipelineLayoutCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    set_layout_count: u32,
    set_layouts: ?[*]const u64,
    push_range_count: u32,
    push_ranges: ?*const anyopaque,
};

const GraphicsPipelineCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    stage_count: u32,
    stages: [*]const PipelineShaderStageCreateInfo,
    vertex_input: *const PipelineVertexInputStateCreateInfo,
    input_assembly: *const PipelineInputAssemblyStateCreateInfo,
    tessellation: ?*const anyopaque,
    viewport_state: *const PipelineViewportStateCreateInfo,
    rasterization: *const PipelineRasterizationStateCreateInfo,
    multisample: *const PipelineMultisampleStateCreateInfo,
    depth_stencil: ?*const anyopaque,
    color_blend: *const PipelineColorBlendStateCreateInfo,
    dynamic_state: ?*const anyopaque,
    layout: u64,
    render_pass: u64,
    subpass: u32,
    base_pipeline: u64,
    base_index: i32,
};

const DescriptorSetLayoutBinding = extern struct {
    binding: u32,
    descriptor_type: u32,
    count: u32,
    stage_flags: u32,
    immutable_samplers: ?[*]const u64,
};

const DescriptorSetLayoutCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    binding_count: u32,
    bindings: [*]const DescriptorSetLayoutBinding,
};

const DescriptorPoolSize = extern struct { descriptor_type: u32, count: u32 };

const DescriptorPoolCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    max_sets: u32,
    size_count: u32,
    sizes: [*]const DescriptorPoolSize,
};

const DescriptorSetAllocateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    pool: u64,
    count: u32,
    layouts: [*]const u64,
};

const DescriptorImageInfo = extern struct {
    sampler: u64,
    image_view: u64,
    image_layout: u32,
};

const WriteDescriptorSet = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    dst_set: u64,
    dst_binding: u32,
    dst_array_element: u32,
    descriptor_count: u32,
    descriptor_type: u32,
    image_info: ?[*]const DescriptorImageInfo,
    buffer_info: ?*const anyopaque,
    texel_buffer_view: ?*const anyopaque,
};

const SamplerCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    mag_filter: u32,
    min_filter: u32,
    mipmap_mode: u32,
    address_u: u32,
    address_v: u32,
    address_w: u32,
    mip_lod_bias: f32,
    anisotropy_enable: u32,
    max_anisotropy: f32,
    compare_enable: u32,
    compare_op: u32,
    min_lod: f32,
    max_lod: f32,
    border_color: u32,
    unnormalized_coordinates: u32,
};

const ImageCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    image_type: u32,
    format: u32,
    extent: Extent3D,
    mip_levels: u32,
    array_layers: u32,
    samples: u32,
    tiling: u32,
    usage: u32,
    sharing_mode: u32,
    queue_family_index_count: u32,
    queue_family_indices: ?[*]const u32,
    initial_layout: u32,
};

const MemoryRequirements = extern struct { size: u64, alignment: u64, type_bits: u32 };

const MemoryAllocateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    allocation_size: u64,
    memory_type_index: u32,
};

const BufferCreateInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    flags: u32,
    size: u64,
    usage: u32,
    sharing_mode: u32,
    queue_family_index_count: u32,
    queue_family_indices: ?[*]const u32,
};

const MemoryType = extern struct { property_flags: u32, heap_index: u32 };
const MemoryHeap = extern struct { size: u64, flags: u32, reserved: u32 };

const PhysicalDeviceMemoryProperties = extern struct {
    type_count: u32,
    types: [32]MemoryType,
    heap_count: u32,
    heaps: [16]MemoryHeap,
};

const ImageMemoryBarrier = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    src_access_mask: u32,
    dst_access_mask: u32,
    old_layout: u32,
    new_layout: u32,
    src_family: u32,
    dst_family: u32,
    image: u64,
    subresource_range: ImageSubresourceRange,
};

const ImageSubresourceLayers = extern struct {
    aspect_mask: u32,
    mip_level: u32,
    base_array_layer: u32,
    layer_count: u32,
};

const BufferImageCopy = extern struct {
    buffer_offset: u64,
    buffer_row_length: u32,
    buffer_image_height: u32,
    image_subresource: ImageSubresourceLayers,
    image_offset: Offset3D,
    image_extent: Extent3D,
};

const SubmitInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    wait_count: u32,
    waits: ?[*]const u64,
    wait_stages: ?[*]const u32,
    command_count: u32,
    commands: [*]const ?*anyopaque,
    signal_count: u32,
    signals: ?[*]const u64,
};

const PresentInfo = extern struct {
    s_type: u32,
    p_next: ?*const anyopaque,
    wait_count: u32,
    waits: ?[*]const u64,
    swapchain_count: u32,
    swapchains: [*]const u64,
    image_indices: [*]const u32,
    results: ?[*]c_int,
};

const FenceCreateInfo = extern struct { s_type: u32, p_next: ?*const anyopaque, flags: u32 };
const SemaphoreCreateInfo = extern struct { s_type: u32, p_next: ?*const anyopaque, flags: u32 };

// ---- Vulkan 入口（libvulkan.so 直接导出）----------------------------------

const VkInstance = ?*anyopaque;
const VkDevice = ?*anyopaque;
const VkQueue = ?*anyopaque;
const VkCommandBuffer = ?*anyopaque;
const VkPhysicalDevice = u64;

extern "c" fn vkCreateInstance(info: *const InstanceCreateInfo, allocator: ?*const anyopaque, instance: *VkInstance) c_int;
extern "c" fn vkDestroyInstance(instance: VkInstance, allocator: ?*const anyopaque) void;
extern "c" fn vkCreateSurfaceOHOS(instance: VkInstance, info: *const SurfaceCreateInfoOHOS, allocator: ?*const anyopaque, surface: *u64) c_int;
extern "c" fn vkDestroySurfaceKHR(instance: VkInstance, surface: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkEnumeratePhysicalDevices(instance: VkInstance, count: *u32, devices: ?[*]VkPhysicalDevice) c_int;
extern "c" fn vkGetPhysicalDeviceQueueFamilyProperties(device: VkPhysicalDevice, count: *u32, families: ?[*]QueueFamilyProperties) void;
extern "c" fn vkGetPhysicalDeviceMemoryProperties(device: VkPhysicalDevice, properties: *PhysicalDeviceMemoryProperties) void;
extern "c" fn vkGetPhysicalDeviceSurfaceSupportKHR(device: VkPhysicalDevice, family: u32, surface: u64, supported: *u32) c_int;
extern "c" fn vkGetPhysicalDeviceSurfaceCapabilitiesKHR(device: VkPhysicalDevice, surface: u64, caps: *SurfaceCapabilities) c_int;
extern "c" fn vkGetPhysicalDeviceSurfaceFormatsKHR(device: VkPhysicalDevice, surface: u64, count: *u32, formats: ?[*]SurfaceFormat) c_int;
extern "c" fn vkGetPhysicalDeviceSurfacePresentModesKHR(device: VkPhysicalDevice, surface: u64, count: *u32, modes: ?[*]u32) c_int;
extern "c" fn vkCreateDevice(physical: VkPhysicalDevice, info: *const DeviceCreateInfo, allocator: ?*const anyopaque, device: *VkDevice) c_int;
extern "c" fn vkDestroyDevice(device: VkDevice, allocator: ?*const anyopaque) void;
extern "c" fn vkGetDeviceQueue(device: VkDevice, family: u32, index: u32, queue: *VkQueue) void;
extern "c" fn vkDeviceWaitIdle(device: VkDevice) c_int;
extern "c" fn vkCreateSwapchainKHR(device: VkDevice, info: *const SwapchainCreateInfo, allocator: ?*const anyopaque, swapchain: *u64) c_int;
extern "c" fn vkDestroySwapchainKHR(device: VkDevice, swapchain: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkGetSwapchainImagesKHR(device: VkDevice, swapchain: u64, count: *u32, images: ?[*]u64) c_int;
extern "c" fn vkAcquireNextImageKHR(device: VkDevice, swapchain: u64, timeout: u64, semaphore: u64, fence: u64, index: *u32) c_int;
extern "c" fn vkQueuePresentKHR(queue: VkQueue, info: *const PresentInfo) c_int;
extern "c" fn vkCreateImageView(device: VkDevice, info: *const ImageViewCreateInfo, allocator: ?*const anyopaque, view: *u64) c_int;
extern "c" fn vkDestroyImageView(device: VkDevice, view: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkCreateRenderPass(device: VkDevice, info: *const RenderPassCreateInfo, allocator: ?*const anyopaque, pass: *u64) c_int;
extern "c" fn vkCreateFramebuffer(device: VkDevice, info: *const FramebufferCreateInfo, allocator: ?*const anyopaque, buffer: *u64) c_int;
extern "c" fn vkDestroyFramebuffer(device: VkDevice, buffer: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkCreateCommandPool(device: VkDevice, info: *const CommandPoolCreateInfo, allocator: ?*const anyopaque, pool: *u64) c_int;
extern "c" fn vkAllocateCommandBuffers(device: VkDevice, info: *const CommandBufferAllocateInfo, buffers: [*]VkCommandBuffer) c_int;
extern "c" fn vkBeginCommandBuffer(cmd: VkCommandBuffer, info: *const CommandBufferBeginInfo) c_int;
extern "c" fn vkEndCommandBuffer(cmd: VkCommandBuffer) c_int;
extern "c" fn vkCmdBeginRenderPass(cmd: VkCommandBuffer, info: *const RenderPassBeginInfo, contents: u32) void;
extern "c" fn vkCmdEndRenderPass(cmd: VkCommandBuffer) void;
extern "c" fn vkCmdBindPipeline(cmd: VkCommandBuffer, bind_point: u32, pipeline: u64) void;
extern "c" fn vkCmdSetViewport(cmd: VkCommandBuffer, first: u32, count: u32, viewports: [*]const Viewport) void;
extern "c" fn vkCmdSetScissor(cmd: VkCommandBuffer, first: u32, count: u32, scissors: [*]const Rect2D) void;
extern "c" fn vkCmdBindVertexBuffers(cmd: VkCommandBuffer, first: u32, count: u32, buffers: [*]const u64, offsets: [*]const u64) void;
extern "c" fn vkCmdBindDescriptorSets(cmd: VkCommandBuffer, bind_point: u32, layout: u64, first: u32, count: u32, sets: [*]const u64, dynamic_count: u32, dynamic_offsets: ?[*]const u32) void;
extern "c" fn vkCmdDraw(cmd: VkCommandBuffer, vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32) void;
extern "c" fn vkCmdCopyBufferToImage(cmd: VkCommandBuffer, buffer: u64, image: u64, layout: u32, count: u32, regions: [*]const BufferImageCopy) void;
extern "c" fn vkCmdPipelineBarrier(cmd: VkCommandBuffer, src_stage: u32, dst_stage: u32, dependency_flags: u32, memory_count: u32, memory: ?*const anyopaque, buffer_count: u32, buffers: ?*const anyopaque, image_count: u32, images: ?[*]const ImageMemoryBarrier) void;
extern "c" fn vkQueueSubmit(queue: VkQueue, count: u32, submits: [*]const SubmitInfo, fence: u64) c_int;
extern "c" fn vkCreateShaderModule(device: VkDevice, info: *const ShaderModuleCreateInfo, allocator: ?*const anyopaque, module: *u64) c_int;
extern "c" fn vkDestroyShaderModule(device: VkDevice, module: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkCreateGraphicsPipelines(device: VkDevice, cache: u64, count: u32, infos: [*]const GraphicsPipelineCreateInfo, allocator: ?*const anyopaque, pipelines: [*]u64) c_int;
extern "c" fn vkDestroyPipeline(device: VkDevice, pipeline: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkDestroyPipelineLayout(device: VkDevice, layout: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkDestroyDescriptorSetLayout(device: VkDevice, set_layout: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkDestroyDescriptorPool(device: VkDevice, pool: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkDestroySampler(device: VkDevice, sampler: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkDestroyRenderPass(device: VkDevice, pass: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkDestroyCommandPool(device: VkDevice, pool: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkCreatePipelineLayout(device: VkDevice, info: *const PipelineLayoutCreateInfo, allocator: ?*const anyopaque, layout: *u64) c_int;
extern "c" fn vkCreateDescriptorSetLayout(device: VkDevice, info: *const DescriptorSetLayoutCreateInfo, allocator: ?*const anyopaque, set_layout: *u64) c_int;
extern "c" fn vkCreateDescriptorPool(device: VkDevice, info: *const DescriptorPoolCreateInfo, allocator: ?*const anyopaque, pool: *u64) c_int;
extern "c" fn vkAllocateDescriptorSets(device: VkDevice, info: *const DescriptorSetAllocateInfo, sets: [*]u64) c_int;
extern "c" fn vkFreeDescriptorSets(device: VkDevice, pool: u64, count: u32, sets: [*]const u64) c_int;
extern "c" fn vkUpdateDescriptorSets(device: VkDevice, count: u32, writes: [*]const WriteDescriptorSet, copy_count: u32, copies: ?*const anyopaque) void;
extern "c" fn vkFreeCommandBuffers(device: VkDevice, pool: u64, count: u32, buffers: [*]const VkCommandBuffer) void;
extern "c" fn vkCreateSampler(device: VkDevice, info: *const SamplerCreateInfo, allocator: ?*const anyopaque, sampler: *u64) c_int;
extern "c" fn vkCreateImage(device: VkDevice, info: *const ImageCreateInfo, allocator: ?*const anyopaque, image: *u64) c_int;
extern "c" fn vkDestroyImage(device: VkDevice, image: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkGetImageMemoryRequirements(device: VkDevice, image: u64, requirements: *MemoryRequirements) void;
extern "c" fn vkBindImageMemory(device: VkDevice, image: u64, memory: u64, offset: u64) c_int;
extern "c" fn vkAllocateMemory(device: VkDevice, info: *const MemoryAllocateInfo, allocator: ?*const anyopaque, memory: *u64) c_int;
extern "c" fn vkFreeMemory(device: VkDevice, memory: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkCreateBuffer(device: VkDevice, info: *const BufferCreateInfo, allocator: ?*const anyopaque, buffer: *u64) c_int;
extern "c" fn vkDestroyBuffer(device: VkDevice, buffer: u64, allocator: ?*const anyopaque) void;
extern "c" fn vkGetBufferMemoryRequirements(device: VkDevice, buffer: u64, requirements: *MemoryRequirements) void;
extern "c" fn vkBindBufferMemory(device: VkDevice, buffer: u64, memory: u64, offset: u64) c_int;
extern "c" fn vkMapMemory(device: VkDevice, memory: u64, offset: u64, size: u64, flags: u32, data: *?*anyopaque) c_int;
extern "c" fn vkUnmapMemory(device: VkDevice, memory: u64) void;
extern "c" fn vkCreateFence(device: VkDevice, info: *const FenceCreateInfo, allocator: ?*const anyopaque, fence: *u64) c_int;
extern "c" fn vkWaitForFences(device: VkDevice, count: u32, fences: [*]const u64, wait_all: u32, timeout: u64) c_int;
extern "c" fn vkResetFences(device: VkDevice, count: u32, fences: [*]const u64) c_int;
extern "c" fn vkDestroyFence(device: VkDevice, fence: u64, allocator: ?*const anyopaque) void;
// libnative_vsync.so：逐帧动画的节拍来源。
extern "c" fn OH_NativeVSync_Create(name: [*:0]const u8, length: c_uint) ?*anyopaque;
extern "c" fn OH_NativeVSync_RequestFrame(vsync: ?*anyopaque, callback: *const fn (timestamp: i64, data: ?*anyopaque) callconv(.c) void, data: ?*anyopaque) c_int;
extern "c" fn OH_NativeVSync_Destroy(vsync: ?*anyopaque) void;

extern "c" fn vkCreateSemaphore(device: VkDevice, info: *const SemaphoreCreateInfo, allocator: ?*const anyopaque, semaphore: *u64) c_int;
extern "c" fn vkDestroySemaphore(device: VkDevice, semaphore: u64, allocator: ?*const anyopaque) void;

// ---- 顶点布局与着色器 -----------------------------------------------------

// 一个顶点：NDC 位置、纹理坐标、不透明度。与 shaders/quads.wgsl 的 @location 对应。
const Vertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    opacity: f32,
};

const quad_vertex_shader: []const u8 = @embedFile("shaders/quads.spv");

// ---- 图形设备 -------------------------------------------------------------

const Gpu = struct {
    instance: VkInstance,
    physical: VkPhysicalDevice,
    device: VkDevice,
    queue: VkQueue,
    family: u32,
    cmd_pool: u64,
    pipeline: u64,
    pipeline_format: u32,
    pipeline_layout: u64,
    set_layout: u64,
    sampler: u64,
    desc_pool: u64,
    render_pass_format: u32,
    render_pass: u64,
    vertex_buffer: u64,
    vertex_memory: u64,
    vertex_mapped: [*]u8,
    vertex_capacity: usize,
    staging_buffer: u64,
    staging_memory: u64,
    staging_mapped: [*]u8,
    staging_capacity: usize,
};

var gpu: ?Gpu = null;

fn vkFailed(what: []const u8, result: c_int) void {
    std.log.err("Vulkan {s} 失败，结果 {d}", .{ what, result });
}

fn findMemoryType(properties: *const PhysicalDeviceMemoryProperties, type_bits: u32, wanted: u32) ?u32 {
    var i: u32 = 0;
    while (i < properties.type_count) : (i += 1) {
        if ((type_bits & (@as(u32, 1) << @intCast(i))) == 0) continue;
        if ((properties.types[i].property_flags & wanted) == wanted) return i;
    }
    return null;
}

// 建实例与设备。实例只启用交换链需要的两个扩展。
fn createGpu() ?*Gpu {
    if (gpu) |*found| return found;
    const extensions = [_][*:0]const u8{ "VK_KHR_surface", "VK_OHOS_surface" };
    const app = ApplicationInfo{
        .s_type = st_application_info,
        .p_next = null,
        .application_name = "sniplite",
        .application_version = 1,
        .engine_name = null,
        .engine_version = 0,
        .api_version = api_version_1_0,
    };
    const instance_info = InstanceCreateInfo{
        .s_type = st_instance_create_info,
        .p_next = null,
        .flags = 0,
        .application_info = &app,
        .layer_count = 0,
        .layer_names = null,
        .extension_count = extensions.len,
        .extension_names = &extensions,
    };
    var instance: VkInstance = null;
    const created = vkCreateInstance(&instance_info, null, &instance);
    if (created != vk_success or instance == null) {
        vkFailed("vkCreateInstance", created);
        return null;
    }
    var count: u32 = 0;
    if (vkEnumeratePhysicalDevices(instance, &count, null) != vk_success or count == 0) {
        std.log.err("Vulkan 没有可用的物理设备", .{});
        return null;
    }
    var devices: [8]VkPhysicalDevice = @splat(0);
    var total: u32 = @min(count, devices.len);
    if (vkEnumeratePhysicalDevices(instance, &total, &devices) != vk_success) {
        std.log.err("vkEnumeratePhysicalDevices 失败", .{});
        return null;
    }
    const physical = devices[0];
    var family_count: u32 = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &family_count, null);
    var families: [16]QueueFamilyProperties = undefined;
    var family_total: u32 = @min(family_count, families.len);
    vkGetPhysicalDeviceQueueFamilyProperties(physical, &family_total, &families);
    var family: ?u32 = null;
    for (families[0..family_total], 0..) |family_info, index| {
        if (family_info.queue_flags & queue_graphics != 0) {
            family = @intCast(index);
            break;
        }
    }
    const chosen_family = family orelse {
        std.log.err("Vulkan 没有图形队列族", .{});
        return null;
    };
    const priorities = [_]f32{1.0};
    const queue_info = DeviceQueueCreateInfo{
        .s_type = st_device_queue_create_info,
        .p_next = null,
        .flags = 0,
        .family_index = chosen_family,
        .queue_count = 1,
        .priorities = &priorities,
    };
    const device_extensions = [_][*:0]const u8{"VK_KHR_swapchain"};
    const device_info = DeviceCreateInfo{
        .s_type = st_device_create_info,
        .p_next = null,
        .flags = 0,
        .queue_count = 1,
        .queues = @as([*]const DeviceQueueCreateInfo, @ptrCast(&queue_info)),
        .layer_count = 0,
        .layer_names = null,
        .extension_count = device_extensions.len,
        .extension_names = &device_extensions,
        .enabled_features = null,
    };
    var device: VkDevice = null;
    const device_result = vkCreateDevice(physical, &device_info, null, &device);
    if (device_result != vk_success or device == null) {
        vkFailed("vkCreateDevice", device_result);
        return null;
    }
    var queue: VkQueue = null;
    vkGetDeviceQueue(device, chosen_family, 0, &queue);
    const pool_info = CommandPoolCreateInfo{
        .s_type = st_command_pool_create_info,
        .p_next = null,
        .flags = command_pool_create_reset,
        .family_index = chosen_family,
    };
    var cmd_pool: u64 = 0;
    const pool_result = vkCreateCommandPool(device, &pool_info, null, &cmd_pool);
    if (pool_result != vk_success) {
        vkFailed("vkCreateCommandPool", pool_result);
        return null;
    }

    gpu = .{
        .instance = instance,
        .physical = physical,
        .device = device,
        .queue = queue,
        .family = chosen_family,
        .cmd_pool = cmd_pool,
        .pipeline = 0,
        .pipeline_format = 0,
        .pipeline_layout = 0,
        .set_layout = 0,
        .sampler = 0,
        .desc_pool = 0,
        .render_pass_format = 0,
        .render_pass = 0,
        .vertex_buffer = 0,
        .vertex_memory = 0,
        .vertex_mapped = undefined,
        .vertex_capacity = 0,
        .staging_buffer = 0,
        .staging_memory = 0,
        .staging_mapped = undefined,
        .staging_capacity = 0,
    };
    return &gpu.?;
}

// ---- 资源 -----------------------------------------------------------------

const Texture = struct {
    image: u64 = 0,
    memory: u64 = 0,
    view: u64 = 0,
    set: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    layout: u32 = layout_undefined,
};

fn acquireDescriptorSet(g: *Gpu) ?u64 {
    const layout = g.set_layout;
    const info = DescriptorSetAllocateInfo{
        .s_type = st_descriptor_set_allocate_info,
        .p_next = null,
        .pool = g.desc_pool,
        .count = 1,
        .layouts = @ptrCast(&layout),
    };
    var set: u64 = 0;
    if (vkAllocateDescriptorSets(g.device, &info, @ptrCast(&set)) != vk_success) {
        std.log.err("vkAllocateDescriptorSets 失败", .{});
        return null;
    }
    return set;
}

fn createTexture(g: *Gpu, width: u32, height: u32) ?Texture {
    var texture = Texture{ .width = width, .height = height };
    const image_info = ImageCreateInfo{
        .s_type = st_image_create_info,
        .p_next = null,
        .flags = 0,
        .image_type = image_type_2d,
        .format = format_b8g8r8a8_unorm,
        .extent = .{ .width = width, .height = height, .depth = 1 },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = sample_count_1,
        .tiling = image_tiling_optimal,
        .usage = image_usage_transfer_dst | image_usage_sampled,
        .sharing_mode = sharing_mode_exclusive,
        .queue_family_index_count = 0,
        .queue_family_indices = null,
        .initial_layout = layout_undefined,
    };
    var result = vkCreateImage(g.device, &image_info, null, &texture.image);
    if (result != vk_success) {
        vkFailed("vkCreateImage", result);
        return null;
    }
    var requirements: MemoryRequirements = undefined;
    vkGetImageMemoryRequirements(g.device, texture.image, &requirements);
    var properties: PhysicalDeviceMemoryProperties = undefined;
    vkGetPhysicalDeviceMemoryProperties(g.physical, &properties);
    const type_index = findMemoryType(&properties, requirements.type_bits, memory_device_local) orelse {
        std.log.err("找不到显存类型", .{});
        destroyTexture(g, &texture);
        return null;
    };
    const allocate = MemoryAllocateInfo{
        .s_type = st_memory_allocate_info,
        .p_next = null,
        .allocation_size = requirements.size,
        .memory_type_index = type_index,
    };
    result = vkAllocateMemory(g.device, &allocate, null, &texture.memory);
    if (result != vk_success) {
        vkFailed("vkAllocateMemory", result);
        destroyTexture(g, &texture);
        return null;
    }
    if (vkBindImageMemory(g.device, texture.image, texture.memory, 0) != vk_success) {
        std.log.err("vkBindImageMemory 失败", .{});
        destroyTexture(g, &texture);
        return null;
    }
    const view_info = ImageViewCreateInfo{
        .s_type = st_image_view_create_info,
        .p_next = null,
        .flags = 0,
        .image = texture.image,
        .view_type = image_view_type_2d,
        .format = format_b8g8r8a8_unorm,
        .components = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .subresource_range = .{
            .aspect_mask = aspect_color,
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        },
    };
    result = vkCreateImageView(g.device, &view_info, null, &texture.view);
    if (result != vk_success) {
        vkFailed("vkCreateImageView", result);
        destroyTexture(g, &texture);
        return null;
    }
    texture.set = acquireDescriptorSet(g) orelse {
        destroyTexture(g, &texture);
        return null;
    };
    const image_desc = DescriptorImageInfo{ .sampler = 0, .image_view = texture.view, .image_layout = layout_shader_read_only_optimal };
    const sampler_desc = DescriptorImageInfo{ .sampler = g.sampler, .image_view = 0, .image_layout = layout_undefined };
    const writes = [_]WriteDescriptorSet{
        .{
            .s_type = st_write_descriptor_set,
            .p_next = null,
            .dst_set = texture.set,
            .dst_binding = 0,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = descriptor_sampled_image,
            .image_info = @ptrCast(&image_desc),
            .buffer_info = null,
            .texel_buffer_view = null,
        },
        .{
            .s_type = st_write_descriptor_set,
            .p_next = null,
            .dst_set = texture.set,
            .dst_binding = 1,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = descriptor_sampler,
            .image_info = @ptrCast(&sampler_desc),
            .buffer_info = null,
            .texel_buffer_view = null,
        },
    };
    vkUpdateDescriptorSets(g.device, writes.len, &writes, 0, null);
    return texture;
}

fn destroyTexture(g: *Gpu, texture: *Texture) void {
    if (texture.set != 0 and g.desc_pool != 0) {
        var set = texture.set;
        const sets: [*]const u64 = @ptrCast(&set);
        if (vkFreeDescriptorSets(g.device, g.desc_pool, 1, sets) != vk_success) {
            std.log.err("vkFreeDescriptorSets 失败", .{});
        }
    }
    if (texture.view != 0) vkDestroyImageView(g.device, texture.view, null);
    if (texture.image != 0) vkDestroyImage(g.device, texture.image, null);
    if (texture.memory != 0) vkFreeMemory(g.device, texture.memory, null);
    texture.* = .{};
}

// 3 个交换链图像之外的固定数：交换链图像数与帧缓冲按驱动回报的建。
const SwapchainSlot = struct {
    image: u64 = 0,
    view: u64 = 0,
    framebuffer: u64 = 0,
};

// ---- 界面记录 -------------------------------------------------------------

pub const Kind = enum {
    main,
    overlay,
    pin,
    settings,
    confirm,
    color,
    record,
    long,
    other,
};

fn parseKind(text: []const u8) Kind {
    if (std.mem.eql(u8, text, "main")) return .main;
    if (std.mem.eql(u8, text, "overlay")) return .overlay;
    if (std.mem.eql(u8, text, "pin")) return .pin;
    if (std.mem.eql(u8, text, "settings")) return .settings;
    if (std.mem.eql(u8, text, "confirm")) return .confirm;
    if (std.mem.eql(u8, text, "color")) return .color;
    if (std.mem.eql(u8, text, "record")) return .record;
    if (std.mem.eql(u8, text, "long")) return .long;
    return .other;
}

const Surface = struct {
    used: bool = false,
    id: [64]u8 = @splat(0),
    id_len: usize = 0,
    window_id: u32 = 0,
    display_id: u32 = 0,
    kind: Kind = .other,
    binding: ?input.NodeBinding = null,
    window: ?*anyopaque = null,
    vk_surface: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    swapchain: u64 = 0,
    format: u32 = 0,
    slots: [max_swapchain_images]SwapchainSlot = @splat(.{}),
    slot_count: usize = 0,
    render_pass: u64 = 0,
    cmd: VkCommandBuffer = null,
    fence: u64 = 0,
    image_available: u64 = 0,
    render_finished: u64 = 0,
    ready: bool = false,
    focused: bool = false,
    frame: Texture = .{},
    frame_pixels: ?[]u32 = null,
    frame_width: i32 = 0,
    frame_height: i32 = 0,
    frame_dirty: bool = false,
    // 这一帧的像素已经由 present_frame（整帧缓冲）填好，呈现时不要再调一次 paint 回调。
    frame_filled: bool = false,
    present_count: u32 = 0,

    pub fn idSlice(self: *const Surface) []const u8 {
        return self.id[0..self.id_len];
    }
};

var surfaces: [max_surfaces]Surface = @splat(.{});

const Layer = struct {
    solid: bool = false,
    solid_color: u32 = 0,
    cpu: ?[]u32 = null,
    cpu_owned: bool = false,
    cpu_width: i32 = 0,
    cpu_height: i32 = 0,
    dirty: ?types.Rect = null,
    frame: types.Rect = .{},
    opacity: u8 = 255,
    visible: bool = false,
    touched: bool = false,
    texture: Texture = .{},
};

var layers: [max_layers]Layer = @splat(.{});

// ---- 各窗口种类的绘制与输入处理 -------------------------------------------
//
// 处理函数按窗口种类登记在 state.zig 的三张表里，各任务的源文件互不引用：
//   dialog_handlers —— confirm / color 对话框（dialogs.zig）
//   record_handlers —— 录屏控制条（录屏模块）
//   window_handlers —— 其它窗口（pin、settings 等）
// 合成器按 surface 的 kind 找到处理函数：有 paint 的种类走整帧纹理，其余走 25 个语义层。

fn kindName(kind: Kind) []const u8 {
    return switch (kind) {
        .main => "main",
        .overlay => "overlay",
        .pin => "pin",
        .settings => "settings",
        .confirm => "confirm",
        .color => "color",
        .record => "record",
        .long => "long",
        .other => "other",
    };
}

fn windowHandlersFor(kind: Kind) ?state.WindowHandlers {
    const name = kindName(kind);
    for (state.window_handlers) |maybe| {
        const entry = maybe orelse continue;
        if (std.mem.eql(u8, entry.kind, name)) return entry;
    }
    return null;
}

fn dialogHandlersFor(kind: Kind) ?state.DialogHandlers {
    if (kind != .confirm and kind != .color) return null;
    return state.dialog_handlers;
}

// 该种类是否有整帧绘制来源。
fn hasPaint(kind: Kind) bool {
    if (kind == .record) return state.record_handlers != null;
    if (windowHandlersFor(kind)) |entry| return entry.paint != null;
    if (dialogHandlersFor(kind)) |handlers| return handlers.paint != null;
    return false;
}

// 让拥有该窗口的模块把当前整帧写进 buf；返回 false 表示它没有内容要画。
fn paintSurface(surface: *Surface, buf: [*]u32) bool {
    const name = kindName(surface.kind);
    const width: i32 = @intCast(surface.width);
    const height: i32 = @intCast(surface.height);
    if (surface.kind == .record) {
        const handlers = state.record_handlers orelse return false;
        return handlers.paint(width, height, buf);
    }
    if (windowHandlersFor(surface.kind)) |entry| {
        if (entry.paint) |paint| return paint(name, surface.window_id, width, height, buf);
    }
    if (dialogHandlersFor(surface.kind)) |handlers| {
        if (handlers.paint) |paint| return paint(name, width, height, buf);
    }
    return false;
}

// ---- 帧驱动 ---------------------------------------------------------------
//
// 需要逐帧推进的状态（设置窗的点击涟漪等）经 state.frame_tick 注册。驱动有两条：
// 输入分发时立刻调一次，以及下面这个由 native vsync 触发、投到 UI 线程的 ticker。
// present 路径不调 tick：呈现可能由 tick 自己引起（tick -> render -> present_frame
// -> presentSurface），从 present 回调 tick 就成了同步递归。

// 一次 tick：在 UI 线程上调用已注册的帧驱动。
pub fn pokeTicks(now_ms: f64) void {
    if (state.frame_tick) |tick| tick(now_ms);
}

const VsyncTicker = struct {
    vsync: ?*anyopaque = null,
    // 还允许继续请求下一帧的截止时刻（单调时钟毫秒）；0 表示当前没有动画在跑。
    active_until_ms: f64 = 0.0,
    // 已经发出一次 vsync 请求但回调还没回来，避免同一帧重复请求。
    frame_pending: bool = false,
};

var vsync_ticker: VsyncTicker = .{};

// 让 ticker 在接下来的一段时间里持续出帧：任何输入或呈现都会把窗口往后推。
// 动画停下来之后这扇窗过期，ticker 自己停，不空转。
const ticker_window_ms: f64 = 600.0;

fn keepTickerAlive() void {
    if (state.frame_tick == null) return;
    vsync_ticker.active_until_ms = state.monotonicMs() + ticker_window_ms;
    requestTickerFrame();
}

fn requestTickerFrame() void {
    if (vsync_ticker.frame_pending) return;
    if (vsync_ticker.active_until_ms <= 0.0) return;
    if (vsync_ticker.vsync == null) {
        vsync_ticker.vsync = OH_NativeVSync_Create("sniplite", 8) orelse {
            std.log.err("OH_NativeVSync_Create 失败，逐帧动画只能靠输入驱动", .{});
            vsync_ticker.active_until_ms = 0.0;
            return;
        };
    }
    vsync_ticker.frame_pending = true;
    if (OH_NativeVSync_RequestFrame(vsync_ticker.vsync, onVsyncFrame, null) != 0) {
        vsync_ticker.frame_pending = false;
        std.log.err("OH_NativeVSync_RequestFrame 失败", .{});
        vsync_ticker.active_until_ms = 0.0;
    }
}

// vsync 回调在系统线程上，帧驱动只能在 UI 线程跑（核心不是线程安全的）。
fn onVsyncFrame(timestamp: i64, data: ?*anyopaque) callconv(.c) void {
    _ = timestamp;
    _ = data;
    if (vsync_ticker.active_until_ms <= 0.0) {
        vsync_ticker.frame_pending = false;
        return;
    }
    if (!ui_thread.post(tickerOnUi, null)) {
        // 投不到 UI 线程就停掉这轮动画驱动，别在系统线程上碰核心。
        vsync_ticker.frame_pending = false;
        vsync_ticker.active_until_ms = 0.0;
        std.log.err("vsync 帧回调投不到 UI 线程，逐帧动画停止", .{});
    }
}

fn tickerOnUi(data: ?*anyopaque) callconv(.c) void {
    _ = data;
    vsync_ticker.frame_pending = false;
    const now = state.monotonicMs();
    if (now >= vsync_ticker.active_until_ms) {
        vsync_ticker.active_until_ms = 0.0;
        return;
    }
    pokeTicks(now);
    requestTickerFrame();
}

fn stopTicker() void {
    vsync_ticker.active_until_ms = 0.0;
    vsync_ticker.frame_pending = false;
    if (vsync_ticker.vsync) |vsync| {
        OH_NativeVSync_Destroy(vsync);
        vsync_ticker.vsync = null;
    }
}

// 交给 dialogs.zig 的重画入口。
fn dialogRefresh(kind: []const u8) void {
    refreshKind(kind);
}

// 交给录屏模块的重画入口。
fn recordRefresh() callconv(.c) void {
    refreshKind("record");
}

// 交给长截图工具栏与预览条的重画入口。
fn longRefresh() callconv(.c) void {
    refreshKind("long");
}

pub fn init() void {
    state.dialog_refresh = dialogRefresh;
    state.record_refresh = recordRefresh;
    state.long_refresh = longRefresh;
    state.present_frame = presentFrame;
}

// 贴图窗与设置窗把自己的整帧 BGRA 交给合成器送显。
pub fn presentFrame(surface_id: []const u8, pixels: []const u32, width: i32, height: i32) bool {
    if (pixels.len < @as(usize, @intCast(width)) * @as(usize, @intCast(height))) {
        std.log.err("presentFrame: 缓冲 {d} 像素小于 {d}x{d}", .{ pixels.len, width, height });
        return false;
    }
    return presentSurfaceBuffer(surface_id, pixels.ptr, width, height);
}

// 新窗口出现时让它按当前状态出一帧。
fn requestPaint(surface: *Surface) void {
    if (surface.kind == .record) {
        if (state.record_refresh) |refresh| refresh();
        return;
    }
    surface.frame_dirty = true;
}

// ---- 表面生命周期 ---------------------------------------------------------

fn surfaceIndexById(id: []const u8) ?usize {
    for (&surfaces, 0..) |*surface, index| {
        if (!surface.used) continue;
        if (std.mem.eql(u8, surface.idSlice(), id)) return index;
    }
    return null;
}

var primary_fallback_warned: bool = false;

// surface 的 displayId 换成抓屏显示表里的下标；对不上时按主屏处理并写明。
fn displayIndexOf(surface: *const Surface) ?i32 {
    if (capture.displayIndexForId(surface.display_id)) |index| return index;
    if (capture.count() == 0) return null;
    if (!primary_fallback_warned) {
        primary_fallback_warned = true;
        std.log.warn("surface {s} 的 displayId={d} 不在抓屏屏幕之间，按主屏（序号 0）呈现", .{ surface.idSlice(), surface.display_id });
    }
    return 0;
}

// ArkTS 交出 surface 的名称、窗口编号、屏幕编号与种类。
pub fn attachSurface(surface_id: []const u8, window_id: u32, display_id: u32, kind_text: []const u8) bool {
    if (surface_id.len == 0 or surface_id.len > 63) {
        std.log.err("attachSurface: surfaceId 长度不合法", .{});
        return false;
    }
    if (surfaceIndexById(surface_id)) |index| {
        std.log.warn("attachSurface: surface {s} 已经登记，覆盖原记录", .{surface_id});
        releaseSurface(index);
    }
    var slot: ?usize = null;
    for (&surfaces, 0..) |*surface, index| {
        if (surface.used) continue;
        slot = index;
        break;
    }
    const index = slot orelse {
        std.log.err("attachSurface: 表面表已满", .{});
        return false;
    };
    const surface = &surfaces[index];
    surface.* = .{
        .used = true,
        .window_id = window_id,
        .display_id = display_id,
        .kind = parseKind(kind_text),
    };
    @memcpy(surface.id[0..surface_id.len], surface_id);
    surface.id_len = surface_id.len;
    std.log.info("attachSurface: surface={s} window={d} display={d} kind={s}", .{ surface_id, window_id, display_id, kind_text });
    if (surface.kind == .record or hasPaint(surface.kind)) requestPaint(surface);
    return true;
}

fn releaseSurface(index: usize) void {
    const surface = &surfaces[index];
    if (!surface.used) return;
    if (windowHandlersFor(surface.kind)) |entry| {
        if (entry.closed) |closed| closed(kindName(surface.kind), surface.window_id);
    }
    if (dialogHandlersFor(surface.kind)) |handlers| {
        if (handlers.closed) |closed| closed(kindName(surface.kind));
    }
    destroySwapchain(surface);
    if (surface.frame.image != 0) {
        if (gpu) |*g| destroyTexture(g, &surface.frame);
    }
    if (surface.frame_pixels) |pixels| gpa.free(pixels);
    if (surface.binding) |binding| input.unbindSurface(binding);
    if (gpu) |*g| {
        if (surface.vk_surface != 0) vkDestroySurfaceKHR(g.instance, surface.vk_surface, null);
        if (surface.fence != 0) vkDestroyFence(g.device, surface.fence, null);
        if (surface.image_available != 0) vkDestroySemaphore(g.device, surface.image_available, null);
        if (surface.render_finished != 0) vkDestroySemaphore(g.device, surface.render_finished, null);
        if (surface.cmd != null) {
            var cmd = surface.cmd;
            const buffers: [*]const VkCommandBuffer = @ptrCast(&cmd);
            vkFreeCommandBuffers(g.device, g.cmd_pool, 1, buffers);
        }
    }
    surface.render_pass = 0;
    std.log.info("detachSurface: surface={s}", .{surface.idSlice()});
    surface.* = .{};
}

pub fn detachSurface(surface_id: []const u8) bool {
    const index = surfaceIndexById(surface_id) orelse {
        std.log.warn("detachSurface: surface {s} 没有登记", .{surface_id});
        return false;
    };
    releaseSurface(index);
    return true;
}

// ArkTS 把 NodeContent 交进来：native 建 XComponent 节点并挂到槽位上。
pub fn setNode(surface_id: []const u8, content: ?*anyopaque) bool {
    const index = surfaceIndexById(surface_id) orelse {
        std.log.err("setNode: surface {s} 没有登记，先调 attachSurface", .{surface_id});
        return false;
    };
    const surface = &surfaces[index];
    if (surface.binding != null) {
        std.log.warn("setNode: surface {s} 已经绑定过节点", .{surface_id});
        return false;
    }
    // ArkTS 给的是 NodeContent 的 napi 对象，先换成 ArkUI 的句柄。
    const content_handle = input.contentFromNapi(state.runtime.env, content) orelse {
        std.log.err("setNode: surface={s} 的 nodeContent 不是 NodeContent 对象", .{surface_id});
        return false;
    };
    const binding = input.bindSurface(content_handle, index) orelse {
        std.log.err("setNode: 建 XComponent 节点失败，surface={s}", .{surface_id});
        return false;
    };
    surface.binding = binding;
    std.log.info("setNode: surface={s} 节点已挂到槽位", .{surface_id});
    return true;
}

// surface 建立：拿 native window 建 VkSurface 与交换链。
pub fn onSurfaceCreated(index: usize, window: ?*anyopaque) void {
    const surface = &surfaces[index];
    if (!surface.used) return;
    if (surface.vk_surface != 0) {
        std.log.warn("surface {s} 重复创建，先释放旧的交换链", .{surface.idSlice()});
        destroySwapchain(surface);
        if (gpu) |*g| {
            vkDestroySurfaceKHR(g.instance, surface.vk_surface, null);
            surface.vk_surface = 0;
        }
    }
    surface.window = window;
    const g = createGpu() orelse {
        std.log.err("surface {s}: Vulkan 初始化失败", .{surface.idSlice()});
        return;
    };
    const vk_window: *anyopaque = window orelse {
        std.log.err("surface {s}: native window 为空", .{surface.idSlice()});
        return;
    };
    const create_info = SurfaceCreateInfoOHOS{
        .s_type = st_surface_create_info_ohos,
        .p_next = null,
        .flags = 0,
        .window = vk_window,
    };
    var vk_surface: u64 = 0;
    const created = vkCreateSurfaceOHOS(g.instance, &create_info, null, &vk_surface);
    if (created != vk_success or vk_surface == 0) {
        vkFailed("vkCreateSurfaceOHOS", created);
        return;
    }
    surface.vk_surface = vk_surface;
    if (!ensureSyncObjects(g, surface)) return;
    surface.ready = true;
    std.log.info("surface {s} 已建立 VkSurface，等待窗口就绪", .{surface.idSlice()});
    presentSurface(surface);
}

pub fn onSurfaceResized(index: usize, width: u32, height: u32) void {
    const surface = &surfaces[index];
    if (!surface.used) return;
    resizeSurface(surface, width, height);
}

pub fn onSurfaceDestroyed(index: usize) void {
    const surface = &surfaces[index];
    if (!surface.used) return;
    destroySwapchain(surface);
    if (gpu) |*g| {
        if (surface.vk_surface != 0) {
            vkDestroySurfaceKHR(g.instance, surface.vk_surface, null);
            surface.vk_surface = 0;
        }
    }
    surface.ready = false;
    std.log.info("surface {s} 的 surface 已销毁", .{surface.idSlice()});
}

pub fn surfaceResized(surface_id: []const u8, width: u32, height: u32) bool {
    const index = surfaceIndexById(surface_id) orelse return false;
    resizeSurface(&surfaces[index], width, height);
    return true;
}

fn resizeSurface(surface: *Surface, width: u32, height: u32) void {
    if (width == 0 or height == 0) {
        std.log.warn("surface {s}: 尺寸为 0，忽略 {d}x{d}", .{ surface.idSlice(), width, height });
        return;
    }
    if (surface.width == width and surface.height == height and surface.swapchain != 0) return;
    const g = if (gpu) |*found| found else return;
    if (surface.swapchain != 0) _ = vkDeviceWaitIdle(g.device);
    destroySwapchainResources(g, surface);
    surface.width = width;
    surface.height = height;
    if (!createSwapchain(g, surface)) return;
    std.log.info("surface {s}: 交换链 {d}x{d} 格式 {d}", .{ surface.idSlice(), width, height, surface.format });
    // 自己出帧的窗口（设置窗、贴图窗）拿到的画布尺寸必须与交换链一致，先通知它重画。
    if (windowHandlersFor(surface.kind)) |entry| {
        if (entry.resized) |handler| handler(kindName(surface.kind), surface.window_id, surface.idSlice(), @intCast(width), @intCast(height));
    }
    presentSurface(surface);
}

pub fn windowReady(window_id: u32) bool {
    var found = false;
    for (&surfaces) |*surface| {
        if (!surface.used or surface.window_id != window_id) continue;
        surface.ready = true;
        found = true;
        std.log.info("windowReady: window={d} surface={s}", .{ window_id, surface.idSlice() });
        presentSurface(surface);
    }
    if (!found) std.log.warn("windowReady: 没有登记 window={d}", .{window_id});
    return found;
}

fn ensureSyncObjects(g: *Gpu, surface: *Surface) bool {
    if (surface.cmd == null) {
        const alloc_info = CommandBufferAllocateInfo{
            .s_type = st_command_buffer_allocate_info,
            .p_next = null,
            .pool = g.cmd_pool,
            .level = command_buffer_level_primary,
            .count = 1,
        };
        var buffer: VkCommandBuffer = null;
        if (vkAllocateCommandBuffers(g.device, &alloc_info, @ptrCast(&buffer)) != vk_success) {
            std.log.err("vkAllocateCommandBuffers 失败", .{});
            return false;
        }
        surface.cmd = buffer;
    }
    if (surface.fence == 0) {
        const fence_info = FenceCreateInfo{ .s_type = st_fence_create_info, .p_next = null, .flags = fence_create_signaled };
        if (vkCreateFence(g.device, &fence_info, null, &surface.fence) != vk_success) {
            std.log.err("vkCreateFence 失败", .{});
            return false;
        }
    }
    if (surface.image_available == 0) {
        const semaphore_info = SemaphoreCreateInfo{ .s_type = st_semaphore_create_info, .p_next = null, .flags = 0 };
        if (vkCreateSemaphore(g.device, &semaphore_info, null, &surface.image_available) != vk_success) {
            std.log.err("vkCreateSemaphore 失败", .{});
            return false;
        }
        if (vkCreateSemaphore(g.device, &semaphore_info, null, &surface.render_finished) != vk_success) {
            std.log.err("vkCreateSemaphore 失败", .{});
            return false;
        }
    }
    return true;
}

fn destroySwapchainResources(g: *Gpu, surface: *Surface) void {
    for (surface.slots[0..surface.slot_count]) |slot| {
        if (slot.framebuffer != 0) vkDestroyFramebuffer(g.device, slot.framebuffer, null);
        if (slot.view != 0) vkDestroyImageView(g.device, slot.view, null);
    }
    surface.slot_count = 0;
    if (surface.swapchain != 0) {
        vkDestroySwapchainKHR(g.device, surface.swapchain, null);
        surface.swapchain = 0;
    }
}

fn destroySwapchain(surface: *Surface) void {
    const g = if (gpu) |*found| found else return;
    _ = vkDeviceWaitIdle(g.device);
    destroySwapchainResources(g, surface);
}

fn createSwapchain(g: *Gpu, surface: *Surface) bool {
    _ = vkDeviceWaitIdle(g.device);
    var caps: SurfaceCapabilities = undefined;
    if (vkGetPhysicalDeviceSurfaceCapabilitiesKHR(g.physical, surface.vk_surface, &caps) != vk_success) {
        std.log.err("vkGetPhysicalDeviceSurfaceCapabilitiesKHR 失败", .{});
        return false;
    }
    var format_count: u32 = 0;
    if (vkGetPhysicalDeviceSurfaceFormatsKHR(g.physical, surface.vk_surface, &format_count, null) != vk_success or format_count == 0) {
        std.log.err("surface 没有可用的格式", .{});
        return false;
    }
    var formats: [32]SurfaceFormat = undefined;
    var format_total: u32 = @min(format_count, formats.len);
    _ = vkGetPhysicalDeviceSurfaceFormatsKHR(g.physical, surface.vk_surface, &format_total, &formats);
    var chosen = formats[0];
    for (formats[0..format_total]) |format| {
        if (format.format == format_r8g8b8a8_unorm) {
            chosen = format;
            break;
        }
    }
    var mode_count: u32 = 0;
    _ = vkGetPhysicalDeviceSurfacePresentModesKHR(g.physical, surface.vk_surface, &mode_count, null);
    var modes: [16]u32 = undefined;
    var mode_total: u32 = @min(mode_count, modes.len);
    _ = vkGetPhysicalDeviceSurfacePresentModesKHR(g.physical, surface.vk_surface, &mode_total, &modes);
    var present_mode = present_mode_fifo;
    for (modes[0..mode_total]) |mode| {
        if (mode == present_mode_mailbox) present_mode = mode;
    }
    const composite_alpha: u32 = if (caps.supported_composite_alpha & composite_alpha_inherit != 0) composite_alpha_inherit else composite_alpha_opaque;
    const min_images = @max(caps.min_image_count, 3);
    surface.format = chosen.format;
    const info = SwapchainCreateInfo{
        .s_type = st_swapchain_create_info_khr,
        .p_next = null,
        .flags = 0,
        .surface = surface.vk_surface,
        .min_image_count = if (caps.max_image_count == 0) min_images else @min(min_images, caps.max_image_count),
        .image_format = chosen.format,
        .image_color_space = chosen.color_space,
        .image_extent = .{ .width = surface.width, .height = surface.height },
        .image_array_layers = 1,
        .image_usage = image_usage_color_attachment,
        .image_sharing_mode = sharing_mode_exclusive,
        .queue_family_index_count = 0,
        .queue_family_indices = null,
        .pre_transform = caps.current_transform,
        .composite_alpha = composite_alpha,
        .present_mode = present_mode,
        .clipped = 1,
        .old_swapchain = 0,
    };
    const created = vkCreateSwapchainKHR(g.device, &info, null, &surface.swapchain);
    if (created != vk_success) {
        vkFailed("vkCreateSwapchainKHR", created);
        return false;
    }
    var images: [max_swapchain_images]u64 = @splat(0);
    var image_count: u32 = max_swapchain_images;
    if (vkGetSwapchainImagesKHR(g.device, surface.swapchain, &image_count, &images) != vk_success) {
        std.log.err("vkGetSwapchainImagesKHR 失败", .{});
        return false;
    }
    if (!ensurePipeline(g, chosen.format)) return false;
    const render_pass = renderPassFor(g, chosen.format) orelse return false;
    surface.render_pass = render_pass;
    surface.slot_count = 0;
    for (images[0..image_count], 0..) |image, i| {
        var slot = SwapchainSlot{ .image = image };
        const view_info = ImageViewCreateInfo{
            .s_type = st_image_view_create_info,
            .p_next = null,
            .flags = 0,
            .image = image,
            .view_type = image_view_type_2d,
            .format = chosen.format,
            .components = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .subresource_range = .{
                .aspect_mask = aspect_color,
                .base_mip_level = 0,
                .level_count = 1,
                .base_array_layer = 0,
                .layer_count = 1,
            },
        };
        if (vkCreateImageView(g.device, &view_info, null, &slot.view) != vk_success) {
            std.log.err("vkCreateImageView 失败", .{});
            return false;
        }
        const framebuffer_info = FramebufferCreateInfo{
            .s_type = st_framebuffer_create_info,
            .p_next = null,
            .flags = 0,
            .render_pass = render_pass,
            .attachment_count = 1,
            .attachments = @ptrCast(&slot.view),
            .width = surface.width,
            .height = surface.height,
            .layers = 1,
        };
        if (vkCreateFramebuffer(g.device, &framebuffer_info, null, &slot.framebuffer) != vk_success) {
            std.log.err("vkCreateFramebuffer 失败", .{});
            return false;
        }
        surface.slots[i] = slot;
        surface.slot_count = i + 1;
    }
    std.log.info("surface {s}: 交换链 {d} 张图像，格式 {d}，present mode {d}", .{ surface.idSlice(), surface.slot_count, chosen.format, present_mode });
    return true;
}

// 渲染过程按格式缓存：不同 surface 可能拿到不同格式。
var render_passes: [4]struct { format: u32 = 0, pass: u64 = 0 } = @splat(.{});

fn renderPassFor(g: *Gpu, format: u32) ?u64 {
    for (&render_passes) |*entry| {
        if (entry.format == format and entry.pass != 0) return entry.pass;
    }
    const color_ref = AttachmentReference{ .attachment = 0, .layout = layout_color_attachment_optimal };
    const attachment = AttachmentDescription{
        .flags = 0,
        .format = format,
        .samples = sample_count_1,
        .load_op = load_op_clear,
        .store_op = store_op_store,
        .stencil_load_op = 0,
        .stencil_store_op = 1,
        .initial_layout = layout_undefined,
        .final_layout = layout_present_src,
    };
    const subpass = SubpassDescription{
        .flags = 0,
        .bind_point = 0,
        .input_count = 0,
        .inputs = null,
        .color_count = 1,
        .colors = @ptrCast(&color_ref),
        .resolves = null,
        .depth = null,
        .preserve_count = 0,
        .preserves = null,
    };
    const dependency = SubpassDependency{
        .src_subpass = 0xFFFFFFFF,
        .dst_subpass = 0,
        .src_stage_mask = stage_color_attachment_output,
        .dst_stage_mask = stage_color_attachment_output,
        .src_access_mask = 0,
        .dst_access_mask = access_color_attachment_write,
        .flags = 0,
    };
    const pass_info = RenderPassCreateInfo{
        .s_type = st_render_pass_create_info,
        .p_next = null,
        .flags = 0,
        .attachment_count = 1,
        .attachments = @ptrCast(&attachment),
        .subpass_count = 1,
        .subpasses = @ptrCast(&subpass),
        .dependency_count = 1,
        .dependencies = &dependency,
    };
    var pass: u64 = 0;
    const result = vkCreateRenderPass(g.device, &pass_info, null, &pass);
    if (result != vk_success) {
        vkFailed("vkCreateRenderPass", result);
        return null;
    }
    for (&render_passes) |*entry| {
        if (entry.pass != 0) continue;
        entry.* = .{ .format = format, .pass = pass };
        return pass;
    }
    std.log.warn("渲染过程缓存已满，复用最后一个", .{});
    return pass;
}

fn ensurePipeline(g: *Gpu, format: u32) bool {
    if (g.pipeline != 0 and g.pipeline_format == format) return true;
    if (g.pipeline != 0) {
        _ = vkDeviceWaitIdle(g.device);
        vkDestroyPipeline(g.device, g.pipeline, null);
        g.pipeline = 0;
    }
    const bindings = [_]DescriptorSetLayoutBinding{
        .{ .binding = 0, .descriptor_type = descriptor_sampled_image, .count = 1, .stage_flags = shader_stage_fragment, .immutable_samplers = null },
        .{ .binding = 1, .descriptor_type = descriptor_sampler, .count = 1, .stage_flags = shader_stage_fragment, .immutable_samplers = null },
    };
    const set_layout_info = DescriptorSetLayoutCreateInfo{
        .s_type = st_descriptor_set_layout_create_info,
        .p_next = null,
        .flags = 0,
        .binding_count = bindings.len,
        .bindings = &bindings,
    };
    if (vkCreateDescriptorSetLayout(g.device, &set_layout_info, null, &g.set_layout) != vk_success) {
        std.log.err("vkCreateDescriptorSetLayout 失败", .{});
        return false;
    }
    const sizes = [_]DescriptorPoolSize{
        .{ .descriptor_type = descriptor_sampled_image, .count = 2048 },
        .{ .descriptor_type = descriptor_sampler, .count = 2048 },
    };
    const pool_info = DescriptorPoolCreateInfo{
        .s_type = st_descriptor_pool_create_info,
        .p_next = null,
        .flags = descriptor_pool_free_set,
        .max_sets = 1024,
        .size_count = sizes.len,
        .sizes = &sizes,
    };
    if (vkCreateDescriptorPool(g.device, &pool_info, null, &g.desc_pool) != vk_success) {
        std.log.err("vkCreateDescriptorPool 失败", .{});
        return false;
    }
    const sampler_info = SamplerCreateInfo{
        .s_type = st_sampler_create_info,
        .p_next = null,
        .flags = 0,
        .mag_filter = filter_nearest,
        .min_filter = filter_nearest,
        .mipmap_mode = sampler_mipmap_mode_nearest,
        .address_u = sampler_address_clamp_to_edge,
        .address_v = sampler_address_clamp_to_edge,
        .address_w = sampler_address_clamp_to_edge,
        .mip_lod_bias = 0.0,
        .anisotropy_enable = 0,
        .max_anisotropy = 1.0,
        .compare_enable = 0,
        .compare_op = compare_op_never,
        .min_lod = 0.0,
        .max_lod = 0.0,
        .border_color = border_color_float_opaque_black,
        .unnormalized_coordinates = 0,
    };
    if (vkCreateSampler(g.device, &sampler_info, null, &g.sampler) != vk_success) {
        std.log.err("vkCreateSampler 失败", .{});
        return false;
    }
    const layout_info = PipelineLayoutCreateInfo{
        .s_type = st_pipeline_layout_create_info,
        .p_next = null,
        .flags = 0,
        .set_layout_count = 1,
        .set_layouts = @ptrCast(&g.set_layout),
        .push_range_count = 0,
        .push_ranges = null,
    };
    if (vkCreatePipelineLayout(g.device, &layout_info, null, &g.pipeline_layout) != vk_success) {
        std.log.err("vkCreatePipelineLayout 失败", .{});
        return false;
    }
    const module_info = ShaderModuleCreateInfo{
        .s_type = st_shader_module_create_info,
        .p_next = null,
        .flags = 0,
        .code_size = quad_vertex_shader.len,
        .code = @ptrCast(@alignCast(quad_vertex_shader.ptr)),
    };
    var module: u64 = 0;
    if (vkCreateShaderModule(g.device, &module_info, null, &module) != vk_success) {
        std.log.err("vkCreateShaderModule 失败", .{});
        return false;
    }
    defer vkDestroyShaderModule(g.device, module, null);
    const stages = [_]PipelineShaderStageCreateInfo{
        .{ .s_type = st_pipeline_shader_stage_create_info, .p_next = null, .flags = 0, .stage = shader_stage_vertex, .module = module, .entry = "vs_main", .specialization = null },
        .{ .s_type = st_pipeline_shader_stage_create_info, .p_next = null, .flags = 0, .stage = shader_stage_fragment, .module = module, .entry = "fs_main", .specialization = null },
    };
    const vertex_binding = VertexInputBindingDescription{ .binding = 0, .stride = @sizeOf(Vertex), .input_rate = vertex_input_rate_vertex };
    const vertex_attributes = [_]VertexInputAttributeDescription{
        .{ .location = 0, .binding = 0, .format = format_r32g32_sfloat, .offset = 0 },
        .{ .location = 1, .binding = 0, .format = format_r32g32_sfloat, .offset = 8 },
        .{ .location = 2, .binding = 0, .format = format_r32_sfloat, .offset = 16 },
    };
    const vertex_input = PipelineVertexInputStateCreateInfo{
        .s_type = st_pipeline_vertex_input_state_create_info,
        .p_next = null,
        .flags = 0,
        .binding_count = 1,
        .bindings = @ptrCast(&vertex_binding),
        .attribute_count = vertex_attributes.len,
        .attributes = &vertex_attributes,
    };
    const input_assembly = PipelineInputAssemblyStateCreateInfo{
        .s_type = st_pipeline_input_assembly_state_create_info,
        .p_next = null,
        .flags = 0,
        .topology = topology_triangle_list,
        .primitive_restart = 0,
    };
    // 视口与裁剪在命令缓冲里动态设置。
    const viewport_state = PipelineViewportStateCreateInfo{
        .s_type = st_pipeline_viewport_state_create_info,
        .p_next = null,
        .flags = 0,
        .viewport_count = 1,
        .viewports = @ptrCast(&vertex_binding),
        .scissor_count = 1,
        .scissors = @ptrCast(&vertex_binding),
    };
    const rasterization = PipelineRasterizationStateCreateInfo{
        .s_type = st_pipeline_rasterization_state_create_info,
        .p_next = null,
        .flags = 0,
        .depth_clamp = 0,
        .rasterizer_discard = 0,
        .polygon_mode = polygon_mode_fill,
        .cull_mode = cull_mode_none,
        .front_face = front_face_ccw,
        .depth_bias = 0,
        .depth_bias_constant = 0.0,
        .depth_bias_clamp = 0.0,
        .depth_bias_slope = 0.0,
        .line_width = 1.0,
    };
    const multisample = PipelineMultisampleStateCreateInfo{
        .s_type = st_pipeline_multisample_state_create_info,
        .p_next = null,
        .flags = 0,
        .rasterization_samples = sample_count_1,
        .sample_shading = 0,
        .min_sample_shading = 0.0,
        .sample_mask = null,
        .alpha_to_coverage = 0,
        .alpha_to_one = 0,
    };
    const blend_attachment = PipelineColorBlendAttachmentState{
        .blend_enable = 1,
        .src_color = blend_factor_one,
        .dst_color = blend_factor_one_minus_src_alpha,
        .color_op = blend_op_add,
        .src_alpha = blend_factor_one,
        .dst_alpha = blend_factor_one_minus_src_alpha,
        .alpha_op = blend_op_add,
        .color_write_mask = color_component_all,
    };
    const color_blend = PipelineColorBlendStateCreateInfo{
        .s_type = st_pipeline_color_blend_state_create_info,
        .p_next = null,
        .flags = 0,
        .logic_op_enable = 0,
        .logic_op = 0,
        .attachment_count = 1,
        .attachments = @ptrCast(&blend_attachment),
        .blend_constants = .{ 0.0, 0.0, 0.0, 0.0 },
    };
    const pass = renderPassFor(g, format) orelse return false;
    const pipeline_info = GraphicsPipelineCreateInfo{
        .s_type = st_graphics_pipeline_create_info,
        .p_next = null,
        .flags = 0,
        .stage_count = stages.len,
        .stages = &stages,
        .vertex_input = &vertex_input,
        .input_assembly = &input_assembly,
        .tessellation = null,
        .viewport_state = &viewport_state,
        .rasterization = &rasterization,
        .multisample = &multisample,
        .depth_stencil = null,
        .color_blend = &color_blend,
        .dynamic_state = null,
        .layout = g.pipeline_layout,
        .render_pass = pass,
        .subpass = 0,
        .base_pipeline = 0,
        .base_index = -1,
    };
    const result = vkCreateGraphicsPipelines(g.device, 0, 1, @ptrCast(&pipeline_info), null, @ptrCast(&g.pipeline));
    if (result != vk_success) {
        vkFailed("vkCreateGraphicsPipelines", result);
        g.pipeline = 0;
        return false;
    }
    g.pipeline_format = format;
    std.log.info("Vulkan 管线就绪，交换链格式 {d}", .{format});
    return true;
}

// ---- 层与呈现 -------------------------------------------------------------

fn layerSlot(display_index: i32, kind: types.LayerKind) ?usize {
    if (display_index < 0 or display_index >= @as(i32, types.MAX_DISPLAYS)) return null;
    const kind_index = @intFromEnum(kind);
    if (kind_index < 0) return null;
    const kind_offset: usize = @intCast(kind_index);
    if (kind_offset >= layer_kind_count) return null;
    return @as(usize, @intCast(display_index)) * layer_slots + kind_offset;
}

fn layerHandleOf(slot: usize) types.LayerHandle {
    return @intCast(slot + 1);
}

fn layerOf(handle: types.LayerHandle) ?*Layer {
    if (handle == 0) return null;
    const slot: usize = @intCast(handle - 1);
    if (slot >= max_layers) return null;
    return &layers[slot];
}

fn displayIndexOfSlot(slot: usize) i32 {
    return @intCast(slot / layer_slots);
}

pub fn layerGet(display_index: i32, kind: types.LayerKind) types.LayerHandle {
    const slot = layerSlot(display_index, kind) orelse {
        std.log.err("layer_get: 屏幕序号 {d} 或层 {d} 越界", .{ display_index, @intFromEnum(kind) });
        return 0;
    };
    const layer = &layers[slot];
    layer.touched = true;
    return layerHandleOf(slot);
}

pub fn layerSetSolid(handle: types.LayerHandle, premul_bgra: u32) void {
    const layer = layerOf(handle) orelse {
        std.log.err("layer_set_solid: 无效句柄 {d}", .{handle});
        return;
    };
    if (layer.cpu == null or !layer.cpu_owned or layer.cpu.?.len != 1) {
        if (layer.cpu_owned) {
            if (layer.cpu) |old| gpa.free(old);
            layer.cpu = null;
            layer.cpu_owned = false;
        }
        layer.cpu = gpa.alloc(u32, 1) catch {
            std.log.err("layer_set_solid: 分配 1 像素失败", .{});
            return;
        };
        layer.cpu_owned = true;
    }
    layer.solid = true;
    layer.solid_color = premul_bgra;
    layer.cpu.?[0] = premul_bgra;
    layer.cpu_width = 1;
    layer.cpu_height = 1;
    layer.dirty = .{ .right = 1, .bottom = 1 };
}

pub fn layerBindTexture(handle: types.LayerHandle, native_texture: ?*anyopaque, width: i32, height: i32) void {
    _ = native_texture;
    _ = width;
    _ = height;
    // 抓屏走 CPU 冻结帧，不提供 GPU 纹理；核心只在 native_texture 非空时调本钩子。
    std.log.warn("layer_bind_texture: 句柄 {d} 没有零拷贝纹理来源", .{handle});
}

pub fn layerUploadDirty(handle: types.LayerHandle, dirty: types.Rect, pixels: [*]const u32, full_width: i32, full_height: i32, stride: i32) void {
    const layer = layerOf(handle) orelse {
        std.log.err("layer_upload_dirty: 无效句柄 {d}", .{handle});
        return;
    };
    if (full_width <= 0 or full_height <= 0 or stride < full_width) {
        std.log.err("layer_upload_dirty: 尺寸不合法 {d}x{d} 行距 {d}", .{ full_width, full_height, stride });
        return;
    }
    const rect = dirty.intersect(.{ .right = full_width, .bottom = full_height });
    if (rect.is_empty()) return;
    const width: usize = @intCast(full_width);
    const height: usize = @intCast(full_height);
    const needed = width * height;
    // 只有自己分配的缓冲才能写。背景层借的是抓屏冻结帧（cpu_owned == false），
    // 长度可能正好等于这里的 needed，所以必须先看所有权再判长度，否则会写进冻结帧。
    if (!layer.cpu_owned) {
        if (layer.cpu) |old| {
            // 借来的指针放掉即可，不释放它指向的内存。
            _ = old;
        }
        layer.cpu = null;
    }
    if (layer.cpu == null or layer.cpu.?.len != needed) {
        if (layer.cpu) |old| gpa.free(old);
        layer.cpu = gpa.alloc(u32, needed) catch {
            std.log.err("layer_upload_dirty: 分配 {d} 像素的缓冲失败", .{needed});
            layer.cpu = null;
            return;
        };
        layer.cpu_owned = true;
    }
    const target = layer.cpu.?;
    layer.cpu_width = full_width;
    layer.cpu_height = full_height;
    const w: usize = @intCast(rect.width());
    var row: i32 = rect.top;
    while (row < rect.bottom) : (row += 1) {
        const src = pixels + @as(usize, @intCast(row)) * @as(usize, @intCast(stride)) + @as(usize, @intCast(rect.left));
        const dst = target.ptr + @as(usize, @intCast(row)) * width + @as(usize, @intCast(rect.left));
        @memcpy(dst[0..w], src[0..w]);
    }
    layer.dirty = if (layer.dirty) |old| old.unite(rect) else rect;
}

pub fn layerSetBox(handle: types.LayerHandle, frame: types.Rect, opacity: u8, visible: bool) void {
    const layer = layerOf(handle) orelse {
        std.log.err("layer_set_box: 无效句柄 {d}", .{handle});
        return;
    };
    layer.frame = frame;
    layer.opacity = opacity;
    layer.visible = visible;
}

pub fn layerCommit() void {
    for (&surfaces) |*surface| {
        if (!surface.used) continue;
        if (surface.kind != .overlay and surface.kind != .main) continue;
        presentSurface(surface);
    }
}

// ---- 层内容与呈现 ---------------------------------------------------------

pub fn refreshKind(kind_text: []const u8) void {
    const kind = parseKind(kind_text);
    for (&surfaces) |*surface| {
        if (!surface.used or surface.kind != kind) continue;
        if (hasPaint(kind)) surface.frame_dirty = true;
        presentSurface(surface);
    }
}

// 指定窗口重画并呈现（贴图窗的缩放、变换与显隐变化走这里）。
pub fn refreshWindow(window_id: u32) void {
    for (&surfaces) |*surface| {
        if (!surface.used or surface.window_id != window_id) continue;
        if (hasPaint(surface.kind)) surface.frame_dirty = true;
        presentSurface(surface);
    }
}

// 整块 BGRA 直接送显：T5 的录屏条与对话框都走这里。
pub fn presentSurfaceBuffer(surface_id: []const u8, pixels: [*]const u32, width: i32, height: i32) bool {
    const index = surfaceIndexById(surface_id) orelse {
        std.log.err("presentSurfaceBuffer: surface {s} 没有登记", .{surface_id});
        return false;
    };
    const surface = &surfaces[index];
    if (width <= 0 or height <= 0) return false;
    const needed: usize = @intCast(width * height);
    if (surface.frame_pixels == null or surface.frame_pixels.?.len != needed) {
        if (surface.frame_pixels) |old| gpa.free(old);
        surface.frame_pixels = gpa.alloc(u32, needed) catch {
            std.log.err("presentSurfaceBuffer: 分配 {d} 像素失败", .{needed});
            return false;
        };
    }
    @memcpy(surface.frame_pixels.?[0..needed], pixels[0..needed]);
    surface.frame_width = width;
    surface.frame_height = height;
    surface.frame_dirty = true;
    surface.frame_filled = true;
    presentSurface(surface);
    return true;
}

// 背景层用本次抓屏的冻结帧：帧换了就重新绑定，抓屏结束后丢掉借来的指针。
fn ensureBackground(display_index: i32) void {
    const slot = layerSlot(display_index, .background) orelse return;
    const layer = &layers[slot];
    const index: usize = @intCast(display_index);
    const pixels = capture.framePixels(index) orelse {
        if (layer.cpu != null and !layer.cpu_owned) {
            layer.cpu = null;
            layer.dirty = null;
        }
        return;
    };
    const size = capture.frameSize(index) orelse return;
    if (layer.cpu != null and !layer.cpu_owned and layer.cpu.?.ptr == pixels.ptr and layer.cpu_width == size.width and layer.cpu_height == size.height) return;
    layer.cpu = @constCast(pixels);
    layer.cpu_owned = false;
    layer.cpu_width = size.width;
    layer.cpu_height = size.height;
    layer.dirty = .{ .right = size.width, .bottom = size.height };
}

// capture_end 之后调用：冻结帧会被释放，借来的指针必须放掉。
pub fn forgetFrames() void {
    for (&layers) |*layer| {
        if (layer.cpu != null and !layer.cpu_owned) {
            layer.cpu = null;
            layer.dirty = null;
        }
    }
}

fn ensureStaging(g: *Gpu, bytes: usize) bool {
    if (bytes <= g.staging_capacity) return true;
    if (g.staging_buffer != 0) {
        vkDestroyBuffer(g.device, g.staging_buffer, null);
        vkFreeMemory(g.device, g.staging_memory, null);
        g.staging_buffer = 0;
        g.staging_memory = 0;
    }
    const size: u64 = @max(bytes, 64 * 1024);
    const buffer_info = BufferCreateInfo{
        .s_type = st_buffer_create_info,
        .p_next = null,
        .flags = 0,
        .size = size,
        .usage = buffer_usage_transfer_src,
        .sharing_mode = sharing_mode_exclusive,
        .queue_family_index_count = 0,
        .queue_family_indices = null,
    };
    if (vkCreateBuffer(g.device, &buffer_info, null, &g.staging_buffer) != vk_success) {
        std.log.err("vkCreateBuffer(staging) 失败", .{});
        return false;
    }
    var requirements: MemoryRequirements = undefined;
    vkGetBufferMemoryRequirements(g.device, g.staging_buffer, &requirements);
    var properties: PhysicalDeviceMemoryProperties = undefined;
    vkGetPhysicalDeviceMemoryProperties(g.physical, &properties);
    const type_index = findMemoryType(&properties, requirements.type_bits, memory_host_visible | memory_host_coherent) orelse {
        std.log.err("找不到可映射的内存类型（staging）", .{});
        return false;
    };
    const allocate = MemoryAllocateInfo{
        .s_type = st_memory_allocate_info,
        .p_next = null,
        .allocation_size = requirements.size,
        .memory_type_index = type_index,
    };
    if (vkAllocateMemory(g.device, &allocate, null, &g.staging_memory) != vk_success) {
        std.log.err("vkAllocateMemory(staging) 失败", .{});
        return false;
    }
    if (vkBindBufferMemory(g.device, g.staging_buffer, g.staging_memory, 0) != vk_success) {
        std.log.err("vkBindBufferMemory(staging) 失败", .{});
        return false;
    }
    var mapped: ?*anyopaque = null;
    if (vkMapMemory(g.device, g.staging_memory, 0, size, 0, &mapped) != vk_success or mapped == null) {
        std.log.err("vkMapMemory(staging) 失败", .{});
        return false;
    }
    g.staging_mapped = @ptrCast(mapped);
    g.staging_capacity = @intCast(size);
    return true;
}

fn ensureVertexBuffer(g: *Gpu, bytes: usize) bool {
    if (bytes <= g.vertex_capacity) return true;
    if (g.vertex_buffer != 0) {
        vkDestroyBuffer(g.device, g.vertex_buffer, null);
        vkFreeMemory(g.device, g.vertex_memory, null);
        g.vertex_buffer = 0;
        g.vertex_memory = 0;
    }
    const size: u64 = @max(bytes, 64 * 1024);
    const buffer_info = BufferCreateInfo{
        .s_type = st_buffer_create_info,
        .p_next = null,
        .flags = 0,
        .size = size,
        .usage = buffer_usage_vertex,
        .sharing_mode = sharing_mode_exclusive,
        .queue_family_index_count = 0,
        .queue_family_indices = null,
    };
    if (vkCreateBuffer(g.device, &buffer_info, null, &g.vertex_buffer) != vk_success) {
        std.log.err("vkCreateBuffer(vertices) 失败", .{});
        return false;
    }
    var requirements: MemoryRequirements = undefined;
    vkGetBufferMemoryRequirements(g.device, g.vertex_buffer, &requirements);
    var properties: PhysicalDeviceMemoryProperties = undefined;
    vkGetPhysicalDeviceMemoryProperties(g.physical, &properties);
    const type_index = findMemoryType(&properties, requirements.type_bits, memory_host_visible | memory_host_coherent) orelse {
        std.log.err("找不到可映射的内存类型（vertices）", .{});
        return false;
    };
    const allocate = MemoryAllocateInfo{
        .s_type = st_memory_allocate_info,
        .p_next = null,
        .allocation_size = requirements.size,
        .memory_type_index = type_index,
    };
    if (vkAllocateMemory(g.device, &allocate, null, &g.vertex_memory) != vk_success) {
        std.log.err("vkAllocateMemory(vertices) 失败", .{});
        return false;
    }
    if (vkBindBufferMemory(g.device, g.vertex_buffer, g.vertex_memory, 0) != vk_success) {
        std.log.err("vkBindBufferMemory(vertices) 失败", .{});
        return false;
    }
    var mapped: ?*anyopaque = null;
    if (vkMapMemory(g.device, g.vertex_memory, 0, size, 0, &mapped) != vk_success or mapped == null) {
        std.log.err("vkMapMemory(vertices) 失败", .{});
        return false;
    }
    g.vertex_mapped = @ptrCast(mapped);
    g.vertex_capacity = @intCast(size);
    return true;
}

const Draw = struct {
    layer_slot: usize = 0,
    texture: Texture = .{},
    x0: f32 = 0.0,
    y0: f32 = 0.0,
    x1: f32 = 0.0,
    y1: f32 = 0.0,
    opacity: f32 = 1.0,
};

// 呈现一帧：先拿交换链图像，再把脏层上传、画四边形、提交并送显。
//
// 重入防护：呈现过程中不能再进一次 presentSurface。整帧绘制回调（paint）由拥有窗口的
// 模块实现，它可能在回调里调用 present_frame 要求刷新自己；那条路会同步回到这里，
// 而 Vulkan 的命令缓冲、staging 与顶点缓冲这时正在使用中，递归会破坏它们。
// 重入时记一行 WARN 并直接返回，由外层这次呈现负责把帧送出去。
var presenting: bool = false;

fn presentSurface(surface: *Surface) void {
    if (presenting) {
        std.log.warn("presentSurface 重入（surface={s}），忽略内层请求", .{surface.idSlice()});
        return;
    }
    presenting = true;
    defer presenting = false;
    if (!surface.used or !surface.ready) return;
    if (surface.vk_surface == 0) return;
    if (surface.width == 0 or surface.height == 0) return;
    if (surface.swapchain == 0) {
        // 尺寸来自 SurfaceHolder 的 changed 回调；还没到就等它。
        return;
    }
    const g = if (gpu) |*found| found else return;
    if (surface.cmd == null) return;
    // overlay 与 main 呈现核心的 25 个语义层；其余种类由拥有它的模块画整帧。
    const padded = surface.kind == .overlay or surface.kind == .main;
    const paint_mode = !padded and hasPaint(surface.kind);
    if (!padded and !paint_mode) {
        // 没有绘制来源的窗口只清一次黑。
        if (surface.present_count != 0) return;
    }
    const display_index: ?i32 = displayIndexOf(surface);
    if (padded and display_index == null) {
        std.log.warn("surface {s}: 屏幕 {d} 不在本次抓屏里，跳过呈现", .{ surface.idSlice(), surface.display_id });
        return;
    }
    if (padded and display_index != null) ensureBackground(display_index.?);
    // 画整帧的窗口先让 owner 填缓冲。
    if (paint_mode) {
        const needed: usize = @intCast(surface.width * surface.height);
        if (surface.frame_pixels == null or surface.frame_pixels.?.len != needed) {
            if (surface.frame_pixels) |old| gpa.free(old);
            surface.frame_pixels = gpa.alloc(u32, needed) catch null;
        }
        if (surface.frame_pixels) |pixels| {
            if (surface.frame_filled) {
                // 整帧已经由 present_frame 交来（贴图窗、设置窗），直接用它，不再重画一遍。
                surface.frame_filled = false;
                surface.frame_width = @intCast(surface.width);
                surface.frame_height = @intCast(surface.height);
                surface.frame_dirty = true;
            } else {
                const filled = paintSurface(surface, pixels.ptr);
                if (!filled) @memset(pixels, 0xFF000000);
                surface.frame_width = @intCast(surface.width);
                surface.frame_height = @intCast(surface.height);
                surface.frame_dirty = true;
            }
        }
    }
    var image_index: u32 = 0;
    const acquired = vkAcquireNextImageKHR(g.device, surface.swapchain, std.math.maxInt(u64), surface.image_available, 0, &image_index);
    if (acquired == vk_error_out_of_date) {
        recreateSwapchain(g, surface);
        return;
    }
    if (acquired != vk_success and acquired != vk_suboptimal) {
        vkFailed("vkAcquireNextImageKHR", acquired);
        return;
    }
    if (image_index >= surface.slot_count) {
        std.log.err("vkAcquireNextImageKHR 给出的下标 {d} 越界", .{image_index});
        return;
    }
    const begin_info = CommandBufferBeginInfo{ .s_type = st_command_buffer_begin_info, .p_next = null, .flags = command_buffer_usage_one_time_submit, .inheritance = null };
    if (vkBeginCommandBuffer(surface.cmd, &begin_info) != vk_success) {
        std.log.err("vkBeginCommandBuffer 失败", .{});
        return;
    }
    const cmd = surface.cmd;
    var staging_used: usize = 0;
    var draws: [layer_slots]Draw = undefined;
    var draw_count: usize = 0;
    var vertex_index: usize = 0;
    if (padded and display_index != null) {
        const base = @as(usize, @intCast(display_index.?)) * layer_slots;
        var kind_index: usize = 0;
        while (kind_index < layer_kind_count) : (kind_index += 1) {
            const layer = &layers[base + kind_index];
            if (!layer.touched) continue;
            if (layer.dirty) |rect| {
                if (!uploadLayer(g, layer, rect, &staging_used, cmd)) continue;
                layer.dirty = null;
            }
            if (!layer.visible or layer.texture.view == 0) continue;
            if (layer.frame.is_empty()) continue;
            if (draw_count >= layer_kind_count) break;
            const sx: f32 = @as(f32, @floatFromInt(surface.width)) / @as(f32, @floatFromInt(displayPixelWidth(display_index.?)));
            const sy: f32 = @as(f32, @floatFromInt(surface.height)) / @as(f32, @floatFromInt(displayPixelHeight(display_index.?)));
            draws[draw_count] = .{
                .layer_slot = kind_index,
                .texture = layer.texture,
                .x0 = @as(f32, @floatFromInt(layer.frame.left)) * sx,
                .y0 = @as(f32, @floatFromInt(layer.frame.top)) * sy,
                .x1 = @as(f32, @floatFromInt(layer.frame.right)) * sx,
                .y1 = @as(f32, @floatFromInt(layer.frame.bottom)) * sy,
                .opacity = @as(f32, @floatFromInt(layer.opacity)) / 255.0,
            };
            draw_count += 1;
        }
    }
    // 整帧软件缓冲：一张纹理加一个满屏四边形。
    if (!padded and surface.frame_dirty and surface.frame_pixels != null and surface.frame_width > 0 and surface.frame_height > 0) {
        if (uploadTexture(g, &surface.frame, surface.frame_pixels.?.ptr, surface.frame_width, surface.frame_height, .{ .right = surface.frame_width, .bottom = surface.frame_height }, &staging_used, cmd)) {
            surface.frame_dirty = false;
            draws[draw_count] = .{
                .layer_slot = layer_slots - 1,
                .texture = surface.frame,
                .x0 = 0.0,
                .y0 = 0.0,
                .x1 = @floatFromInt(surface.width),
                .y1 = @floatFromInt(surface.height),
                .opacity = 1.0,
            };
            draw_count += 1;
        }
    }
    if (draw_count != 0) {
        if (!ensureVertexBuffer(g, 6 * @sizeOf(Vertex) * draw_count)) {
            _ = vkEndCommandBuffer(cmd);
            return;
        }
        for (draws[0..draw_count]) |draw| {
            const width = @as(f32, @floatFromInt(surface.width));
            const height = @as(f32, @floatFromInt(surface.height));
            const x0 = draw.x0 / width * 2.0 - 1.0;
            const x1 = draw.x1 / width * 2.0 - 1.0;
            // 鸿蒙的 Vulkan 表面把 NDC 的 +Y 放在屏幕上方（与常见约定相反），所以 Y 取反；
            // 否则画面会上下镜像。
            const y0 = 1.0 - draw.y0 / height * 2.0;
            const y1 = 1.0 - draw.y1 / height * 2.0;
            const tl = Vertex{ .x = x0, .y = y0, .u = 0.0, .v = 0.0, .opacity = draw.opacity };
            const tr = Vertex{ .x = x1, .y = y0, .u = 1.0, .v = 0.0, .opacity = draw.opacity };
            const bl = Vertex{ .x = x0, .y = y1, .u = 0.0, .v = 1.0, .opacity = draw.opacity };
            const br = Vertex{ .x = x1, .y = y1, .u = 1.0, .v = 1.0, .opacity = draw.opacity };
            const quad = [_]Vertex{ tl, tr, bl, tr, br, bl };
            const dest = g.vertex_mapped + vertex_index * @sizeOf(Vertex);
            @memcpy(dest[0 .. 6 * @sizeOf(Vertex)], @as([*]const u8, @ptrCast(&quad))[0 .. 6 * @sizeOf(Vertex)]);
            vertex_index += 6;
        }
    }
    const slot = &surface.slots[image_index];
    const clear = ClearValue{ .color = .{ .float32 = .{ 0.0, 0.0, 0.0, 1.0 } } };
    const pass_begin = RenderPassBeginInfo{
        .s_type = st_render_pass_begin_info,
        .p_next = null,
        .render_pass = surface.render_pass,
        .framebuffer = slot.framebuffer,
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = surface.width, .height = surface.height } },
        .clear_count = 1,
        .clears = @ptrCast(&clear),
    };
    vkCmdBeginRenderPass(cmd, &pass_begin, 0);
    if (draw_count != 0) {
        vkCmdBindPipeline(cmd, 0, g.pipeline);
        const viewport = Viewport{ .x = 0.0, .y = 0.0, .width = @floatFromInt(surface.width), .height = @floatFromInt(surface.height), .min_depth = 0.0, .max_depth = 1.0 };
        vkCmdSetViewport(cmd, 0, 1, @ptrCast(&viewport));
        const scissor = Rect2D{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = surface.width, .height = surface.height } };
        vkCmdSetScissor(cmd, 0, 1, @ptrCast(&scissor));
        const offset: u64 = 0;
        vkCmdBindVertexBuffers(cmd, 0, 1, @ptrCast(&g.vertex_buffer), @ptrCast(&offset));
        for (draws[0..draw_count], 0..) |draw, i| {
            const set = draw.texture.set;
            vkCmdBindDescriptorSets(cmd, 0, g.pipeline_layout, 0, 1, @ptrCast(&set), 0, null);
            vkCmdDraw(cmd, 6, 1, @intCast(i * 6), 0);
        }
    }
    vkCmdEndRenderPass(cmd);
    if (vkEndCommandBuffer(cmd) != vk_success) {
        std.log.err("vkEndCommandBuffer 失败", .{});
        return;
    }
    const wait_stage = [_]u32{stage_color_attachment_output};
    const cmds = [_]VkCommandBuffer{cmd};
    const submit = SubmitInfo{
        .s_type = st_submit_info,
        .p_next = null,
        .wait_count = 1,
        .waits = @ptrCast(&surface.image_available),
        .wait_stages = &wait_stage,
        .command_count = 1,
        .commands = @ptrCast(&cmds),
        .signal_count = 1,
        .signals = @ptrCast(&surface.render_finished),
    };
    // 提交前才复位栅栏：中间任何提前返回都不会留下一个永不触发的栅栏。
    _ = vkWaitForFences(g.device, 1, @ptrCast(&surface.fence), 1, std.math.maxInt(u64));
    _ = vkResetFences(g.device, 1, @ptrCast(&surface.fence));
    if (vkQueueSubmit(g.queue, 1, @ptrCast(&submit), surface.fence) != vk_success) {
        std.log.err("vkQueueSubmit 失败", .{});
        return;
    }
    const present = PresentInfo{
        .s_type = st_present_info_khr,
        .p_next = null,
        .wait_count = 1,
        .waits = @ptrCast(&surface.render_finished),
        .swapchain_count = 1,
        .swapchains = @ptrCast(&surface.swapchain),
        .image_indices = @ptrCast(&image_index),
        .results = null,
    };
    const presented = vkQueuePresentKHR(g.queue, &present);
    if (presented == vk_error_out_of_date) {
        recreateSwapchain(g, surface);
    } else if (presented != vk_success and presented != vk_suboptimal) {
        vkFailed("vkQueuePresentKHR", presented);
    }
    // 等这一帧用完再复用 staging 与顶点缓冲。
    _ = vkWaitForFences(g.device, 1, @ptrCast(&surface.fence), 1, std.math.maxInt(u64));
    surface.present_count += 1;
    if (surface.present_count <= 2 or surface.present_count % 60 == 0) {
        std.log.info("present surface={s} {d}x{d} 第 {d} 帧，绘制 {d} 个四边形", .{ surface.idSlice(), surface.width, surface.height, surface.present_count, draw_count });
    }
    // 呈现说明刚有内容变化：把逐帧驱动的窗口往后推，动画能接着出下一帧。
    keepTickerAlive();
    if (acquired == vk_suboptimal) recreateSwapchain(g, surface);
}

fn recreateSwapchain(g: *Gpu, surface: *Surface) void {
    _ = vkDeviceWaitIdle(g.device);
    destroySwapchainResources(g, surface);
    if (!createSwapchain(g, surface)) std.log.err("surface {s}: 重建交换链失败", .{surface.idSlice()});
}

fn displayPixelWidth(display_index: i32) i32 {
    const size = capture.frameSize(@intCast(display_index)) orelse return 1;
    return @max(size.width, 1);
}

fn displayPixelHeight(display_index: i32) i32 {
    const size = capture.frameSize(@intCast(display_index)) orelse return 1;
    return @max(size.height, 1);
}

// 把层的 CPU 镜像的一个矩形上传进它的纹理；纹理尺寸变化时重建。
fn uploadLayer(g: *Gpu, layer: *Layer, rect: types.Rect, staging_used: *usize, cmd: VkCommandBuffer) bool {
    const cpu = layer.cpu orelse return false;
    if (layer.cpu_width <= 0 or layer.cpu_height <= 0) return false;
    return uploadTexture(g, &layer.texture, cpu.ptr, layer.cpu_width, layer.cpu_height, rect, staging_used, cmd);
}

fn uploadTexture(g: *Gpu, texture: *Texture, pixels: [*]u32, width: i32, height: i32, rect: types.Rect, staging_used: *usize, cmd: VkCommandBuffer) bool {
    const clipped = rect.intersect(.{ .right = width, .bottom = height });
    if (clipped.is_empty()) return false;
    const target_width: u32 = @intCast(width);
    const target_height: u32 = @intCast(height);
    if (texture.image == 0 or texture.width != target_width or texture.height != target_height) {
        if (texture.image != 0) destroyTexture(g, texture);
        const created = createTexture(g, target_width, target_height) orelse return false;
        texture.* = created;
        texture.layout = layout_undefined;
        // 新纹理整块脏：把整个缓冲当作上传区域。
        return uploadRegion(g, texture, pixels, width, .{ .right = width, .bottom = height }, staging_used, cmd);
    }
    return uploadRegion(g, texture, pixels, width, clipped, staging_used, cmd);
}

fn uploadRegion(g: *Gpu, texture: *Texture, pixels: [*]u32, width: i32, rect: types.Rect, staging_used: *usize, cmd: VkCommandBuffer) bool {
    const rect_width = rect.width();
    const rect_height = rect.height();
    const bytes: usize = @intCast(rect_width * rect_height * 4);
    const base = (staging_used.* + 255) & ~@as(usize, 255);
    if (!ensureStaging(g, base + bytes)) return false;
    const dest = g.staging_mapped + base;
    var row: i32 = 0;
    while (row < rect_height) : (row += 1) {
        const src = pixels + @as(usize, @intCast(rect.top + row)) * @as(usize, @intCast(width)) + @as(usize, @intCast(rect.left));
        const target = dest + @as(usize, @intCast(row)) * @as(usize, @intCast(rect_width)) * 4;
        @memcpy(target[0 .. @as(usize, @intCast(rect_width)) * 4], @as([*]const u8, @ptrCast(src))[0 .. @as(usize, @intCast(rect_width)) * 4]);
    }
    staging_used.* = base + bytes;
    const range = ImageSubresourceRange{ .aspect_mask = aspect_color, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 };
    const to_transfer = ImageMemoryBarrier{
        .s_type = st_image_memory_barrier,
        .p_next = null,
        .src_access_mask = if (texture.layout == layout_shader_read_only_optimal) access_shader_read else 0,
        .dst_access_mask = access_transfer_write,
        .old_layout = texture.layout,
        .new_layout = layout_transfer_dst_optimal,
        .src_family = 0xFFFFFFFF,
        .dst_family = 0xFFFFFFFF,
        .image = texture.image,
        .subresource_range = range,
    };
    vkCmdPipelineBarrier(cmd, if (texture.layout == layout_undefined) stage_top_of_pipe else stage_fragment_shader, stage_transfer, 0, 0, null, 0, null, 1, @ptrCast(&to_transfer));
    const copy = BufferImageCopy{
        .buffer_offset = @intCast(base),
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{ .aspect_mask = aspect_color, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
        .image_offset = .{ .x = rect.left, .y = rect.top, .z = 0 },
        .image_extent = .{ .width = @intCast(rect_width), .height = @intCast(rect_height), .depth = 1 },
    };
    vkCmdCopyBufferToImage(cmd, g.staging_buffer, texture.image, layout_transfer_dst_optimal, 1, @ptrCast(&copy));
    const to_shader = ImageMemoryBarrier{
        .s_type = st_image_memory_barrier,
        .p_next = null,
        .src_access_mask = access_transfer_write,
        .dst_access_mask = access_shader_read,
        .old_layout = layout_transfer_dst_optimal,
        .new_layout = layout_shader_read_only_optimal,
        .src_family = 0xFFFFFFFF,
        .dst_family = 0xFFFFFFFF,
        .image = texture.image,
        .subresource_range = range,
    };
    vkCmdPipelineBarrier(cmd, stage_transfer, stage_fragment_shader, 0, 0, null, 0, null, 1, @ptrCast(&to_shader));
    texture.layout = layout_shader_read_only_optimal;
    return true;
}

// ---- 输入分发 -------------------------------------------------------------

pub fn onPointer(surface_index: usize, phase: types.PointerKind, button: types.Button, win_x: i32, win_y: i32, global_x: i32, global_y: i32, modifiers: u32, wheel: f32) void {
    if (surface_index >= surfaces.len) return;
    const surface = &surfaces[surface_index];
    if (!surface.used) return;
    state.last_input_window_id = surface.window_id;
    pokeTicks(state.monotonicMs());
    keepTickerAlive();
    if (surface.kind == .record) {
        const handlers = state.record_handlers orelse {
            std.log.warn("pointer: 录屏窗口没有处理函数，事件丢弃", .{});
            return;
        };
        if (handlers.pointer(phase, win_x, win_y)) refreshKind("record");
        return;
    }
    if (windowHandlersFor(surface.kind)) |entry| {
        if (entry.pointer) |handler| {
            // 贴图拖动按桌面坐标算位移：窗口自身在动，窗口内坐标会跟着变，不能用来算滑动量。
            const px: i32 = if (surface.kind == .pin) global_x else win_x;
            const py: i32 = if (surface.kind == .pin) global_y else win_y;
            if (handler(kindName(surface.kind), surface.window_id, phase, px, py, button, wheel, modifiers)) {
                surface.frame_dirty = true;
                presentSurface(surface);
                return;
            }
        }
    }
    if (dialogHandlersFor(surface.kind)) |handlers| {
        if (handlers.pointer) |handler| {
            if (handler(kindName(surface.kind), phase, win_x, win_y)) {
                surface.frame_dirty = true;
                presentSurface(surface);
                return;
            }
        }
    }
    if (surface.kind != .overlay and surface.kind != .main) {
        if (windowHandlersFor(surface.kind) == null and dialogHandlersFor(surface.kind) == null) {
            std.log.warn("pointer: kind={s} 没有处理函数，事件丢弃", .{kindName(surface.kind)});
        }
        return;
    }
    if (!state.runtime.started) return;
    if (phase != .move) {
        std.log.info("pointer: kind={s} {s} button={d} 桌面坐标 ({d},{d}) wheel={d} 修饰 {d}", .{
            kindName(surface.kind), @tagName(phase), @intFromEnum(button), global_x, global_y, wheel, modifiers,
        });
    }
    const event = types.PointerEvent{
        .kind = phase,
        .button = button,
        .x = global_x,
        .y = global_y,
        .wheel_delta_y = wheel,
        .modifiers = modifiers,
    };
    platform.onPointer(event);
}

pub fn onKey(surface_index: usize, event: *const types.KeyEvent) bool {
    if (surface_index >= surfaces.len) return false;
    const surface = &surfaces[surface_index];
    if (!surface.used) return false;
    state.last_input_window_id = surface.window_id;
    pokeTicks(state.monotonicMs());
    keepTickerAlive();
    if (surface.kind == .record) {
        const handlers = state.record_handlers orelse {
            std.log.warn("key: 录屏窗口没有处理函数，事件丢弃", .{});
            return false;
        };
        if (handlers.key(event.key, event.is_down, event.modifiers)) refreshKind("record");
        return true;
    }
    if (windowHandlersFor(surface.kind)) |entry| {
        if (entry.key) |handler| {
            if (handler(kindName(surface.kind), surface.window_id, event)) {
                surface.frame_dirty = true;
                presentSurface(surface);
                return true;
            }
        }
    }
    if (dialogHandlersFor(surface.kind)) |handlers| {
        if (handlers.key) |handler| {
            if (handler(kindName(surface.kind), event.key, event.is_down)) {
                surface.frame_dirty = true;
                presentSurface(surface);
                return true;
            }
        }
    }
    if (surface.kind != .overlay and surface.kind != .main) return false;
    if (!state.runtime.started) return false;
    std.log.info("key: kind={s} virtual_key=0x{x} key={s} down={} 修饰 {d}", .{
        kindName(surface.kind), event.virtual_key, @tagName(event.key), event.is_down, event.modifiers,
    });
    platform.onKey(event.*);
    return true;
}

pub fn onFocus(surface_index: usize, focused: bool) void {
    if (surface_index >= surfaces.len) return;
    const surface = &surfaces[surface_index];
    if (!surface.used) return;
    surface.focused = focused;
    std.log.info("surface {s}: 焦点 {s}", .{ surface.idSlice(), if (focused) "进入" else "离开" });
    // 失焦等于指针捕获丢失：按住拖到别的窗口时核心不能把松手当成点击。
    if (!focused and (surface.kind == .overlay or surface.kind == .main) and state.runtime.started) {
        platform.pointerCaptureLost();
    }
}

// 触摸或鼠标取消：核心按捕获丢失处理，其它窗口按松手收尾。
pub fn onPointerCancel(surface_index: usize, win_x: i32, win_y: i32, modifiers: u32) void {
    if (surface_index >= surfaces.len) return;
    const surface = &surfaces[surface_index];
    if (!surface.used) return;
    std.log.info("pointer: kind={s} 取消", .{kindName(surface.kind)});
    if (surface.kind == .overlay or surface.kind == .main) {
        if (state.runtime.started) platform.pointerCaptureLost();
        return;
    }
    if (surface.kind == .record) {
        if (state.record_handlers) |handlers| {
            if (handlers.pointer(.up, win_x, win_y)) refreshKind("record");
        }
        return;
    }
    if (windowHandlersFor(surface.kind)) |entry| {
        if (entry.pointer) |handler| {
            if (handler(kindName(surface.kind), surface.window_id, .up, win_x, win_y, .none, 0, modifiers)) {
                surface.frame_dirty = true;
                presentSurface(surface);
            }
        }
        return;
    }
    if (dialogHandlersFor(surface.kind)) |handlers| {
        if (handlers.pointer) |handler| {
            if (handler(kindName(surface.kind), .up, win_x, win_y)) {
                surface.frame_dirty = true;
                presentSurface(surface);
            }
        }
    }
}

// ---- 收尾 -----------------------------------------------------------------

// 进程退出前释放全部表面、图层与设备对象。stop 之后再 start 会从零重建（gpu = null）。
pub fn shutdown() void {
    stopTicker();
    for (&surfaces, 0..) |_, index| releaseSurface(index);
    for (&layers) |*layer| {
        if (layer.cpu_owned) {
            if (layer.cpu) |old| gpa.free(old);
        }
        layer.cpu = null;
        layer.cpu_owned = false;
        layer.dirty = null;
        if (gpu) |*g| {
            if (layer.texture.image != 0) destroyTexture(g, &layer.texture);
        }
        layer.texture = .{};
        layer.touched = false;
        layer.visible = false;
    }
    if (gpu) |*g| {
        _ = vkDeviceWaitIdle(g.device);
        if (g.vertex_buffer != 0) vkDestroyBuffer(g.device, g.vertex_buffer, null);
        if (g.vertex_memory != 0) vkFreeMemory(g.device, g.vertex_memory, null);
        if (g.staging_buffer != 0) vkDestroyBuffer(g.device, g.staging_buffer, null);
        if (g.staging_memory != 0) vkFreeMemory(g.device, g.staging_memory, null);
        if (g.pipeline != 0) vkDestroyPipeline(g.device, g.pipeline, null);
        if (g.pipeline_layout != 0) vkDestroyPipelineLayout(g.device, g.pipeline_layout, null);
        if (g.sampler != 0) vkDestroySampler(g.device, g.sampler, null);
        if (g.desc_pool != 0) vkDestroyDescriptorPool(g.device, g.desc_pool, null);
        if (g.set_layout != 0) vkDestroyDescriptorSetLayout(g.device, g.set_layout, null);
        for (&render_passes) |*entry| {
            if (entry.pass != 0) vkDestroyRenderPass(g.device, entry.pass, null);
            entry.* = .{};
        }
        if (g.cmd_pool != 0) vkDestroyCommandPool(g.device, g.cmd_pool, null);
        vkDestroyDevice(g.device, null);
        vkDestroyInstance(g.instance, null);
        gpu = null;
    }
}

comptime {
    if (@sizeOf(Vertex) != 20) @compileError("Vertex 必须是 20 字节");
}
