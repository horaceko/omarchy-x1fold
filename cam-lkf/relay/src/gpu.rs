//! Vulkan: reads the decoder's surfaces in place (dmabuf import with the DRM tiling modifier)
//! and runs the turn shader into a host-cached buffer the CPU copies to the loopback device.

use crate::vaapi::Plane;
use ash::vk;
use std::ffi::CStr;

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Params {
    pub out_size: [i32; 2],
    pub turns: i32,
    pub pad0: i32,
    pub crop_pos: [f32; 2],
    pub crop_size: [f32; 2],
    pub cont_pos: [f32; 2],
    pub cont_size: [f32; 2],
    pub chroma_scale: [f32; 2],
}

struct SurfaceImages {
    images: [vk::Image; 3],
    views: [vk::ImageView; 3],
    memory: Vec<vk::DeviceMemory>,
    set: vk::DescriptorSet,
}

pub struct Gpu {
    _entry: ash::Entry,
    instance: ash::Instance,
    device: ash::Device,
    queue: vk::Queue,
    queue_family: u32,
    pool: vk::CommandPool,
    cmd: vk::CommandBuffer,
    fence: vk::Fence,
    sampler: vk::Sampler,
    set_layout: vk::DescriptorSetLayout,
    descriptor_pool: vk::DescriptorPool,
    pipeline_layout: vk::PipelineLayout,
    pipeline: vk::Pipeline,
    surfaces: Vec<SurfaceImages>,
    out_buffer: vk::Buffer,
    out_memory: vk::DeviceMemory,
    out_ptr: *const u8,
    out_len: usize,
    out_w: u32,
    out_h: u32,
}

type R<T> = Result<T, String>;

fn vkerr(what: &'static str) -> impl Fn(vk::Result) -> String {
    move |e| {
        if e == vk::Result::ERROR_DEVICE_LOST {
            // never recovers in this process; exit non-zero so systemd restarts the service
            eprintln!("{what}: {e}: GPU device lost, exiting");
            std::process::exit(2);
        }
        format!("{what}: {e}")
    }
}

static SHADER: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/turn.spv"));

impl Gpu {
    pub fn new(planes: &[[Plane; 3]], out_w: u32, out_h: u32) -> R<Gpu> {
        unsafe { Self::create(planes, out_w, out_h) }
    }

