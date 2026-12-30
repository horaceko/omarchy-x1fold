//! VA-API JPEG decoding into a few fixed surfaces, each exported once as dmabufs (one layer
//! per plane) so Vulkan can read them in place.

use crate::jpeg;
use crate::sys;
use std::ffi::CStr;
use std::mem::size_of;
use std::os::raw::c_void;

pub struct Plane {
    pub fd: i32,
    pub object_size: u64,
    pub modifier: u64,
    pub offset: u64,
    pub pitch: u64,
    pub width: u32,
    pub height: u32,
}

pub struct Decoder {
    _drm_fd: i32,
    dpy: sys::VADisplay,
    config: sys::VAConfigID,
    context: sys::VAContextID,
    surfaces: Vec<sys::VASurfaceID>,
    pub planes: Vec<[Plane; 3]>,
    pub width: u32,
    pub height: u32,
}

fn check(what: &str, s: sys::VAStatus) -> Result<(), String> {
    if s == sys::VA_STATUS_SUCCESS as sys::VAStatus {
        return Ok(());
    }
    let msg = unsafe { CStr::from_ptr(sys::vaErrorStr(s)) }.to_string_lossy();
    Err(format!("{what}: {msg} ({s})"))
}

impl Decoder {
    pub fn new(render_node: &str, width: u32, height: u32, count: usize) -> Result<Decoder, String> {
        let path = std::ffi::CString::new(render_node).unwrap();
        let drm_fd = unsafe { libc::open(path.as_ptr(), libc::O_RDWR | libc::O_CLOEXEC) };
        if drm_fd < 0 {
            return Err(format!("{render_node}: {}", std::io::Error::last_os_error()));
        }
        let dpy = unsafe { sys::vaGetDisplayDRM(drm_fd) };
        if dpy.is_null() {
            return Err("vaGetDisplayDRM failed".into());
        }
        let (mut major, mut minor) = (0, 0);
        check("vaInitialize", unsafe { sys::vaInitialize(dpy, &mut major, &mut minor) })?;
        let vendor = unsafe { CStr::from_ptr(sys::vaQueryVendorString(dpy)) }.to_string_lossy();
        eprintln!("VA-API {major}.{minor}: {vendor}");

        let mut attr = sys::VAConfigAttrib {
            type_: sys::VAConfigAttribType_VAConfigAttribRTFormat,
            value: sys::VA_RT_FORMAT_YUV422,
        };
        let mut config = 0;
        check("vaCreateConfig (JPEG baseline, 4:2:2)", unsafe {
            sys::vaCreateConfig(dpy, sys::VAProfile_VAProfileJPEGBaseline,
                                sys::VAEntrypoint_VAEntrypointVLD, &mut attr, 1, &mut config)
        })?;
        // Planar 4:2:2 (three R8 planes for Vulkan); iHD picks packed YUY2 otherwise.
        let mut format = sys::VASurfaceAttrib {
            type_: sys::VASurfaceAttribType_VASurfaceAttribPixelFormat,
            flags: sys::VA_SURFACE_ATTRIB_SETTABLE,
            value: sys::VAGenericValue {
                type_: sys::VAGenericValueType_VAGenericValueTypeInteger,
                value: sys::_VAGenericValue__bindgen_ty_1 { i: sys::VA_FOURCC_422H as i32 },
            },
        };
        let mut surfaces = vec![0; count];
        check("vaCreateSurfaces (422H)", unsafe {
            sys::vaCreateSurfaces(dpy, sys::VA_RT_FORMAT_YUV422, width, height,
                                  surfaces.as_mut_ptr(), count as u32, &mut format, 1)
        })?;
        let mut context = 0;
        check("vaCreateContext", unsafe {
            sys::vaCreateContext(dpy, config, width as i32, height as i32, sys::VA_PROGRESSIVE as i32,
                                 surfaces.as_mut_ptr(), count as i32, &mut context)
        })?;

        let mut planes = Vec::new();
        for &s in &surfaces {
            let mut d = sys::VADRMPRIMESurfaceDescriptor::default();
            check("vaExportSurfaceHandle", unsafe {
                sys::vaExportSurfaceHandle(dpy, s, sys::VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
                                           sys::VA_EXPORT_SURFACE_READ_ONLY
                                               | sys::VA_EXPORT_SURFACE_SEPARATE_LAYERS,
                                           &mut d as *mut _ as *mut c_void)
            })?;
            if planes.is_empty() {
                let fourcc = String::from_utf8_lossy(&d.fourcc.to_le_bytes()).into_owned();
                eprintln!("decoder surfaces: {fourcc} {}x{}, {} object(s), {} layer(s), modifier {:#x}",
                          d.width, d.height, d.num_objects, d.num_layers, d.objects[0].drm_format_modifier);
            }
            if d.fourcc != sys::VA_FOURCC_422H || d.num_layers != 3 {
                return Err(format!("unexpected surface layout: fourcc {:#x}, {} layers",
                                   d.fourcc, d.num_layers));
            }
            let plane = |k: usize| {
                let l = &d.layers[k];
                let o = &d.objects[l.object_index[0] as usize];
                Plane {
                    fd: o.fd,
                    object_size: o.size as u64,
                    modifier: o.drm_format_modifier,
                    offset: l.offset[0] as u64,
                    pitch: l.pitch[0] as u64,
                    width: if k == 0 { width } else { width / 2 },
                    height,
                }
            };
            planes.push([plane(0), plane(1), plane(2)]);
        }
        Ok(Decoder { _drm_fd: drm_fd, dpy, config, context, surfaces, planes, width, height })
    }

