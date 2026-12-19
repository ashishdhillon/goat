//! `agent-iphone serve` arguments for the supervised daemon.

use std::path::Path;

/// Builds `agent-iphone serve` CLI arguments, forwarding `--adb-addr` whenever a loopback ADB
/// server endpoint is configured via `ADB_SERVER_SOCKET` / `ANDROID_ADB_SERVER_PORT` (#5820). The
/// person's Phone Use guard choices add theirs ([goat2_phone::PhoneGuardToggles::serve_args]).
pub(crate) fn build_serve_args(
    socket_path: &Path,
    token_path: &Path,
    dex: Option<&Path>,
    adb_addr: Option<&str>,
    guards: &goat2_phone::PhoneGuardToggles,
) -> Vec<std::ffi::OsString> {
    let mut args: Vec<std::ffi::OsString> = vec![
        "serve".into(),
        "--socket".into(),
        socket_path.as_os_str().to_os_string(),
        "--token-file".into(),
        token_path.as_os_str().to_os_string(),
        "--ws-port".into(),
        "0".into(),
    ];
    if let Some(dex) = dex {
        args.push("--dex-path".into());
        args.push(dex.as_os_str().to_os_string());
    }
    if let Some(addr) = adb_addr {
        args.push("--adb-addr".into());
        args.push(addr.into());
    }
    args.extend(guards.serve_args().into_iter().map(Into::into));
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sensitive_apps_are_allowed_unless_the_person_opted_in_to_blocking() {
        let args = |block: bool| {
            let guards = goat2_phone::PhoneGuardToggles::new(block, false);
            build_serve_args(Path::new("/s"), Path::new("/t"), None, None, &guards)
        };
        assert!(args(false).iter().any(|a| a == "--allow-sensitive-apps"));
        assert!(!args(true).iter().any(|a| a == "--allow-sensitive-apps"));
        assert_eq!(args(true)[0], "serve");
    }
}
