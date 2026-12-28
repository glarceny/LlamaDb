// LlamaDB Transaction Manager (MVCC-ready TxID allocator + WAL lifecycle)
namespace tx;

struct TxManager {
    next_tx_id: u64,
    active: bool,
    current_tx_id: u64,
    last_lsn: u64,
    committed_count: u64,
    aborted_count: u64,
}

fn create() -> TxManager {
    return TxManager {
        next_tx_id: 1,
        active: false,
        current_tx_id: 0,
        last_lsn: 0,
        committed_count: 0,
        aborted_count: 0,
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
    return tid, true;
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
    tm.committed_count = tm.committed_count + 1;
    return true;
}

fn rollback(tm: TxManager&, wm: wal::WalManager&) -> bool {
    if !tm.active { return false; }
    let empty: u8[0] = [];
    let lsn, ok = wal::append(wm, tm.current_tx_id, tm.last_lsn, wal::REC_ABORT, empty[0..0]);
    if !ok { return false; }
    if !wal::sync(wm) { return false; }
    tm.last_lsn = lsn;
    tm.active = false;
    tm.current_tx_id = 0;
    tm.aborted_count = tm.aborted_count + 1;
    return true;
}
