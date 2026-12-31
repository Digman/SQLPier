//! 数据文件不进入 JSON SQL 文本、命令行、日志或历史。预检结果拥有未消费的参数。
use anyhow::{Result, ensure};
use std::{fs::File, io::Read, os::unix::fs::FileExt};
use uuid::Uuid;

pub(crate) struct FieldUpload {
    ticket: Uuid,
    sizes: Vec<usize>,
    text: Vec<bool>,
    total: u64,
    offset: u64,
    file: File,
}

impl FieldUpload {
    pub(crate) fn new(ticket: Uuid, sizes: Vec<usize>, text: Option<Vec<bool>>) -> Result<Self> {
        let total = sizes
            .iter()
            .try_fold(0usize, |n, part| n.checked_add(*part))
            .ok_or_else(|| anyhow::anyhow!("Invalid upload size"))?;
        ensure!(
            sizes.len() <= 4096 && (1..=512 << 20).contains(&total),
            "Invalid upload size"
        );
        let text = text.unwrap_or_else(|| vec![false; sizes.len()]);
        ensure!(text.len() == sizes.len(), "Invalid upload types");
        Ok(Self {
            ticket,
            sizes,
            text,
            total: total as u64,
            offset: 0,
            file: tempfile::tempfile()?,
        })
    }

    pub(crate) fn append(&mut self, ticket: Uuid, offset: u64, bytes: &[u8]) -> Result<u64> {
        ensure!(
            self.ticket == ticket
                && self.offset == offset
                && bytes.len() as u64 <= self.total - offset,
            "Invalid upload offset"
        );
        self.file.write_all_at(bytes, offset)?;
        self.offset += bytes.len() as u64;
        Ok(self.offset)
    }

    pub(crate) fn complete(&self, ticket: Uuid) -> bool {
        self.ticket == ticket && self.offset == self.total
    }

    pub(super) fn parameter_count(&self) -> usize {
        self.sizes.len()
    }

    /// MySQL 按预编译参数顺序读取；空值也要发一帧，不能退化成 NULL。
    pub(super) fn stream_parameter(
        &mut self,
        index: usize,
        mut send: impl FnMut(&[u8]) -> Result<()>,
    ) -> Result<()> {
        ensure!(self.offset == self.total, "Incomplete upload");
        let mut remaining = self.sizes[index];
        let mut bytes = vec![0; remaining.min(256 << 10)];
        loop {
            let length = remaining.min(bytes.len());
            self.file.read_exact(&mut bytes[..length])?;
            send(&bytes[..length])?;
            remaining -= length;
            if remaining == 0 {
                return Ok(());
            }
        }
    }

    /// SQLite 绑定后复制参数，下一次读取前即可释放上一份应用层缓冲区。
    pub(super) fn parameter(&mut self, index: usize) -> Result<(Vec<u8>, bool)> {
        ensure!(self.offset == self.total, "Incomplete upload");
        let mut bytes = vec![0; self.sizes[index]];
        self.file.read_exact(&mut bytes)?;
        Ok((bytes, self.text[index]))
    }
}
