//! The C interface the iOS app calls. Every call takes UTF-8 C strings and
//! returns a JSON document the caller frees with [`hz_string_free`], so the
//! Swift side needs no knowledge of the engine's types. One extraction runs
//! at a time; its progress lives in globals the app polls with
//! [`hz_progress`], so no Swift closure is ever called from a Rust thread.

use std::ffi::{CStr, CString, c_char};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

use anyhow::{Result, bail};
use hatchzip_core::archive::storage::Reads;
use hatchzip_core::archive::{Damaged, Kind, PasswordNeeded, WrongPassword};
use hatchzip_core::engine::{self, Job, Outcome, Progress, Run};
use hatchzip_core::journal::Paths;
use hatchzip_core::session::{self, Output, State};
use serde_json::{Value, json};

static STOP: AtomicBool = AtomicBool::new(false);
static DONE: AtomicU64 = AtomicU64::new(0);
static TOTAL: AtomicU64 = AtomicU64::new(0);
static ARCHIVE_LEN: AtomicU64 = AtomicU64::new(0);
/// 0 idle, 1 opening, 2 checking volumes, 3 extracting.
static PHASE: AtomicU64 = AtomicU64::new(0);

fn reads() -> &'static Arc<Reads> {
    static READS: OnceLock<Arc<Reads>> = OnceLock::new();
    READS.get_or_init(Arc::default)
}

/// Entries listed for the contents preview. A game archive can hold
/// hundreds of thousands; the app shows the first ones and the count.
const PREVIEW: usize = 2000;

#[repr(C)]
pub struct HzProgress {
    pub phase: u64,
    pub done: u64,
    pub total: u64,
    pub archive_len: u64,
    pub reads_done: u64,
    pub reads_total: u64,
}

/// # Safety
/// `out` must point at a writable `HzProgress`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hz_progress(out: *mut HzProgress) {
    if out.is_null() {
        return;
    }
    let r = reads();
    let p = HzProgress {
        phase: PHASE.load(Ordering::Relaxed),
        done: DONE.load(Ordering::Relaxed),
        total: TOTAL.load(Ordering::Relaxed),
        archive_len: ARCHIVE_LEN.load(Ordering::Relaxed),
        reads_done: r.done.load(Ordering::Relaxed),
        reads_total: r.total.load(Ordering::Relaxed),
    };
    // SAFETY: the caller promises a writable struct.
    unsafe { out.write(p) };
}

/// Asks the running extraction to pause after the batch it is on. The
/// journal keeps what is done, so the next extract call resumes.
#[unsafe(no_mangle)]
pub extern "C" fn hz_stop() {
    STOP.store(true, Ordering::Relaxed);
}

/// # Safety
/// `s` must be a string returned by this library, or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hz_string_free(s: *mut c_char) {
    if !s.is_null() {
        // SAFETY: made by `CString::into_raw` in `respond`.
        drop(unsafe { CString::from_raw(s) });
    }
}

/// What an archive holds and whether extracting it fits, without changing
/// anything on disk.
///
/// # Safety
/// `archive` must be a UTF-8 C string; `password` one or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hz_inspect(
    archive: *const c_char,
    password: *const c_char,
    keep_free: u64,
) -> *mut c_char {
    // SAFETY: passed through from the caller's promise.
    let (archive, password) = unsafe { (arg(archive), arg(password)) };
    respond(|| inspect(&archive?, password.ok(), keep_free))
}

