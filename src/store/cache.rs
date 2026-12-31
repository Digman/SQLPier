//! 每次追加完整落在一种介质里。内存前缀不可变，首次溢出后只追加一个匿名文件。
use anyhow::{Context, Result};
use std::{
    borrow::Cow,
    fs::File,
    os::unix::fs::FileExt,
    sync::atomic::{AtomicUsize, Ordering::Relaxed},
};

const LOCAL: usize = 4 << 20;
const GLOBAL: usize = 64 << 20;
static USED: AtomicUsize = AtomicUsize::new(0);

pub(super) struct Cache {
    blocks: Vec<(u64, Box<[u8]>)>,
    memory: usize,
    disk: Option<File>,
    used: &'static AtomicUsize,
}

impl Default for Cache {
    fn default() -> Self {
        Self::with_budget(&USED)
    }
}

impl Cache {
    fn with_budget(used: &'static AtomicUsize) -> Self {
        Self {
            blocks: Vec::new(),
            memory: 0,
            disk: None,
            used,
        }
    }

    pub(super) fn append(&mut self, at: u64, data: Cow<'_, [u8]>) -> Result<()> {
        let len = data.len();
        if self.disk.is_none()
            && len <= LOCAL - self.memory
            && self
                .used
                .try_update(Relaxed, Relaxed, |n| (n + len <= GLOBAL).then_some(n + len))
                .is_ok()
        {
            self.memory += len;
            self.blocks.push((at, data.into_owned().into_boxed_slice()));
        } else {
            if self.disk.is_none() {
                self.disk = Some(tempfile::tempfile().context("无法创建临时结果缓存")?);
            }
            self.disk
                .as_ref()
                .unwrap()
                .write_all_at(&data, at - self.memory as u64)
                .context("无法写入临时结果缓存")?;
        }
        Ok(())
    }

    /// 跨缓存复制的单元格必须连续存在同一介质，允许任意偏移跨越复制块的边界。
    pub(super) fn copy_value(
        &mut self,
        at: u64,
        source: &Self,
        start: u64,
        len: usize,
    ) -> Result<()> {
        if len <= LOCAL {
            return self.append(at, source.read(start, len)?);
        }
        if self.disk.is_none() {
            self.disk = Some(tempfile::tempfile().context("无法创建临时结果缓存")?);
        }
        for offset in (0..len).step_by(262_144) {
            let chunk = source.read(start + offset as u64, (len - offset).min(262_144))?;
            self.append(at + offset as u64, chunk)?;
        }
        Ok(())
    }

    pub(super) fn read(&self, at: u64, len: usize) -> Result<Cow<'_, [u8]>> {
        if at < self.memory as u64 {
            let index = self.blocks.partition_point(|(start, _)| *start <= at);
            let (start, data) = &self.blocks[index - 1];
            let offset = (at - start) as usize;
            return Ok(Cow::Borrowed(
                data.get(offset..offset + len)
                    .context("Invalid cache range")?,
            ));
        }
        let mut data = vec![0; len];
        self.disk
            .as_ref()
            .context("Missing result cache")?
            .read_exact_at(&mut data, at - self.memory as u64)
            .context("无法读取临时结果缓存")?;
        Ok(Cow::Owned(data))
    }

    /// 即使写到一半才失败，回收也以已经发布的边界为准，而不是最后一次成功追加的位置。
    pub(super) fn truncate(&mut self, end: u64) -> Result<()> {
        if end <= self.memory as u64 {
            self.disk = None;
            let keep = self.blocks.partition_point(|(start, _)| *start < end);
            self.blocks.truncate(keep);
            self.give_back(self.memory - end as usize);
        } else {
            self.disk
                .as_ref()
                .context("Missing result cache")?
                .set_len(end - self.memory as u64)?;
        }
        Ok(())
    }

    fn give_back(&mut self, bytes: usize) {
        if bytes != 0 {
            self.memory -= bytes;
            self.used.fetch_sub(bytes, Relaxed);
        }
    }

    #[cfg(test)]
    pub(super) fn len(&self) -> Result<u64> {
        Ok(self.memory as u64
            + self
                .disk
                .as_ref()
                .map_or(Ok(0), |f| f.metadata().map(|m| m.len()))?)
    }
}

impl Drop for Cache {
    fn drop(&mut self) {
        self.blocks.clear();
        self.give_back(self.memory);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spill_keeps_prefix_and_rolls_back_both_media() -> Result<()> {
        static COUNT: AtomicUsize = AtomicUsize::new(0);
        let mut c = Cache::with_budget(&COUNT);
        c.append(0, Cow::Borrowed(b"first"))?;
        assert!(c.disk.is_none());
        c.append(5, Cow::Owned(vec![7; LOCAL]))?;
        c.append(5 + LOCAL as u64, Cow::Borrowed(b"end"))?;
        assert_eq!(c.memory, 5);
        assert_eq!(c.read(1, 3)?.as_ref(), b"irs");
        assert_eq!(c.read(5 + LOCAL as u64, 3)?.as_ref(), b"end");
        c.truncate(6)?;
        assert_eq!(c.len()?, 6);
        assert!(c.read(5, 2).is_err());
        c.truncate(5)?;
        assert!(c.disk.is_none());
        c.append(5, Cow::Borrowed(b"pending"))?;
        c.truncate(5)?;
        assert_eq!(COUNT.load(Relaxed), 5);
        drop(c);
        assert_eq!(COUNT.load(Relaxed), 0);
        Ok(())
    }

    #[test]
    fn copied_fields_support_unaligned_ranges_across_blocks() -> Result<()> {
        let mut source = Cache::default();
        let mut target = Cache::default();
        let bytes = vec![7; LOCAL + 101];
        source.append(0, Cow::Borrowed(&bytes))?;
        target.append(0, Cow::Borrowed(b"page"))?;
        target.copy_value(4, &source, 0, bytes.len())?;
        assert_eq!(target.read(4 + 262_143, 8)?.as_ref(), &[7; 8]);
        assert_eq!(target.read(4 + LOCAL as u64 - 1, 4)?.as_ref(), &[7; 4]);
        assert_eq!(target.read(0, 4)?.as_ref(), b"page");
        Ok(())
    }

    #[test]
    fn failed_write_does_not_change_published_bytes() -> Result<()> {
        let mut c = Cache::default();
        c.append(0, Cow::Borrowed(b"old"))?;
        let file = tempfile::NamedTempFile::new()?;
        c.disk = Some(File::open(file.path())?);
        assert!(c.append(3, Cow::Borrowed(b"new")).is_err());
        c.truncate(3)?;
        assert_eq!(c.read(0, 3)?.as_ref(), b"old");
        Ok(())
    }

    #[test]
    fn concurrent_reservations_never_exceed_the_shared_limit() {
        static COUNT: AtomicUsize = AtomicUsize::new(GLOBAL - LOCAL);
        let caches: Vec<_> = (0..8)
            .map(|_| {
                std::thread::spawn(|| {
                    let mut c = Cache::with_budget(&COUNT);
                    c.append(0, Cow::Owned(vec![1; LOCAL / 2])).unwrap();
                    c
                })
            })
            .collect();
        let held: Vec<_> = caches.into_iter().map(|t| t.join().unwrap()).collect();
        assert_eq!(held.iter().filter(|c| c.disk.is_none()).count(), 2);
        assert_eq!(COUNT.load(Relaxed), GLOBAL);
        drop(held);
        assert_eq!(COUNT.load(Relaxed), GLOBAL - LOCAL);
    }
}
