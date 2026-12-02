#include <sqlite3.h>

// Swift cannot call variadic sqlite3_db_config. A gate must not checkpoint a WAL
// merely because it was the last connection to close after declining an upgrade.
static inline int seqdeck_no_checkpoint_on_close(sqlite3 *db) {
    return sqlite3_db_config(db, SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, 1, 0);
}

// Used ONLY on a freshly opened, otherwise unused SQLite handle, before its pager
// reads anything. Use SQLite's own VFS (and its process-local POSIX lock bookkeeping).
static inline int seqdeck_standalone_lock(sqlite3 *db, int acquire) {
    sqlite3_file *file = 0;
    int rc = sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file);
    if (rc != SQLITE_OK) return rc;
    if (!acquire) return file->pMethods->xUnlock(file, SQLITE_LOCK_NONE);
    rc = file->pMethods->xLock(file, SQLITE_LOCK_SHARED);
    if (rc == SQLITE_OK) rc = file->pMethods->xLock(file, SQLITE_LOCK_EXCLUSIVE);
    return rc;
}

static inline int seqdeck_wal_header(sqlite3 *db, int *wal) {
    sqlite3_file *file = 0;
    unsigned char version[2] = {0, 0};
    int rc = sqlite3_file_control(db, "main", SQLITE_FCNTL_FILE_POINTER, &file);
    if (rc != SQLITE_OK) return rc;
    rc = file->pMethods->xRead(file, version, sizeof(version), 18);
    *wal = version[0] == 2 || version[1] == 2;
    return rc == SQLITE_IOERR_SHORT_READ ? SQLITE_OK : rc;
}