/// Extracts the archive, or resumes or finishes one already started. Blocks
/// until it finishes, pauses or fails: call it off the main thread.
/// `existing` says what to do with files already at the archive's paths:
/// 0 refuse, 1 replace them, 2 keep them.
///
/// # Safety
/// `archive` must be a UTF-8 C string; `password` one or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn hz_extract(
    archive: *const c_char,
    password: *const c_char,
    keep_archive: bool,
    existing: u32,
    keep_free: u64,
) -> *mut c_char {
    // SAFETY: passed through from the caller's promise.
    let (archive, password) = unsafe { (arg(archive), arg(password)) };
    STOP.store(false, Ordering::Relaxed);
    DONE.store(0, Ordering::Relaxed);
    TOTAL.store(0, Ordering::Relaxed);
    ARCHIVE_LEN.store(0, Ordering::Relaxed);
    let r = respond(|| extract(&archive?, password.ok(), keep_archive, existing, keep_free));
    PHASE.store(0, Ordering::Relaxed);
    r
}

unsafe fn arg(s: *const c_char) -> Result<String> {
    if s.is_null() {
        bail!("missing argument");
    }
    // SAFETY: the caller promises a terminated string.
    Ok(unsafe { CStr::from_ptr(s) }.to_str()?.to_owned())
}

fn respond(f: impl FnOnce() -> Result<Value>) -> *mut c_char {
    let value = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => failure(&e),
        Err(_) => json!({"ok": false, "kind": "other", "error": "internal error (panic)"}),
    };
    let text = value.to_string().replace('\0', "");
    CString::new(text).unwrap_or_default().into_raw()
}

fn failure(e: &anyhow::Error) -> Value {
    let kind = if e.chain().any(|c| c.is::<WrongPassword>()) {
        "wrong_password"
    } else if e.chain().any(|c| c.is::<PasswordNeeded>()) {
        "password_needed"
    } else if e.chain().any(|c| c.is::<Damaged>()) {
        "damaged"
    } else {
        "other"
    };
    json!({"ok": false, "kind": kind, "error": format!("{e:#}")})
}

/// Opens the archive and proves the password, as the desktop front ends do,
/// but never asks: a missing or wrong one comes back as an error the app
/// turns into a prompt.
fn open(archive: &Path, password: Option<String>, writable: bool) -> Result<(State, Paths)> {
    let (primary, paths) = session::locate(archive)?;
    reads().reset();
    let (state, _) = session::open_encrypted(
        &primary,
        &paths,
        Output::Default,
        None,
        writable,
        password.filter(|p| !p.is_empty()),
        reads(),
        |_| None,
    )?;
    Ok((state, paths))
}

fn entries(job: &Job) -> Value {
    let list: Vec<Value> = job
        .units
        .iter()
        .flat_map(|u| &u.items)
        .take(PREVIEW)
        .map(|i| {
            json!({
                "path": i.path.to_string_lossy(),
                "size": i.size,
                "dir": i.kind == Kind::Dir,
            })
        })
        .collect();
    Value::Array(list)
}

fn plan_json(p: &session::SpacePlan) -> Value {
    json!({
        "free": p.free,
        "needed": p.needed,
        "keepFree": p.keep_free,
        "fits": p.fits,
        "freeAfter": p.free_after,
        "normalNeeds": p.normal_needs,
        "inPlaceNeeds": p.in_place_needs,
        "normalFits": p.normal_fits(),
        "inPlaceFits": p.in_place_fits(),
        "reclaims": p.reclaims,
        "solidBlockBound": p.solid_block_bound,
        "archiveKeptWhole": p.archive_kept_whole,
    })
}

