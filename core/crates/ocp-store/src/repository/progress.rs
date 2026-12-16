//! Session-local progress, confirmation/revision barriers and projection updates.
//! Native hosts execute disk effects between beginFinal and finishFinal.
use super::*;

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Record {
    item: Value,
    recorded_at: f64,
    confirmed_at: Option<f64>,
    #[serde(default)]
    completed: bool,
    #[serde(default)]
    revision: u64,
}
impl Record {
    fn protects(&self, started: f64) -> bool {
        self.confirmed_at.is_none_or(|t| started <= t)
    }
}

/// Swift `Date` 在 `JSONEncoder` 默认策略下编码成「2001-01-01 起秒数」；
/// `lastPlayedAt` 则是服务端 ISO8601。比较前先把两者换算到同一个时间基准。
const SWIFT_REFERENCE_DATE_UNIX_OFFSET: f64 = 978_307_200.0;
/// 本地与服务端的时钟偏差容忍；只有明显更晚的 LastPlayedDate 才算新播放。
const SERVER_CLOCK_TOLERANCE_SECONDS: f64 = 30.0;
/// 未确认的本地末次进度最多保护一天；服务端长期不能同位置回读时，不能再
/// 永久压住别的客户端后写入的进度。
const UNCONFIRMED_PROTECTION_TTL_SECONDS: f64 = 24.0 * 60.0 * 60.0;

fn server_played_unix_seconds(state: &Value) -> Option<f64> {
    let raw = state.get("lastPlayedAt")?.as_str()?;
    let parsed = chrono::DateTime::parse_from_rfc3339(raw).ok()?;
    Some(parsed.timestamp() as f64 + f64::from(parsed.timestamp_subsec_nanos()) / 1_000_000_000.0)
}

fn remote_played_after_local(state: &Value, recorded_at: f64) -> bool {
    server_played_unix_seconds(state).is_some_and(|unix| {
        unix - SWIFT_REFERENCE_DATE_UNIX_OFFSET > recorded_at + SERVER_CLOCK_TOLERANCE_SECONDS
    })
}

/// 按请求发起时刻判断过期，避免超时回包本身按“处理时刻”取得接管资格。
fn unconfirmed_expired(record: &Record, request_started: f64) -> bool {
    record.confirmed_at.is_none()
        && request_started - record.recorded_at >= UNCONFIRMED_PROTECTION_TTL_SECONDS
}

