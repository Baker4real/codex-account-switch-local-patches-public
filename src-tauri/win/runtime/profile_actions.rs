use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

#[cfg(not(test))]
use tauri_plugin_opener::OpenerExt;

use crate::errors::{AppError, AppResult};
use crate::models::ProfileMetadata;
use crate::platform;
use crate::platform::hooks::AppExitObservation;
use crate::shared::codex_app_server::DeviceCodePrompt;

use super::config::sync_root_openai_base_url_for_profile;
use super::fs_ops::{atomic_write_file, remove_path};
use super::login_runtime::{login_profile_with_device_code_with_home, login_profile_with_home};
use super::metadata::{
    load_profile_metadata, save_profile_metadata, sync_profile_nickname,
    sync_profile_openai_base_url,
};
use super::paths::{
    get_backup_root, get_codex_home, get_login_runtime_dir, get_runtime_dir, list_profile_dirs,
    validate_profile_name, ACTIVE_MARKER_FILE,
};
#[cfg(not(test))]
use super::paths::{CONTACT_URL, RELEASES_URL, XIAOHONGSHU_URL};
use super::profiles::resolve_current_profile;
use super::restart_log::{append_restart_record, RestartRecord, RestartStage};

const AUTH_TEMPLATE: &str = include_str!("../../../examples/account_backup/demo/auth.json.example");

fn normalize_openai_base_url(openai_base_url: &str) -> AppResult<Option<String>> {
    let trimmed = openai_base_url.trim();
    if trimmed.is_empty() {
        return Ok(None);
    }

    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        return Ok(Some(trimmed.to_string()));
    }

    Err(AppError::new(
        "INVALID_BASE_URL",
        "Base Url must start with http:// or https://.",
    ))
}

pub fn open_codex_app() -> AppResult<String> {
    platform::open_or_activate_codex_app(None)
}

fn restart_after_verified_exit(
    stage: &mut RestartStage,
    mut verify_exit: impl FnMut() -> AppResult<()>,
    mut launch: impl FnMut() -> AppResult<String>,
    mut verify_start: impl FnMut() -> AppResult<()>,
) -> AppResult<String> {
    *stage = RestartStage::Exit;
    verify_exit()?;
    *stage = RestartStage::Launch;
    let path = launch().map_err(|error| AppError::new("APP_RELAUNCH_FAILED", error.message))?;
    *stage = RestartStage::Start;
    verify_start()?;
    *stage = RestartStage::Done;
    Ok(path)
}

/// Restart the managed Windows Store Codex app as one serialized lifecycle
/// operation. The platform hook owns package-scoped discovery and shutdown;
/// launching is attempted exactly once, and only after a verified stable exit.
/// Every attempt appends one line to the runtime restart log; the log is
/// diagnostics only, so a failed write never changes the restart result.
pub fn restart_codex_app() -> AppResult<String> {
    let started = Instant::now();
    let codex_home = get_codex_home();
    let mut stage = RestartStage::Lock;
    let mut observation = AppExitObservation::default();
    let result = restart_codex_app_with_home(&codex_home, &mut stage, &mut observation);
    let record = RestartRecord::new(stage, observation, &result, started.elapsed());
    let _ = append_restart_record(&get_runtime_dir(Some(&codex_home)), &record);
    result
}

fn restart_codex_app_with_home(
    codex_home: &Path,
    stage: &mut RestartStage,
    observation: &mut AppExitObservation,
) -> AppResult<String> {
    let _lock = crate::shared::process_lock::acquire_process_lock(
        Some(codex_home),
        "RESTART_BUSY",
        "Another profile or Codex lifecycle operation is already in progress.",
    )?;
    let hooks = platform::current_hooks();
    restart_after_verified_exit(
        stage,
        || hooks.quit_codex_app_and_observe(&mut *observation),
        || hooks.open_or_activate_codex_app(Some(codex_home)),
        super::process::wait_for_codex_app_start,
    )
}