fn inspect(archive: &str, password: Option<String>, keep_free: u64) -> Result<Value> {
    PHASE.store(1, Ordering::Relaxed);
    let opened = open(Path::new(archive), password, false);
    PHASE.store(0, Ordering::Relaxed);
    let (state, _) = opened?;
    match state {
        State::Orphan(journal) => Ok(json!({
            "ok": true,
            "state": "finishing",
            "output": journal.output.to_string_lossy(),
            "keep": journal.keep,
        })),
        State::Resume(job, journal) => {
            let keep = journal.keep;
            let plan = session::plan(&job, &journal.output, true, keep_free, keep)?;
            Ok(json!({
                "ok": true,
                "state": "resume",
                "name": session::display_name(&job),
                "format": job.format_name,
                "entries": job.item_count(),
                "totalSize": journal.total_size,
                "remaining": job.remaining_size(),
                "encrypted": job.encrypted(),
                "output": journal.output.to_string_lossy(),
                "keep": keep,
                "selected": journal.only.is_some(),
                "plan": plan_json(&plan),
                "planKeep": Value::Null,
                "inPlaceRefusal": Value::Null,
                "existing": 0,
                "list": entries(&job),
            }))
        }
        State::Fresh(job, out) => {
            let in_place = session::plan(&job, &out, false, keep_free, false)?;
            let keeping = session::plan(&job, &out, false, keep_free, true)?;
            let existing = session::existing(&job, &out).map(|f| f.len()).unwrap_or(0);
            Ok(json!({
                "ok": true,
                "state": "fresh",
                "name": session::display_name(&job),
                "format": job.format_name,
                "entries": job.item_count(),
                "totalSize": job.remaining_size(),
                "remaining": job.remaining_size(),
                "encrypted": job.encrypted(),
                "output": out.to_string_lossy(),
                "keep": false,
                "selected": false,
                "plan": plan_json(&in_place),
                "planKeep": plan_json(&keeping),
                "inPlaceRefusal": job.in_place_refusal(),
                "existing": existing,
                "list": entries(&job),
            }))
        }
    }
}

fn no_space(plan: &session::SpacePlan) -> Value {
    json!({
        "ok": false,
        "kind": "no_space",
        "error": format!(
            "Not enough free space: the extraction needs {} free, plus {} kept in reserve, and {} is free.",
            hatchzip_core::human(plan.needed),
            hatchzip_core::human(plan.keep_free),
            hatchzip_core::human(plan.free),
        ),
        "plan": plan_json(plan),
    })
}

