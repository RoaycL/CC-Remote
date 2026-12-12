use std::{fs, path::PathBuf, sync::Mutex, time::SystemTime};

pub mod changes {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/wallpaper_watch.rs"));
}

const WIDTH: u32 = 800;
const HEIGHT: u32 = 320;
const TARGET_BYTES: usize = 80_000;

struct Thumbnail {
    source: (PathBuf, SystemTime, u64),
    base64: String,
}

static THUMBNAIL: Mutex<Option<Thumbnail>> = Mutex::new(None);

// Never expose a local file path over the Flutter bridge.
fn source_stamp() -> Option<(PathBuf, SystemTime, u64)> {
    wallpaper_path().and_then(|path| {
        let metadata = fs::metadata(&path).ok()?;
        if !metadata.is_file() || metadata.len() == 0 {
            return None;
        }
        Some((path, metadata.modified().ok()?, metadata.len()))
    })
}

pub fn revision() -> String {
    let _ = changes::subscribe();
    use std::hash::{Hash, Hasher};
    let Some(source) = source_stamp() else { return String::new() };
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    source.hash(&mut hash);
    hash.finish().to_string()
}

pub fn local_thumbnail() -> String {
    let source = source_stamp().filter(|s| fs::File::open(&s.0).is_ok());
    let Ok(mut thumbnail) = THUMBNAIL.lock() else {
        return String::new();
    };
    if let Some(source) = source {
        if let Some(cached) = thumbnail.as_ref() {
            if cached.source == source {
                return cached.base64.clone();
            }
        }
        if let Some(jpeg) = read_wallpaper(&source.0).and_then(encode_thumbnail) {
            let base64 = crate::encode64(&jpeg);
            *thumbnail = Some(Thumbnail {
                source,
                base64: base64.clone(),
            });
            return base64;
        }
        hbb_common::log::trace!("Desktop wallpaper thumbnail unavailable");
    }
    *thumbnail = None;
    String::new()
}

fn encode_thumbnail(rgb: image::RgbImage) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    for quality in [75, 65, 55, 45, 35, 25] {
        bytes.clear();
        image::codecs::jpeg::JpegEncoder::new_with_quality(&mut bytes, quality)
            .encode(rgb.as_raw(), WIDTH, HEIGHT, image::ColorType::Rgb8)
            .ok()?;
        if bytes.len() < TARGET_BYTES {
            return Some(bytes);
        }
    }
    Some(bytes)
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
fn read_wallpaper(path: &std::path::Path) -> Option<image::RgbImage> {
    // TranscodedWallpaper has no extension. Detect its format from the bytes.
    let mut reader = image::io::Reader::open(path)
        .ok()?
        .with_guessed_format()
        .ok()?;
    let mut limits = image::io::Limits::default();
    limits.max_image_width = Some(16_384);
    limits.max_image_height = Some(16_384);
    reader.limits(limits);
    let image = reader.decode().ok()?;
    Some(
        image
            .resize_to_fill(WIDTH, HEIGHT, image::imageops::FilterType::Triangle)
            .to_rgb8(),
    )
}

#[cfg(target_os = "windows")]
fn wallpaper_path() -> Option<PathBuf> {
    use std::{ffi::OsString, os::windows::ffi::OsStringExt};
    use winapi::um::winuser::{SystemParametersInfoW, SPI_GETDESKWALLPAPER};

    let mut buffer = [0u16; 260];
    let found = unsafe {
        SystemParametersInfoW(
            SPI_GETDESKWALLPAPER,
            buffer.len() as u32,
            buffer.as_mut_ptr().cast(),
            0,
        )
    };
    if found != 0 {
        if let Some(end) = buffer.iter().position(|&unit| unit == 0) {
            let path = PathBuf::from(OsString::from_wide(&buffer[..end]));
            if path.is_file() && fs::File::open(&path).is_ok() {
                return Some(path);
            }
        }
    }
    Some(
        PathBuf::from(std::env::var_os("APPDATA")?)
            .join("Microsoft\\Windows\\Themes\\TranscodedWallpaper"),
    )
}

