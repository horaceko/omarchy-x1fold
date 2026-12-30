// Bindings for libva (+ JPEG decode, DRM PRIME export) and V4L2, and the compute shader.
use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let out = PathBuf::from(env::var("OUT_DIR").unwrap());

    println!("cargo:rerun-if-changed=wrapper.h");
    println!("cargo:rustc-link-lib=va");
    println!("cargo:rustc-link-lib=va-drm");
    bindgen::Builder::default()
        .header("wrapper.h")
        .allowlist_function("va(GetDisplayDRM|Initialize|Terminate|CreateConfig|DestroyConfig|CreateSurfaces|DestroySurfaces|CreateContext|DestroyContext|CreateBuffer|DestroyBuffer|BeginPicture|RenderPicture|EndPicture|SyncSurface|ExportSurfaceHandle|ErrorStr|QueryVendorString|SetInfoCallback|SetErrorCallback)")
        .allowlist_type("VA.*|_VA.*|v4l2_.*")
        .allowlist_var("VA_.*|V4L2_.*")
        .derive_default(true)
        .layout_tests(false)
        .generate()
        .expect("bindgen")
        .write_to_file(out.join("bindings.rs"))
        .expect("write bindings");

    println!("cargo:rerun-if-changed=shaders/turn.comp");
    let spv = out.join("turn.spv");
    let status = Command::new("glslc")
        .args(["--target-env=vulkan1.2", "-O", "shaders/turn.comp", "-o"])
        .arg(&spv)
        .status()
        .expect("glslc (shaderc package) not found");
    assert!(status.success(), "glslc failed");
}