    unsafe fn create(planes: &[[Plane; 3]], out_w: u32, out_h: u32) -> R<Gpu> {
        let entry = unsafe { ash::Entry::load() }.map_err(|e| format!("libvulkan: {e}"))?;
        let app = vk::ApplicationInfo::default()
            .application_name(c"lkf-camera-relay")
            .api_version(vk::API_VERSION_1_2);
        let instance = unsafe { entry.create_instance(&vk::InstanceCreateInfo::default().application_info(&app), None) }
            .map_err(vkerr("vkCreateInstance"))?;
        let pdev = *unsafe { instance.enumerate_physical_devices() }
            .map_err(vkerr("vkEnumeratePhysicalDevices"))?
            .first()
            .ok_or("no Vulkan device")?;
        let props = unsafe { instance.get_physical_device_properties(pdev) };
        let name = unsafe { CStr::from_ptr(props.device_name.as_ptr()) }.to_string_lossy();
        eprintln!("Vulkan device: {name}");

        let queue_family = unsafe { instance.get_physical_device_queue_family_properties(pdev) }
            .iter()
            .position(|q| q.queue_flags.contains(vk::QueueFlags::COMPUTE))
            .ok_or("no compute queue")? as u32;
        let extensions = [
            ash::khr::external_memory_fd::NAME.as_ptr(),
            ash::ext::external_memory_dma_buf::NAME.as_ptr(),
            ash::ext::image_drm_format_modifier::NAME.as_ptr(),
            ash::ext::queue_family_foreign::NAME.as_ptr(),
        ];
        let prio = [1.0];
        let qinfo = [vk::DeviceQueueCreateInfo::default().queue_family_index(queue_family).queue_priorities(&prio)];
        let device = unsafe {
            instance.create_device(pdev, &vk::DeviceCreateInfo::default()
                .queue_create_infos(&qinfo)
                .enabled_extension_names(&extensions), None)
        }.map_err(vkerr("vkCreateDevice"))?;
        let queue = unsafe { device.get_device_queue(queue_family, 0) };
        let fd_ext = ash::khr::external_memory_fd::Device::new(&instance, &device);
        let mem_props = unsafe { instance.get_physical_device_memory_properties(pdev) };

        // The decoder's tiling must be something this driver can sample from.
        let modifier = planes[0][0].modifier;
        let mut mods = vk::DrmFormatModifierPropertiesListEXT::default();
        let mut fp = vk::FormatProperties2::default().push_next(&mut mods);
        unsafe { instance.get_physical_device_format_properties2(pdev, vk::Format::R8_UNORM, &mut fp) };
        let mut list = vec![vk::DrmFormatModifierPropertiesEXT::default(); mods.drm_format_modifier_count as usize];
        let mut mods = vk::DrmFormatModifierPropertiesListEXT::default().drm_format_modifier_properties(&mut list);
        let mut fp = vk::FormatProperties2::default().push_next(&mut mods);
        unsafe { instance.get_physical_device_format_properties2(pdev, vk::Format::R8_UNORM, &mut fp) };
        if !list.iter().any(|m| m.drm_format_modifier == modifier
            && m.drm_format_modifier_tiling_features.contains(vk::FormatFeatureFlags::SAMPLED_IMAGE)) {
            return Err(format!("Vulkan can't sample R8 with modifier {modifier:#x}"));
        }

        let pool = unsafe {
            device.create_command_pool(&vk::CommandPoolCreateInfo::default()
                .queue_family_index(queue_family)
                .flags(vk::CommandPoolCreateFlags::RESET_COMMAND_BUFFER), None)
        }.map_err(vkerr("vkCreateCommandPool"))?;
        let cmd = unsafe {
            device.allocate_command_buffers(&vk::CommandBufferAllocateInfo::default()
                .command_pool(pool).level(vk::CommandBufferLevel::PRIMARY).command_buffer_count(1))
        }.map_err(vkerr("vkAllocateCommandBuffers"))?[0];
        let fence = unsafe { device.create_fence(&vk::FenceCreateInfo::default(), None) }
            .map_err(vkerr("vkCreateFence"))?;
        let sampler = unsafe {
            device.create_sampler(&vk::SamplerCreateInfo::default()
                .mag_filter(vk::Filter::NEAREST).min_filter(vk::Filter::NEAREST)
                .address_mode_u(vk::SamplerAddressMode::CLAMP_TO_EDGE)
                .address_mode_v(vk::SamplerAddressMode::CLAMP_TO_EDGE), None)
        }.map_err(vkerr("vkCreateSampler"))?;

        let bindings = [0, 1, 2].map(|b| vk::DescriptorSetLayoutBinding::default()
            .binding(b).descriptor_type(vk::DescriptorType::COMBINED_IMAGE_SAMPLER)
            .descriptor_count(1).stage_flags(vk::ShaderStageFlags::COMPUTE));
        let bindings = [bindings[0], bindings[1], bindings[2], vk::DescriptorSetLayoutBinding::default()
            .binding(3).descriptor_type(vk::DescriptorType::STORAGE_BUFFER)
            .descriptor_count(1).stage_flags(vk::ShaderStageFlags::COMPUTE)];
        let set_layout = unsafe {
            device.create_descriptor_set_layout(&vk::DescriptorSetLayoutCreateInfo::default().bindings(&bindings), None)
        }.map_err(vkerr("vkCreateDescriptorSetLayout"))?;
        let n = planes.len() as u32;
        let sizes = [
            vk::DescriptorPoolSize { ty: vk::DescriptorType::COMBINED_IMAGE_SAMPLER, descriptor_count: 3 * n },
            vk::DescriptorPoolSize { ty: vk::DescriptorType::STORAGE_BUFFER, descriptor_count: n },
        ];
        let descriptor_pool = unsafe {
            device.create_descriptor_pool(&vk::DescriptorPoolCreateInfo::default().max_sets(n).pool_sizes(&sizes), None)
        }.map_err(vkerr("vkCreateDescriptorPool"))?;
        let push = [vk::PushConstantRange::default()
            .stage_flags(vk::ShaderStageFlags::COMPUTE).offset(0).size(size_of::<Params>() as u32)];
        let layouts = [set_layout];
        let pipeline_layout = unsafe {
            device.create_pipeline_layout(&vk::PipelineLayoutCreateInfo::default()
                .set_layouts(&layouts).push_constant_ranges(&push), None)
        }.map_err(vkerr("vkCreatePipelineLayout"))?;
        let code = ash::util::read_spv(&mut std::io::Cursor::new(SHADER)).map_err(|e| e.to_string())?;
        let module = unsafe { device.create_shader_module(&vk::ShaderModuleCreateInfo::default().code(&code), None) }
            .map_err(vkerr("vkCreateShaderModule"))?;
        let stage = vk::PipelineShaderStageCreateInfo::default()
            .stage(vk::ShaderStageFlags::COMPUTE).module(module).name(c"main");
        let pipeline = unsafe {
            device.create_compute_pipelines(vk::PipelineCache::null(),
                &[vk::ComputePipelineCreateInfo::default().stage(stage).layout(pipeline_layout)], None)
        }.map_err(|(_, e)| format!("vkCreateComputePipelines: {e}"))?[0];
        unsafe { device.destroy_shader_module(module, None) };

        // Output: one I420 frame, host-visible and preferably cached (the CPU reads it).
        let out_len = (out_w * out_h * 3 / 2) as usize;
        let out_buffer = unsafe {
            device.create_buffer(&vk::BufferCreateInfo::default()
                .size(out_len as u64).usage(vk::BufferUsageFlags::STORAGE_BUFFER), None)
        }.map_err(vkerr("vkCreateBuffer"))?;
        let req = unsafe { device.get_buffer_memory_requirements(out_buffer) };
        let want = |flags: vk::MemoryPropertyFlags| (0..mem_props.memory_type_count).find(|&i| {
            req.memory_type_bits & (1 << i) != 0
                && mem_props.memory_types[i as usize].property_flags.contains(flags)
        });
        let hv = vk::MemoryPropertyFlags::HOST_VISIBLE | vk::MemoryPropertyFlags::HOST_COHERENT;
        let out_type = want(hv | vk::MemoryPropertyFlags::HOST_CACHED).or_else(|| want(hv))
            .ok_or("no host-visible memory")?;
        let out_memory = unsafe {
            device.allocate_memory(&vk::MemoryAllocateInfo::default()
                .allocation_size(req.size).memory_type_index(out_type), None)
        }.map_err(vkerr("vkAllocateMemory"))?;
        unsafe { device.bind_buffer_memory(out_buffer, out_memory, 0) }.map_err(vkerr("vkBindBufferMemory"))?;
        let out_ptr = unsafe { device.map_memory(out_memory, 0, vk::WHOLE_SIZE, vk::MemoryMapFlags::empty()) }
            .map_err(vkerr("vkMapMemory"))? as *const u8;

        let mut gpu = Gpu {
            _entry: entry, instance, device, queue, queue_family, pool, cmd, fence, sampler,
            set_layout, descriptor_pool, pipeline_layout, pipeline, surfaces: Vec::new(),
            out_buffer, out_memory, out_ptr, out_len, out_w, out_h,
        };
        for surface in planes {
            let s = unsafe { gpu.import(&fd_ext, &mem_props, surface) }?;
            gpu.surfaces.push(s);
        }
        // Imported images start UNDEFINED: move them to GENERAL once and hand them to the
        // decoder's (foreign) queue; every frame then borrows them and gives them back.
        unsafe { gpu.submit(|g, cmd| {
            for s in &g.surfaces {
                g.barriers(cmd, s, vk::ImageLayout::UNDEFINED, g.queue_family, vk::QUEUE_FAMILY_FOREIGN_EXT,
                           vk::PipelineStageFlags::TOP_OF_PIPE, vk::PipelineStageFlags::BOTTOM_OF_PIPE);
            }
        }) }?;
        Ok(gpu)
    }