pub fn login_profile(profile_name: &str) -> AppResult<String> {
    let codex_home = get_codex_home();
    let runtime_home = get_login_runtime_dir(Some(&codex_home));
    let hooks = platform::current_hooks();
    login_profile_with_home(hooks, profile_name, Some(&codex_home), &runtime_home)
}

pub fn login_profile_device_code<F>(profile_name: &str, show_device_code: F) -> AppResult<String>
where
    F: FnMut(&DeviceCodePrompt) -> AppResult<()>,
{
    let codex_home = get_codex_home();
    let runtime_home = get_login_runtime_dir(Some(&codex_home));
    let hooks = platform::current_hooks();
    login_profile_with_device_code_with_home(
        hooks,
        profile_name,
        Some(&codex_home),
        &runtime_home,
        show_device_code,
    )
}

pub fn login_current_profile() -> AppResult<String> {
    let codex_home = get_codex_home();
    let backup_root = get_backup_root(Some(&codex_home));
    let current_profile = resolve_current_profile(&backup_root).ok_or_else(|| {
        AppError::new(
            "CURRENT_PROFILE_MISSING",
            "No active profile is selected. Switch to a profile before logging in.",
        )
    })?;

    let profile_dir = backup_root.join(&current_profile);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {current_profile}"),
        ));
    }

    let runtime_home = get_login_runtime_dir(Some(&codex_home));
    let hooks = platform::current_hooks();
    login_profile_with_home(hooks, &current_profile, Some(&codex_home), &runtime_home)
}

pub fn update_profile_base_url(profile_name: &str, openai_base_url: &str) -> AppResult<String> {
    let codex_home = get_codex_home();
    let backup_root = get_backup_root(Some(&codex_home));
    let profile_name = validate_profile_name(profile_name)?;
    let profile_dir = backup_root.join(&profile_name);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {profile_name}"),
        ));
    }

    let normalized_base_url = normalize_openai_base_url(openai_base_url)?;
    sync_profile_openai_base_url(&profile_name, normalized_base_url, Some(&codex_home))?;
    if resolve_current_profile(&backup_root).as_deref() == Some(profile_name.as_str()) {
        sync_root_openai_base_url_for_profile(&profile_name, Some(&codex_home))?;
    }
    super::profiles_index::reload_profiles_index_after_mutation(Some(&codex_home))?;

    Ok(profile_dir.to_string_lossy().into_owned())
}

fn ensure_profile_not_current(
    backup_root: &Path,
    profile_name: &str,
    error_code: &'static str,
    message: &'static str,
) -> AppResult<()> {
    if resolve_current_profile(backup_root).as_deref() == Some(profile_name) {
        return Err(AppError::new(error_code, message));
    }

    Ok(())
}

pub fn delete_profile(profile_name: &str) -> AppResult<String> {
    let codex_home = get_codex_home();
    let backup_root = get_backup_root(Some(&codex_home));
    let profile_name = validate_profile_name(profile_name)?;
    ensure_profile_not_current(
        &backup_root,
        &profile_name,
        "CURRENT_PROFILE_DELETE_FORBIDDEN",
        "The active profile cannot be deleted while it is in use.",
    )?;

    let profile_dir = backup_root.join(&profile_name);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {profile_name}"),
        ));
    }

    let deletion_stage = backup_root.join(format!(
        ".delete-{}-{}",
        std::process::id(),
        profile_name
    ));
    fs::rename(&profile_dir, &deletion_stage).map_err(|error| {
        AppError::new(
            "PROFILE_DELETE_FAILED",
            format!("Failed to stage profile {}: {error}", profile_dir.display()),
        )
    })?;
    if let Err(error) = super::profiles_index::compact_profile_folders(&codex_home) {
        let _ = fs::rename(&deletion_stage, &profile_dir);
        return Err(error);
    }
    if let Err(error) = finalize_profile_delete(&deletion_stage) {
        let _ = super::profiles_index::reload_profiles_index_after_mutation(Some(&codex_home));
        return Err(error);
    }
    super::profiles_index::reload_profiles_index_after_mutation(Some(&codex_home))?;

    Ok(profile_dir.to_string_lossy().into_owned())
}

