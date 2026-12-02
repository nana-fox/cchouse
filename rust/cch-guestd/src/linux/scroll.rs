use std::{
    fs::{File, OpenOptions},
    io::{self, Write},
    os::{fd::AsRawFd, unix::fs::OpenOptionsExt},
};

// Linux UAPI, linux/uinput.h and linux/input-event-codes.h.
const UINPUT: u32 = b'U' as u32;
const EV_SYN: u16 = 0;
const EV_KEY: libc::c_int = 1;
const EV_REL: u16 = 2;
const BTN_LEFT: libc::c_int = 0x110;
const REL_X: u16 = 0;
const REL_Y: u16 = 1;
const REL_HWHEEL: u16 = 0x06;
const REL_WHEEL: u16 = 0x08;
const REL_WHEEL_HI_RES: u16 = 0x0b;
const REL_HWHEEL_HI_RES: u16 = 0x0c;
const DETENT: i32 = 120;
const MAX_DELTA: i32 = 64 * DETENT;

pub(super) struct ScrollDevice {
    file: File,
    horizontal: i32,
    vertical: i32,
}

impl ScrollDevice {
    pub(super) fn open() -> io::Result<Self> {
        let file = OpenOptions::new()
            .write(true)
            .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
            .open("/dev/uinput")?;
        let fd = file.as_raw_fd();
        let set_bit = |cmd, bit: libc::c_int| {
            // SAFETY: uinput's UI_SET_*BIT ioctls take an integer value.
            ioctl_result(unsafe { libc::ioctl(fd, libc::_IOW::<libc::c_int>(UINPUT, cmd), bit) })
        };
        // Relative axes and a button capability let udev/libinput classify it as a mouse.
        // The only events exposed by the protocol are wheel events.
        set_bit(100, EV_KEY)?;
        set_bit(100, libc::c_int::from(EV_REL))?;
        set_bit(101, BTN_LEFT)?;
        for axis in [
            REL_X,
            REL_Y,
            REL_HWHEEL,
            REL_WHEEL,
            REL_WHEEL_HI_RES,
            REL_HWHEEL_HI_RES,
        ] {
            set_bit(102, libc::c_int::from(axis))?;
        }
        // SAFETY: the setup structure is valid with zeroed optional fields.
        let mut setup: libc::uinput_setup = unsafe { std::mem::zeroed() };
        setup.id.bustype = 0x03; // BUS_USB
        setup.id.vendor = 0x1d6b; // Linux Foundation
        setup.id.product = 0xc001;
        for (byte, ch) in setup.name.iter_mut().zip(b"cchouse virtual wheel") {
            *byte = *ch as libc::c_char;
        }
        // SAFETY: UI_DEV_SETUP takes a pointer to a uinput_setup.
        ioctl_result(unsafe {
            libc::ioctl(fd, libc::_IOW::<libc::uinput_setup>(UINPUT, 3), &setup)
        })?;
        // SAFETY: UI_DEV_CREATE has no pointer argument.
        ioctl_result(unsafe { libc::ioctl(fd, libc::_IO(UINPUT, 1)) })?;
        Ok(Self {
            file,
            horizontal: 0,
            vertical: 0,
        })
    }

    pub(super) fn scroll(&mut self, dx: i32, dy: i32) -> io::Result<()> {
        if !(-MAX_DELTA..=MAX_DELTA).contains(&dx) || !(-MAX_DELTA..=MAX_DELTA).contains(&dy) {
            return Err(crate::protocol::invalid("scroll delta out of range"));
        }
        if dx == 0 && dy == 0 {
            return Ok(());
        }
        let mut events = Vec::with_capacity(5);
        let x = axis_events(
            &mut events,
            dx,
            self.horizontal,
            REL_HWHEEL_HI_RES,
            REL_HWHEEL,
        );
        let y = axis_events(&mut events, dy, self.vertical, REL_WHEEL_HI_RES, REL_WHEEL);
        events.push(event(EV_SYN, 0, 0)); // SYN_REPORT
        // SAFETY: input_event values were fully zero-initialized, including padding.
        let bytes = unsafe {
            std::slice::from_raw_parts(
                events.as_ptr().cast::<u8>(),
                std::mem::size_of_val(events.as_slice()),
            )
        };
        self.file.write_all(bytes)?;
        self.horizontal = x;
        self.vertical = y;
        Ok(())
    }
}

impl Drop for ScrollDevice {
    fn drop(&mut self) {
        // SAFETY: UI_DEV_DESTROY takes no pointer; the descriptor is still open.
        unsafe { libc::ioctl(self.file.as_raw_fd(), libc::_IO(UINPUT, 2)) };
    }
}

fn ioctl_result(rc: libc::c_int) -> io::Result<()> {
    if rc < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn axis_events(
    events: &mut Vec<libc::input_event>,
    delta: i32,
    remainder: i32,
    high: u16,
    legacy: u16,
) -> i32 {
    if delta == 0 {
        return remainder;
    }
    let sum = remainder + delta;
    events.push(event(EV_REL, high, delta));
    let steps = sum / DETENT;
    if steps != 0 {
        events.push(event(EV_REL, legacy, steps));
    }
    sum % DETENT
}

fn event(kind: u16, code: u16, value: i32) -> libc::input_event {
    // SAFETY: input_event is a C structure of integers.
    let mut event: libc::input_event = unsafe { std::mem::zeroed() };
    event.type_ = kind;
    event.code = code;
    event.value = value;
    event
}
