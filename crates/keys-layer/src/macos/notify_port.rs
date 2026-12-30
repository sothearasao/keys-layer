//! Drops the reconnect subscriptions karabiner-driverkit leaks on every reseize.
//!
//! Each grab/regrab calls `IOServiceAddMatchingNotification` once per keyboard and
//! never removes it. After weeks of sleep/wake a single Bluetooth reconnect fired
//! hundreds of stale callbacks, each trying to seize the already-open board
//! ("exclusive access and device already open"). Replacing the notification port
//! while input is released discards them; the next regrab subscribes afresh.

use std::ffi::c_void;
use std::ptr::addr_of_mut;

use karabiner_driverkit::release_input_only;

type IONotificationPortRef = *mut c_void;

extern "C" {
    /// Global defined in karabiner-driverkit's `driverkit.hpp` (crate version pinned).
    static mut notification_port: IONotificationPortRef;

    fn IONotificationPortCreate(main_port: u32) -> IONotificationPortRef;
    fn IONotificationPortDestroy(notify: IONotificationPortRef);
}

/// Release seized keyboards and forget all reconnect subscriptions.
pub(super) fn release_input() {
    // Joins the driver's listener thread, the only other user of the port.
    release_input_only();
    reset();
}

fn reset() {
    // SAFETY: the listener thread is stopped, so nothing else touches the port.
    unsafe {
        let port = addr_of_mut!(notification_port);
        let fresh = IONotificationPortCreate(0);
        if fresh.is_null() {
            return;
        }
        let old = port.replace(fresh);
        if !old.is_null() {
            IONotificationPortDestroy(old);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" {
        fn IONotificationPortGetMachPort(notify: IONotificationPortRef) -> u32;
        fn mach_port_type(task: u32, name: u32, ptype: *mut u32) -> i32;
        static mach_task_self_: u32;
    }

    #[test]
    fn reset_destroys_the_old_port_and_installs_a_live_one() {
        const MACH_PORT_TYPE_RECEIVE: u32 = 1 << 17;
        unsafe {
            let is_live = |name: u32| {
                let mut kind = 0;
                mach_port_type(mach_task_self_, name, &mut kind) == 0
                    && kind & MACH_PORT_TYPE_RECEIVE != 0
            };
            let old = IONotificationPortGetMachPort(addr_of_mut!(notification_port).read());
            assert!(is_live(old));
            reset();
            let new = IONotificationPortGetMachPort(addr_of_mut!(notification_port).read());
            assert_ne!(old, new);
            assert!(!is_live(old), "old subscriptions must be gone");
            assert!(is_live(new));
        }
    }
}
