//! 页号只由结果集内的行序和显示容量决定。不可变的源块仍供导出和延迟字段读取。
use super::{Set, Store, projection};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::sync::Mutex;

const INVALID: &str = "Invalid result page";

#[derive(Clone, Copy)]
pub(crate) struct Request {
    pub size: usize,
    pub offset: usize,
}

impl Request {
    pub(crate) fn parse(r: &Value) -> Result<Option<Self>> {
        let Some(size) = r.get("pageSize") else {
            ensure!(r.get("offset").is_none(), INVALID);
            return Ok(None);
        };
        let size = size.as_u64().context(INVALID)? as usize;
        ensure!(matches!(size, 100 | 250 | 500 | 1000), INVALID);
        let offset = match r.get("offset") {
            Some(n) => n.as_u64().context(INVALID)? as usize,
            None => 0,
        };
        ensure!(offset <= size, INVALID);
        Ok(Some(Self { size, offset }))
    }
}

pub(super) struct Slice {
    pub start: usize,
    pub end: usize,
    capacity: usize,
    limit: usize,
    pages: usize,
    offset: usize,
    size: usize,
}

impl Slice {
    pub(super) fn new(
        source: Option<&Set>,
        count: usize,
        page: usize,
        request: Request,
    ) -> Result<Self> {
        // 预留单元格、类型及坐标开销。分段还要给 JSON 转义（最多六倍）留出帧空间。
        let width = source.map_or(4096, |s| s.widest.max(4096) + s.names.len() * 96);
        let limit = ((24 << 20) / width).clamp(1, 1000);
        let capacity = request.size.min(limit);
        let pages = count.div_ceil(capacity);
        ensure!(page < pages.max(1), INVALID);
        let base = page * capacity;
        let length = capacity.min(count - base);
        // 接收期间新出现的宽行可能缩小第一页。旧前缀仍然有效，客户端同步缩短。
        ensure!(
            request.offset <= length
                || (page == 0 && capacity < request.offset && length == capacity),
            INVALID
        );
        let offset = request.offset.min(length);
        let start = base + offset;
        let end = (start + ((6 << 20) / width).max(1)).min(base + length);
        Ok(Self {
            start,
            end,
            capacity,
            limit,
            pages,
            offset,
            size: request.size,
        })
    }

    pub(super) fn describe(&self, response: &mut Value) {
        response["pageSize"] = json!(self.size);
        response["effectiveSize"] = json!(self.capacity);
        response["pageLimit"] = json!(self.limit);
        response["displayPages"] = json!(self.pages);
        response["offset"] = json!(self.offset);
    }
}

/// 只复制本段涉及的坐标。即使写者在跨块读取期间追加了新行，本段仍以同一份头信息为准。
pub(crate) fn page(
    store: &Mutex<Store>,
    set: usize,
    page: usize,
    request: Request,
    analysis: bool,
    stopped: &impl Fn() -> bool,
) -> Result<Value> {
    let (response, positions) = {
        let mut store = store.lock().unwrap();
        let source = store.sets.get(set);
        ensure!(set == 0 || source.is_some(), INVALID);
        let count = source.map_or(0, |s| s.count);
        let range = Slice::new(source, count, page, request)?;
        let mut positions = Vec::new();
        let mut whole = None;
        if let Some(source) = source.filter(|_| range.start < range.end) {
            let mut p = source
                .chunks
                .partition_point(|block| block.first <= range.start)
                - 1;
            let mut row = range.start;
            while row < range.end {
                let first = source.chunks[p].first;
                let limit = source.chunks.get(p + 1).map_or(count, |next| next.first);
                if row == range.start
                    && row == first
                    && limit == range.end
                    && !source.deferred.contains_key(&p)
                {
                    whole = Some(p);
                    break;
                }
                let end = limit.min(range.end);
                positions.extend((row - first..end - first).map(|r| ((p as u32) << 8) | r as u32));
                p += 1;
                row = end;
            }
        }
        let mut reply = if let Some(p) = whole {
            store.read_page(set, p, true)?
        } else {
            store.header(set, page, true)?
        };
        store.desktop_status(&mut reply, true, analysis && set == 0)?;
        reply["set"] = json!(set);
        reply["page"] = json!(page);
        range.describe(&mut reply);
        if positions.is_empty() {
            return Ok(reply);
        }
        (reply, positions)
    };
    projection::gather(store, None, set, response, positions, stopped)
}
