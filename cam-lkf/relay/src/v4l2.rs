//! V4L2: the real camera (MJPEG capture through mmap'd buffers) and the v4l2loopback device
//! apps read (we write finished frames to it and watch v4l2loopback's reader-count event).

use crate::sys;
use std::ffi::CString;
use std::io;
use std::mem::{size_of, zeroed};
use std::os::raw::c_ulong;

const fn ioc(dir: c_ulong, nr: c_ulong, size: usize) -> c_ulong {
    (dir << 30) | ((size as c_ulong) << 16) | ((b'V' as c_ulong) << 8) | nr
}
const W: c_ulong = 1;
const R: c_ulong = 2;
const RW: c_ulong = 3;
const VIDIOC_S_FMT: c_ulong = ioc(RW, 5, size_of::<sys::v4l2_format>());
const VIDIOC_REQBUFS: c_ulong = ioc(RW, 8, size_of::<sys::v4l2_requestbuffers>());
const VIDIOC_QUERYBUF: c_ulong = ioc(RW, 9, size_of::<sys::v4l2_buffer>());
const VIDIOC_QBUF: c_ulong = ioc(RW, 15, size_of::<sys::v4l2_buffer>());
const VIDIOC_DQBUF: c_ulong = ioc(RW, 17, size_of::<sys::v4l2_buffer>());
const VIDIOC_STREAMON: c_ulong = ioc(W, 18, size_of::<i32>());
const VIDIOC_STREAMOFF: c_ulong = ioc(W, 19, size_of::<i32>());
const VIDIOC_S_PARM: c_ulong = ioc(RW, 22, size_of::<sys::v4l2_streamparm>());
const VIDIOC_DQEVENT: c_ulong = ioc(R, 89, size_of::<sys::v4l2_event>());
const VIDIOC_SUBSCRIBE_EVENT: c_ulong = ioc(W, 90, size_of::<sys::v4l2_event_subscription>());
const VIDIOC_UNSUBSCRIBE_EVENT: c_ulong = ioc(W, 91, size_of::<sys::v4l2_event_subscription>());

const fn fourcc(s: &[u8; 4]) -> u32 {
    u32::from_le_bytes(*s)
}
const PIX_MJPEG: u32 = fourcc(b"MJPG");
const PIX_YUV420: u32 = fourcc(b"YU12");
/// v4l2loopback's "number of readers changed" event (V4L2_EVENT_PRI_CLIENT_USAGE)
const EVENT_CLIENT_USAGE: u32 = sys::V4L2_EVENT_PRIVATE_START + 0x08E0_0000 + 1;

fn xioctl<T>(fd: i32, req: c_ulong, arg: &mut T) -> io::Result<()> {
    loop {
        let r = unsafe { libc::ioctl(fd, req, arg as *mut T) };
        if r >= 0 {
            return Ok(());
        }
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::Interrupted {
            return Err(e);
        }
    }
}

fn open(path: &str, flags: i32) -> io::Result<i32> {
    let c = CString::new(path).unwrap();
    let fd = unsafe { libc::open(c.as_ptr(), flags | libc::O_CLOEXEC) };
    if fd < 0 { Err(io::Error::last_os_error()) } else { Ok(fd) }
}

fn set_fps(fd: i32, buf_type: u32, fps: u32) -> io::Result<()> {
    let mut parm: sys::v4l2_streamparm = unsafe { zeroed() };
    parm.type_ = buf_type;
    if buf_type == sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_OUTPUT {
        parm.parm.output.timeperframe = sys::v4l2_fract { numerator: 1, denominator: fps };
    } else {
        parm.parm.capture.timeperframe = sys::v4l2_fract { numerator: 1, denominator: fps };
    }
    xioctl(fd, VIDIOC_S_PARM, &mut parm)
}

pub struct Camera {
    fd: i32,
    bufs: Vec<(*mut libc::c_void, usize)>,
}

pub struct CameraFrame {
    pub index: u32,
    pub data: &'static [u8],
}

impl Camera {
    pub fn open(path: &str, width: u32, height: u32, fps: u32) -> io::Result<Camera> {
        let fd = open(path, libc::O_RDWR | libc::O_NONBLOCK)?;
        let mut cam = Camera { fd, bufs: Vec::new() };
        let mut fmt: sys::v4l2_format = unsafe { zeroed() };
        fmt.type_ = sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_CAPTURE;
        fmt.fmt.pix.width = width;
        fmt.fmt.pix.height = height;
        fmt.fmt.pix.pixelformat = PIX_MJPEG;
        fmt.fmt.pix.field = sys::v4l2_field_V4L2_FIELD_NONE;
        xioctl(fd, VIDIOC_S_FMT, &mut fmt)?;
        let (w, h, pf) = unsafe { (fmt.fmt.pix.width, fmt.fmt.pix.height, fmt.fmt.pix.pixelformat) };
        if (w, h, pf) != (width, height, PIX_MJPEG) {
            return Err(io::Error::other(format!("camera gave {w}x{h} {pf:#x}")));
        }
        set_fps(fd, sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_CAPTURE, fps)?;
        let mut req: sys::v4l2_requestbuffers = unsafe { zeroed() };
        req.count = 4;
        req.type_ = sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_CAPTURE;
        req.memory = sys::v4l2_memory_V4L2_MEMORY_MMAP;
        xioctl(fd, VIDIOC_REQBUFS, &mut req)?;
        for i in 0..req.count {
            let mut b = cam.buffer(i);
            xioctl(fd, VIDIOC_QUERYBUF, &mut b)?;
            let len = b.length as usize;
            let ptr = unsafe {
                libc::mmap(std::ptr::null_mut(), len, libc::PROT_READ, libc::MAP_SHARED, fd,
                           b.m.offset as libc::off_t)
            };
            if ptr == libc::MAP_FAILED {
                return Err(io::Error::last_os_error());
            }
            cam.bufs.push((ptr, len));
            xioctl(fd, VIDIOC_QBUF, &mut b)?;
        }
        let mut t = sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_CAPTURE as i32;
        xioctl(fd, VIDIOC_STREAMON, &mut t)?;
        Ok(cam)
    }