    fn buffer<T>(&self, kind: sys::VABufferType, data: *const T, size: usize) -> Result<sys::VABufferID, String> {
        let mut id = 0;
        check("vaCreateBuffer", unsafe {
            sys::vaCreateBuffer(self.dpy, self.context, kind, size as u32, 1,
                                data as *mut c_void, &mut id)
        })?;
        Ok(id)
    }

    /// Decode one JPEG into surface `index` and wait for it. The JPEG data is copied into VA
    /// buffers before this returns, so the caller can recycle its buffer right after.
    pub fn decode(&self, index: usize, f: &jpeg::Frame) -> Result<(), String> {
        if (f.width as u32, f.height as u32) != (self.width, self.height) {
            return Err(format!("frame is {}x{}", f.width, f.height));
        }
        let pic = f.picture_param();
        let iq = f.iq_matrix();
        let huff = f.huffman_table()?;
        let slice = f.slice_param();
        let mut bufs = Vec::with_capacity(5);
        let result = (|| {
            bufs.push(self.buffer(sys::VABufferType_VAPictureParameterBufferType, &pic, size_of::<sys::VAPictureParameterBufferJPEGBaseline>())?);
            bufs.push(self.buffer(sys::VABufferType_VAIQMatrixBufferType, &iq, size_of::<sys::VAIQMatrixBufferJPEGBaseline>())?);
            bufs.push(self.buffer(sys::VABufferType_VAHuffmanTableBufferType, &huff, size_of::<sys::VAHuffmanTableBufferJPEGBaseline>())?);
            bufs.push(self.buffer(sys::VABufferType_VASliceParameterBufferType, &slice, size_of::<sys::VASliceParameterBufferJPEGBaseline>())?);
            bufs.push(self.buffer(sys::VABufferType_VASliceDataBufferType, f.scan.as_ptr(), f.scan.len())?);
            let surface = self.surfaces[index];
            check("vaBeginPicture", unsafe { sys::vaBeginPicture(self.dpy, self.context, surface) })?;
            check("vaRenderPicture", unsafe {
                sys::vaRenderPicture(self.dpy, self.context, bufs.as_mut_ptr(), bufs.len() as i32)
            })?;
            check("vaEndPicture", unsafe { sys::vaEndPicture(self.dpy, self.context) })?;
            check("vaSyncSurface", unsafe { sys::vaSyncSurface(self.dpy, surface) })
        })();
        for b in bufs {
            unsafe { sys::vaDestroyBuffer(self.dpy, b) };
        }
        result
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        unsafe {
            for p in self.planes.iter().flatten() {
                libc::close(p.fd);
            }
            sys::vaDestroyContext(self.dpy, self.context);
            sys::vaDestroySurfaces(self.dpy, self.surfaces.as_mut_ptr(), self.surfaces.len() as i32);
            sys::vaDestroyConfig(self.dpy, self.config);
            sys::vaTerminate(self.dpy);
        }
    }
}
