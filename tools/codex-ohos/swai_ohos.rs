// SPDX-License-Identifier: Apache-2.0
//! Narrow in-process host for Codex on OHOS. No CLI dispatch or process exits.
use codex_build_info::BuildInfo;
use codex_http_client::ClientRouteClass;
use codex_login::{AuthCredentialsStoreMode, CLIENT_ID, ServerOptions};
use codex_protocol::models::ContentItem;
use std::ffi::{CStr, CString, c_char};
use std::path::PathBuf;
use std::time::Duration;

type Notify = extern "C" fn(*const c_char);
type Cancel = extern "C" fn() -> bool;

fn publish(cb: Notify, text: &str) {
    if let Ok(s) = CString::new(text) {
        cb(s.as_ptr());
    }
}

async fn run(home: PathBuf, action: i32, update: Notify) -> Result<String, &'static str> {
    let pieces = [
        ContentItem::InputText {
            text: "Swai".into(),
        },
        ContentItem::InputText {
            text: "Codex".into(),
        },
    ];
    let check = codex_core::content_items_to_text(&pieces);
    if check.as_deref() != Some("Swai\nCodex") {
        return Err("核心自检失败");
    }
    let route = codex_core::config::resolve_bootstrap_auth_route_config(&Default::default(), None)
        .map_err(|_| "Codex 配置初始化失败")?;
    if action == 0 {
        let info = BuildInfo::get();
        return Ok(format!(
            "核心自检通过 · Codex {}\n{} · PID {}",
            info.display_version(),
            info.target().unwrap_or("unknown"),
            std::process::id()
        ));
    }
    let mut opts = ServerOptions::new(
        home,
        CLIENT_ID.to_string(),
        None,
        AuthCredentialsStoreMode::File,
        Default::default(),
        route,
    );
    opts.open_browser = false;
    if action == 1 {
        let url = format!("{}/codex/device", opts.issuer);
        let client = opts
            .auth_route_config
            .http_client_factory()
            .build_client_without_request_logging(&url, ClientRouteClass::Auth)
            .map_err(|_| "HTTPS 客户端初始化失败")?;
        let response = client.head(&url).send().await.map_err(|e| {
            let mut cause: Option<&dyn std::error::Error> = Some(&e);
            while let Some(item) = cause {
                let detail = item.to_string().to_lowercase();
                if detail.contains("certificate") || detail.contains("ssl routines") {
                    return "TLS 证书验证未通过";
                }
                if detail.contains("dns") || detail.contains("lookup address") {
                    return "域名解析失败";
                }
                cause = item.source();
            }
            "HTTPS 连接失败"
        })?;
        return Ok(format!(
            "官方登录站点 · TLS 已验证\nHTTP {}",
            response.status().as_u16()
        ));
    }
    if action != 2 {
        return Err("未知操作");
    }
    let device = codex_login::request_device_code(&opts)
        .await
        .map_err(|_| "未能获取设备码，请检查网络或账号设置")?;
    publish(
        update,
        &format!("{}\n{}", device.verification_url, device.user_code),
    );
    codex_login::complete_device_code_login(opts, device)
        .await
        .map_err(|_| "设备授权未完成，请重新发起")?;
    Ok("官方设备登录成功".into())
}

async fn cancelled(cb: Cancel) {
    while !cb() {
        tokio::time::sleep(Duration::from_millis(150)).await;
    }
}

// SAFETY: the synchronous native caller owns the directory string and callbacks
// until this function returns. Callback arguments live for that call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn swai_codex_run(
    dir: *const c_char,
    action: i32,
    update: Notify,
    cancel: Cancel,
    finish: Notify,
) {
    let result = std::panic::catch_unwind(|| {
        if dir.is_null() {
            return Err("无沙箱目录");
        }
        let home = PathBuf::from(
            unsafe { CStr::from_ptr(dir) }
                .to_str()
                .map_err(|_| "无效沙箱目录")?,
        )
        .join(".codex");
        if !home.is_absolute() {
            return Err("沙箱路径错误");
        }
        std::fs::create_dir_all(&home).map_err(|_| "无法创建 Codex 沙箱目录")?;
        BuildInfo::initialize("6d54857");
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|_| "无法创建异步运行时")?;
        let limit = if action == 2 { 930 } else { 25 };
        let result = rt.block_on(async {
            tokio::select! {
                biased;
                () = cancelled(cancel) => Err("已停止"),
                value = tokio::time::timeout(Duration::from_secs(limit),run(home,action,update)) =>
                    value.map_err(|_| "操作超时")?,
            }
        });
        rt.shutdown_timeout(Duration::from_secs(1));
        result
    })
    .unwrap_or(Err("Codex 初始化异常"));
    match result {
        Ok(message) => publish(finish, &message),
        Err(message) => publish(finish, message),
    }
}
