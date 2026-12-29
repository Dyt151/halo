//! 配置服务：从 SQLite `config` 表读取/写入，缺省回退默认值。

pub mod settings;

use std::sync::{Arc, Mutex, RwLock};

use crate::error::{AppError, CommandResult};
use crate::lock_ext::{LockExt, RwLockExt};
use rusqlite::OptionalExtension;
use settings::Config;

const CONFIG_KEY: &str = "app_config";
const MIGRATION_MARKER_KEY: &str = "migrated_v6_defaults";
/// v8：状态栏面板新增网络/蓝牙，旧配置的模块列表里补齐这两项（只跑一次，
/// 用户之后自己取消勾选不会被加回来）。
const STATUSBAR_NETWORK_MARKER_KEY: &str = "migrated_v8_statusbar_network";

/// v6 一次性默认值迁移：旧默认「唤起面板 Control+C」「敏感策略 ignore」改成新默认
/// （Control+Option+C / mask）。只在标记键不存在时执行一次。
fn migrate_user_defaults(
    conn: &rusqlite::Connection,
    config: &mut Config,
) -> Result<bool, rusqlite::Error> {
    let mut changed = false;

    if !marker_set(conn, MIGRATION_MARKER_KEY)? {
        if config.hotkeys.toggle == "Control+C" {
            config.hotkeys.toggle = settings::default_toggle_hotkey();
            changed = true;
        }
        if config.sensitivity == settings::SensitivityPolicy::Ignore {
            config.sensitivity = settings::SensitivityPolicy::Mask;
            changed = true;
        }
        if changed {
            persist_config(conn, config)?;
        }
        set_marker(conn, MIGRATION_MARKER_KEY)?;
    }

    if !marker_set(conn, STATUSBAR_NETWORK_MARKER_KEY)? {
        // 空列表视为用户主动清空，不硬塞新模块。
        if !config.statusbar.sections.is_empty() {
            let mut sections = Vec::with_capacity(config.statusbar.sections.len() + 2);
            let mut inserted = false;
            for id in &config.statusbar.sections {
                sections.push(id.clone());
                if !inserted && id == "battery" {
                    sections.push("network".to_string());
                    sections.push("bluetooth".to_string());
                    inserted = true;
                }
            }
            if !inserted {
                sections.splice(0..0, ["network".to_string(), "bluetooth".to_string()]);
            }
            let mut seen = std::collections::HashSet::new();
            sections.retain(|id| seen.insert(id.clone()));
            if sections != config.statusbar.sections {
                config.statusbar.sections = sections;
                config.statusbar.normalize();
                persist_config(conn, config)?;
                changed = true;
            }
        }
        set_marker(conn, STATUSBAR_NETWORK_MARKER_KEY)?;
    }

    Ok(changed)
}

/// 一次性迁移标记键是否存在。
fn marker_set(conn: &rusqlite::Connection, key: &str) -> Result<bool, rusqlite::Error> {
    Ok(conn
        .query_row("SELECT value FROM config WHERE key = ?1", [key], |r| {
            r.get::<_, String>(0)
        })
        .optional()?
        .is_some())
}

fn set_marker(conn: &rusqlite::Connection, key: &str) -> Result<(), rusqlite::Error> {
    conn.execute(
        "INSERT INTO config (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        rusqlite::params![key, "1"],
    )?;
    Ok(())
}

fn persist_config(conn: &rusqlite::Connection, config: &Config) -> Result<(), rusqlite::Error> {
    let json = serde_json::to_string(config).map_err(|_| {
        rusqlite::Error::FromSqlConversionFailure(
            0,
            rusqlite::types::Type::Text,
            Box::new(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "serialize migrated config",
            )),
        )
    })?;
    conn.execute(
        "INSERT INTO config (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        rusqlite::params![CONFIG_KEY, json],
    )?;
    Ok(())
}

/// 配置服务。内部以读写锁缓存当前配置，写操作同时落库。
#[derive(Clone)]
pub struct ConfigService {
    db: Arc<Mutex<rusqlite::Connection>>,
    cache: Arc<RwLock<Config>>,
    /// 写串行化锁：`patch` 是「读-改-写」，两个并发 patch（例如托盘切监控与
    /// 设置页改字号同时发生）不加锁会互相丢改动（评审 F3）。
    write_lock: Arc<Mutex<()>>,
}

