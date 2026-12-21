// SPDX-License-Identifier: Apache-2.0
//! One ephemeral turn. No shell, MCP, history or filesystem access by the model.
use crate::config::{ConfigBuilder, ConfigOverrides};
use crate::{CodexResponsesMetadata, ModelClient, Prompt, ResponseEvent};
use codex_protocol::{
    ThreadId,
    auth::AuthMode,
    error::CodexErr,
    models::{ContentItem, ResponseItem},
    protocol::SessionSource,
};
use futures::StreamExt;
use std::{path::PathBuf, sync::Arc};

pub enum Outcome {
    Reply(String),
    ListDownloads,
}

fn failure(err: CodexErr) -> String {
    match err.http_status_code_value() {
        Some(code) => format!("Codex 对话 · HTTP {code}"),
        None => "Codex 对话连接或响应异常".into(),
    }
}

pub async fn run(home: PathBuf, message: String, files: bool) -> Result<Outcome, String> {
    let cwd = home.parent().ok_or("沙箱不可用")?.join("workspace");
    std::fs::create_dir_all(&cwd).map_err(|_| "工作目录不可用")?;
    let mut cfg = ConfigBuilder::default()
        .codex_home(home)
        .harness_overrides(ConfigOverrides {
            cwd: Some(cwd.clone()),
            ..Default::default()
        })
        .fallback_cwd(Some(cwd))
        .without_project_context()
        .build()
        .await
        .map_err(|_| "对话配置初始化失败")?;
    cfg.ephemeral = true;
    cfg.cli_auth_credentials_store_mode = codex_login::AuthCredentialsStoreMode::File;
    let auth = codex_login::AuthManager::shared_from_config(&cfg, false)
        .await
        .map_err(|_| "登录管理器不可用")?;
    if auth.auth_mode() != Some(AuthMode::Chatgpt) {
        return Err("请先完成官方设备登录".into());
    }
    let installation = crate::resolve_installation_id(&cfg.codex_home)
        .await
        .map_err(|_| "安装标识不可用")?;
    let models = crate::build_models_manager(&cfg, auth.clone(), None);
    let model = models
        .get_default_model(
            &cfg.model,
            true,
            codex_models_manager::manager::RefreshStrategy::OnlineIfUncached,
            cfg.http_client_factory(),
        )
        .await;
    let info = models
        .get_model_info(&model, &cfg.to_models_manager_config())
        .await
        .model;
    let source = SessionSource::Custom("swai".into());
    let id = ThreadId::new();
    let telemetry = codex_otel::SessionTelemetry::new(
        id,
        &model,
        &info.slug,
        None,
        None,
        Some(codex_otel::TelemetryAuthMode::Chatgpt),
        "swai".to_string(),
        false,
        "HarmonyOS".into(),
        source.clone(),
    );
    let provider =
        codex_model_provider::create_model_provider(cfg.model_provider.clone(), Some(auth));
    let client = ModelClient::new(
        provider,
        codex_login::auth::AgentIdentityAuthPolicy::JwtOnly,
        id,
        codex_thread_context_ids::ThreadContextIds::for_thread(),
        source,
        "swai".into(),
        cfg.model_verbosity,
        false,
        false,
        false,
        false,
        None,
        false,
        false,
        None,
        cfg.http_client_factory(),
        cfg.workspace_routing_context(),
        vec![],
    );
    let meta = CodexResponsesMetadata::new(
        installation,
        id.to_string(),
        id.to_string(),
        format!("{id}:0"),
    );
    let mut prompt = Prompt::default();
    prompt.base_instructions.text="你是 Codex。请用中文简短回答。不能虚构操作结果。如果提供了 files，请只调用一次 files，参数为 {}，由手机显示结果。".into();
    let text = if files {
        "请调用 files 列出本应用的 Download 目录。".into()
    } else {
        message
    };
    prompt.input = vec![ResponseItem::Message {
        status: None,
        encrypted_content: None,
        id: None,
        role: "user".into(),
        content: vec![ContentItem::InputText { text }],
        phase: None,
        internal_chat_message_metadata_passthrough: None,
    }];
    if files {
        prompt.tools=vec![codex_tools::ToolSpec::Function(codex_tools::ResponsesApiTool{name:"files".into(),description:"只读列出应用下载目录，结果仅在手机显示。".into(),strict:true,defer_loading:None,parameters:serde_json::from_value(serde_json::json!({"type":"object","properties":{},"required":[],"additionalProperties":false})).map_err(|_|"工具配置错误")?,output_schema:None})].into();
    }
    let mut session = client.new_session();
    let mut stream = session
        .stream(
            &Arc::new(prompt),
            &info,
            &telemetry,
            cfg.model_reasoning_effort.clone(),
            cfg.model_reasoning_summary
                .unwrap_or(info.default_reasoning_summary),
            None,
            &meta,
            &codex_rollout_trace::InferenceTraceContext::disabled(),
        )
        .await
        .map_err(failure)?;
    let mut reply = String::new();
    let mut list = false;
    while let Some(event) = stream.next().await {
        match event.map_err(failure)? {
            ResponseEvent::OutputTextDelta(delta) => reply.push_str(&delta),
            ResponseEvent::OutputItemDone(ResponseItem::FunctionCall {
                name,
                namespace,
                arguments,
                ..
            }) => {
                if !files
                    || list
                    || name != "files"
                    || namespace.is_some()
                    || !serde_json::from_str::<serde_json::Value>(&arguments)
                        .is_ok_and(|v| v == serde_json::json!({}))
                {
                    return Err("已拒绝未授权工具请求".into());
                }
                list = true;
            }
            ResponseEvent::Completed { .. } => {
                if list {
                    return Ok(Outcome::ListDownloads);
                }
                if files {
                    return Err("模型未调用 files，未访问目录".into());
                }
                if reply.trim().is_empty() {
                    return Err("未收到文本回复".into());
                }
                return Ok(Outcome::Reply(reply));
            }
            _ => {}
        }
    }
    Err("对话流提前结束".into())
}
