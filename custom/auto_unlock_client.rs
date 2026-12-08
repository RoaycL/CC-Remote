use super::*;

impl<T: InvokeUiSession> Remote<T> {
    pub(super) fn md_can_unlock(&self, peer: &Stream) -> bool {
        self.is_connected
            && self.handler.is_default()
            && self.md_unlock_verified_peer
            && peer.is_secured()
            && *self.handler.server_keyboard_enabled.read().unwrap()
            && !self.handler.get_toggle_option("view-only".to_owned())
    }

    pub(super) fn md_publish_unlock_state(&self, can_control: bool) {
        let mut unlock = self.handler.md_auto_unlock.lock().unwrap();
        let state = unlock.state(can_control);
        if state != unlock.published {
            unlock.published = state;
            self.handler.md_auto_unlock_changed(state.as_str());
        }
    }

    pub(super) async fn md_attempt_unlock(&mut self, peer: &mut Stream, password: Option<String>) {
        if !self.md_can_unlock(peer) || !self.handler.md_auto_unlock.lock().unwrap().can_start() {
            return;
        }

        let password = match password.map(Ok).unwrap_or_else(|| {
            hbb_common::config::PeerConfig::mydesk_os_password(&self.handler.get_id())
        }) {
            Ok(password) if !password.is_empty() => password,
            Ok(_) => return,
            Err(_) => {
                hbb_common::throttled_log!(
                    Duration::from_secs(60),
                    warn,
                    "Could not read the saved OS password"
                );
                return;
            }
        };
        self.handler
            .md_auto_unlock
            .lock()
            .unwrap()
            .start(Instant::now());
        self.md_publish_unlock_state(true);

        // The lock-state report advertises a receiver that handles OsLogin itself.
        let mut msg = Message::new();
        msg.set_os_login(OSLogin {
            password,
            ..Default::default()
        });
        if peer.send(&msg).await.is_err() {
            self.handler.md_auto_unlock.lock().unwrap().fail();
            self.md_publish_unlock_state(true);
        }
    }

    pub(super) async fn md_handle_screen_lock(
        &mut self,
        peer: &mut Stream,
        screen: ScreenLockState,
    ) {
        if !self.is_connected || !self.handler.is_default() || !self.md_unlock_verified_peer {
            return;
        }
        let on_connect = self.handler.md_auto_unlock.lock().unwrap().observe(screen);
        if on_connect
            && crate::get_local_option(crate::md_auto_unlock::OPTION) != "N"
            // UU 触控 ID: a guarded password is only sent after a touch.
            && crate::get_local_option("md-touchid-protect") != "Y"
        {
            self.md_attempt_unlock(peer, None).await;
        }
        self.md_publish_unlock_state(self.md_can_unlock(peer));
    }
}
