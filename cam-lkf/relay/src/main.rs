//! Turn the X1 Fold's webcam picture with the device.
//!
//! The camera is mounted upright for one landscape pose (right-up). This daemon feeds a
//! v4l2loopback device ("Integrated Camera", the one apps see; udev hides the real camera from
//! them) with the camera's frames turned to the orientation lkf-rotate writes to
//! $XDG_RUNTIME_DIR/lkf-orientation (the same file Hyprland follows).
//!
//! Per frame: the camera's MJPEG (always 1280x960) is decoded by VA-API into a surface that
//! Vulkan reads in place (dmabuf); one compute shader turns it, crops (landscape: the middle
//! 16:9) or fits it (portrait: black bars) into 1280x720, converts 4:2:2 to 4:2:0 and full to
//! limited range, writing a host-visible buffer that is copied once into the loopback device.
//! VA-API's own scaler (VPP) hangs the Lakefield GPU; decode and Vulkan compute are fine.
//!
//! The camera only runs while an app streams from the loopback device (v4l2loopback's reader
//! event), plus 2 s; turning the device only changes shader parameters.
//!
//! Env: LKF_CAMERA_PORTRAIT=fit (default, bars) | fill (crop), LKF_CAMERA_DEBUG=1.
//! Test without a camera: lkf-camera-relay --test <in.jpg> <out.yuv> <turns 0-3> [fill]

mod gpu;
mod jpeg;
mod v4l2;
mod vaapi;

mod sys {
    #![allow(non_upper_case_globals, non_camel_case_types, non_snake_case, unused, unsafe_op_in_unsafe_fn, clippy::all)]
    include!(concat!(env!("OUT_DIR"), "/bindings.rs"));
}

use std::fs;
use std::path::Path;
use std::time::{Duration, Instant};

const CAM_W: u32 = 1280;
const CAM_H: u32 = 960;
const OUT_W: u32 = 1280;
const OUT_H: u32 = 720;
const FPS: u32 = 30;
const SURFACES: usize = 2;
const LOOPBACK_NAME: &str = "Integrated Camera";
/// SunplusIT RGB camera, USB interface 0 (interface 2 is the IR camera)
const CAMERA_USB: (&str, &str, &str) = ("174f", "118e", "00");
/// Consecutive loopback write failures after which the relay gives up (systemd restarts it).
const MAX_WRITE_ERRORS: u32 = 30;
const STOP_GRACE: Duration = Duration::from_secs(2);

/// Quarter turns (counter-clockwise) that make the picture upright, per lkf-rotate
/// orientation; checked from captured frames in all four poses.
fn turns(orientation: &str) -> i32 {
    match orientation {
        "left-up" => 2,
        "bottom-up" => 3,
        "right-up" => 0,
        _ => 1, // normal
    }
}

fn params(turns: i32, fill: bool) -> gpu::Params {
    let (crop_pos, crop_size, cont_pos, cont_size) = if turns % 2 == 0 {
        // landscape: the middle 16:9 of the 4:3 picture (what the camera's 720p mode shows)
        ([0.0, 120.0], [1280.0, 720.0], [0.0, 0.0], [1280.0, 720.0])
    } else if fill {
        // portrait, filled: the middle 16:9 band of the turned 3:4 picture
        ([370.0, 0.0], [540.0, 960.0], [0.0, 0.0], [1280.0, 720.0])
    } else {
        // portrait, fitted: the turned 960x1280 picture shrunk to 540x720 between black bars
        ([0.0, 0.0], [1280.0, 960.0], [370.0, 0.0], [540.0, 720.0])
    };
    gpu::Params {
        out_size: [OUT_W as i32, OUT_H as i32],
        turns,
        pad0: 0,
        crop_pos,
        crop_size,
        cont_pos,
        cont_size,
        chroma_scale: [0.5, 1.0], // 4:2:2 (the camera's JPEGs: Y 2x1, Cb/Cr 1x1)
    }
}

fn read(path: impl AsRef<Path>) -> Option<String> {
    fs::read_to_string(path).ok().map(|s| s.trim().to_string())
}

fn find_node(matches: impl Fn(&Path) -> bool) -> Option<String> {
    let mut names: Vec<_> = fs::read_dir("/sys/class/video4linux").ok()?
        .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().into_owned()))
        .collect();
    names.sort();
    names.into_iter()
        .find(|n| matches(&Path::new("/sys/class/video4linux").join(n)))
        .map(|n| format!("/dev/{n}"))
}

fn is_camera(sysdir: &Path) -> bool {
    // .../1-2.1/1-2.1:1.0/video4linux/videoN: the interface dir, then the USB device dir
    let Ok(intf) = fs::canonicalize(sysdir.join("device")) else { return false };
    let Some(usb) = intf.parent() else { return false };
    read(sysdir.join("index")).as_deref() == Some("0")
        && read(usb.join("idVendor")).as_deref() == Some(CAMERA_USB.0)
        && read(usb.join("idProduct")).as_deref() == Some(CAMERA_USB.1)
        && read(intf.join("bInterfaceNumber")).as_deref() == Some(CAMERA_USB.2)
}

