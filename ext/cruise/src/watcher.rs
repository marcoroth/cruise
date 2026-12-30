//! The platform-agnostic file watcher.
//!
//! Knows nothing about Ruby or the C ABI. It watches paths, applies the
//! configured kind/glob filters on the debouncer's background thread, and
//! pushes matching `(path, kind)` pairs onto a shared queue. A self-pipe is
//! written to on every batch so a consumer can wait on a file descriptor
//! (`IO#wait_readable`) instead of blocking a thread — which is what makes the
//! watcher cooperate with Ruby's fiber scheduler.

use std::any::Any;
use std::collections::VecDeque;
use std::mem::ManuallyDrop;
use std::os::fd::RawFd;
use std::os::raw::{c_int, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, TryLockError};
use std::time::Duration;

use globset::{Glob, GlobSet, GlobSetBuilder};
use notify::event::{CreateKind, ModifyKind, RemoveKind};
use notify::EventKind;

use crate::backend::{backend_available, Backend};

const MAX_QUEUED_ERRORS: usize = 64;

#[derive(Default)]
struct Pending {
  events: VecDeque<(String, String)>,
  overflowed: bool,
}

pub(crate) struct Shared {
  pending: Mutex<Pending>,
  errors: Mutex<VecDeque<String>>,
  glob_set: Option<GlobSet>,
  only_kinds: Vec<String>,
  limit: Option<usize>,
  write_fd: RawFd,
}

impl Shared {
  pub(crate) fn enqueue(&self, event: notify::Event) -> bool {
    let mut added = false;

    if event.need_rescan() {
      self.enqueue_error("The operating system dropped events, so some changes were not reported.".to_string());
      added = true;
    }

    let kind = event_kind_to_string(&event.kind);

    if !self.only_kinds.is_empty() && !self.only_kinds.iter().any(|allowed| allowed == kind) {
      return added;
    }

    for path in event.paths {
      if let Some(ref globs) = self.glob_set {
        if !globs.is_match(&path) {
          continue;
        }
      }

      if self.push(path.to_string_lossy().into_owned(), kind) {
        added = true;
      }
    }

    added
  }

  /// Runs a callback on the watcher's background thread, and reports a panic
  /// instead of letting it unwind into the operating system's code.
  pub(crate) fn guarded(&self, callback: impl FnOnce()) {
    if let Err(payload) = catch_unwind(AssertUnwindSafe(callback)) {
      self.enqueue_error(format!("Cruise panicked: {}", panic_message(&*payload)));
      self.wake();
    }
  }

  fn push(&self, path: String, kind: &str) -> bool {
    let mut pending = lock(&self.pending);

    if self.limit.is_some_and(|limit| pending.events.len() >= limit) {
      let first = !pending.overflowed;
      pending.overflowed = true;
      drop(pending);

      if first {
        self.enqueue_error("The event queue is full, so some changes were not reported.".to_string());
      }

      return first;
    }

    pending.events.push_back((path, kind.to_string()));

    true
  }

  pub(crate) fn enqueue_error(&self, message: String) {
    let mut errors = lock(&self.errors);

    while errors.len() >= MAX_QUEUED_ERRORS {
      errors.pop_front();
    }

    errors.push_back(message);
  }

  pub(crate) fn wake(&self) {
    let byte = [1u8];
    let _ = unsafe { libc::write(self.write_fd, byte.as_ptr() as *const c_void, 1) };
  }
}

impl Drop for Shared {
  fn drop(&mut self) {
    unsafe { libc::close(self.write_fd) };
  }
}

/// A live filesystem watcher.
///
/// Holds the backend alive (dropping it stops watching) and the shared queue
/// the consumer drains. The read end of the self-pipe is handed to the caller
/// by [`Watcher::new`] and owned by them from that point on.
pub struct Watcher {
  backend: ManuallyDrop<Backend>,
  shared: Arc<Shared>,
  owner: u32,
}

impl Watcher {
  pub fn new(paths: &[String], debounce: f64, globs: &[String], only_kinds: Vec<String>, limit: Option<usize>) -> Result<(Self, RawFd), String> {
    let debounce = Duration::try_from_secs_f64(debounce).map_err(|error| format!("Invalid debounce: {error}"))?;

    if !backend_available() {
      return Err("FSEvents cannot be used in a forked process on macOS".to_string());
    }

    let glob_set = build_glob_set(globs)?;
    let (read_fd, write_fd) = make_pipe()?;

    let shared = Arc::new(Shared {
      pending: Mutex::new(Pending::default()),
      errors: Mutex::new(VecDeque::new()),
      glob_set,
      only_kinds,
      limit,
      write_fd,
    });

    let mut backend = match Backend::new(debounce, Arc::clone(&shared)) {
      Ok(backend) => backend,

      Err(error) => {
        unsafe { libc::close(read_fd) };
        return Err(format!("Failed to create watcher: {error}"));
      }
    };

    for path in paths {
      let watch_path = PathBuf::from(path);

      if !watch_path.exists() {
        unsafe { libc::close(read_fd) };
        return Err(format!("Path does not exist: {}", watch_path.display()));
      }

      if let Err(error) = backend.watch(&watch_path) {
        unsafe { libc::close(read_fd) };
        return Err(format!("Failed to watch path: {error}"));
      }
    }

    Ok((
      Watcher {
        backend: ManuallyDrop::new(backend),
        shared,
        owner: std::process::id(),
      },
      read_fd,
    ))
  }

