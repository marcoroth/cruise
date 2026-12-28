//! The platform-agnostic file watcher.
//!
//! Knows nothing about Ruby or the C ABI. It watches paths, applies the
//! configured kind/glob filters on the debouncer's background thread, and
//! pushes matching `(path, kind)` pairs onto a shared queue. A self-pipe is
//! written to on every batch so a consumer can wait on a file descriptor
//! (`IO#wait_readable`) instead of blocking a thread — which is what makes the
//! watcher cooperate with Ruby's fiber scheduler.

use std::collections::VecDeque;
use std::mem::ManuallyDrop;
use std::os::fd::RawFd;
use std::os::raw::{c_int, c_void};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard};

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

  fn push(&self, path: String, kind: &str) -> bool {
    let mut pending = self.pending.lock().unwrap();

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
    let mut errors = self.errors.lock().unwrap();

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
      mutex.try_lock().ok()
    } else {
      Some(mutex.lock().unwrap())
    }
  }

  fn is_inherited(&self) -> bool {
    self.owner != std::process::id()
  }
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