    fn buffer(&self, index: u32) -> sys::v4l2_buffer {
        let mut b: sys::v4l2_buffer = unsafe { zeroed() };
        b.index = index;
        b.type_ = sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = sys::v4l2_memory_V4L2_MEMORY_MMAP;
        b
    }

    pub fn fd(&self) -> i32 {
        self.fd
    }

    /// The next filled buffer, if any. Hand it back with `requeue` once the data is copied.
    /// The 'static lifetime is a white lie: the slice is valid until `requeue`/drop.
    pub fn dequeue(&mut self) -> io::Result<Option<CameraFrame>> {
        let mut b = self.buffer(0);
        match xioctl(self.fd, VIDIOC_DQBUF, &mut b) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(None),
            Err(e) => return Err(e),
        }
        let (ptr, len) = self.bufs[b.index as usize];
        let used = (b.bytesused as usize).min(len);
        let data = unsafe { std::slice::from_raw_parts(ptr as *const u8, used) };
        Ok(Some(CameraFrame { index: b.index, data }))
    }

    pub fn requeue(&mut self, index: u32) -> io::Result<()> {
        let mut b = self.buffer(index);
        xioctl(self.fd, VIDIOC_QBUF, &mut b)
    }
}

impl Drop for Camera {
    fn drop(&mut self) {
        let mut t = sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_CAPTURE as i32;
        let _ = xioctl(self.fd, VIDIOC_STREAMOFF, &mut t);
        for &(ptr, len) in &self.bufs {
            unsafe { libc::munmap(ptr, len) };
        }
        unsafe { libc::close(self.fd) };
    }
}

pub struct Loopback {
    fd: i32,
    size: usize,
}

impl Loopback {
    /// Claims the output side with an I420 format; apps then see a capture device.
    pub fn open(path: &str, width: u32, height: u32, fps: u32) -> io::Result<Loopback> {
        // non-blocking: VIDIOC_DQEVENT would otherwise wait for the next event
        let fd = open(path, libc::O_RDWR | libc::O_NONBLOCK)?;
        let size = (width * height * 3 / 2) as usize;
        let mut fmt: sys::v4l2_format = unsafe { zeroed() };
        fmt.type_ = sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_OUTPUT;
        fmt.fmt.pix.width = width;
        fmt.fmt.pix.height = height;
        fmt.fmt.pix.pixelformat = PIX_YUV420;
        fmt.fmt.pix.field = sys::v4l2_field_V4L2_FIELD_NONE;
        fmt.fmt.pix.bytesperline = width;
        fmt.fmt.pix.sizeimage = size as u32;
        fmt.fmt.pix.colorspace = sys::v4l2_colorspace_V4L2_COLORSPACE_SRGB;
        xioctl(fd, VIDIOC_S_FMT, &mut fmt)?;
        set_fps(fd, sys::v4l2_buf_type_V4L2_BUF_TYPE_VIDEO_OUTPUT, fps)?;
        let lb = Loopback { fd, size };
        lb.subscribe()?;
        Ok(lb)
    }

    pub fn fd(&self) -> i32 {
        self.fd
    }

    pub fn write(&self, frame: &[u8]) -> io::Result<()> {
        debug_assert_eq!(frame.len(), self.size);
        let n = unsafe { libc::write(self.fd, frame.as_ptr() as *const _, frame.len()) };
        if n < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
    }

    fn subscription() -> sys::v4l2_event_subscription {
        let mut s: sys::v4l2_event_subscription = unsafe { zeroed() };
        s.type_ = EVENT_CLIENT_USAGE;
        s
    }

    /// Subscribing queues the current state as an event.
    pub fn subscribe(&self) -> io::Result<()> {
        xioctl(self.fd, VIDIOC_SUBSCRIBE_EVENT, &mut Self::subscription())
    }

    /// Belt and braces: re-subscribe to get the current state again.
    pub fn resubscribe(&self) -> io::Result<()> {
        xioctl(self.fd, VIDIOC_UNSUBSCRIBE_EVENT, &mut Self::subscription())?;
        self.subscribe()
    }

    /// Latest reader state from pending events (None if no event was pending).
    pub fn readers(&self) -> Option<bool> {
        let mut last = None;
        loop {
            let mut ev: sys::v4l2_event = unsafe { zeroed() };
            if xioctl(self.fd, VIDIOC_DQEVENT, &mut ev).is_err() {
                return last;
            }
            if ev.type_ == EVENT_CLIENT_USAGE {
                let count = unsafe { u32::from_ne_bytes(ev.u.data[..4].try_into().unwrap()) };
                last = Some(count != 0);
            }
        }
    }
}

impl Drop for Loopback {
    fn drop(&mut self) {
        unsafe { libc::close(self.fd) };
    }
}
