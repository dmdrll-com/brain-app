// watchOS only. Make the large, immutable INT4/INT8 panels reclaimable
// instead of retaining all of them on the heap. No input audio reaches this module.
use std::{fs, io::Write, ops::Deref, os::fd::AsRawFd};
use std::sync::atomic::{AtomicUsize, Ordering};

pub enum Panel {
    Heap(Vec<u8>),
    ReadOnly(Mapping),
}

pub struct Mapping {
    address: std::ptr::NonNull<u8>,
    length: usize,
}

// The mapping is read-only, backed by a private unlinked file with no
// remaining file handles. Its only owner unmaps it after all borrows end.
unsafe impl Send for Mapping {}
unsafe impl Sync for Mapping {}

unsafe extern "C" {
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
    fn munmap(addr: *mut u8, len: usize) -> i32;
}

impl Mapping {
    fn new(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < 16384 { return None; }
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!("brain-model-{}-{}",
            std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        let mut file = fs::OpenOptions::new().read(true).write(true).create_new(true).open(&path).ok()?;
        fs::remove_file(path).ok()?;
        file.write_all(bytes).ok()?;
        // Darwin PROT_READ = 1 and MAP_PRIVATE = 2. The full file is initialized.
        let p = unsafe { mmap(std::ptr::null_mut(), bytes.len(), 1, 2, file.as_raw_fd(), 0) };
        if p as usize == usize::MAX { return None; }
        Some(Self { address: std::ptr::NonNull::new(p)?, length: bytes.len() })
    }
}

impl From<Vec<u8>> for Panel {
    fn from(bytes: Vec<u8>) -> Self {
        match Mapping::new(&bytes) {
            Some(mapping) => Self::ReadOnly(mapping),
            None => Self::Heap(bytes),
        }
    }
}

impl Deref for Panel {
    type Target = [u8];
    fn deref(&self) -> &[u8] {
        match self {
            Self::Heap(bytes) => bytes,
            // SAFETY: the returned slice cannot outlive this mapping.
            Self::ReadOnly(m) => unsafe { std::slice::from_raw_parts(m.address.as_ptr(), m.length) },
        }
    }
}

impl Drop for Mapping {
    fn drop(&mut self) {
        // SAFETY: this unique owner releases exactly the original range.
        unsafe { munmap(self.address.as_ptr(), self.length); }
    }
}
