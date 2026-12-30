#[cfg(target_os = "macos")]
use std::os::raw::{c_int, c_void};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use notify::event::{ModifyKind, RenameMode};
use notify::{ErrorKind, EventKind, RecommendedWatcher, RecursiveMode, Watcher as _};
use notify_debouncer_full::{new_debouncer_opt, DebounceEventResult, Debouncer, NoCache};

use crate::watcher::Shared;

pub(crate) enum Backend {
  Debounced(Debouncer<RecommendedWatcher, NoCache>),
  Immediate(RecommendedWatcher),
}

impl Backend {
  pub(crate) fn new(debounce: Duration, shared: Arc<Shared>) -> notify::Result<Self> {
    if debounce.is_zero() {
      return notify::recommended_watcher(move |result| shared.guarded(|| handle_event(&shared, result))).map(Backend::Immediate);
    }

    let handler = move |result: DebounceEventResult| shared.guarded(|| handle_debounced(&shared, result));

    new_debouncer_opt(debounce, None, handler, NoCache, notify::Config::default()).map(Backend::Debounced)
  }

  pub(crate) fn watch(&mut self, path: &Path) -> notify::Result<()> {
    match self {
      Backend::Debounced(debouncer) => debouncer.watch(path, RecursiveMode::Recursive),
      Backend::Immediate(watcher) => watcher.watch(path, RecursiveMode::Recursive),
    }
  }
}

fn handle_debounced(shared: &Shared, result: DebounceEventResult) {
  let mut added = false;

  match result {
    Ok(events) => {
      for debounced_event in events {
        added |= shared.enqueue(debounced_event.event);
      }
    }

    Err(errors) => {
      for error in &errors {
        shared.enqueue_error(describe_error(error));
        added = true;
      }
    }
  }

  if added {
    shared.wake();
  }
}

fn handle_event(shared: &Shared, result: notify::Result<notify::Event>) {
  let added = match result {
    Ok(event) if event.kind == EventKind::Modify(ModifyKind::Name(RenameMode::Both)) => false,
    Ok(event) => shared.enqueue(event),

    Err(error) => {
      shared.enqueue_error(describe_error(&error));
      true
    }
  };

  if added {
    shared.wake();
  }
}

#[cfg(target_os = "macos")]
pub(crate) fn backend_available() -> bool {
  const PROC_FLAG_EXEC: u32 = 0x4000;

  let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
  let size = std::mem::size_of::<libc::proc_bsdinfo>() as c_int;

  let written = unsafe {
    libc::proc_pidinfo(
      std::process::id() as c_int,
      libc::PROC_PIDTBSDINFO,
      0,
      &mut info as *mut libc::proc_bsdinfo as *mut c_void,
      size,
    )
  };

  written != size || info.pbi_flags & PROC_FLAG_EXEC != 0
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn backend_available() -> bool {
  true
}

fn describe_error(error: &notify::Error) -> String {
  match error.kind {
    ErrorKind::MaxFilesWatch => format!(
      "Reached the limit of watched files, so parts of the watched tree are no longer monitored. \
       On Linux raise it with `sysctl fs.inotify.max_user_watches`. ({error})"
    ),

    _ => error.to_string(),
  }
}
