"""Standalone Windows probe: py -3 -I test/dispatch/sqlite_wal_spike.py.

Only uses a temporary database and the Windows system SQLite DLL. It does not
validate Dart sqlite3 bindings or anything in the Abyss Release bundle.
"""

import ctypes as c
from pathlib import Path
import subprocess
import sys
import tempfile

# Use the OS DLL by absolute path, never a DLL in the current directory or PATH.
kernel = c.WinDLL("kernel32", use_last_error=True)
get_system_dir = kernel.GetSystemDirectoryW
get_system_dir.argtypes = (c.c_wchar_p, c.c_uint)
get_system_dir.restype = c.c_uint
system_dir = c.create_unicode_buffer(32768)
if not 0 < get_system_dir(system_dir, len(system_dir)) < len(system_dir):
    raise c.WinError(c.get_last_error())
sqlite = c.CDLL(str(Path(system_dir.value) / "winsqlite3.dll"))

sqlite.sqlite3_open.argtypes = (c.c_char_p, c.POINTER(c.c_void_p))
sqlite.sqlite3_close.argtypes = (c.c_void_p,)
sqlite.sqlite3_libversion.restype = c.c_char_p
row_callback = c.CFUNCTYPE(c.c_int, c.c_void_p, c.c_int,
                          c.POINTER(c.c_char_p), c.POINTER(c.c_char_p))
sqlite.sqlite3_exec.argtypes = (c.c_void_p, c.c_char_p, row_callback,
                                c.c_void_p, c.c_void_p)

BUSY = 5
CONSTRAINT = 19


def run(db, sql, expected=0):
    rows = []

    @row_callback
    def collect(_, count, values, _names):
        rows.append(tuple(values[i].decode() for i in range(count)))
        return 0

    rc = sqlite.sqlite3_exec(db, sql.encode(), collect, None, None)
    assert rc == expected, (sql, rc, expected)
    return rows


def connect(path):
    db = c.c_void_p()
    rc = sqlite.sqlite3_open(str(path).encode(), c.byref(db))
    if rc != 0:
        if db.value:
            sqlite.sqlite3_close(db)
        raise RuntimeError(f"sqlite3_open: {rc}")
    return db


def child(path, action):
    db = connect(path)
    try:
        assert run(db, "PRAGMA journal_mode") == [("wal",)]
        run(db, "PRAGMA busy_timeout=250")
        if action == "while-locked":
            assert run(db, "SELECT count(*) FROM locks") == [("0",)]
            run(db, "BEGIN IMMEDIATE", BUSY)
            print("B while A uncommitted: reads old snapshot; BEGIN IMMEDIATE -> SQLITE_BUSY (5)")
        else:
            assert run(db, "SELECT owner FROM locks WHERE resource='repo'") == [("A",)]
            run(db, "BEGIN IMMEDIATE")
            run(db, "INSERT INTO locks VALUES ('repo', 'B')", CONSTRAINT)
            run(db, "INSERT INTO locks VALUES ('other-repo', 'B')")
            run(db, "COMMIT")
            print("B after A commit: sees A; duplicate -> SQLITE_CONSTRAINT (19); independent claim committed")
    finally:
        assert sqlite.sqlite3_close(db) == 0


def main():
    print(f"Windows system SQLite {sqlite.sqlite3_libversion().decode()}", flush=True)
    with tempfile.TemporaryDirectory(prefix="dispatch-wal-") as scratch:
        path = Path(scratch) / "probe.db"
        db = connect(path)
        try:
            assert run(db, "PRAGMA journal_mode=WAL") == [("wal",)]
            run(db, "CREATE TABLE locks(resource TEXT NOT NULL PRIMARY KEY, owner TEXT NOT NULL)")
            run(db, "BEGIN IMMEDIATE")
            run(db, "INSERT INTO locks VALUES ('repo', 'A')")
            for action in ("while-locked", "after-commit"):
                if action == "after-commit":
                    run(db, "COMMIT")
                subprocess.run([sys.executable, "-I", __file__, str(path), action],
                               check=True, timeout=30)
            assert run(db, "SELECT owner FROM locks ORDER BY owner") == [("A",), ("B",)]
        finally:
            assert sqlite.sqlite3_close(db) == 0
        db = connect(path)
        try:
            assert run(db, "SELECT owner FROM locks ORDER BY owner") == [("A",), ("B",)]
            print("Both committed owners are visible after reopening the database")
        finally:
            assert sqlite.sqlite3_close(db) == 0


if __name__ == "__main__":
    if len(sys.argv) == 1:
        main()
    else:
        child(Path(sys.argv[1]), sys.argv[2])
