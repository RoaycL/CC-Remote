use block::{Block, ConcreteBlock};
use hbb_common::{libc::c_void, log};
use std::{
    ptr,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

use super::config::Config;
use super::display::Display;
use super::ffi::*;
use super::frame::Frame;

pub struct Capturer {
    stream: CGDisplayStreamRef,
    queue: DispatchQueue,

    width: usize,
    height: usize,
    format: PixelFormat,
    display: Display,
    stopped: Arc<AtomicBool>,
}

impl Capturer {
    pub fn new<F: Fn(Frame) + 'static>(
        display: Display,
        width: usize,
        height: usize,
        format: PixelFormat,
        config: Config,
        handler: F,
    ) -> Result<Capturer, CGError> {
        let stopped = Arc::new(AtomicBool::new(false));
        let cloned_stopped = stopped.clone();
        let handler: FrameAvailableHandler =
            ConcreteBlock::new(move |status, _, surface: IOSurfaceRef, _| {
            use self::CGDisplayStreamFrameStatus::*;
            if status == Stopped {
                cloned_stopped.store(true, Ordering::Release);
                return;
            }
            if status == FrameComplete && !surface.is_null() {
                handler(unsafe { Frame::new(surface) });
            }
        })
        .copy();

        let queue = unsafe {
            dispatch_queue_create(
                b"quadrupleslap.scrap\0".as_ptr() as *const i8,
                ptr::null_mut(),
            )
        };
        if queue.is_null() {
            return Err(CGError::Failure);
        }

        let stream = unsafe {
            let config = config.build();
            let stream = CGDisplayStreamCreateWithDispatchQueue(
                display.id(),
                width,
                height,
                format,
                config,
                queue,
                &*handler as *const Block<_, _> as *const c_void,
            );
            CFRelease(config);
            stream
        };
        if stream.is_null() {
            unsafe {
                dispatch_release(queue);
            }
            return Err(CGError::Failure);
        }

        match unsafe { CGDisplayStreamStart(stream) } {
            CGError::Success => Ok(Capturer {
                stream,
                queue,
                width,
                height,
                format,
                display,
                stopped,
            }),
            x => {
                unsafe {
                    CFRelease(stream);
                    dispatch_release(queue);
                }
                Err(x)
            }
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }
    pub fn height(&self) -> usize {
        self.height
    }
    pub fn format(&self) -> PixelFormat {
        self.format
    }
    pub fn display(&self) -> Display {
        self.display
    }
    pub fn is_stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        unsafe {
            let stop_err = CGDisplayStreamStop(self.stream);
            if !super::helper::wait_until_stopped(
                super::helper::DROP_STOP_TIMEOUT,
                super::helper::DROP_STOP_POLL_INTERVAL,
                || self.is_stopped(),
            ) {
                log::warn!(
                    "Timed out waiting for CGDisplayStream Stopped callback on display {} (CGDisplayStreamStop: {:?}, CGError {}); releasing anyway",
                    self.display.id(),
                    stop_err,
                    stop_err as i32
                );
            }
            CFRelease(self.stream);
            dispatch_release(self.queue);
        }
    }
}