    unsafe fn import(&self, fd_ext: &ash::khr::external_memory_fd::Device,
                     mem_props: &vk::PhysicalDeviceMemoryProperties, planes: &[Plane; 3]) -> R<SurfaceImages> {
        let d = &self.device;
        let mut images = [vk::Image::null(); 3];
        let mut views = [vk::ImageView::null(); 3];
        let mut memory = Vec::new();
        for (k, p) in planes.iter().enumerate() {
            let layout = [vk::SubresourceLayout { offset: p.offset, size: 0, row_pitch: p.pitch, array_pitch: 0, depth_pitch: 0 }];
            let mut explicit = vk::ImageDrmFormatModifierExplicitCreateInfoEXT::default()
                .drm_format_modifier(p.modifier).plane_layouts(&layout);
            let mut external = vk::ExternalMemoryImageCreateInfo::default()
                .handle_types(vk::ExternalMemoryHandleTypeFlags::DMA_BUF_EXT);
            let image = unsafe {
                d.create_image(&vk::ImageCreateInfo::default()
                    .image_type(vk::ImageType::TYPE_2D).format(vk::Format::R8_UNORM)
                    .extent(vk::Extent3D { width: p.width, height: p.height, depth: 1 })
                    .mip_levels(1).array_layers(1).samples(vk::SampleCountFlags::TYPE_1)
                    .tiling(vk::ImageTiling::DRM_FORMAT_MODIFIER_EXT)
                    .usage(vk::ImageUsageFlags::SAMPLED)
                    .sharing_mode(vk::SharingMode::EXCLUSIVE)
                    .initial_layout(vk::ImageLayout::UNDEFINED)
                    .push_next(&mut external).push_next(&mut explicit), None)
            }.map_err(vkerr("vkCreateImage (dmabuf plane)"))?;
            let mut fd_props = vk::MemoryFdPropertiesKHR::default();
            unsafe { fd_ext.get_memory_fd_properties(vk::ExternalMemoryHandleTypeFlags::DMA_BUF_EXT, p.fd, &mut fd_props) }
                .map_err(vkerr("vkGetMemoryFdPropertiesKHR"))?;
            let req = unsafe { d.get_image_memory_requirements(image) };
            let bits = req.memory_type_bits & fd_props.memory_type_bits;
            let mem_type = (0..mem_props.memory_type_count).find(|&i| bits & (1 << i) != 0)
                .ok_or("no memory type for the dmabuf")?;
            if req.size > p.object_size {
                return Err(format!("plane {k} needs {} bytes, dmabuf has {}", req.size, p.object_size));
            }
            let fd = unsafe { libc::dup(p.fd) }; // the import takes ownership
            let mut import = vk::ImportMemoryFdInfoKHR::default()
                .handle_type(vk::ExternalMemoryHandleTypeFlags::DMA_BUF_EXT).fd(fd);
            let mut dedicated = vk::MemoryDedicatedAllocateInfo::default().image(image);
            let mem = unsafe {
                d.allocate_memory(&vk::MemoryAllocateInfo::default()
                    .allocation_size(p.object_size).memory_type_index(mem_type)
                    .push_next(&mut import).push_next(&mut dedicated), None)
            }.map_err(|e| { unsafe { libc::close(fd) }; format!("vkAllocateMemory (dmabuf import): {e}") })?;
            unsafe { d.bind_image_memory(image, mem, 0) }.map_err(vkerr("vkBindImageMemory"))?;
            let view = unsafe {
                d.create_image_view(&vk::ImageViewCreateInfo::default()
                    .image(image).view_type(vk::ImageViewType::TYPE_2D).format(vk::Format::R8_UNORM)
                    .subresource_range(vk::ImageSubresourceRange {
                        aspect_mask: vk::ImageAspectFlags::COLOR, base_mip_level: 0, level_count: 1,
                        base_array_layer: 0, layer_count: 1 }), None)
            }.map_err(vkerr("vkCreateImageView"))?;
            images[k] = image;
            views[k] = view;
            memory.push(mem);
        }
        let set = unsafe {
            d.allocate_descriptor_sets(&vk::DescriptorSetAllocateInfo::default()
                .descriptor_pool(self.descriptor_pool).set_layouts(&[self.set_layout]))
        }.map_err(vkerr("vkAllocateDescriptorSets"))?[0];
        let infos = views.map(|v| [vk::DescriptorImageInfo::default()
            .sampler(self.sampler).image_view(v).image_layout(vk::ImageLayout::GENERAL)]);
        let buf = [vk::DescriptorBufferInfo::default().buffer(self.out_buffer).offset(0).range(vk::WHOLE_SIZE)];
        let mut writes: Vec<vk::WriteDescriptorSet> = (0..3).map(|b| vk::WriteDescriptorSet::default()
            .dst_set(set).dst_binding(b as u32).descriptor_type(vk::DescriptorType::COMBINED_IMAGE_SAMPLER)
            .image_info(&infos[b])).collect();
        writes.push(vk::WriteDescriptorSet::default().dst_set(set).dst_binding(3)
            .descriptor_type(vk::DescriptorType::STORAGE_BUFFER).buffer_info(&buf));
        unsafe { d.update_descriptor_sets(&writes, &[]) };
        Ok(SurfaceImages { images, views, memory, set })
    }