fn finalize_profile_delete(stage: &Path) -> AppResult<()> {
    finalize_profile_delete_with(stage, remove_path)
}

fn finalize_profile_delete_with<F>(stage: &Path, remove: F) -> AppResult<()>
where
    F: FnOnce(&Path) -> AppResult<()>,
{
    remove(stage).map_err(|error| {
        AppError::new(
            "PROFILE_DELETE_CLEANUP_FAILED",
            format!(
                "Profile was removed from the active list, but its recovery staging directory could not be deleted ({}): {}",
                stage.display(), error.message
            ),
        )
    })
}

pub fn clear_profile_account(profile_name: &str) -> AppResult<String> {
    let codex_home = get_codex_home();
    let backup_root = get_backup_root(Some(&codex_home));
    let profile_name = validate_profile_name(profile_name)?;
    ensure_profile_not_current(
        &backup_root,
        &profile_name,
        "CURRENT_PROFILE_CLEAR_FORBIDDEN",
        "The active profile cannot be cleared while it is in use.",
    )?;

    let profile_dir = backup_root.join(&profile_name);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {profile_name}"),
        ));
    }

    remove_path(&profile_dir.join("auth.json"))?;
    remove_path(&profile_dir.join(ACTIVE_MARKER_FILE))?;
    let mut metadata = load_profile_metadata(&profile_name, Some(&codex_home));
    metadata.account_label = None;
    metadata.email = None;
    metadata.account_name = None;
    metadata.nickname_override = None;
    metadata.plan_name = None;
    metadata.plan_source = crate::models::PlanSource::Unknown;
    metadata.subscription_expires_at = None;
    metadata.last_authorization_method = None;
    metadata.last_authorization_account_id = None;
    metadata.quota = Default::default();
    metadata.quota_updated_at_ms = None;
    metadata.last_plan_check_ms = None;
    save_profile_metadata(&profile_name, &metadata, Some(&codex_home))?;
    super::profiles_index::reload_profiles_index_after_mutation(Some(&codex_home))?;

    Ok(profile_dir.to_string_lossy().into_owned())
}

#[cfg(test)]
fn rename_profile_with_home(
    profile_name: &str,
    new_folder_name: &str,
    codex_home: Option<&Path>,
) -> AppResult<String> {
    let codex_home = codex_home.map(PathBuf::from).unwrap_or_else(get_codex_home);
    let backup_root = get_backup_root(Some(&codex_home));
    let profile_name = validate_profile_name(profile_name)?;
    let new_folder_name = validate_profile_name(new_folder_name)?;

    if profile_name == new_folder_name {
        return Err(AppError::new(
            "PROFILE_RENAME_UNCHANGED",
            "The new folder name must be different from the current name.",
        ));
    }

    if resolve_current_profile(&backup_root).as_deref() == Some(profile_name.as_str()) {
        return Err(AppError::new(
            "CURRENT_PROFILE_RENAME_FORBIDDEN",
            "The active profile cannot be renamed while it is in use.",
        ));
    }

    let profile_dir = backup_root.join(&profile_name);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {profile_name}"),
        ));
    }

    let renamed_dir = backup_root.join(&new_folder_name);
    if renamed_dir.exists() {
        return Err(AppError::new(
            "PROFILE_ALREADY_EXISTS",
            format!("Profile already exists: {new_folder_name}"),
        ));
    }

    let mut metadata = load_profile_metadata(&profile_name, Some(&codex_home));

    fs::rename(&profile_dir, &renamed_dir).map_err(|error| {
        AppError::new(
            "PROFILE_RENAME_FAILED",
            format!(
                "Failed to rename profile directory {} -> {}: {error}",
                profile_dir.display(),
                renamed_dir.display()
            ),
        )
    })?;

    metadata.folder_name = Some(new_folder_name.clone());
    save_profile_metadata(&new_folder_name, &metadata, Some(&codex_home))?;
    super::profiles_index::reload_profiles_index_after_mutation(Some(&codex_home))?;

    Ok(renamed_dir.to_string_lossy().into_owned())
}

