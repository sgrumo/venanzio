use rustler::{NifResult, Error};
use std::slice;

rustler::atoms! {
    ok,
}

/// Capture a frame from Xvfb at the given display number.
/// Returns an RGBA binary (width * height * 4 bytes).
///
/// Runs on DirtyIo scheduler — blocks on XGetImage.
#[rustler::nif(schedule = "DirtyIo")]
fn capture_frame(display_num: i32, width: u32, height: u32) -> NifResult<(rustler::Atom, Vec<u8>)> {
    let display_str = format!(":{}\0", display_num);

    unsafe {
        let display = x11::xlib::XOpenDisplay(display_str.as_ptr() as *const std::os::raw::c_char);
        if display.is_null() {
            return Err(Error::Term(Box::new(format!(
                "Failed to open display :{}",
                display_num
            ))));
        }

        let screen = x11::xlib::XDefaultScreen(display);
        let root = x11::xlib::XRootWindow(display, screen);

        let image = x11::xlib::XGetImage(
            display,
            root,
            0,
            0,
            width,
            height,
            x11::xlib::XAllPlanes(),
            x11::xlib::ZPixmap,
        );

        if image.is_null() {
            x11::xlib::XCloseDisplay(display);
            return Err(Error::Term(Box::new("XGetImage failed".to_string())));
        }

        let img = &*image;
        let data_len = (width * height * 4) as usize;
        let src = slice::from_raw_parts(img.data as *const u8, data_len);

        // Xvfb stores pixels as BGRA (little-endian 32-bit).
        // Convert to RGBA by swapping R and B channels.
        let mut rgba = Vec::with_capacity(data_len);
        for chunk in src.chunks_exact(4) {
            rgba.push(chunk[2]); // R (was B)
            rgba.push(chunk[1]); // G
            rgba.push(chunk[0]); // B (was R)
            rgba.push(chunk[3]); // A
        }

        x11::xlib::XDestroyImage(image);
        x11::xlib::XCloseDisplay(display);

        Ok((ok(), rgba))
    }
}