    unsafe fn barriers(&self, cmd: vk::CommandBuffer, s: &SurfaceImages, old: vk::ImageLayout,
                       src_q: u32, dst_q: u32, src_stage: vk::PipelineStageFlags, dst_stage: vk::PipelineStageFlags) {
        let range = vk::ImageSubresourceRange {
            aspect_mask: vk::ImageAspectFlags::COLOR, base_mip_level: 0, level_count: 1, base_array_layer: 0, layer_count: 1 };
        let b = s.images.map(|image| vk::ImageMemoryBarrier::default()
            .image(image).subresource_range(range)
            .old_layout(old).new_layout(vk::ImageLayout::GENERAL)
            .src_queue_family_index(src_q).dst_queue_family_index(dst_q)
            .src_access_mask(vk::AccessFlags::empty())
            .dst_access_mask(if dst_q == self.queue_family { vk::AccessFlags::SHADER_READ } else { vk::AccessFlags::empty() }));
        unsafe { self.device.cmd_pipeline_barrier(cmd, src_stage, dst_stage, vk::DependencyFlags::empty(), &[], &[], &b) };
    }

    unsafe fn submit(&self, record: impl FnOnce(&Gpu, vk::CommandBuffer)) -> R<()> {
        let d = &self.device;
        unsafe {
            d.reset_command_buffer(self.cmd, vk::CommandBufferResetFlags::empty()).map_err(vkerr("vkResetCommandBuffer"))?;
            d.begin_command_buffer(self.cmd, &vk::CommandBufferBeginInfo::default()
                .flags(vk::CommandBufferUsageFlags::ONE_TIME_SUBMIT)).map_err(vkerr("vkBeginCommandBuffer"))?;
            record(self, self.cmd);
            d.end_command_buffer(self.cmd).map_err(vkerr("vkEndCommandBuffer"))?;
            let cmds = [self.cmd];
            d.queue_submit(self.queue, &[vk::SubmitInfo::default().command_buffers(&cmds)], self.fence)
                .map_err(vkerr("vkQueueSubmit"))?;
            d.wait_for_fences(&[self.fence], true, 1_000_000_000).map_err(vkerr("vkWaitForFences"))?;
            d.reset_fences(&[self.fence]).map_err(vkerr("vkResetFences"))?;
        }
        Ok(())
    }

