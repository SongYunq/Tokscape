//! Antigravity 本地日志增量采集器骨架（使用 `rayon` 并发解析）。

use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};

use crate::cache::UsageCacheStore;
use crate::models::{ProviderSnapshot, UsageSource};

pub struct AgyCollector {
    pub brain_roots: Vec<PathBuf>,
    pub utc_offset_seconds: i64,
}

impl AgyCollector {
    pub fn new(brain_roots: Vec<PathBuf>, utc_offset_seconds: i64) -> Self {
        Self {
            brain_roots,
            utc_offset_seconds,
        }
    }

    /// 默认扫描路径（Windows 下对应 `%USERPROFILE%\.gemini\antigravity*\brain`）。
    pub fn default_brain_roots() -> Vec<PathBuf> {
        let Some(home) = std::env::var_os("USERPROFILE")
            .or_else(|| std::env::var_os("HOME"))
            .map(PathBuf::from)
        else {
            return Vec::new();
        };
        let gemini = home.join(".gemini");
        vec![
            gemini.join("antigravity").join("brain"),
            gemini.join("antigravity-cli").join("brain"),
            gemini.join("antigravity-ide").join("brain"),
        ]
    }

    /// 默认并发解析线程数（与 `rayon` 全局线程池对齐）。
    pub fn worker_count() -> usize {
        rayon::current_num_threads()
    }

    /// 打开正在被 Antigravity 写入的日志时，Windows 必须显式允许共享读/写/删除，避免文件锁冲突。
    pub fn open_shared_read(path: &Path) -> io::Result<File> {
        #[cfg(windows)]
        {
            use std::fs::OpenOptions;
            use std::os::windows::fs::OpenOptionsExt;

            const FILE_SHARE_READ: u32 = 0x0000_0001;
            const FILE_SHARE_WRITE: u32 = 0x0000_0002;
            const FILE_SHARE_DELETE: u32 = 0x0000_0004;

            OpenOptions::new()
                .read(true)
                .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
                .open(path)
        }
        #[cfg(not(windows))]
        {
            File::open(path)
        }
    }

    /// TODO(win-m1): 实现目录发现（按 `<conv_id>` 去重）、`(mtime_ms, file_size)` 增量比对、
    /// `rayon` 并行扫描与过期缓存清理。
    pub fn collect(&self, cache: &mut UsageCacheStore, _now_unix: f64) -> ProviderSnapshot {
        let _ = cache;
        ProviderSnapshot::empty(
            UsageSource::Agy,
            Some("Antigravity 采集器骨架待实现".to_string()),
        )
    }
}
