//! One JSON line per manual Codex restart, written next to the runtime CLI so a
//! failed "重启 Codex" leaves evidence of which binary ran, how far the
//! lifecycle got and whether package processes had to be force-terminated.

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::Path;
use std::time::Duration;

use serde::Serialize;

use crate::errors::AppResult;
use crate::platform::hooks::AppExitObservation;

use super::paths::utc_timestamp;

pub const RESTART_LOG_FILENAME: &str = "restart_log.jsonl";
pub const RESTART_LOG_ROTATED_FILENAME: &str = "restart_log.1.jsonl";
/// The live file rotates once it reaches this size, so the pair stays near 128 KiB.
const RESTART_LOG_MAX_BYTES: u64 = 64 * 1024;

/// The last lifecycle stage a restart entered.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RestartStage {
    Lock,
    Exit,
    Launch,
    Start,
    Done,
}

#[derive(Debug, Serialize)]
pub struct RestartRecord {
    ts: String,
    exe: String,
    version: &'static str,
    stage: RestartStage,
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error_code: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    app_was_running: bool,
    had_processes: bool,
    forced_termination: bool,
    elapsed_ms: u64,
}

impl RestartRecord {
    pub fn new(
        stage: RestartStage,
        observation: AppExitObservation,
        result: &AppResult<String>,
        elapsed: Duration,
    ) -> Self {
        let error = result.as_ref().err();
        Self {
            ts: utc_timestamp(),
            exe: std::env::current_exe()
                .map(|path| path.display().to_string())
                .unwrap_or_default(),
            version: env!("CARGO_PKG_VERSION"),
            stage,
            ok: result.is_ok(),
            error_code: error.map(|error| error.error_code),
            error: error.map(|error| error.message.clone()),
            app_was_running: observation.app_was_running,
            had_processes: observation.had_processes,
            forced_termination: observation.forced_termination,
            elapsed_ms: u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX),
        }
    }
}

/// Appends one record to `restart_log.jsonl` in the Windows runtime directory.
pub fn append_restart_record(runtime_dir: &Path, record: &RestartRecord) -> io::Result<()> {
    append_restart_record_with_limit(runtime_dir, record, RESTART_LOG_MAX_BYTES)
}

fn append_restart_record_with_limit(
    runtime_dir: &Path,
    record: &RestartRecord,
    max_bytes: u64,
) -> io::Result<()> {
    fs::create_dir_all(runtime_dir)?;
    let path = runtime_dir.join(RESTART_LOG_FILENAME);
    if fs::metadata(&path).is_ok_and(|metadata| metadata.len() >= max_bytes) {
        fs::rename(&path, runtime_dir.join(RESTART_LOG_ROTATED_FILENAME))?;
    }
    let mut line = serde_json::to_vec(record)?;
    line.push(b'\n');
    OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)?
        .write_all(&line)
}

#[cfg(test)]
mod tests {
    use super::{
        append_restart_record, append_restart_record_with_limit, RestartRecord, RestartStage,
        RESTART_LOG_FILENAME, RESTART_LOG_ROTATED_FILENAME,
    };
    use crate::errors::AppError;
    use crate::platform::hooks::AppExitObservation;
    use serde_json::Value;
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    fn temp_runtime_dir(name: &str) -> PathBuf {
        let unique = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("codex-switch-restart-log-{name}-{unique}"))
    }

    fn read_records(path: &Path) -> Vec<Value> {
        fs::read_to_string(path)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    fn succeeded(stage: RestartStage) -> RestartRecord {
        RestartRecord::new(
            stage,
            AppExitObservation::default(),
            &Ok("shell:AppsFolder\\OpenAI.Codex!App".to_string()),
            Duration::from_millis(5),
        )
    }

    #[test]
    fn restart_log_appends_one_json_line_per_attempt() {
        let runtime_dir = temp_runtime_dir("append");
        let forced_exit = AppExitObservation {
            app_was_running: true,
            had_processes: true,
            forced_termination: true,
        };
        let failed = RestartRecord::new(
            RestartStage::Exit,
            forced_exit,
            &Err(AppError::new(
                "APP_EXIT_COMMAND_FAILED",
                "Failed to terminate verified Codex Store process 15528: 5",
            )),
            Duration::from_millis(2400),
        );

        append_restart_record(&runtime_dir, &failed).unwrap();
        append_restart_record(&runtime_dir, &succeeded(RestartStage::Done)).unwrap();

        let records = read_records(&runtime_dir.join(RESTART_LOG_FILENAME));
        assert_eq!(records.len(), 2);
        assert_eq!(records[0]["stage"], "exit");
        assert_eq!(records[0]["ok"], false);
        assert_eq!(records[0]["error_code"], "APP_EXIT_COMMAND_FAILED");
        assert_eq!(records[0]["forced_termination"], true);
        assert_eq!(records[0]["elapsed_ms"], 2400);
        assert_eq!(records[0]["version"], env!("CARGO_PKG_VERSION"));
        assert!(records[0]["exe"].as_str().is_some_and(|exe| !exe.is_empty()));
        assert_eq!(records[1]["stage"], "done");
        assert_eq!(records[1]["ok"], true);
        assert_eq!(records[1]["forced_termination"], false);
        assert!(records[1].get("error_code").is_none());
        assert!(records[1].get("error").is_none());
        fs::remove_dir_all(&runtime_dir).unwrap();
    }

    #[test]
    fn restart_log_rotates_the_live_file_once_it_reaches_the_limit() {
        let runtime_dir = temp_runtime_dir("rotate");
        for stage in [RestartStage::Lock, RestartStage::Launch, RestartStage::Start] {
            append_restart_record_with_limit(&runtime_dir, &succeeded(stage), 1).unwrap();
        }

        // With a 1-byte limit every append after the first rotates, so the
        // rotated file keeps only the previous record.
        let rotated = read_records(&runtime_dir.join(RESTART_LOG_ROTATED_FILENAME));
        let live = read_records(&runtime_dir.join(RESTART_LOG_FILENAME));
        assert_eq!(rotated.len(), 1);
        assert_eq!(rotated[0]["stage"], "launch");
        assert_eq!(live.len(), 1);
        assert_eq!(live[0]["stage"], "start");
        fs::remove_dir_all(&runtime_dir).unwrap();
    }
}