#[cfg(target_os = "linux")]
fn wallpaper_path() -> Option<PathBuf> {
    let output = std::process::Command::new("gsettings")
        .args(["get", "org.gnome.desktop.background", "picture-uri"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let value = String::from_utf8(output.stdout).ok()?;
    let uri = url::Url::parse(value.trim().trim_matches(['\'', '"'])).ok()?;
    if uri.scheme() != "file" || uri.host_str().is_some_and(|host| host != "localhost") {
        return None;
    }
    uri.to_file_path().ok()
}

#[cfg(target_os = "macos")]
fn wallpaper_path() -> Option<PathBuf> {
    use objc::{class, msg_send, rc::autoreleasepool, sel, sel_impl};
    use std::{
        ffi::{CStr, OsStr},
        os::unix::ffi::OsStrExt,
        sync::mpsc,
        time::{Duration, Instant},
    };

    let query = || {
        autoreleasepool(|| unsafe {
            let screens: cocoa::base::id = msg_send![class!(NSScreen), screens];
            // The first screen owns the menu bar. mainScreen follows keyboard focus.
            let screen: cocoa::base::id = msg_send![screens, firstObject];
            if screen.is_null() {
                return None;
            }
            let workspace: cocoa::base::id = msg_send![class!(NSWorkspace), sharedWorkspace];
            let url: cocoa::base::id = msg_send![workspace, desktopImageURLForScreen: screen];
            let is_file: cocoa::base::BOOL = msg_send![url, isFileURL];
            if is_file == cocoa::base::NO {
                return None;
            }
            let path: *const std::os::raw::c_char = msg_send![url, fileSystemRepresentation];
            if path.is_null() {
                return None;
            }
            Some(PathBuf::from(OsStr::from_bytes(
                CStr::from_ptr(path).to_bytes(),
            )))
        })
    };
    let is_main: cocoa::base::BOOL = unsafe { msg_send![class!(NSThread), isMainThread] };
    if is_main == cocoa::base::YES {
        query()
    } else {
        // Tray setup can return before the server's main thread enters the run loop.
        let timeout = Duration::from_secs(2);
        let started = Instant::now();
        let (send, receive) = mpsc::channel();
        dispatch::Queue::main().exec_async(move || {
            if started.elapsed() < timeout && send.send(query()).is_err() {
                hbb_common::log::trace!("Desktop wallpaper query reply timed out");
            }
        });
        match receive.recv_timeout(timeout) {
            Ok(path) => path,
            Err(error) => {
                hbb_common::log::trace!("Desktop wallpaper query unavailable: {error}");
                None
            }
        }
    }
}

#[cfg(target_os = "macos")]
fn read_wallpaper(path: &std::path::Path) -> Option<image::RgbImage> {
    use core_foundation::{
        base::{CFType, CFTypeRef, TCFType},
        boolean::CFBoolean,
        dictionary::{CFDictionary, CFDictionaryRef},
        number::CFNumber,
        string::{CFString, CFStringRef},
        url::{CFURLRef, CFURL},
    };
    use core_graphics::{
        base::kCGImageAlphaPremultipliedLast,
        color_space::CGColorSpace,
        context::{CGContext, CGInterpolationQuality},
        geometry::{CGPoint, CGRect, CGSize},
        image::CGImage,
        sys::CGImageRef,
    };
    use foreign_types::ForeignType;
    use std::ptr::null;

    #[link(name = "ImageIO", kind = "framework")]
    extern "C" {
        fn CGImageSourceCreateWithURL(url: CFURLRef, options: CFDictionaryRef) -> CFTypeRef;
        fn CGImageSourceGetCount(source: CFTypeRef) -> usize;
        fn CGImageSourceCreateThumbnailAtIndex(
            source: CFTypeRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        static kCGImageSourceCreateThumbnailFromImageAlways: CFStringRef;
        static kCGImageSourceCreateThumbnailWithTransform: CFStringRef;
        static kCGImageSourceThumbnailMaxPixelSize: CFStringRef;
    }

    let url = CFURL::from_path(path, false)?;
    let image = unsafe {
        let source = CGImageSourceCreateWithURL(url.as_concrete_TypeRef(), null());
        if source.is_null() {
            return None;
        }
        let source = CFType::wrap_under_create_rule(source);
        // Dynamic HEIC wallpapers and animated images have multiple frames.
        if CGImageSourceGetCount(source.as_CFTypeRef()) != 1 {
            return None;
        }
        let yes = CFBoolean::true_value().as_CFType();
        let options = CFDictionary::from_CFType_pairs(&[
            (
                CFString::wrap_under_get_rule(kCGImageSourceCreateThumbnailFromImageAlways),
                yes.clone(),
            ),
            (
                CFString::wrap_under_get_rule(kCGImageSourceCreateThumbnailWithTransform),
                yes,
            ),
            (
                CFString::wrap_under_get_rule(kCGImageSourceThumbnailMaxPixelSize),
                CFNumber::from(4096).as_CFType(),
            ),
        ]);
        let image = CGImageSourceCreateThumbnailAtIndex(
            source.as_CFTypeRef(),
            0,
            options.as_concrete_TypeRef(),
        );
        if image.is_null() {
            return None;
        }
        CGImage::from_ptr(image)
    };
    let scale =
        (f64::from(WIDTH) / image.width() as f64).max(f64::from(HEIGHT) / image.height() as f64);
    let width = image.width() as f64 * scale;
    let height = image.height() as f64 * scale;
    let mut context = CGContext::create_bitmap_context(
        None,
        WIDTH as usize,
        HEIGHT as usize,
        8,
        WIDTH as usize * 4,
        &CGColorSpace::create_device_rgb(),
        kCGImageAlphaPremultipliedLast,
    );
    context.set_interpolation_quality(CGInterpolationQuality::CGInterpolationQualityHigh);
    context.draw_image(
        CGRect::new(
            &CGPoint::new(
                (f64::from(WIDTH) - width) / 2.0,
                (f64::from(HEIGHT) - height) / 2.0,
            ),
            &CGSize::new(width, height),
        ),
        &image,
    );
    let rgba = context.data();
    // ImageIO can return a lazy image whose decoder fails during drawing.
    if !rgba.chunks_exact(4).any(|pixel| pixel[3] != 0) {
        return None;
    }
    let pixels = rgba
        .chunks_exact(4)
        .flat_map(|pixel| [pixel[0], pixel[1], pixel[2]])
        .collect();
    image::RgbImage::from_raw(WIDTH, HEIGHT, pixels)
}