impl ConfigService {
    /// 使用共享数据库连接构建（与其他服务共享同一连接）。
    pub fn new(db: Arc<Mutex<rusqlite::Connection>>) -> Self {
        // 从库中加载配置，失败则使用默认值。
        //
        // 不能默默吞掉失败：默认值会让快捷键/主题/容量全部回到出厂状态，
        // 用户只会看到「我的设置被重置了」而不知道原因。这里是唯一的诊断入口。
        let loaded = match Self::load_from_db(&db) {
            Ok(config) => config,
            Err(e) => {
                tracing::error!(
                    "读取配置失败，本次启动使用默认配置（库里的原值未被覆盖，改任意设置后会重写）：{e}"
                );
                Config::default()
            }
        };
        let cache = Arc::new(RwLock::new(loaded));
        Self {
            db,
            cache,
            write_lock: Arc::new(Mutex::new(())),
        }
    }

    fn load_from_db(db: &Arc<Mutex<rusqlite::Connection>>) -> Result<Config, rusqlite::Error> {
        let conn = db.lock_ok();
        let row: Option<String> = conn
            .query_row(
                "SELECT value FROM config WHERE key = ?1",
                [CONFIG_KEY],
                |r| r.get(0),
            )
            .optional()?;
        match row {
            Some(json) => {
                let value: serde_json::Value = serde_json::from_str(&json).map_err(|_| {
                    rusqlite::Error::FromSqlConversionFailure(
                        0,
                        rusqlite::types::Type::Text,
                        Box::new(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "invalid config json",
                        )),
                    )
                })?;
                let mut config: Config = serde_json::from_value(value).map_err(|_| {
                    rusqlite::Error::FromSqlConversionFailure(
                        0,
                        rusqlite::types::Type::Text,
                        Box::new(std::io::Error::new(
                            std::io::ErrorKind::InvalidData,
                            "invalid config json",
                        )),
                    )
                })?;
                // 旧版配置（环形动作存的是格式名、JPG 质量是全局字段）在这里
                // 一次性升级到预设模型，保证后面的代码只需认识 preset id。
                config.migrate();
                migrate_user_defaults(&conn, &mut config)?;
                Ok(config)
            }
            // 首次启动或本地库被删重建时：若 iCloud 散件库里存有 `vault/config.json`，
            // 第一时间恢复用户的真实配置（横排卡片布局、快捷键、高度、状态栏等），避免退回出厂默认。
            None => {
                #[cfg(not(test))]
                if let Some(mut cloud_cfg) = crate::core::icloud::load_vault_config() {
                    cloud_cfg.migrate();
                    let _ = persist_config(&conn, &cloud_cfg);
                    // 云端恢复的配置是用户现行设置，一次性迁移不该再改它：落标记。
                    let _ = set_marker(&conn, MIGRATION_MARKER_KEY);
                    let _ = set_marker(&conn, STATUSBAR_NETWORK_MARKER_KEY);
                    tracing::info!("本地配置为空，已自动从 iCloud 散件库恢复用户配置");
                    return Ok(cloud_cfg);
                }
                let mut config = Config::default();
                config.migrate();
                // 新装即落迁移标记：否则用户日后主动选旧默认值（Control+C / ignore），
                // 下次启动会被一次性迁移当成旧配置改掉。
                set_marker(&conn, MIGRATION_MARKER_KEY)?;
                set_marker(&conn, STATUSBAR_NETWORK_MARKER_KEY)?;
                Ok(config)
            }
        }
    }

    /// 读取当前配置（克隆副本）。
    pub fn get(&self) -> Config {
        self.cache.read_ok().clone()
    }

    /// 写入整份配置（落库 + 更新缓存）。
    pub fn save(&self, config: Config) -> CommandResult<Config> {
        let _guard = self.write_lock.lock_ok();
        self.save_inner(config, true)
    }

    /// 仅落本地库与缓存（供从 iCloud 拉取远端 `vault/config.json` 时使用，避免回写死循环）。
    pub fn save_local_only(&self, config: Config) -> CommandResult<Config> {
        let _guard = self.write_lock.lock_ok();
        self.save_inner(config, false)
    }

    fn save_inner(&self, config: Config, sync_cloud: bool) -> CommandResult<Config> {
        // 前端 patch 的 `ring` 子块可能来自旧缓存（格式 id / 旧的 jpeg_quality），
        // 落库前统一过一遍迁移，避免老字段又写回库里。
        let mut config = config;
        config.migrate();
        let json = serde_json::to_string(&config)?;
        {
            let conn = self.db.lock_ok();
            conn.execute(
                "INSERT INTO config (key, value) VALUES (?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                rusqlite::params![CONFIG_KEY, json],
            )?;
        }
        *self.cache.write_ok() = config.clone();
        #[cfg(not(test))]
        if sync_cloud && config.icloud_sync_enabled {
            crate::core::icloud::sync_config_to_vault(&config);
        }
        let _ = sync_cloud;
        Ok(config)
    }

    /// 部分更新：递归合并对象字段（前端或系统设置面板可只传要改的嵌套字段，如
    /// `{"hotkeys": {"screenshot": "Command+Shift+A"}}` 或 `{"statusbar": {"glyph_colored": false}}`），
    /// 不会覆盖同级其它字段；数组与标量仍整值替换。
    ///
    /// 「读-合并-写」全程持写锁，避免两处同时 patch 时后写覆盖先写（评审 F3）。
    pub fn patch(&self, patch: serde_json::Value) -> CommandResult<Config> {
        fn deep_merge(dst: &mut serde_json::Value, src: serde_json::Value) {
            match (dst, src) {
                (serde_json::Value::Object(dst_map), serde_json::Value::Object(src_map)) => {
                    for (k, v) in src_map {
                        match dst_map.get_mut(&k) {
                            Some(existing) if existing.is_object() && v.is_object() => {
                                deep_merge(existing, v);
                            }
                            _ => {
                                dst_map.insert(k, v);
                            }
                        }
                    }
                }
                (dst_slot, src_val) => {
                    *dst_slot = src_val;
                }
            }
        }

        let _guard = self.write_lock.lock_ok();
        let current = self.get();
        let mut merged = serde_json::to_value(&current)?;
        deep_merge(&mut merged, patch);
        let config: Config = serde_json::from_value(merged)
            .map_err(|e| AppError::with_details(5001, "配置项不合法", e.to_string()))?;
        self.save_inner(config, true)
    }

    /// 更新同步配置子块。
    pub fn set_sync_config(&self, sync: settings::SyncConfig) -> CommandResult<Config> {
        let _guard = self.write_lock.lock_ok();
        let mut cfg = self.get();
        cfg.sync = sync;
        self.save_inner(cfg, true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn memory_db() -> rusqlite::Connection {
        let conn = rusqlite::Connection::open_in_memory().expect("memory db");
        conn.execute_batch("CREATE TABLE config (key TEXT PRIMARY KEY, value TEXT NOT NULL);")
            .expect("create config table");
        conn
    }

    /// v8 只把网络/蓝牙并进旧列表一次；用户之后取消勾选不会被加回来。
    #[test]
    fn v8_adds_network_and_bluetooth_once() {
        let conn = memory_db();
        let mut config = Config::default();
        config.migrate();
        config.statusbar.sections = vec![
            "battery".into(),
            "volume".into(),
            "audio_input".into(),
            "input_source".into(),
        ];

        assert!(migrate_user_defaults(&conn, &mut config).expect("v8 迁移"));
        assert_eq!(
            config.statusbar.sections,
            vec![
                "battery".to_string(),
                "network".to_string(),
                "bluetooth".to_string(),
                "volume".to_string(),
                "audio_input".to_string(),
                "input_source".to_string(),
            ]
        );

        config.statusbar.sections.retain(|id| id != "bluetooth");
        assert!(!migrate_user_defaults(&conn, &mut config).expect("第二次迁移"));
        assert!(!config.statusbar.sections.iter().any(|id| id == "bluetooth"));
    }

    /// 系统设置面板只推嵌套子字段时，不得把同级其它字段重置成默认值。
    #[test]
    fn patch_deep_merges_nested_hotkeys_and_statusbar() {
        let db = Arc::new(Mutex::new(memory_db()));
        let svc = ConfigService::new(db);
        let first = svc
            .patch(serde_json::json!({
                "hotkeys": { "toggle": "Command+Shift+V", "screenshot": "Option+A" },
                "statusbar": { "glyph_colored": false, "glyph_center": "wifi" }
            }))
            .expect("first patch");
        assert_eq!(first.hotkeys.toggle, "Command+Shift+V");
        assert_eq!(first.hotkeys.screenshot, "Option+A");
        assert!(!first.statusbar.glyph_colored);
        assert_eq!(first.statusbar.glyph_center, "wifi");

        let second = svc
            .patch(serde_json::json!({
                "hotkeys": { "screenshot": "Command+Shift+A" },
                "statusbar": { "enabled": true }
            }))
            .expect("partial nested patch");
        assert_eq!(second.hotkeys.toggle, "Command+Shift+V");
        assert_eq!(second.hotkeys.screenshot, "Command+Shift+A");
        assert!(!second.statusbar.glyph_colored);
        assert_eq!(second.statusbar.glyph_center, "wifi");
    }
}
