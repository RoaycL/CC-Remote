use clipboard::MACOS_PASTEBOARD_LOCK;
use clipboard_master::{CallbackResult, ClipboardHandler};
use hbb_common::log;
use objc::{
    msg_send,
    rc::autoreleasepool,
    runtime::{Class, Object},
    sel, sel_impl,
};
use objc_id::Id;
use std::{
    io,
    sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender, TryRecvError},
    thread::{self, JoinHandle},
};

pub(super) struct Shutdown(Sender<()>);

impl Shutdown {
    pub(super) fn signal(self) {
        drop(self.0);
    }
}

pub(super) fn start(
    handler: impl ClipboardHandler + Send + 'static,
    tx_start_res: Sender<(Option<Shutdown>, String)>,
) -> JoinHandle<()> {
    let (shutdown, stop) = channel();
    thread::spawn(move || {
        if tx_start_res
            .send((Some(Shutdown(shutdown)), String::new()))
            .is_err()
        {
            return;
        }
        log::debug!("Clipboard listener started");
        match poll(handler, stop) {
            Ok(()) => log::debug!("Clipboard listener stopped"),
            Err(err) => log::error!("Failed to run clipboard listener: {}", err),
        }
    })
}

fn poll(mut handler: impl ClipboardHandler, stop: Receiver<()>) -> io::Result<()> {
    let pasteboard: Id<Object> = {
        let _lock = MACOS_PASTEBOARD_LOCK.lock().unwrap();
        autoreleasepool(|| {
            let class = Class::get("NSPasteboard")?;
            let board: *mut Object = unsafe { msg_send![class, generalPasteboard] };
            (!board.is_null()).then(|| unsafe { Id::from_ptr(board) })
        })
        .ok_or_else(|| io::Error::other("Unable to create mac pasteboard"))?
    };
    let mut previous = change_count(&pasteboard);

    loop {
        let count = change_count(&pasteboard);
        if count == previous {
            match stop.recv_timeout(handler.sleep_interval()) {
                Err(RecvTimeoutError::Timeout) => continue,
                Ok(()) | Err(RecvTimeoutError::Disconnected) => return Ok(()),
            }
        }

        previous = count;
        match handler.on_clipboard_change() {
            CallbackResult::Next => {}
            CallbackResult::Stop => return Ok(()),
            CallbackResult::StopWithError(err) => return Err(err),
        }
        match stop.try_recv() {
            Err(TryRecvError::Empty) => {}
            Ok(()) | Err(TryRecvError::Disconnected) => return Ok(()),
        }
    }
}

fn change_count(pasteboard: &Object) -> isize {
    let _lock = MACOS_PASTEBOARD_LOCK.lock().unwrap();
    autoreleasepool(|| unsafe { msg_send![pasteboard, changeCount] })
}