#[derive(Default)]
pub(super) struct Session {
    records: HashMap<String, Record>,
    shutdown: bool,
    revision: u64,
}
fn id(item: &Value) -> Result<String, String> {
    item["id"]
        .as_str()
        .map(|s| s.nfc().collect())
        .ok_or("item id required".into())
}
fn clock(v: &Value, field: &str) -> Result<f64, String> {
    v[field]
        .as_f64()
        .filter(|x| x.is_finite())
        .ok_or_else(|| format!("finite {field} required"))
}
fn array(v: &Value, field: &str) -> Result<Vec<Value>, String> {
    let values = v[field]
        .as_array()
        .ok_or_else(|| format!("{field} array required"))?;
    for item in values {
        id(item)?;
    }
    Ok(values.clone())
}
fn boolean(v: &Value, field: &str) -> Result<bool, String> {
    v[field]
        .as_bool()
        .ok_or_else(|| format!("boolean {field} required"))
}
fn validate_state(v: &Value) -> Result<(), String> {
    boolean(v, "played")?;
    clock(v, "percentage")?;
    clock(v, "positionSeconds")?;
    if !v["unplayedCount"].is_null() && v["unplayedCount"].as_i64().is_none() {
        return Err("unplayedCount must be Int64".into());
    }
    Ok(())
}
fn get(repo: &mut Repository, bucket: &str, key: &Value) -> Value {
    repo.call(
        "get",
        &json!({"bucket":bucket,"payloadJSON":json!({"key":key}).to_string()}),
    )
    .unwrap()
}
fn put(repo: &mut Repository, bucket: &str, key: &Value, entry: Value) {
    repo.call(
        "put",
        &json!({"bucket":bucket,"payloadJSON":json!({"key":key,"entry":entry}).to_string()}),
    )
    .unwrap();
}
fn next_revision(repo: &mut Repository) -> Result<u64, String> {
    let next = repo
        .progress
        .revision
        .checked_add(1)
        .ok_or("progress revision exhausted")?;
    repo.progress.revision = next;
    Ok(next)
}
pub(super) fn merged(repo: &Repository, values: Vec<Value>, started: f64) -> Vec<Value> {
    values
        .into_iter()
        .map(|mut item| {
            if let Some(p) = repo.progress.records.get(&id(&item).unwrap()).filter(|p| {
                let expired = p.confirmed_at.is_none()
                    && started - p.recorded_at >= UNCONFIRMED_PROTECTION_TTL_SECONDS;
                (p.protects(started) && !expired) || !item["playState"].is_object()
            }) {
                item["playState"] = p.item["playState"].clone();
            }
            item
        })
        .collect()
}
pub(super) fn filter_resume(repo: &Repository, values: &mut Vec<Value>) {
    values.retain(|i| {
        !repo
            .progress
            .records
            .get(&id(i).unwrap())
            .is_some_and(|p| p.completed)
    });
}
fn playback_state(position: f64, duration: Option<f64>, played: bool, previous: &Value) -> Value {
    let percentage = if let Some(d) = duration.filter(|d| *d > 0.0) {
        (position / d).clamp(0.0, 1.0)
    } else if played {
        1.0
    } else {
        previous["percentage"].as_f64().unwrap_or(0.0)
    };
    let mut result = json!({"played":played,"percentage":percentage,"positionSeconds":position});
    if !previous["unplayedCount"].is_null() {
        result["unplayedCount"] = previous["unplayedCount"].clone();
    }
    result
}
fn is_valid_resume_item(item: &Value) -> bool {
    item["id"].as_str().is_some_and(|s| !s.is_empty())
        && item["name"].as_str().is_some_and(|s| !s.is_empty())
        && item["kind"].as_str().is_some_and(|s| !s.is_empty())
}
fn remove_matching(items: &mut Value, item_id: &str) -> bool {
    if let Some(items) = items.as_array_mut() {
        let before = items.len();
        items.retain(|i| id(i).map(|v| v != item_id).unwrap_or(true));
        return items.len() != before;
    }
    false
}
fn update_first(items: &mut Value, item_id: &str, state: &Value) -> bool {
    if let Some(items) = items.as_array_mut() {
        if let Some(item) = items
            .iter_mut()
            .find(|i| id(i).is_ok_and(|id| id == item_id))
        {
            item["playState"] = state.clone();
            return true;
        }
    }
    false
}
// Projection storage is deliberately generic. A progress operation requires
// complete media projections, so validate them before touching recency or state.
fn validate_items(items: &Value) -> Result<(), String> {
    for item in items
        .as_array()
        .ok_or("projection items must be an array")?
    {
        id(item)?;
    }
    Ok(())
}
fn validate_projections(repo: &Repository) -> Result<(), String> {
    for (bucket, entries) in &repo.buckets {
        for (_, entry) in entries.values.values() {
            let value = &entry["value"];
            match bucket.as_str() {
                "items" => {
                    id(value)?;
                }
                "details" => {
                    id(&value["item"])?;
                    validate_items(&value["episodes"])?;
                }
                "episodes" => {
                    validate_items(value)?;
                }
                "pages" => {
                    validate_items(&value["items"])?;
                }
                "home" => {
                    for rail in ["resume", "nextUp", "latest"] {
                        validate_items(&value[rail])?;
                    }
                }
                _ => return Err("invalid projection bucket".into()),
            }
        }
    }
    Ok(())
}
fn apply(
    repo: &mut Repository,
    item_id: &str,
    state: &Value,
    persist: bool,
    now: f64,
) -> Result<Value, String> {
    if repo.progress.shutdown {
        return Ok(json!({"applied":false}));
    }
    validate_projections(repo)?;
    let lookup: String = item_id.nfc().collect();
    let key = json!(item_id);
    let entry = get(repo, "items", &key);
    let mut fallback = if entry.is_object() {
        entry["value"].clone()
    } else {
        repo.progress
            .records
            .get(&lookup)
            .map(|p| p.item.clone())
            .unwrap_or_else(
                || json!({"id":item_id,"name":item_id,"kind":"other","genres":[],"cast":[]}),
            )
    };
    fallback["playState"] = state.clone();
    if persist {
        let revision = next_revision(repo)?;
        repo.progress.records.insert(
            lookup.clone(),
            Record {
                item: fallback.clone(),
                recorded_at: now,
                confirmed_at: Some(now),
                completed: false,
                revision,
            },
        );
    }
    if entry.is_object() {
        put(
            repo,
            "items",
            &key,
            json!({"value":fallback,"fetchedAt":now}),
        );
    }
    let mut entry = get(repo, "details", &key);
    if entry.is_object() {
        entry["value"]["item"]["playState"] = state.clone();
        entry["fetchedAt"] = json!(now);
        put(repo, "details", &key, entry);
    }
    for bucket in ["details", "episodes", "pages"] {
        let rows = repo.call("all", &json!({"bucket":bucket})).unwrap();
        for row in rows.as_array().unwrap() {
            let mut entry = row["entry"].clone();
            let items = match bucket {
                "details" => &mut entry["value"]["episodes"],
                "pages" => &mut entry["value"]["items"],
                _ => &mut entry["value"],
            };
            if update_first(items, &lookup, state) {
                entry["fetchedAt"] = json!(now);
                put(repo, bucket, &row["key"], entry);
            }
        }
    }
    let mut entry = get(repo, "home", &json!("home"));
    if entry.is_object() {
        for rail in ["resume", "nextUp", "latest"] {
            update_first(&mut entry["value"][rail], &lookup, state);
        }
        if let Some(resume) = entry["value"]["resume"].as_array_mut() {
            filter_resume(repo, resume);
        }
        entry["fetchedAt"] = json!(now);
        put(repo, "home", &json!("home"), entry);
    }
    Ok(json!({"applied":true,"fallbackItem":fallback}))
}