fn extract(
    archive: &str,
    password: Option<String>,
    keep_asked: bool,
    existing: u32,
    keep_free: u64,
) -> Result<Value> {
    PHASE.store(1, Ordering::Relaxed);
    let (state, paths) = open(Path::new(archive), password, true)?;
    let mut kept: Vec<PathBuf> = Vec::new();
    let (job, journal) = match state {
        State::Orphan(mut journal) => {
            let warning = engine::finish_orphaned(&mut journal, &paths)?;
            return Ok(json!({
                "ok": true,
                "outcome": "finished",
                "output": journal.output.to_string_lossy(),
                "kept": journal.keep,
                "warning": warning,
            }));
        }
        State::Resume(job, journal) => {
            // A half-extracted archive goes on in the mode it started in.
            let keep = journal.keep;
            let plan = session::plan(&job, &journal.output, true, keep_free, keep)?;
            if !plan.fits {
                return Ok(no_space(&plan));
            }
            session::clear_uncommitted(&job, &journal.output)?;
            (job, journal)
        }
        State::Fresh(job, out) => {
            if !keep_asked && let Some(why) = job.in_place_refusal() {
                bail!("{why}. Turn on Keep archive to extract it normally");
            }
            let found = session::existing(&job, &out)?;
            if !found.is_empty() && existing == 0 {
                return Ok(json!({
                    "ok": false,
                    "kind": "existing",
                    "count": found.len(),
                    "error": format!(
                        "{} file(s) the archive holds already exist in {}.",
                        found.len(),
                        out.display()
                    ),
                }));
            }
            let plan = session::plan(&job, &out, false, keep_free, keep_asked)?;
            if !plan.fits {
                return Ok(no_space(&plan));
            }
            PHASE.store(2, Ordering::Relaxed);
            session::check_sfv(&job.storage, &|| STOP.load(Ordering::Relaxed))?;
            if STOP.load(Ordering::Relaxed) {
                return Ok(
                    json!({"ok": true, "outcome": "paused", "output": out.to_string_lossy()}),
                );
            }
            let skip = existing == 2;
            if skip {
                kept.clone_from(&found);
            }
            let choices = hatchzip_core::replace::Choices {
                keep: if skip { found.clone() } else { Vec::new() },
                both: Vec::new(),
            };
            let replace = (!found.is_empty()).then_some(&choices);
            let journal = session::begin(&job, &paths, out, keep_asked, replace)?;
            (job, journal)
        }
    };

    let keep = journal.keep;
    let output = journal.output.clone();
    let count = job.item_count();
    TOTAL.store(journal.total_size, Ordering::Relaxed);
    DONE.store(
        journal.total_size.saturating_sub(job.remaining_size()),
        Ordering::Relaxed,
    );
    ARCHIVE_LEN.store(journal.committed_len, Ordering::Relaxed);
    PHASE.store(3, Ordering::Relaxed);
    let run = Run {
        job,
        journal,
        paths,
        stop: &STOP,
        progress: Progress {
            on_bytes: Box::new(|n| {
                DONE.fetch_add(n, Ordering::Relaxed);
            }),
            on_commit: Box::new(|len| ARCHIVE_LEN.store(len, Ordering::Relaxed)),
        },
        keep_free,
    };
    match run.execute() {
        Ok(Outcome::Finished(warning)) => Ok(json!({
            "ok": true,
            "outcome": "finished",
            "output": output.to_string_lossy(),
            "entries": count,
            "kept": keep,
            "skipped": kept.len(),
            "warning": warning,
        })),
        Ok(Outcome::Paused) => Ok(json!({
            "ok": true,
            "outcome": "paused",
            "output": output.to_string_lossy(),
        })),
        Err(e) => {
            let mut v = failure(&e);
            v["saved"] = json!(true);
            Ok(v)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn call(f: *mut c_char) -> Value {
        let text = unsafe { CStr::from_ptr(f) }.to_str().unwrap().to_owned();
        unsafe { hz_string_free(f) };
        serde_json::from_str(&text).unwrap()
    }

    #[test]
    fn inspects_and_extracts_a_zip_in_place() {
        let dir = std::env::temp_dir().join(format!("hz-ios-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let archive = dir.join("game.zip");
        {
            let mut w = zip::ZipWriter::new(std::fs::File::create(&archive).unwrap());
            let opts = zip::write::SimpleFileOptions::default();
            for i in 0..5 {
                w.start_file(format!("game/file{i}.bin"), opts).unwrap();
                w.write_all(&vec![i as u8; 100_000]).unwrap();
            }
            w.finish().unwrap();
        }
        let a = CString::new(archive.to_str().unwrap()).unwrap();

        let v = call(unsafe { hz_inspect(a.as_ptr(), std::ptr::null(), 0) });
        assert_eq!(v["ok"], true, "{v}");
        assert_eq!(v["state"], "fresh");
        assert!(v["entries"].as_u64().unwrap() >= 5, "{v}");

        let v = call(unsafe { hz_extract(a.as_ptr(), std::ptr::null(), false, 0, 0) });
        assert_eq!(v["ok"], true, "{v}");
        assert_eq!(v["outcome"], "finished");
        assert!(!archive.exists(), "the archive is consumed");
        let out = PathBuf::from(v["output"].as_str().unwrap());
        for i in 0..5 {
            let data = std::fs::read(out.join(format!("game/file{i}.bin"))).unwrap();
            assert_eq!(data, vec![i as u8; 100_000]);
        }
        let mut p = HzProgress {
            phase: 9,
            done: 0,
            total: 0,
            archive_len: 0,
            reads_done: 0,
            reads_total: 0,
        };
        unsafe { hz_progress(&mut p) };
        assert_eq!(p.phase, 0);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_archive_is_an_error() {
        let a = CString::new("/nonexistent/x.zip").unwrap();
        let v = call(unsafe { hz_inspect(a.as_ptr(), std::ptr::null(), 0) });
        assert_eq!(v["ok"], false);
        assert!(v["error"].as_str().is_some());
    }
}