pub fn rename_profile(profile_name: &str, new_folder_name: &str) -> AppResult<String> {
    set_profile_nickname_with_home(profile_name, new_folder_name, None)
}

fn set_profile_nickname_with_home(
    profile_name: &str,
    nickname: &str,
    codex_home: Option<&Path>,
) -> AppResult<String> {
    let codex_home = codex_home.map(PathBuf::from).unwrap_or_else(get_codex_home);
    let profile_name = validate_profile_name(profile_name)?;
    let profile_dir = get_backup_root(Some(&codex_home)).join(&profile_name);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {profile_name}"),
        ));
    }
    let nickname = nickname.trim();
    let metadata = sync_profile_nickname(
        &profile_name,
        (!nickname.is_empty()).then(|| nickname.to_string()),
        Some(&codex_home),
    )?;
    if resolve_current_profile(&get_backup_root(Some(&codex_home))).as_deref()
        == Some(profile_name.as_str())
    {
        super::metadata::sync_root_metadata_if_current_profile(
            &profile_name,
            &metadata,
            Some(&codex_home),
        )?;
    }
    super::profiles_index::reload_profiles_index_after_mutation(Some(&codex_home))?;
    Ok(profile_dir.to_string_lossy().into_owned())
}

#[cfg(not(test))]
pub fn open_profile_folder(app: &tauri::AppHandle, profile_name: &str) -> AppResult<String> {
    let profile_name = validate_profile_name(profile_name)?;
    let profile_dir = get_backup_root(None).join(&profile_name);
    if !profile_dir.is_dir() {
        return Err(AppError::new(
            "PROFILE_NOT_FOUND",
            format!("Profile not found: {profile_name}"),
        ));
    }

    app.opener()
        .open_path(profile_dir.to_string_lossy().into_owned(), None::<&str>)
        .map_err(|error| {
            AppError::new(
                "PROFILE_FOLDER_OPEN_FAILED",
                format!("Failed to open profile folder: {error}"),
            )
        })?;

    Ok(profile_dir.to_string_lossy().into_owned())
}

pub fn add_profile(folder_name: &str, openai_base_url: Option<&str>) -> AppResult<String> {
    add_profile_named(folder_name, openai_base_url)
}

pub fn add_profile_auto(
    _folder_name: Option<&str>,
    openai_base_url: Option<&str>,
) -> AppResult<String> {
    let codex_home = get_codex_home();
    super::profiles_index::compact_profile_folders(&codex_home)?;
    let folder_name = list_profile_dirs(&get_backup_root(Some(&codex_home))).len();
    let folder_name = super::profiles::sequence_name(folder_name);
    add_profile_named(&folder_name, openai_base_url)
}

fn add_profile_named(folder_name: &str, openai_base_url: Option<&str>) -> AppResult<String> {
    let folder_name = validate_profile_name(folder_name)?;
    let profile_dir = get_backup_root(None).join(&folder_name);
    if profile_dir.exists() {
        return Err(AppError::new(
            "PROFILE_ALREADY_EXISTS",
            format!("Profile already exists: {folder_name}"),
        ));
    }

    fs::create_dir_all(&profile_dir).map_err(|error| {
        AppError::new(
            "PROFILE_CREATE_FAILED",
            format!(
                "Failed to create profile directory {}: {error}",
                profile_dir.display()
            ),
        )
    })?;
    let auth_path = profile_dir.join("auth.json");
    atomic_write_file(&auth_path, AUTH_TEMPLATE).map_err(|error| {
        AppError::new(
            "AUTH_TEMPLATE_WRITE_FAILED",
            format!(
                "Failed to write auth.json {}: {}",
                auth_path.display(),
                error.message
            ),
        )
    })?;

    let mut metadata = ProfileMetadata::with_folder_name(&folder_name);
    metadata.openai_base_url = normalize_openai_base_url(openai_base_url.unwrap_or_default())?;
    save_profile_metadata(&folder_name, &metadata, None)?;
    super::profiles_index::reload_profiles_index_after_mutation(None)?;

    Ok(profile_dir.to_string_lossy().into_owned())
}

