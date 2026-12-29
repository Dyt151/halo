//! FTS5（trigram）+ 短词 LIKE 查询构造：根据 `HistoryQuery` 生成 SQL 与绑定参数。

use rusqlite::types::Value;

use super::super::clipboard::types::HistoryQuery;

/// 将用户关键词转成安全的 FTS5 MATCH 查询串（每个词双引号包裹，隐式 AND，并过滤 `\0`）。
pub fn fts_query(keyword: &str) -> String {
    keyword
        .split_whitespace()
        .map(|term| term.replace('\0', ""))
        .filter(|term| !term.is_empty())
        .map(|term| format!("\"{}\"", term.replace('"', "\"\"")))
        .collect::<Vec<_>>()
        .join(" ")
}

/// 转义 SQLite `LIKE ... ESCAPE '\'` 里的通配符，构造 `%escaped%`。
fn like_pattern(term: &str) -> String {
    let mut out = String::with_capacity(term.len() + 4);
    out.push('%');
    for ch in term.chars() {
        if ch == '\0' {
            continue;
        }
        if matches!(ch, '\\' | '%' | '_') {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('%');
    out
}

/// 构造历史查询语句与参数。
///
/// `clips_fts` 使用 `trigram` 分词器：
/// - 长度 ≥ 3 个字符的词走 FTS5 `MATCH`，支持中英文任意子串检索；
/// - 长度 1–2 个字符的短词（trigram 索引不覆盖）自动降级为 `LIKE` 子串匹配，
///   避免搜「你好」「风电」「AI」这类高频短词返回空列表。
///
/// 返回 `(sql, params)`，sql 以 `SELECT` 开头（调用方负责追加排序/分页）。
pub fn build_query(q: &HistoryQuery) -> (String, Vec<Value>) {
    let mut sql = String::from(
        "SELECT id, content_type, content, preview, source_app, created_at, \
         last_used_at, pinned, favorite, sensitive, size_bytes, hash, sync_state, \
         source_app_icon, tag \
         FROM clips c",
    );
    let mut wheres: Vec<String> = Vec::new();
    let mut params: Vec<Value> = Vec::new();

    if let Some(keyword) = q.keyword.as_deref().map(str::trim) {
        let cleaned = keyword.replace('\0', "");
        if !cleaned.is_empty() {
            let mut fts_terms = Vec::new();
            let mut short_terms = Vec::new();
            for term in cleaned.split_whitespace() {
                if term.chars().count() >= 3 {
                    fts_terms.push(term);
                } else {
                    short_terms.push(term);
                }
            }
            if !fts_terms.is_empty() {
                let fts = fts_query(&fts_terms.join(" "));
                if !fts.is_empty() {
                    wheres.push(
                        "c.id IN (SELECT rowid FROM clips_fts WHERE clips_fts MATCH ?)".into(),
                    );
                    params.push(Value::Text(fts));
                }
            }
            for short in short_terms {
                let pat = like_pattern(short);
                wheres.push(
                    "(c.preview LIKE ? ESCAPE '\\' OR c.search_text LIKE ? ESCAPE '\\')".into(),
                );
                params.push(Value::Text(pat.clone()));
                params.push(Value::Text(pat));
            }
        }
    }

    if let Some(ct) = q.content_type {
        wheres.push("c.content_type = ?".into());
        params.push(Value::Text(ct.as_str().to_string()));
    }

    if q.pinned_only {
        wheres.push("c.pinned = 1".into());
    }

    if q.favorite_only {
        wheres.push("c.favorite = 1".into());
    }

    if let Some(tag) = q.tag.as_deref() {
        wheres.push("c.tag = ?".into());
        params.push(Value::Text(tag.to_string()));
    }

    if !wheres.is_empty() {
        sql.push_str(" WHERE ");
        sql.push_str(&wheres.join(" AND "));
    }

    (sql, params)
}