fn is_loopback(sysdir: &Path) -> bool {
    read(sysdir.join("name")).as_deref() == Some(LOOPBACK_NAME)
        && fs::canonicalize(sysdir).is_ok_and(|p| p.to_string_lossy().contains("/virtual/"))
}

fn render_node() -> String {
    // the i915 render node (the only GPU here)
    (128..136).map(|n| format!("/dev/dri/renderD{n}"))
        .find(|p| read(format!("/sys/class/drm/{}/device/driver/module/../module/drivers",
                               p.trim_start_matches("/dev/dri/"))).is_some() || Path::new(p).exists())
        .unwrap_or_else(|| "/dev/dri/renderD128".into())
}

/// Count consecutive loopback write failures; a persistent one means the device is gone.
fn note_write(result: std::io::Result<()>, failures: &mut u32) {
    match result {
        Ok(()) => *failures = 0,
        Err(e) => {
            *failures += 1;
            if *failures <= 3 {
                eprintln!("loopback write: {e}");
            }
            if *failures >= MAX_WRITE_ERRORS {
                eprintln!("loopback write failed {failures} times in a row ({e}), exiting");
                std::process::exit(3);
            }
        }
    }
}

fn black_frame() -> Vec<u8> {
    let luma = (OUT_W * OUT_H) as usize;
    let mut f = vec![16u8; luma * 3 / 2];
    f[luma..].fill(128);
    f
}

struct Pipeline {
    decoder: vaapi::Decoder,
    gpu: gpu::Gpu,
    next: usize,
}

impl Pipeline {
    fn new() -> Result<Pipeline, String> {
        let decoder = vaapi::Decoder::new(&render_node(), CAM_W, CAM_H, SURFACES)?;
        let gpu = gpu::Gpu::new(&decoder.planes, OUT_W, OUT_H)?;
        Ok(Pipeline { decoder, gpu, next: 0 })
    }

    /// JPEG in, finished frame out. `done_with_input` runs as soon as the JPEG is copied.
    fn frame(&mut self, jpeg_data: &[u8], params: &gpu::Params,
             done_with_input: impl FnOnce()) -> Result<&[u8], String> {
        let index = self.next;
        self.next = (self.next + 1) % SURFACES;
        let parsed = jpeg::parse(jpeg_data);
        let decoded = parsed.and_then(|f| self.decoder.decode(index, &f));
        done_with_input();
        decoded?;
        self.gpu.process(index, params)
    }
}