    /// Turn decoder surface `index` into the output frame; returns it (valid until the next call).
    pub fn process(&self, index: usize, params: &Params) -> R<&[u8]> {
        let s = &self.surfaces[index];
        unsafe {
            self.submit(|g, cmd| {
                let d = &g.device;
                g.barriers(cmd, s, vk::ImageLayout::GENERAL, vk::QUEUE_FAMILY_FOREIGN_EXT, g.queue_family,
                           vk::PipelineStageFlags::TOP_OF_PIPE, vk::PipelineStageFlags::COMPUTE_SHADER);
                d.cmd_bind_pipeline(cmd, vk::PipelineBindPoint::COMPUTE, g.pipeline);
                d.cmd_bind_descriptor_sets(cmd, vk::PipelineBindPoint::COMPUTE, g.pipeline_layout, 0, &[s.set], &[]);
                let bytes = std::slice::from_raw_parts(params as *const Params as *const u8, size_of::<Params>());
                d.cmd_push_constants(cmd, g.pipeline_layout, vk::ShaderStageFlags::COMPUTE, 0, bytes);
                d.cmd_dispatch(cmd, (g.out_w / 4).div_ceil(16), g.out_h.div_ceil(8), 1);
                g.barriers(cmd, s, vk::ImageLayout::GENERAL, g.queue_family, vk::QUEUE_FAMILY_FOREIGN_EXT,
                           vk::PipelineStageFlags::COMPUTE_SHADER, vk::PipelineStageFlags::BOTTOM_OF_PIPE);
                let host = [vk::BufferMemoryBarrier::default()
                    .buffer(g.out_buffer).offset(0).size(vk::WHOLE_SIZE)
                    .src_access_mask(vk::AccessFlags::SHADER_WRITE).dst_access_mask(vk::AccessFlags::HOST_READ)
                    .src_queue_family_index(vk::QUEUE_FAMILY_IGNORED).dst_queue_family_index(vk::QUEUE_FAMILY_IGNORED)];
                d.cmd_pipeline_barrier(cmd, vk::PipelineStageFlags::COMPUTE_SHADER, vk::PipelineStageFlags::HOST,
                                       vk::DependencyFlags::empty(), &[], &host, &[]);
            })?;
            Ok(std::slice::from_raw_parts(self.out_ptr, self.out_len))
        }
    }
}

impl Drop for Gpu {
    fn drop(&mut self) {
        let d = &self.device;
        unsafe {
            let _ = d.device_wait_idle();
            for s in &self.surfaces {
                for v in s.views { d.destroy_image_view(v, None); }
                for i in s.images { d.destroy_image(i, None); }
                for &m in &s.memory { d.free_memory(m, None); }
            }
            d.unmap_memory(self.out_memory);
            d.destroy_buffer(self.out_buffer, None);
            d.free_memory(self.out_memory, None);
            d.destroy_pipeline(self.pipeline, None);
            d.destroy_pipeline_layout(self.pipeline_layout, None);
            d.destroy_descriptor_pool(self.descriptor_pool, None);
            d.destroy_descriptor_set_layout(self.set_layout, None);
            d.destroy_sampler(self.sampler, None);
            d.destroy_fence(self.fence, None);
            d.destroy_command_pool(self.pool, None);
            d.destroy_device(None);
            self.instance.destroy_instance(None);
        }
    }
}