#[cfg(not(test))]
pub fn open_contact(app: &tauri::AppHandle) -> AppResult<String> {
    app.opener()
        .open_url(CONTACT_URL, None::<&str>)
        .map_err(|error| {
            AppError::new(
                "CONTACT_URL_OPEN_FAILED",
                format!("Failed to open contact URL: {error}"),
            )
        })?;

    Ok(CONTACT_URL.to_string())
}

#[cfg(not(test))]
pub fn open_releases(app: &tauri::AppHandle) -> AppResult<String> {
    app.opener()
        .open_url(RELEASES_URL, None::<&str>)
        .map_err(|error| {
            AppError::new(
                "RELEASES_URL_OPEN_FAILED",
                format!("Failed to open releases URL: {error}"),
            )
        })?;

    Ok(RELEASES_URL.to_string())
}

#[cfg(not(test))]
pub fn open_url(app: &tauri::AppHandle, url: &str) -> AppResult<String> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("https://") || trimmed.starts_with("http://")) {
        return Err(AppError::new(
            "URL_OPEN_INVALID",
            "URL must start with http:// or https://.",
        ));
    }

    app.opener()
        .open_url(trimmed, None::<&str>)
        .map_err(|error| {
            AppError::new("URL_OPEN_FAILED", format!("Failed to open URL: {error}"))
        })?;

    Ok(trimmed.to_string())
}

#[cfg(not(test))]
pub fn open_xiaohongshu(app: &tauri::AppHandle) -> AppResult<String> {
    app.opener()
        .open_url(XIAOHONGSHU_URL, None::<&str>)
        .map_err(|error| {
            AppError::new(
                "XIAOHONGSHU_URL_OPEN_FAILED",
                format!("Failed to open Xiaohongshu URL: {error}"),
            )
        })?;

    Ok(XIAOHONGSHU_URL.to_string())
}