pub(super) fn call(repo: &mut Repository, method: &str, args: &Value) -> Result<Value, String> {
    let v: Value = if let Some(raw) = args["payloadJSON"].as_str() {
        serde_json::from_str(raw).map_err(|e| e.to_string())?
    } else {
        args.clone()
    };
    if !v.is_object() {
        return Err("progress arguments must be an object".into());
    }
    match method {
        "lifecycle" => Ok(json!(repo.progress.shutdown)),
        "stats" => Ok(
            json!({"shutdown":repo.progress.shutdown,"records":repo.progress.records.values().collect::<Vec<_>>()}),
        ),
        "shutdown" | "invalidate" => {
            let discard = if method == "invalidate" {
                boolean(&v, "discardLocalProgress")?
            } else {
                false
            };
            if method == "shutdown" {
                repo.progress.shutdown = true;
            }
            if discard {
                repo.progress.records.clear();
            }
            repo.call("clear", &json!({}))
        }
        "merge" | "filterResume" => {
            let items = array(&v, "items")?;
            if method == "merge" {
                Ok(json!(merged(repo, items, clock(&v, "requestStartedAt")?)))
            } else {
                let mut items = items;
                filter_resume(repo, &mut items);
                Ok(json!(items))
            }
        }
        "incoming" => {
            let incoming = array(&v, "incoming")?;
            let values = array(&v, "merged")?;
            let started = clock(&v, "requestStartedAt")?;
            let now = clock(&v, "now")?;
            if !repo.progress.shutdown
                && incoming
                    .iter()
                    .any(|i| repo.progress.records.contains_key(&id(i).unwrap()))
            {
                validate_projections(repo)?;
            }
            let mut state_updates = Vec::new();
            for remote in incoming {
                let item_id = id(&remote)?;
                if let Some(p) = repo.progress.records.get_mut(&item_id) {
                    let previous = p.item["playState"].clone();
                    // 远端 LastPlayedDate 晚于本地写入，说明本地停播之后又发生了
                    // 新的播放行为（典型是另一台设备继续看）；或未确认记录已过期。
                    // 这两种情况不能再等一个可能永远不会到来的“同位置回读”。
                    let trust_remote = p.confirmed_at.is_none()
                        && started >= p.recorded_at
                        && (remote_played_after_local(&remote["playState"], p.recorded_at)
                            || unconfirmed_expired(p, started));
                    if (!p.protects(started) || trust_remote) && remote["playState"].is_object() {
                        let local_position = p.item["playState"]["positionSeconds"].as_f64();
                        let remote_position = remote["playState"]["positionSeconds"].as_f64();
                        let replayed = local_position
                            .zip(remote_position)
                            .is_some_and(|(l, r)| r < l - 2.0 || (l == 0.0 && r > 0.0));
                        let cleared_completion =
                            remote["playState"]["played"] == true && remote_position == Some(0.0);
                        if replayed
                            && remote["playState"]["percentage"]
                                .as_f64()
                                .is_some_and(|p| p < 1.0)
                            && !cleared_completion
                        {
                            p.completed = false;
                        }
                        p.item["playState"] = remote["playState"].clone();
                        if trust_remote {
                            p.confirmed_at = Some(now);
                        }
                    }
                    let local = &p.item["playState"];
                    let state = &remote["playState"];
                    if p.confirmed_at.is_none()
                        && started >= p.recorded_at
                        && local.is_object()
                        && state.is_object()
                    {
                        let same = local["played"] == state["played"]
                            && local["positionSeconds"]
                                .as_f64()
                                .zip(state["positionSeconds"].as_f64())
                                .is_some_and(|(a, b)| (a - b).abs() < 1.0);
                        let finished = p.completed && state["played"] == true;
                        if same || finished {
                            if finished {
                                p.item["playState"] = state.clone();
                            }
                            p.confirmed_at = Some(now);
                        }
                    }
                    if p.item["playState"] != previous {
                        state_updates.push((item_id, p.item["playState"].clone()));
                    }
                }
            }
            for (item_id, state) in state_updates {
                apply(repo, &item_id, &state, false, now)?;
            }
            let mut values = merged(repo, values, started);
            if v["rail"] == "resume" {
                filter_resume(repo, &mut values);
                let ids: std::collections::HashSet<_> =
                    values.iter().map(|i| id(i).unwrap()).collect();
                let mut missing: Vec<_> = repo
                    .progress
                    .records
                    .values()
                    .filter(|p| {
                        !p.completed
                            && p.protects(started)
                            && !unconfirmed_expired(p, started)
                            && is_valid_resume_item(&p.item)
                            && !ids.contains(&id(&p.item).unwrap())
                            && (p.item["playState"]["played"] == false || p.confirmed_at.is_none())
                            && p.item["playState"]["positionSeconds"]
                                .as_f64()
                                .unwrap_or(0.0)
                                > 0.0
                    })
                    .cloned()
                    .collect();
                missing.sort_by(|a, b| {
                    b.recorded_at
                        .total_cmp(&a.recorded_at)
                        .then_with(|| id(&a.item).unwrap().cmp(&id(&b.item).unwrap()))
                });
                for p in missing {
                    let entry = get(repo, "items", &p.item["id"]);
                    let mut item = if entry.is_object() {
                        entry["value"].clone()
                    } else {
                        p.item.clone()
                    };
                    item["playState"] = p.item["playState"].clone();
                    values.push(item);
                }
            }
            Ok(json!(values))
        }
        "apply" => {
            id(&json!({"id":v["itemID"]}))?;
            validate_state(&v["state"])?;
            let now = clock(&v, "now")?;
            let persist = boolean(&v, "persistToStore")?;
            apply(
                repo,
                v["itemID"].as_str().unwrap(),
                &v["state"],
                persist,
                now,
            )
        }
        "playbackState" | "beginFinal" => {
            let item_id = if method == "beginFinal" {
                id(&v["item"])?
            } else {
                id(&json!({"id":v["itemID"]}))?
            };
            let position = clock(&v, "positionSeconds")?;
            let duration = if v["durationSeconds"].is_null() {
                None
            } else {
                Some(clock(&v, "durationSeconds")?)
            };
            let timestamp = if method == "beginFinal" {
                Some(clock(&v, "recordedAt")?)
            } else {
                None
            };
            let played = if method == "playbackState" {
                Some(boolean(&v, "played")?)
            } else {
                None
            };
            if timestamp.is_some_and(|t| {
                repo.progress
                    .records
                    .get(&item_id)
                    .is_some_and(|p| p.recorded_at > t)
            }) {
                return Ok(json!({"accepted":false}));
            }
            let key = if method == "beginFinal" {
                &v["item"]["id"]
            } else {
                &v["itemID"]
            };
            let cached = get(repo, "items", key);
            let mut previous = cached["value"]["playState"].clone();
            if method == "beginFinal" && previous.is_null() {
                previous = repo
                    .progress
                    .records
                    .get(&item_id)
                    .map(|p| p.item["playState"].clone())
                    .filter(|p| !p.is_null())
                    .unwrap_or_else(|| v["item"]["playState"].clone());
            }
            let state = playback_state(
                position,
                duration,
                played.unwrap_or_else(|| previous["played"].as_bool().unwrap_or(false)),
                &previous,
            );
            if let Some(recorded_at) = timestamp {
                let revision = next_revision(repo)?;
                let mut item = v["item"].clone();
                item["playState"] = state.clone();
                repo.progress.records.insert(
                    item_id,
                    Record {
                        item,
                        recorded_at,
                        confirmed_at: None,
                        completed: duration
                            .is_some_and(|d| d > 0.0 && position >= (d - 2.0).max(0.0)),
                        revision,
                    },
                );
                Ok(json!({"accepted":true,"revision":revision,"state":state}))
            } else {
                Ok(state)
            }
        }
        "finishFinal" => {
            let item_id = id(&json!({"id":v["itemID"]}))?;
            let revision = v["revision"].as_u64().ok_or("UInt64 revision required")?;
            validate_state(&v["state"])?;
            let now = clock(&v, "now")?;
            let newer: Option<Record> = if v["newerRecord"].is_null() {
                None
            } else {
                let p: Record =
                    serde_json::from_value(v["newerRecord"].clone()).map_err(|e| e.to_string())?;
                if id(&p.item)? != item_id
                    || !p.recorded_at.is_finite()
                    || p.confirmed_at.is_some_and(|t| !t.is_finite())
                {
                    return Err("invalid newer progress record".into());
                }
                Some(p)
            };
            let Some(current) = repo
                .progress
                .records
                .get(&item_id)
                .filter(|p| p.revision == revision && p.confirmed_at.is_none())
                .cloned()
            else {
                return Ok(json!({"applied":false}));
            };
            if !repo.progress.shutdown {
                validate_projections(repo)?;
            }
            let mut item = current.item;
            item["playState"] = v["state"].clone();
            let mut accepted = newer.unwrap_or(Record {
                item: item.clone(),
                ..current
            });
            accepted.item = item.clone();
            accepted.revision = next_revision(repo)?;
            repo.progress.records.insert(item_id.clone(), accepted);
            if repo.progress.shutdown {
                return Ok(json!({"applied":false}));
            }
            if get(repo, "items", &item["id"]).is_null() {
                put(
                    repo,
                    "items",
                    &item["id"],
                    json!({"value":item,"fetchedAt":now}),
                );
            }
            apply(repo, v["itemID"].as_str().unwrap(), &v["state"], false, now)
        }
        "confirm" => {
            let item_id = id(&json!({"id":v["itemID"]}))?;
            let now = clock(&v, "now")?;
            let recorded_bound = if v["recordedAt"].is_null() {
                None
            } else {
                Some(clock(&v, "recordedAt")?)
            };
            let confirmed = if let Some(record) = repo.progress.records.get_mut(&item_id) {
                if record.confirmed_at.is_none()
                    && recorded_bound.is_none_or(|bound| record.recorded_at <= bound + 1e-6)
                {
                    record.confirmed_at = Some(now);
                    true
                } else {
                    false
                }
            } else {
                false
            };
            Ok(json!({"confirmed":confirmed}))
        }
        "removeItem" => {
            let item_id = id(&json!({"id":v["itemID"]}))?;
            let raw_id = v["itemID"].as_str().unwrap();
            repo.progress.records.remove(&item_id);
            if !repo.progress.shutdown {
                validate_projections(repo)?;
                let key = json!(raw_id);
                put(repo, "items", &key, Value::Null);
                put(repo, "details", &key, Value::Null);
                for bucket in ["details", "episodes", "pages"] {
                    let rows = repo.call("all", &json!({"bucket":bucket})).unwrap();
                    for row in rows.as_array().unwrap() {
                        let mut entry = row["entry"].clone();
                        let items = match bucket {
                            "details" => &mut entry["value"]["episodes"],
                            "pages" => &mut entry["value"]["items"],
                            _ => &mut entry["value"],
                        };
                        if remove_matching(items, &item_id) {
                            put(repo, bucket, &row["key"], entry);
                        }
                    }
                }
                let mut entry = get(repo, "home", &json!("home"));
                if entry.is_object() {
                    let mut changed = false;
                    for rail in ["resume", "nextUp", "latest"] {
                        changed |= remove_matching(&mut entry["value"][rail], &item_id);
                    }
                    if changed {
                        put(repo, "home", &json!("home"), entry);
                    }
                }
            }
            Ok(json!({"removed":true}))
        }
        _ => Err("unknown repository progress command".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn item(id: &str, position: f64) -> Value {
        json!({"id":id,"name":"作品","kind":"movie","year":i64::MAX,"playState":{"played":false,"percentage":0.4,"positionSeconds":position,"unplayedCount":i64::MAX},"extra":{"retained":true}})
    }
    fn invoke(r: &mut Repository, method: &str, v: Value) -> Value {
        call(r, method, &v).unwrap()
    }
    fn begin(r: &mut Repository, i: Value, position: f64, at: f64) -> Value {
        invoke(
            r,
            "beginFinal",
            json!({"item":i,"positionSeconds":position,"durationSeconds":100,"recordedAt":at}),
        )
    }
    fn finish(r: &mut Repository, receipt: &Value, state: Value, newer: Value) -> Value {
        invoke(
            r,
            "finishFinal",
            json!({"itemID":"movie","revision":receipt["revision"],"state":state,"newerRecord":newer,"now":30}),
        )
    }
    #[test]
    fn apply_updates_every_projection_first_duplicate_and_preserves_original_unicode_payload() {
        let mut r = Repository::default();
        let i = item("e\u{301}", 2.0);
        let key = &i["id"];
        put(&mut r, "items", key, json!({"value":i,"fetchedAt":1}));
        put(
            &mut r,
            "details",
            key,
            json!({"value":{"item":i,"episodes":[i,i]},"fetchedAt":1}),
        );
        put(
            &mut r,
            "episodes",
            &json!({"season":"s"}),
            json!({"value":[i,i],"fetchedAt":1}),
        );
        put(
            &mut r,
            "pages",
            &json!({"query":"q"}),
            json!({"value":{"items":[i,i],"totalCount":i64::MAX},"fetchedAt":1}),
        );
        put(
            &mut r,
            "home",
            &json!("home"),
            json!({"value":{"resume":[i,i],"nextUp":[i],"latest":[i],"libraries":[]},"fetchedAt":1}),
        );
        let state =
            json!({"played":true,"percentage":1,"positionSeconds":0,"unplayedCount":i64::MAX});
        let result = invoke(
            &mut r,
            "apply",
            json!({"itemID":"é","state":state,"persistToStore":true,"now":20}),
        );
        assert_eq!(result["fallbackItem"]["id"], "e\u{301}");
        for bucket in ["items", "details", "episodes", "pages", "home"] {
            let rows = r.call("all", &json!({"bucket":bucket})).unwrap();
            assert_eq!(rows[0]["entry"]["fetchedAt"], 20.0);
            assert!(rows.to_string().contains(&i64::MAX.to_string()));
        }
        let detail = get(&mut r, "details", key);
        assert_eq!(detail["value"]["episodes"][0]["playState"], state);
        assert_eq!(detail["value"]["episodes"][1]["playState"], i["playState"]);
        let r2 = invoke(
            &mut r,
            "apply",
            json!({"itemID":"a\u{301}","state":state,"persistToStore":true,"now":21}),
        );
        assert_eq!(r2["fallbackItem"]["id"], "a\u{301}");
    }
    #[test]
    fn revisions_survive_invalidation_reject_older_final_and_accept_owned_final_after_shutdown() {
        let mut r = Repository::default();
        let i = item("movie", 0.0);
        let receipt = begin(&mut r, i.clone(), 42.0, 10.0);
        assert_eq!(begin(&mut r, i.clone(), 12.0, 9.0)["accepted"], false);
        invoke(&mut r, "invalidate", json!({"discardLocalProgress":false}));
        assert_eq!(
            finish(&mut r, &receipt, receipt["state"].clone(), Value::Null)["applied"],
            true
        );
        let stale = begin(&mut r, i.clone(), 60.0, 20.0);
        let newer = begin(&mut r, i, 70.0, 21.0);
        assert_eq!(
            finish(&mut r, &stale, stale["state"].clone(), Value::Null)["applied"],
            false
        );
        invoke(&mut r, "shutdown", json!({}));
        assert_eq!(
            finish(&mut r, &newer, newer["state"].clone(), Value::Null)["applied"],
            false
        );
        let stats = invoke(&mut r, "stats", json!({}));
        assert_eq!(
            stats["records"][0]["item"]["playState"]["positionSeconds"],
            70.0
        );
        assert_eq!(get(&mut r, "items", &json!("movie")), Value::Null);
        assert_eq!(invoke(&mut r, "lifecycle", json!({})), true);
        invoke(&mut r, "invalidate", json!({"discardLocalProgress":true}));
        assert_eq!(invoke(&mut r, "stats", json!({}))["records"], json!([]));
    }
    #[test]
    fn confirmation_and_finished_resume_boundaries_match_native_observation() {
        let mut r = Repository::default();
        let i = item("movie", 0.0);
        begin(&mut r, i.clone(), 99.0, 10.0);
        let mut completed = i.clone();
        completed["playState"] = json!({"played":true,"positionSeconds":0,"percentage":1});
        let older = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[completed],"merged":[completed],"rail":"resume","requestStartedAt":9,"now":12}),
        );
        assert_eq!(older, json!([]));
        let confirmed = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[completed],"merged":[completed],"rail":"resume","requestStartedAt":10,"now":12}),
        );
        assert_eq!(confirmed, json!([]));
        let changed = item("movie", 4.0);
        let protected = invoke(
            &mut r,
            "merge",
            json!({"items":[changed],"requestStartedAt":12}),
        );
        assert_eq!(protected[0]["playState"]["played"], true);
        let fresh = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[changed],"merged":[changed],"requestStartedAt":13,"now":14}),
        );
        assert_eq!(fresh[0]["playState"]["positionSeconds"], 4.0);
    }
    #[test]
    fn resume_reinserts_missing_pending_items_using_current_metadata_and_record_order() {
        let mut r = Repository::default();
        begin(&mut r, item("movie", 0.0), 42.0, 10.0);
        begin(&mut r, item("newer", 0.0), 60.0, 11.0);
        let mut metadata = item("movie", 1.0);
        metadata["name"] = json!("Updated title");
        put(
            &mut r,
            "items",
            &json!("movie"),
            json!({"value":metadata,"fetchedAt":12}),
        );
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[],"merged":[],"rail":"resume","requestStartedAt":0,"now":13}),
        );
        assert_eq!(rows[0]["id"], "newer");
        assert_eq!(rows[1]["name"], "Updated title");
        assert_eq!(rows[1]["playState"]["positionSeconds"], 42.0);
    }
    #[test]
    fn completed_resume_stays_removed_until_a_new_local_or_confirmed_remote_replay() {
        let mut r = Repository::default();
        let receipt = begin(&mut r, item("movie", 0.0), 100.0, 10.0);
        finish(&mut r, &receipt, receipt["state"].clone(), Value::Null);
        for incoming in [
            json!([]),
            json!([item("movie", 0.0)]),
            json!([item("movie", 100.0)]),
        ] {
            let rows = invoke(
                &mut r,
                "incoming",
                json!({"incoming":incoming,"merged":incoming,"rail":"resume","requestStartedAt":11,"now":12}),
            );
            assert_eq!(rows, json!([]));
        }
        for position in [101.0, 100.0, 98.0, 100.0] {
            let incoming = item("movie", position);
            let rows = invoke(
                &mut r,
                "incoming",
                json!({"incoming":[incoming],"merged":[incoming],"rail":"resume","requestStartedAt":13,"now":14}),
            );
            assert_eq!(rows, json!([]));
        }
        let missing = json!({"id":"movie","name":"Missing progress"});
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[missing],"merged":[missing],"rail":"resume","requestStartedAt":13,"now":14}),
        );
        assert_eq!(rows, json!([]));
        let replay = item("movie", 12.0);
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[replay],"merged":[replay],"rail":"resume","requestStartedAt":13,"now":14}),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"], 12.0);
        begin(&mut r, item("movie", 0.0), 99.0, 15.0);
        let receipt = begin(&mut r, item("movie", 0.0), 42.0, 16.0);
        finish(&mut r, &receipt, receipt["state"].clone(), Value::Null);
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[],"merged":[],"rail":"resume","requestStartedAt":17,"now":18}),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"], 42.0);
    }
    #[test]
    fn newer_disk_confirmation_is_adopted_without_reopening_protection_and_preflight_is_atomic() {
        let mut r = Repository::default();
        let receipt = begin(&mut r, item("movie", 0.0), 42.0, 10.0);
        let state = json!({"played":true,"percentage":1,"positionSeconds":0});
        let newer =
            json!({"item":item("movie",0.0),"recordedAt":20,"confirmedAt":20,"completed":false});
        assert_eq!(
            finish(&mut r, &receipt, state.clone(), newer)["applied"],
            true
        );
        let merged = invoke(
            &mut r,
            "merge",
            json!({"items":[item("movie",1.0)],"requestStartedAt":21}),
        );
        assert_eq!(merged[0]["playState"]["positionSeconds"], 1.0);
        let before = invoke(&mut r, "stats", json!({}));
        assert!(call(
            &mut r,
            "apply",
            &json!({"itemID":"movie","state":{},"now":22,"persistToStore":true})
        )
        .is_err());
        assert_eq!(invoke(&mut r, "stats", json!({})), before);
        for position in [-10.0_f64, 0.0, 50.0, 200.0] {
            for duration in [None, Some(-1.0), Some(0.0), Some(100.0)] {
                let state = invoke(
                    &mut r,
                    "playbackState",
                    json!({"itemID":"movie","positionSeconds":position,"durationSeconds":duration,"played":false}),
                );
                let expected = if duration.is_some_and(|d| d > 0.0) {
                    (position / duration.unwrap()).clamp(0.0, 1.0)
                } else {
                    1.0
                };
                assert_eq!(state["percentage"], json!(expected));
            }
        }
    }
    #[test]
    fn confirm_and_remove_item_release_protection_and_scrub_all_projections() {
        let mut r = Repository::default();
        let receipt = begin(&mut r, item("movie", 0.0), 10.0, 10.0);
        finish(&mut r, &receipt, receipt["state"].clone(), Value::Null);
        let keeper = item("keeper", 20.0);
        put(
            &mut r,
            "home",
            &json!("home"),
            json!({"value":{"libraries":[],"resume":[item("movie",10.0),keeper.clone()],"nextUp":[item("movie",10.0)],"latest":[item("movie",10.0),keeper.clone()]},"fetchedAt":11}),
        );
        put(
            &mut r,
            "details",
            &json!("movie"),
            json!({"value":{"item":item("movie",10.0),"episodes":[]},"fetchedAt":11}),
        );
        // Confirm respects recordedAt bound and releases protection for subsequent requests.
        assert_eq!(
            invoke(
                &mut r,
                "confirm",
                json!({"itemID":"movie","recordedAt":5.0,"now":15.0})
            )["confirmed"],
            false
        );
        assert_eq!(
            invoke(
                &mut r,
                "confirm",
                json!({"itemID":"movie","recordedAt":10.0,"now":15.0})
            )["confirmed"],
            true
        );
        let after_confirm = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[],"merged":[],"rail":"resume","requestStartedAt":16.0,"now":17.0}),
        );
        assert_eq!(after_confirm, json!([]));

        // removeItem strips progress record, items/details cache, and home rails.
        assert_eq!(
            invoke(&mut r, "removeItem", json!({"itemID":"movie"}))["removed"],
            true
        );
        assert!(get(&mut r, "items", &json!("movie")).is_null());
        assert!(get(&mut r, "details", &json!("movie")).is_null());
        let home = get(&mut r, "home", &json!("home"));
        assert_eq!(home["value"]["resume"].as_array().unwrap().len(), 1);
        assert_eq!(home["value"]["resume"][0]["id"], "keeper");
        assert!(home["value"]["nextUp"].as_array().unwrap().is_empty());
        assert_eq!(home["value"]["latest"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn later_server_play_and_expired_unconfirmed_progress_release_local_state() {
        let mut r = Repository::default();
        begin(&mut r, item("movie", 0.0), 42.0, 10.0);
        let mut remote = item("movie", 90.0);
        remote["playState"]["lastPlayedAt"] = json!("2026-12-15T16:50:23.7772067Z");
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[remote.clone()],"merged":[remote],"requestStartedAt":11.0,"now":20.0}),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"].as_f64(), Some(90.0));
        let stats = invoke(&mut r, "stats", json!({}));
        assert!(stats["records"][0]["confirmedAt"].as_f64().is_some());
        // Once the newer server snapshot is adopted (and confirmed), a later
        // remote move is accepted even without another timestamp update.
        let changed = item("movie", 120.0);
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[changed.clone()],"merged":[changed],"requestStartedAt":21.0,"now":22.0}),
        );
        assert_eq!(
            rows[0]["playState"]["positionSeconds"].as_f64(),
            Some(120.0)
        );

        let mut r = Repository::default();
        begin(&mut r, item("movie", 0.0), 42.0, 10.0);
        let remote = item("movie", 90.0);
        let expired = 10.0 + 24.0 * 60.0 * 60.0;
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[remote.clone()],"merged":[remote.clone()],"rail":"resume","requestStartedAt":11.0,"now":expired - 1.0}),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"].as_f64(), Some(42.0));
        let missing = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[],"merged":[],"rail":"resume","requestStartedAt":expired,"now":expired}),
        );
        assert!(missing.as_array().unwrap().is_empty());
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[remote.clone()],"merged":[remote.clone()],"rail":"resume","requestStartedAt":expired - 1.0,"now":expired + 30.0}),
        );
        assert_eq!(
            rows[0]["playState"]["positionSeconds"].as_f64(),
            Some(42.0),
            "a reply started before expiry must retain the unconfirmed local boundary"
        );
        let rows = invoke(
            &mut r,
            "incoming",
            json!({"incoming":[remote.clone()],"merged":[remote],"rail":"resume","requestStartedAt":expired,"now":expired}),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"].as_f64(), Some(90.0));
    }

    #[test]
    fn expired_unconfirmed_progress_is_not_overlaid_by_merge() {
        let mut r = Repository::default();
        begin(&mut r, item("movie", 0.0), 42.0, 10.0);
        let rows = invoke(
            &mut r,
            "merge",
            json!({
                "items":[item("movie", 90.0)],
                "requestStartedAt":10.0 + 24.0 * 60.0 * 60.0
            }),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"].as_f64(), Some(90.0));
    }

    #[test]
    fn last_played_guard_respects_reference_date_tolerance_and_request_start() {
        fn played_iso(reference_seconds: f64) -> String {
            let unix = reference_seconds + SWIFT_REFERENCE_DATE_UNIX_OFFSET;
            chrono::DateTime::<chrono::Utc>::from_timestamp(unix as i64, 0)
                .unwrap()
                .to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
        }
        let recorded = 1_000_000_000.0;
        for (delta, expected) in [(29.0, 42.0), (31.0, 90.0)] {
            let mut r = Repository::default();
            begin(&mut r, item("movie", 0.0), 42.0, recorded);
            let mut remote = item("movie", 90.0);
            remote["playState"]["lastPlayedAt"] = json!(played_iso(recorded + delta));
            let rows = invoke(
                &mut r,
                "incoming",
                json!({
                    "incoming":[remote.clone()],
                    "merged":[remote],
                    "requestStartedAt":recorded + 1.0,
                    "now":recorded + 2.0
                }),
            );
            assert_eq!(
                rows[0]["playState"]["positionSeconds"].as_f64(),
                Some(expected),
                "delta={delta}: 只有超过 30 秒容差才采用远端"
            );
        }
        // An in-flight reply started before the local write must not take over,
        // even if its LastPlayedDate is newer than the local recordedAt.
        let mut r = Repository::default();
        begin(&mut r, item("movie", 0.0), 42.0, 10.0);
        let mut remote = item("movie", 90.0);
        remote["playState"]["lastPlayedAt"] = json!("2026-12-15T16:50:23.7772067Z");
        let rows = invoke(
            &mut r,
            "incoming",
            json!({
                "incoming":[remote.clone()],
                "merged":[remote],
                "requestStartedAt":9.0,
                "now":20.0
            }),
        );
        assert_eq!(rows[0]["playState"]["positionSeconds"].as_f64(), Some(42.0));
    }
}
