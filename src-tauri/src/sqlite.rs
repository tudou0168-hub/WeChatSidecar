// Minimal SQLite binding over the system library. No extra crates.
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::ptr;

#[repr(C)]
struct Sqlite3 {
    _private: [u8; 0],
}
#[repr(C)]
struct Stmt {
    _private: [u8; 0],
}
#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open(filename: *const c_char, db: *mut *mut Sqlite3) -> c_int;
    fn sqlite3_close(db: *mut Sqlite3) -> c_int;
    fn sqlite3_errmsg(db: *mut Sqlite3) -> *const c_char;
    fn sqlite3_exec(
        db: *mut Sqlite3,
        sql: *const c_char,
        cb: *const c_void,
        arg: *mut c_void,
        err: *mut *mut c_char,
    ) -> c_int;
    fn sqlite3_free(p: *mut c_void);
    fn sqlite3_prepare_v2(
        db: *mut Sqlite3,
        sql: *const c_char,
        n: c_int,
        stmt: *mut *mut Stmt,
        tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_bind_text(stmt: *mut Stmt, i: c_int, s: *const c_char, n: c_int, d: isize) -> c_int;
    fn sqlite3_step(stmt: *mut Stmt) -> c_int;
    fn sqlite3_finalize(stmt: *mut Stmt) -> c_int;
    fn sqlite3_column_text(stmt: *mut Stmt, i: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut Stmt, i: c_int) -> c_int;
    fn sqlite3_last_insert_rowid(db: *mut Sqlite3) -> i64;
}
const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
// SQLITE_TRANSIENT: SQLite copies the bound string.
const TRANSIENT: isize = -1;

pub struct Db {
    raw: *mut Sqlite3,
}

impl Drop for Db {
    fn drop(&mut self) {
        unsafe {
            sqlite3_close(self.raw);
        }
    }
}

impl Db {
    pub fn open(path: &str) -> Result<Db, String> {
        let c = CString::new(path).map_err(|e| e.to_string())?;
        let mut raw = ptr::null_mut();
        let code = unsafe { sqlite3_open(c.as_ptr(), &mut raw) };
        if code != SQLITE_OK || raw.is_null() {
            let msg = if raw.is_null() {
                "无法打开数据库".into()
            } else {
                let s = errmsg(raw);
                unsafe { sqlite3_close(raw) };
                s
            };
            return Err(msg);
        }
        let db = Db { raw };
        db.exec("PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 3000;")?;
        Ok(db)
    }

    fn error(&self) -> String {
        errmsg(self.raw)
    }

    pub fn exec(&self, sql: &str) -> Result<(), String> {
        let c = CString::new(sql).map_err(|e| e.to_string())?;
        let mut err = ptr::null_mut();
        let code = unsafe { sqlite3_exec(self.raw, c.as_ptr(), ptr::null(), ptr::null_mut(), &mut err) };
        if code != SQLITE_OK {
            let msg = if err.is_null() {
                self.error()
            } else {
                let s = unsafe { CStr::from_ptr(err).to_string_lossy().into_owned() };
                unsafe { sqlite3_free(err as *mut c_void) };
                s
            };
            return Err(msg);
        }
        Ok(())
    }

    pub fn run(&self, sql: &str, params: &[&str]) -> Result<i64, String> {
        let stmt = self.prepare(sql, params)?;
        let code = unsafe { sqlite3_step(stmt) };
        unsafe { sqlite3_finalize(stmt) };
        if code != SQLITE_DONE && code != SQLITE_ROW {
            return Err(self.error());
        }
        Ok(unsafe { sqlite3_last_insert_rowid(self.raw) })
    }

    pub fn query(&self, sql: &str, params: &[&str]) -> Result<Vec<Vec<String>>, String> {
        let stmt = self.prepare(sql, params)?;
        let mut rows = Vec::new();
        loop {
            let code = unsafe { sqlite3_step(stmt) };
            if code == SQLITE_ROW {
                let mut cols = Vec::new();
                for i in 0..column_count(stmt) {
                    cols.push(unsafe { column_text(stmt, i) });
                }
                rows.push(cols);
            } else if code == SQLITE_DONE {
                break;
            } else {
                unsafe { sqlite3_finalize(stmt) };
                return Err(self.error());
            }
        }
        unsafe { sqlite3_finalize(stmt) };
        Ok(rows)
    }

    fn prepare(&self, sql: &str, params: &[&str]) -> Result<*mut Stmt, String> {
        let c = CString::new(sql).map_err(|e| e.to_string())?;
        let mut stmt = ptr::null_mut();
        let code = unsafe { sqlite3_prepare_v2(self.raw, c.as_ptr(), -1, &mut stmt, ptr::null_mut()) };
        if code != SQLITE_OK {
            return Err(self.error());
        }
        for (i, p) in params.iter().enumerate() {
            let c = CString::new(*p).map_err(|e| e.to_string())?;
            let code = unsafe { sqlite3_bind_text(stmt, (i + 1) as c_int, c.as_ptr(), -1, TRANSIENT) };
            if code != SQLITE_OK {
                unsafe { sqlite3_finalize(stmt) };
                return Err(self.error());
            }
        }
        Ok(stmt)
    }
}

extern "C" {
    fn sqlite3_column_count(stmt: *mut Stmt) -> c_int;
}
fn column_count(stmt: *mut Stmt) -> c_int {
    unsafe { sqlite3_column_count(stmt) }
}
fn errmsg(raw: *mut Sqlite3) -> String {
    unsafe {
        let p = sqlite3_errmsg(raw);
        if p.is_null() {
            "数据库错误".into()
        } else {
            CStr::from_ptr(p).to_string_lossy().into_owned()
        }
    }
}
unsafe fn column_text(stmt: *mut Stmt, i: c_int) -> String {
    let p = sqlite3_column_text(stmt, i);
    if p.is_null() {
        return String::new();
    }
    let n = sqlite3_column_bytes(stmt, i).max(0) as usize;
    let slice = std::slice::from_raw_parts(p, n);
    String::from_utf8_lossy(slice).into_owned()
}
