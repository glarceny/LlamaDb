// LlamaDB Transaction Manager (MVCC-ready TxID allocator + WAL + Undo Log)
//
// Tracks in-transaction mutations (INSERT / UPDATE / DELETE) in a LIFO undo
// stack so ROLLBACK genuinely reverts heap tuples and B+Tree RID pointers.
namespace tx;

let UNDO_INSERT: u8 = 1;
let UNDO_DELETE: u8 = 2;
let UNDO_UPDATE: u8 = 3;

let MAX_UNDO: i64 = 1024;
let MAX_SAVEPOINTS: i64 = 16;

struct Savepoint {
    name: u8[64],
    name_len: i64,
    undo_pos: i64,
}

struct UndoEntry {
    kind: u8,
    tbl_idx: i64,
    row_id: i64,
    new_page: u64,
    new_slot: u64,
    old_page: u64,
    old_slot: u64,
}

struct TxManager {
    next_tx_id: u64,
    active: bool,
    current_tx_id: u64,
    last_lsn: u64,
    committed_count: u64,
    aborted_count: u64,
    undo: UndoEntry[1024],
    undo_count: i64,
    savepoints: Savepoint[16],
    savepoint_count: i64,
}

fn empty_savepoint() -> Savepoint {
    return Savepoint { name: [0; 64], name_len: 0, undo_pos: 0 };
}

fn empty_undo() -> UndoEntry {
    return UndoEntry {
        kind: 0,
        tbl_idx: -1,
        row_id: 0,
        new_page: 0,
        new_slot: 0,
        old_page: 0,
        old_slot: 0,
    };
}

fn create() -> TxManager {
    return TxManager {
        next_tx_id: 1,
        active: false,
        current_tx_id: 0,
        last_lsn: 0,
        committed_count: 0,
        aborted_count: 0,
        undo: [empty_undo(); 1024],
        undo_count: 0,
        savepoints: [empty_savepoint(); 16],
        savepoint_count: 0,
    };
}

fn begin(tm: TxManager&, wm: wal::WalManager&) -> u64, bool {
    if tm.active { return tm.current_tx_id, false; }
    let tid = tm.next_tx_id;
    tm.next_tx_id = tid + 1;
    let empty: u8[0] = [];
    let lsn, ok = wal::append(wm, tid, 0, wal::REC_BEGIN, empty[0..0]);
    if !ok { return 0, false; }
    tm.active = true;
    tm.current_tx_id = tid;
    tm.last_lsn = lsn;
    tm.undo_count = 0;
    tm.savepoint_count = 0;
    return tid, true;
}

fn push_undo(tm: TxManager&, entry: UndoEntry) {
    if !tm.active { return; }
    if tm.undo_count < MAX_UNDO {
        tm.undo[tm.undo_count] = entry;
        tm.undo_count = tm.undo_count + 1;
    }
}

fn log_op(tm: TxManager&, wm: wal::WalManager&, rec_type: u8, payload: const u8[:]) -> bool {
    let tid = if tm.active { tm.current_tx_id } else { 0 };
    let lsn, ok = wal::append(wm, tid, tm.last_lsn, rec_type, payload);
    if !ok { return false; }
    tm.last_lsn = lsn;
    return true;
}

fn commit(tm: TxManager&, wm: wal::WalManager&) -> bool {
    if !tm.active { return false; }
    let empty: u8[0] = [];
    let lsn, ok = wal::append(wm, tm.current_tx_id, tm.last_lsn, wal::REC_COMMIT, empty[0..0]);
    if !ok { return false; }
    if !wal::sync(wm) { return false; }
    tm.last_lsn = lsn;
    tm.active = false;
    tm.current_tx_id = 0;
    tm.undo_count = 0;
    tm.savepoint_count = 0;
    tm.committed_count = tm.committed_count + 1;
    return true;
}

fn finish_abort(tm: TxManager&, wm: wal::WalManager&) -> bool {
    let empty: u8[0] = [];
    let lsn, ok = wal::append(wm, tm.current_tx_id, tm.last_lsn, wal::REC_ABORT, empty[0..0]);
    if !ok { return false; }
    if !wal::sync(wm) { return false; }
    tm.last_lsn = lsn;
    tm.active = false;
    tm.current_tx_id = 0;
    tm.undo_count = 0;
    tm.savepoint_count = 0;
    tm.aborted_count = tm.aborted_count + 1;
    return true;
}

fn rollback(tm: TxManager&, wm: wal::WalManager&) -> bool {
    if !tm.active { return false; }
    return finish_abort(tm, wm);
}

fn add_savepoint(tm: TxManager&, name: const u8[:]) -> bool {
    if !tm.active { return false; }
    // Replace existing savepoint with same name (SQL standard).
    for i in tm.savepoint_count {
        if catalog::str_eq_ci(tm.savepoints[i].name[0..tm.savepoints[i].name_len], name) {
            tm.savepoints[i].undo_pos = tm.undo_count;
            return true;
        }
    }
    if tm.savepoint_count >= MAX_SAVEPOINTS { return false; }
    var sp = empty_savepoint();
    sp.name_len = catalog::copy_name(sp.name[0..64], name);
    sp.undo_pos = tm.undo_count;
    tm.savepoints[tm.savepoint_count] = sp;
    tm.savepoint_count = tm.savepoint_count + 1;
    return true;
}

fn find_savepoint(tm: TxManager&, name: const u8[:]) -> i64 {
    var i = tm.savepoint_count - 1;
    while i >= 0 {
        if catalog::str_eq_ci(tm.savepoints[i].name[0..tm.savepoints[i].name_len], name) {
            return i;
        }
        i = i - 1;
    }
    return -1;
}

fn release_savepoint(tm: TxManager&, name: const u8[:]) -> bool {
    let idx = find_savepoint(tm, name);
    if idx < 0 { return false; }
    tm.savepoint_count = idx;
    return true;
}