#[cfg(test)]
mod tests {
    use super::{
        add_profile, clear_profile_account, delete_profile,
        rename_profile_with_home, restart_after_verified_exit, update_profile_base_url, AppError,
        RestartStage,
    };
    use crate::models::ProfileMetadata;
    use crate::windows::env_guard;
    use crate::windows::metadata::load_profile_metadata;
    use crate::windows::paths::{get_backup_root, get_current_profile_file};
    use std::fs;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_codex_home(name: &str) -> PathBuf {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("codex-switch-profile-actions-{name}-{unique}"))
    }

    fn write_profile(codex_home: &PathBuf, profile_name: &str) {
        let profile_dir = codex_home.join("account_backup").join(profile_name);
        fs::create_dir_all(&profile_dir).unwrap();
        fs::write(
            profile_dir.join("auth.json"),
            r#"{"tokens":{"account_id":"acct_123"}}"#,
        )
        .unwrap();
        fs::write(
            profile_dir.join("profile.json"),
            format!(
                r#"{{"folder_name":"{profile_name}","account_label":"acct_123","quota":{{"five_hour":{{"remaining_percent":33}},"weekly":{{"remaining_percent":66}}}}}}"#
            ),
        )
        .unwrap();
    }

    #[test]
    fn rename_profile_with_home_moves_directory_and_updates_profile_metadata() {
        let codex_home = temp_codex_home("rename-profile-success");
        write_profile(&codex_home, "old_name");

        let renamed_path =
            rename_profile_with_home("old_name", "new_name", Some(&codex_home)).unwrap();

        assert!(!codex_home.join("account_backup").join("old_name").exists());
        assert!(codex_home.join("account_backup").join("new_name").is_dir());
        assert_eq!(
            renamed_path,
            codex_home
                .join("account_backup")
                .join("new_name")
                .to_string_lossy()
                .into_owned()
        );
        let metadata = load_profile_metadata("new_name", Some(&codex_home));
        assert_eq!(metadata.folder_name.as_deref(), Some("new_name"));
        assert_eq!(metadata.account_label.as_deref(), Some("acct_123"));
        assert_eq!(metadata.quota.five_hour.remaining_percent, Some(33));
        assert_eq!(metadata.quota.weekly.remaining_percent, Some(66));
        let _ = fs::remove_dir_all(&codex_home);
    }

    #[test]
    fn rename_profile_with_home_rejects_current_profile() {
        let codex_home = temp_codex_home("rename-profile-current");
        write_profile(&codex_home, "active");
        fs::write(get_current_profile_file(Some(&codex_home)), "active\n").unwrap();

        let error = rename_profile_with_home("active", "renamed", Some(&codex_home)).unwrap_err();

        assert_eq!(error.error_code, "CURRENT_PROFILE_RENAME_FORBIDDEN");
        assert!(codex_home.join("account_backup").join("active").is_dir());
        assert!(!codex_home.join("account_backup").join("renamed").exists());
        let _ = fs::remove_dir_all(&codex_home);
    }

    #[test]
    fn rename_profile_with_home_persists_sanitized_identity_metadata() {
        let codex_home = temp_codex_home("rename-profile-sanitizes-metadata");
        let profile_dir = codex_home.join("account_backup").join("old_name");
        fs::create_dir_all(&profile_dir).unwrap();
        fs::write(
            profile_dir.join("auth.json"),
            r#"{"tokens":{"account_id":"acct_B"}}"#,
        )
        .unwrap();
        fs::write(
            profile_dir.join("profile.json"),
            r#"{"folder_name":"old_name","account_label":"acct_C","plan_name":"prolite","quota":{"five_hour":{"remaining_percent":12}}}"#,
        )
        .unwrap();

        rename_profile_with_home("old_name", "new_name", Some(&codex_home)).unwrap();

        let stored: ProfileMetadata = serde_json::from_str(
            &fs::read_to_string(
                codex_home
                    .join("account_backup")
                    .join("new_name")
                    .join("profile.json"),
            )
            .unwrap(),
        )
        .unwrap();
        assert_eq!(stored.folder_name.as_deref(), Some("new_name"));
        assert_eq!(stored.account_label.as_deref(), Some("acct_B"));
        assert_eq!(stored.plan_name, None);
        assert_eq!(stored.quota.five_hour.remaining_percent, None);

        let _ = fs::remove_dir_all(&codex_home);
    }

    #[test]
    fn delete_profile_removes_non_current_profile() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("delete-profile");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        write_profile(&codex_home, "delete_me");
        std::env::set_var("CODEX_HOME", &codex_home);

        delete_profile("delete_me").unwrap();

        assert!(!codex_home.join("account_backup").join("delete_me").exists());
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn delete_profile_restores_card_when_compaction_fails() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("delete-profile-rollback");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        write_profile(&codex_home, "a");
        write_profile(&codex_home, "c");
        write_profile(&codex_home, "d");
        let backup_root = get_backup_root(Some(&codex_home));
        fs::write(backup_root.join("b"), "occupied").unwrap();
        std::env::set_var("CODEX_HOME", &codex_home);

        let error = delete_profile("a").unwrap_err();

        assert_eq!(error.error_code, "PROFILE_COMPACT_TARGET_OCCUPIED");
        assert!(backup_root.join("a").is_dir());
        assert!(backup_root.join("c").is_dir());
        assert!(backup_root.join("d").is_dir());
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn delete_cleanup_failure_is_explicit_and_names_recovery_stage() {
        let stage = temp_codex_home("missing-delete-stage");
        let error = super::finalize_profile_delete_with(&stage, |_| {
            Err(AppError::new("FS_REMOVE_FAILED", "injected cleanup failure"))
        })
        .unwrap_err();
        assert_eq!(error.error_code, "PROFILE_DELETE_CLEANUP_FAILED");
        assert!(error.message.contains(&stage.display().to_string()));
    }

    #[test]
    fn clear_profile_account_keeps_card_and_removes_account_binding() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("clear-profile-account");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        write_profile(&codex_home, "clear_me");
        std::env::set_var("CODEX_HOME", &codex_home);

        clear_profile_account("clear_me").unwrap();

        let profile_dir = codex_home.join("account_backup").join("clear_me");
        assert!(profile_dir.is_dir());
        assert!(!profile_dir.join("auth.json").exists());
        let metadata = load_profile_metadata("clear_me", Some(&codex_home));
        assert_eq!(metadata.folder_name.as_deref(), Some("clear_me"));
        assert_eq!(metadata.account_label, None);
        assert_eq!(metadata.openai_base_url, None);
        assert_eq!(metadata.quota.five_hour.remaining_percent, None);
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn delete_and_clear_profile_reject_current_profile() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("delete-profile-current");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        write_profile(&codex_home, "active");
        fs::write(get_current_profile_file(Some(&codex_home)), "active\n").unwrap();
        std::env::set_var("CODEX_HOME", &codex_home);

        let delete_error = delete_profile("active").unwrap_err();
        let clear_error = clear_profile_account("active").unwrap_err();

        assert_eq!(delete_error.error_code, "CURRENT_PROFILE_DELETE_FORBIDDEN");
        assert_eq!(clear_error.error_code, "CURRENT_PROFILE_CLEAR_FORBIDDEN");
        assert!(codex_home
            .join("account_backup")
            .join("active")
            .join("auth.json")
            .is_file());
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn update_profile_base_url_records_non_api_key_metadata_without_root_config() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("base-url-chatgpt");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        let profile_dir = codex_home.join("account_backup").join("chat");
        fs::create_dir_all(&profile_dir).unwrap();
        fs::write(profile_dir.join("auth.json"), r#"{"auth_mode":"chatgpt"}"#).unwrap();
        fs::write(
            profile_dir.join("profile.json"),
            r#"{"folder_name":"chat"}"#,
        )
        .unwrap();
        fs::write(get_current_profile_file(Some(&codex_home)), "chat\n").unwrap();
        fs::write(
            codex_home.join("config.toml"),
            "openai_base_url = \"https://stale.example/v1\"\nmodel = \"gpt-5.4\"\n",
        )
        .unwrap();
        std::env::set_var("CODEX_HOME", &codex_home);

        update_profile_base_url("chat", "https://example.com/v1").unwrap();

        let metadata = load_profile_metadata("chat", Some(&codex_home));
        assert_eq!(
            metadata.openai_base_url.as_deref(),
            Some("https://example.com/v1")
        );
        let config = fs::read_to_string(codex_home.join("config.toml")).unwrap();
        assert!(!config.contains("openai_base_url"));
        assert!(config.contains("model = \"gpt-5.4\""));

        update_profile_base_url("chat", "  ").unwrap();

        let metadata = load_profile_metadata("chat", Some(&codex_home));
        assert_eq!(metadata.openai_base_url, None);
        let config = fs::read_to_string(codex_home.join("config.toml")).unwrap();
        assert!(!config.contains("openai_base_url"));
        assert!(config.contains("model = \"gpt-5.4\""));
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn update_profile_base_url_updates_current_root_config_for_active_api_key_profile() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("base-url-current");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        let profile_dir = codex_home.join("account_backup").join("api");
        fs::create_dir_all(&profile_dir).unwrap();
        fs::write(profile_dir.join("auth.json"), r#"{"auth_mode":"apikey"}"#).unwrap();
        fs::write(profile_dir.join("profile.json"), r#"{"folder_name":"api"}"#).unwrap();
        fs::write(get_current_profile_file(Some(&codex_home)), "api\n").unwrap();
        fs::write(codex_home.join("config.toml"), "model = \"gpt-5.4\"\n").unwrap();
        std::env::set_var("CODEX_HOME", &codex_home);

        update_profile_base_url("api", "https://example.com/v1").unwrap();

        let metadata = load_profile_metadata("api", Some(&codex_home));
        assert_eq!(
            metadata.openai_base_url.as_deref(),
            Some("https://example.com/v1")
        );
        let config = fs::read_to_string(codex_home.join("config.toml")).unwrap();
        assert!(config.contains("openai_base_url = \"https://example.com/v1\""));

        update_profile_base_url("api", "  ").unwrap();

        let metadata = load_profile_metadata("api", Some(&codex_home));
        assert_eq!(metadata.openai_base_url, None);
        let config = fs::read_to_string(codex_home.join("config.toml")).unwrap();
        assert!(!config.contains("openai_base_url"));
        assert!(config.contains("model = \"gpt-5.4\""));
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn add_profile_persists_optional_base_url() {
        let _guard = env_guard();
        let codex_home = temp_codex_home("add-profile-base-url");
        let original_codex_home = std::env::var_os("CODEX_HOME");
        fs::create_dir_all(codex_home.join("account_backup")).unwrap();
        std::env::set_var("CODEX_HOME", &codex_home);

        add_profile("api_new", Some("https://example.com/v1")).unwrap();

        let metadata = load_profile_metadata("api_new", Some(&codex_home));
        assert_eq!(
            metadata.openai_base_url.as_deref(),
            Some("https://example.com/v1")
        );
        let _ = fs::remove_dir_all(&codex_home);
        if let Some(path) = original_codex_home {
            std::env::set_var("CODEX_HOME", path);
        } else {
            std::env::remove_var("CODEX_HOME");
        }
    }

    #[test]
    fn restart_launches_exactly_once_after_verified_exit() {
        let mut stage = RestartStage::Lock;
        let mut exits = 0;
        let mut launches = 0;
        let result = restart_after_verified_exit(
            &mut stage,
            || {
                exits += 1;
                Ok(())
            },
            || {
                launches += 1;
                Ok("shell:AppsFolder\\OpenAI.Codex!App".to_string())
            },
            || Ok(()),
        )
        .unwrap();

        assert_eq!(exits, 1);
        assert_eq!(launches, 1);
        assert!(result.starts_with("shell:AppsFolder"));
        assert_eq!(stage, RestartStage::Done);
    }

    #[test]
    fn restart_never_launches_when_verified_exit_fails() {
        let mut stage = RestartStage::Lock;
        let mut launches = 0;
        let error = restart_after_verified_exit(
            &mut stage,
            || Err(AppError::new("APP_EXIT_FAILED", "still running")),
            || {
                launches += 1;
                Ok("unexpected".to_string())
            },
            || Ok(()),
        )
        .unwrap_err();

        assert_eq!(error.error_code, "APP_EXIT_FAILED");
        assert_eq!(launches, 0);
        assert_eq!(stage, RestartStage::Exit);
    }

    #[test]
    fn restart_reports_launch_failure_explicitly_without_retrying() {
        let mut stage = RestartStage::Lock;
        let mut launches = 0;
        let error = restart_after_verified_exit(
            &mut stage,
            || Ok(()),
            || {
                launches += 1;
                Err(AppError::new("OPEN_FAILED", "explorer spawn failed"))
            },
            || Ok(()),
        )
        .unwrap_err();

        assert_eq!(launches, 1);
        assert_eq!(error.error_code, "APP_RELAUNCH_FAILED");
        assert_eq!(error.message, "explorer spawn failed");
        assert_eq!(stage, RestartStage::Launch);
    }

    #[test]
    fn restart_reports_failure_when_managed_store_process_never_appears() {
        let mut stage = RestartStage::Lock;
        let mut launches = 0;
        let mut start_checks = 0;
        let error = restart_after_verified_exit(
            &mut stage,
            || Ok(()),
            || {
                launches += 1;
                Ok("shell target".to_string())
            },
            || {
                start_checks += 1;
                Err(AppError::new("APP_RELAUNCH_FAILED", "not observed"))
            },
        )
        .unwrap_err();

        assert_eq!(launches, 1);
        assert_eq!(start_checks, 1);
        assert_eq!(error.error_code, "APP_RELAUNCH_FAILED");
        assert_eq!(stage, RestartStage::Start);
    }
}
