use rustler::{NifResult, Error};

/// Inject a keyboard event into the X11 display.
/// `press` = true for KeyPress, false for KeyRelease.
///
/// Runs on DirtyIo scheduler — blocks on X11 calls.
#[rustler::nif(schedule = "DirtyIo")]
fn inject_key(display_num: i32, keycode: u32, press: bool) -> NifResult<rustler::Atom> {
    let display_str = format!(":{}\0", display_num);

    unsafe {
        let display = x11::xlib::XOpenDisplay(display_str.as_ptr() as *const i8);
        if display.is_null() {
            return Err(Error::Term(Box::new(format!(
                "Failed to open display :{}",
                display_num
            ))));
        }

        let is_press = if press { 1 } else { 0 };

        x11::xtst::XTestFakeKeyEvent(display, keycode, is_press, 0);
        x11::xlib::XFlush(display);
        x11::xlib::XCloseDisplay(display);
    }

    Ok(rustler::atoms::ok())
}

/// Inject a mouse motion and optional button event into the X11 display.
/// `button` = 0 means motion only, 1-5 for button press.
///
/// Runs on DirtyIo scheduler — blocks on X11 calls.
#[rustler::nif(schedule = "DirtyIo")]
fn inject_mouse(display_num: i32, x: i32, y: i32, button: u32) -> NifResult<rustler::Atom> {
    let display_str = format!(":{}\0", display_num);

    unsafe {
        let display = x11::xlib::XOpenDisplay(display_str.as_ptr() as *const i8);
        if display.is_null() {
            return Err(Error::Term(Box::new(format!(
                "Failed to open display :{}",
                display_num
            ))));
        }

        let screen = x11::xlib::XDefaultScreen(display);

        // Move mouse to absolute position
        x11::xtst::XTestFakeMotionEvent(display, screen, x, y, 0);

        // If button > 0, send press + release
        if button > 0 {
            x11::xtst::XTestFakeButtonEvent(display, button, 1, 0); // press
            x11::xtst::XTestFakeButtonEvent(display, button, 0, 50); // release after 50ms
        }

        x11::xlib::XFlush(display);
        x11::xlib::XCloseDisplay(display);
    }

    Ok(rustler::atoms::ok())
}