fn test_mode(args: &[String]) -> Result<(), String> {
    let [input, output, turns_arg, rest @ ..] = args else {
        return Err("usage: --test <in.jpg> <out.yuv> <turns 0-3> [fill]".into());
    };
    let data = fs::read(input).map_err(|e| format!("{input}: {e}"))?;
    let p = params(turns_arg.parse().map_err(|_| "turns: 0-3")?, rest.first().is_some_and(|a| a == "fill"));
    let mut pipe = Pipeline::new()?;
    let frame = pipe.frame(&data, &p, || {})?.to_vec();
    fs::write(output, &frame).map_err(|e| format!("{output}: {e}"))?;
    let n = 300;
    let t = Instant::now();
    for _ in 0..n {
        pipe.frame(&data, &p, || {})?;
    }
    let ms = t.elapsed().as_secs_f64() * 1000.0 / n as f64;
    eprintln!("wrote {output} ({}x{} I420); {ms:.2} ms per frame (parse + decode + turn, CPU waits included)",
              OUT_W, OUT_H);
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "--test") {
        if let Err(e) = test_mode(&args[1..]) {
            eprintln!("{e}");
            std::process::exit(1);
        }
        return;
    }
    if let Err(e) = run() {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

fn run() -> Result<(), String> {
    let fill = std::env::var("LKF_CAMERA_PORTRAIT").is_ok_and(|v| v == "fill");
    let debug = std::env::var("LKF_CAMERA_DEBUG").is_ok_and(|v| !v.is_empty() && v != "0");
    let runtime = std::env::var("XDG_RUNTIME_DIR")
        .unwrap_or_else(|_| format!("/run/user/{}", unsafe { libc::getuid() }));
    let orientation_file = Path::new(&runtime).join("lkf-orientation");

    // At boot the module or the camera may still be on their way.
    let (mut loopback_path, mut camera_path) = (None, None);
    for _ in 0..30 {
        loopback_path = find_node(is_loopback);
        camera_path = find_node(is_camera);
        if loopback_path.is_some() && camera_path.is_some() {
            break;
        }
        std::thread::sleep(Duration::from_secs(1));
    }
    let loopback_path = loopback_path.ok_or("no loopback device")?;
    let camera_path = camera_path.ok_or("no camera")?;
    let mut pipe = Pipeline::new()?;
    let lb = v4l2::Loopback::open(&loopback_path, OUT_W, OUT_H, FPS)
        .map_err(|e| format!("{loopback_path}: {e}"))?;
    let black = black_frame();
    lb.write(&black).map_err(|e| format!("loopback write: {e}"))?; // apps now see a camera
    eprintln!("relaying {camera_path} -> {loopback_path}, portrait {}", if fill { "fill" } else { "fit" });

    let mut readers = false;
    let mut idle_since = Instant::now();
    let mut camera: Option<v4l2::Camera> = None;
    let mut retry_at = Instant::now();
    let mut filling = false;
    let mut last_fill = Instant::now();
    let mut last_check = Instant::now();
    let mut orientation = String::new();
    let mut last_orientation = Instant::now() - Duration::from_secs(1);
    let mut p = params(1, fill);
    let mut write_failures = 0u32;
    let (mut frames, mut errors, mut busy) = (0u64, 0u64, Duration::ZERO);

    loop {
        let mut fds = vec![libc::pollfd { fd: lb.fd(), events: libc::POLLPRI, revents: 0 }];
        if let Some(c) = &camera {
            fds.push(libc::pollfd { fd: c.fd(), events: libc::POLLIN, revents: 0 });
        }
        let timeout = if filling { 1000 / FPS as i32 } else { 500 };
        unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };

        if fds[0].revents & libc::POLLPRI != 0 {
            if let Some(r) = lb.readers() {
                if debug {
                    eprintln!("reader event: {r}");
                }
                if r != readers {
                    readers = r;
                    eprintln!("app {} streaming", if r { "started" } else { "stopped" });
                    idle_since = Instant::now();
                    // A new reader first gets the last frame written, possibly long ago; give
                    // it fresh (black) frames at the nominal rate until the camera is up.
                    filling = r;
                }
            }
        }

        if fds.len() > 1 && fds[1].revents != 0 {
            let cam = camera.as_mut().unwrap();
            let mut failed = None;
            loop {
                match cam.dequeue() {
                    Ok(Some(f)) => {
                        let t = Instant::now();
                        let index = f.index;
                        let mut requeue = Ok(());
                        let result = pipe.frame(f.data, &p, || requeue = cam.requeue(index));
                        match result {
                            Ok(out) => {
                                note_write(lb.write(out), &mut write_failures);
                                frames += 1;
                                filling = false;
                            }
                            Err(e) => {
                                errors += 1;
                                if errors <= 5 || errors % 100 == 0 {
                                    eprintln!("frame dropped ({errors} so far): {e}");
                                }
                            }
                        }
                        busy += t.elapsed();
                        if let Err(e) = requeue {
                            failed = Some(e);
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(e) => {
                        failed = Some(e);
                        break;
                    }
                }
            }
            if let Some(e) = failed {
                // e.g. the camera went away around suspend; reopen while an app still streams
                eprintln!("camera: {e}; reopening");
                camera = None;
                retry_at = Instant::now() + Duration::from_secs(1);
            }
        }

        let now = Instant::now();
        if readers && camera.is_none() && now >= retry_at {
            match v4l2::Camera::open(&camera_path, CAM_W, CAM_H, FPS) {
                Ok(c) => {
                    camera = Some(c);
                    last_orientation = now - Duration::from_secs(1);
                    eprintln!("camera on");
                }
                Err(e) => {
                    eprintln!("{camera_path}: {e}");
                    retry_at = now + Duration::from_secs(1);
                }
            }
        } else if !readers && camera.is_some() && now - idle_since > STOP_GRACE {
            // Apps often stop and restart streaming right away (format probing); the grace
            // keeps the camera running across that.
            camera = None;
            note_write(lb.write(&black), &mut write_failures); // don't leave the last picture for the next app
            eprintln!("camera off");
        }

        if camera.is_some() && now - last_orientation > Duration::from_millis(250) {
            last_orientation = now;
            let o = read(&orientation_file).unwrap_or_else(|| "normal".into());
            if o != orientation {
                p = params(turns(&o), fill);
                eprintln!("orientation {o} ({}° turn)", p.turns * 90);
                orientation = o;
            }
        }

        if filling && now - last_fill >= Duration::from_millis(1000 / FPS as u64) {
            last_fill = now;
            note_write(lb.write(&black), &mut write_failures);
        }

        if now - last_check > Duration::from_secs(5) {
            if debug && camera.is_some() {
                let per = if frames > 0 { busy.as_secs_f64() * 1000.0 / frames as f64 } else { 0.0 };
                eprintln!("{frames} frames, {errors} dropped in {:.1} s, {per:.2} ms each",
                          (now - last_check).as_secs_f64());
            }
            (frames, busy) = (0, Duration::ZERO);
            last_check = now;
            if let Err(e) = lb.resubscribe() {
                eprintln!("re-subscribe: {e}");
            }
        }
    }
}