  pub fn poll(&self) -> Option<(String, String)> {
    let mut pending = self.lock(&self.shared.pending)?;
    let event = pending.events.pop_front();

    if pending.events.is_empty() {
      pending.overflowed = false;
    }

    event
  }

  pub fn poll_error(&self) -> Option<String> {
    self.lock(&self.shared.errors)?.pop_front()
  }

  fn lock<'a, T>(&self, mutex: &'a Mutex<T>) -> Option<MutexGuard<'a, T>> {
    if self.is_inherited() {
      match mutex.try_lock() {
        Ok(guard) => Some(guard),
        Err(TryLockError::Poisoned(error)) => Some(error.into_inner()),
        Err(TryLockError::WouldBlock) => None,
      }
    } else {
      Some(lock(mutex))
    }
  }

  fn is_inherited(&self) -> bool {
    self.owner != std::process::id()
  }
}

/// Locks a queue, also when a panic poisoned it: every push and pop leaves the queue usable.
fn lock<T>(queue: &Mutex<T>) -> MutexGuard<'_, T> {
  queue.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(crate) fn panic_message(payload: &(dyn Any + Send)) -> String {
  payload
    .downcast_ref::<&str>()
    .map(|message| (*message).to_string())
    .or_else(|| payload.downcast_ref::<String>().cloned())
    .unwrap_or_else(|| "unknown panic".to_string())
}

impl Drop for Watcher {
  fn drop(&mut self) {
    if !self.is_inherited() {
      unsafe { ManuallyDrop::drop(&mut self.backend) };
    }
  }
}

fn make_pipe() -> Result<(RawFd, RawFd), String> {
  let mut fds = [0 as c_int; 2];

  if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
    return Err("Failed to create event pipe".to_string());
  }

  set_nonblock_cloexec(fds[0]);
  set_nonblock_cloexec(fds[1]);

  Ok((fds[0], fds[1]))
}

fn set_nonblock_cloexec(fd: c_int) {
  unsafe {
    let flags = libc::fcntl(fd, libc::F_GETFL);
    libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);

    let fd_flags = libc::fcntl(fd, libc::F_GETFD);
    libc::fcntl(fd, libc::F_SETFD, fd_flags | libc::FD_CLOEXEC);
  }
}

fn build_glob_set(patterns: &[String]) -> Result<Option<GlobSet>, String> {
  if patterns.is_empty() {
    return Ok(None);
  }

  let mut builder = GlobSetBuilder::new();

  for pattern in patterns {
    let glob = Glob::new(pattern).map_err(|error| format!("Invalid glob pattern '{}': {}", pattern, error))?;
    builder.add(glob);
  }

  let set = builder.build().map_err(|error| format!("Failed to build glob set: {}", error))?;

  Ok(Some(set))
}

fn event_kind_to_string(kind: &EventKind) -> &'static str {
  match kind {
    EventKind::Create(CreateKind::File) => "created",
    EventKind::Create(CreateKind::Folder) => "created",
    EventKind::Create(_) => "created",
    EventKind::Modify(ModifyKind::Data(_)) => "modified",
    EventKind::Modify(ModifyKind::Name(_)) => "renamed",
    EventKind::Modify(_) => "modified",
    EventKind::Remove(RemoveKind::File) => "removed",
    EventKind::Remove(RemoveKind::Folder) => "removed",
    EventKind::Remove(_) => "removed",
    EventKind::Access(_) => "accessed",
    EventKind::Any | EventKind::Other => "changed",
  }
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn a_poisoned_queue_stays_usable() {
    let queue = Mutex::new(VecDeque::from([1]));

    let _ = catch_unwind(AssertUnwindSafe(|| {
      let _guard = queue.lock().unwrap();
      panic!("poison the queue");
    }));

    assert!(queue.is_poisoned());
    assert_eq!(lock(&queue).pop_front(), Some(1));
  }

  #[test]
  fn a_panic_in_a_callback_is_reported() {
    let (read_fd, write_fd) = make_pipe().unwrap();

    let shared = Shared {
      pending: Mutex::new(Pending::default()),
      errors: Mutex::new(VecDeque::new()),
      glob_set: None,
      only_kinds: Vec::new(),
      limit: None,
      write_fd,
    };

    shared.guarded(|| {
      let _guard = shared.pending.lock().unwrap();
      panic!("callback failed");
    });

    let mut byte = [0u8];
    let read = unsafe { libc::read(read_fd, byte.as_mut_ptr() as *mut c_void, 1) };
    unsafe { libc::close(read_fd) };

    assert_eq!(read, 1);
    assert_eq!(lock(&shared.errors).pop_front().as_deref(), Some("Cruise panicked: callback failed"));
    assert!(shared.push("file.rb".to_string(), "modified"));
  }
}
