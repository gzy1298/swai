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

// Only match the fixed message shape from codex-login's request_user_code.
// Never forward an upstream message, response body, URL or header to the UI.
fn usercode_status(message: &str) -> Option<u16> {
    let raw = message
        .strip_prefix("device code request failed with status ")?
        .split_ascii_whitespace()
        .next()?;
    if raw.len() != 3 || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    raw.parse::<u16>().ok().filter(|n| (300..600).contains(n))
}

fn usercode_failure(error: &std::io::Error) -> String {
    use std::io::ErrorKind;
    let http = |n: u16| {
        let hint = match n {
            403 => "申请被拒绝，尚未进入账号确认",
            404 => "服务未提供设备码登录",
            429 => "请求受限，请稍后再试",
            500..=599 => "服务暂时异常",
            _ => "设备码申请未通过",
        };
        format!("设备码 POST · HTTP {n}\n{hint}")
    };
    if error.kind() == ErrorKind::NotFound {
        return http(404);
    }
    if let Some(inner) = error.get_ref() {
        if let Some(e) = inner.downcast_ref::<codex_http_client::HttpError>() {
            if let Some(code) = e.status() {
                return http(code.as_u16());
            }
            let kind = if e.is_timeout() {
                "请求超时"
            } else if e.is_connect() {
                "连接未建立"
            } else if e.is_builder() {
                "客户端初始化失败"
            } else if e.is_body() {
                "响应读取失败"
            } else {
                "传输错误"
            };
            return format!("设备码 POST · {kind}");
        }
        if inner.is::<serde_json::Error>() {
            return "设备码 POST · 数据格式异常".into();
        }
    }
    if let Some(code) = usercode_status(&error.to_string()) {
        return http(code);
    }
    "设备码 POST · 未取得可识别的状态".into()
}

async fn run(
    home: PathBuf,
    action: i32,
    message: String,
    update: Notify,
) -> Result<String, &'static str> {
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
    if matches!(action, 3..=9) {
        use codex_core::swai_turn::{Outcome, run};
        return Ok(match run(home, message, action, |line| publish(update,line)).await {
            Ok(Outcome::Native(request)) => request,
            Ok(Outcome::Ui(payload)) => format!("ui:{payload}"),
            Ok(Outcome::ListDownloads) => "files:list_download".into(),
            Ok(Outcome::Reply(text)) => format!("Codex 回复\n{text}"),
            Err(reason) => reason,
        });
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
        let challenge = response
            .headers()
            .get("cf-mitigated")
            .is_some_and(|h| h.as_bytes().eq_ignore_ascii_case(b"challenge"));
        let hint = if challenge {
            "\n网页要求 Cloudflare 验证"
        } else if response.status().as_u16() == 403 {
            "\n网页拒绝 HEAD，设备码接口待测"
        } else {
            ""
        };
        return Ok(format!(
            "登录页 HEAD · TLS 已验证\nHTTP {}{hint}",
            response.status().as_u16()
        ));
    }
    if action != 2 {
        return Err("未知操作");
    }
    let device = match tokio::time::timeout(
        Duration::from_secs(35),
        codex_login::request_device_code(&opts),
    )
    .await
    {
        Ok(Ok(device)) => device,
        Ok(Err(error)) => return Ok(usercode_failure(&error)),
        Err(_) => return Err("设备码 POST · 请求超时"),
    };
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
    input: *const c_char,
    action: i32,
    update: Notify,
    cancel: Cancel,
    finish: Notify,
) {
    let result = std::panic::catch_unwind(|| {
        if input.is_null() || dir.is_null() {
            return Err("无沙箱目录");
        }
        let input = unsafe { CStr::from_ptr(input) };
        // Eight steps may include escaped multiline shell programs and output.
        if input.to_bytes().len() > if action == 8 { 4_194_304 } else { 196_608 } {
            return Err("输入超过长度限制");
        }
        let message = input.to_str().map_err(|_|"输入无效")?.to_owned();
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
        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).thread_stack_size(8*1024*1024)
            .enable_all()
            .build()
            .map_err(|_| "无法创建异步运行时")?;
        let limit = if action == 2 { 960 } else if action>=3 {120} else { 25 };
        let result = rt.block_on(async {
            tokio::select! {
                biased;
                () = cancelled(cancel) => Err("已停止"),
                value = tokio::time::timeout(Duration::from_secs(limit),run(home,action,message,update)) =>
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
