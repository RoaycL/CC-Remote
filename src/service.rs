use librustdesk::*;

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
fn main() {
    let args: Vec<String> = std::env::args().collect();
    librustdesk::platform::dispatch_cc_update_worker(&args);
    crate::common::load_custom_client();
    if args.get(1).map(String::as_str) == Some("--cc-update-idle") {
        std::process::exit(if librustdesk::platform::cc_update_idle() { 0 } else { 1 });
    }
    if args.get(1).map(String::as_str) == Some("--cc-update-single-user") {
        let allowed = args.get(2).and_then(|uid| uid.parse().ok())
            .is_some_and(librustdesk::platform::cc_update_single_user);
        std::process::exit(if allowed { 0 } else { 1 });
    }
    if args.len() > 1 && args[1] == "--write-plists" {
        if let Err(e) = librustdesk::platform::write_plists() {
            eprintln!("Failed to write plists: {}", e);
            std::process::exit(1);
        }
        std::process::exit(0);
    }
    if librustdesk::config_migration::migrate_current_profile().is_err() {
        std::process::exit(1);
    }
    hbb_common::init_log(false, "service");
    crate::start_os_service();
}
