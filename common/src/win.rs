//! Window and class values of pointer size (GWLP_WNDPROC, GWLP_USERDATA, GCLP_HICON, styles). user32 has
//! `GetWindowLongPtrW` and its relatives only on 64-bit Windows; a 32-bit build calls the plain `...LongW` ones, whose
//! values are 32 bits wide. These take and return pointer-sized integers in both builds, so callers need no `cfg`.
use windows_sys::Win32::{Foundation::HWND, UI::WindowsAndMessaging as wm};

/// `GetWindowLongPtrW`.
///
/// # Safety
/// The same as the Windows call: `h` is a window handle or null.
#[cfg(target_pointer_width = "64")]
pub unsafe fn window_long(h: HWND, index: i32) -> isize {
    unsafe { wm::GetWindowLongPtrW(h, index) }
}

/// `GetWindowLongPtrW`.
///
/// # Safety
/// The same as the Windows call: `h` is a window handle or null.
#[cfg(target_pointer_width = "32")]
pub unsafe fn window_long(h: HWND, index: i32) -> isize {
    unsafe { wm::GetWindowLongW(h, index) as isize }
}

/// `SetWindowLongPtrW`: returns the old value.
///
/// # Safety
/// The same as the Windows call: a GWLP_WNDPROC value must be a window procedure.
#[cfg(target_pointer_width = "64")]
pub unsafe fn set_window_long(h: HWND, index: i32, value: isize) -> isize {
    unsafe { wm::SetWindowLongPtrW(h, index, value) }
}

/// `SetWindowLongPtrW`: returns the old value.
///
/// # Safety
/// The same as the Windows call: a GWLP_WNDPROC value must be a window procedure.
#[cfg(target_pointer_width = "32")]
pub unsafe fn set_window_long(h: HWND, index: i32, value: isize) -> isize {
    unsafe { wm::SetWindowLongW(h, index, value as i32) as isize }
}

/// `GetClassLongPtrW`.
///
/// # Safety
/// The same as the Windows call: `h` is a window handle or null.
#[cfg(target_pointer_width = "64")]
pub unsafe fn class_long(h: HWND, index: i32) -> usize {
    unsafe { wm::GetClassLongPtrW(h, index) }
}

/// `GetClassLongPtrW`.
///
/// # Safety
/// The same as the Windows call: `h` is a window handle or null.
#[cfg(target_pointer_width = "32")]
pub unsafe fn class_long(h: HWND, index: i32) -> usize {
    unsafe { wm::GetClassLongW(h, index) as usize }
}

/// `SetClassLongPtrW`: returns the old value.
///
/// # Safety
/// The same as the Windows call: the value must fit the index (a brush for GCLP_HBRBACKGROUND).
#[cfg(target_pointer_width = "64")]
pub unsafe fn set_class_long(h: HWND, index: i32, value: isize) -> usize {
    unsafe { wm::SetClassLongPtrW(h, index, value) }
}

/// `SetClassLongPtrW`: returns the old value.
///
/// # Safety
/// The same as the Windows call: the value must fit the index (a brush for GCLP_HBRBACKGROUND).
#[cfg(target_pointer_width = "32")]
pub unsafe fn set_class_long(h: HWND, index: i32, value: isize) -> usize {
    unsafe { wm::SetClassLongW(h, index, value as i32) as usize }
}
