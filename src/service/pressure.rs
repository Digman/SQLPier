//! 独立服务也可能收到内存压力通知。回调只唤醒已有的 kqueue，连接由服务线程回收。
use std::ffi::c_void;
use std::os::fd::{AsRawFd, OwnedFd};
use std::{ptr, sync::Arc};

type Object = *mut c_void;

// macOS 的 dispatch/source.h 和 dispatch/object.h。使用函数回调，不依赖 Objective-C block。
unsafe extern "C" {
    static _dispatch_source_type_memorypressure: u8;
    fn dispatch_source_create(kind: *const u8, handle: usize, mask: usize, queue: Object)
    -> Object;
    fn dispatch_set_context(source: Object, context: Object);
    fn dispatch_set_finalizer_f(source: Object, callback: extern "C" fn(Object));
    fn dispatch_source_set_event_handler_f(source: Object, callback: extern "C" fn(Object));
    fn dispatch_activate(source: Object);
    fn dispatch_source_cancel(source: Object);
    fn dispatch_release(source: Object);
}

pub(super) struct Source(Object);

impl Source {
    pub(super) fn new(queue: &Arc<OwnedFd>) -> Option<Self> {
        const WARN: usize = 0x02;
        const CRITICAL: usize = 0x04;
        // 类型是系统导出的静态对象，空目标队列表示全局默认队列。激活前交付一份独立引用。
        unsafe {
            let source = dispatch_source_create(
                &raw const _dispatch_source_type_memorypressure,
                0,
                WARN | CRITICAL,
                ptr::null_mut(),
            );
            if source.is_null() {
                return None;
            }
            dispatch_set_context(source, Arc::into_raw(queue.clone()).cast_mut().cast());
            dispatch_set_finalizer_f(source, release);
            dispatch_source_set_event_handler_f(source, notify);
            dispatch_activate(source);
            Some(Self(source))
        }
    }
}

impl Drop for Source {
    fn drop(&mut self) {
        // 只取消并释放自身的引用；已提交的回调可能尚未完成。
        unsafe {
            dispatch_source_cancel(self.0);
            dispatch_release(self.0);
        }
    }
}

extern "C" fn release(context: Object) {
    // libdispatch 只在最后一次回调结束且源已释放后调用一次 finalizer。
    drop(unsafe { Arc::from_raw(context.cast::<OwnedFd>()) });
}

extern "C" fn notify(context: Object) {
    // 同一 ident 的连续通知自动合并；不向回调传递可变服务状态。
    let queue = unsafe { &*context.cast::<OwnedFd>() };
    wake(queue);
}

fn wake(queue: &OwnedFd) {
    let event = libc::kevent {
        ident: 0,
        filter: libc::EVFILT_USER,
        flags: libc::EV_ADD | libc::EV_CLEAR,
        fflags: libc::NOTE_TRIGGER,
        data: 0,
        udata: ptr::null_mut(),
    };
    // 只有一个输入事件，没有输出缓冲区或阻塞等待。
    let fd = queue.as_raw_fd();
    unsafe { libc::kevent(fd, &event, 1, ptr::null_mut(), 0, ptr::null()) };
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::FromRawFd;
    use std::time::{Duration, Instant};

    #[test]
    fn notification_wakes_poll_and_releases_its_queue() {
        let fd = unsafe { libc::kqueue() };
        assert!(fd >= 0);
        let queue = Arc::new(unsafe { OwnedFd::from_raw_fd(fd) });
        let source = Source::new(&queue).expect("memory pressure source");
        // 用同一个入口注入合成通知，不能让测试给整台机器制造内存压力。
        notify(Arc::as_ptr(&queue).cast_mut().cast());
        let mut event = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        assert_eq!(unsafe { libc::poll(&mut event, 1, 500) }, 1);
        assert_eq!(event.revents, libc::POLLIN);
        drop(source);
        let deadline = Instant::now() + Duration::from_secs(2);
        while Arc::strong_count(&queue) > 1 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(Arc::strong_count(&queue), 1);
    }
}
