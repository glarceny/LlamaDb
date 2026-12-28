// LlamaDB SQL — Abstract Syntax Tree (flat inline structs, idiomatic Goose)
namespace sql_ast;

let STMT_NONE: u8 = 0;
let STMT_CREATE_TABLE: u8 = 1;
let STMT_DROP_TABLE: u8 = 2;
let STMT_SHOW_TABLES: u8 = 3;
let STMT_INSERT: u8 = 4;
let STMT_SELECT: u8 = 5;
let STMT_UPDATE: u8 = 6;
let STMT_DELETE: u8 = 7;
let STMT_BEGIN: u8 = 8;
let STMT_COMMIT: u8 = 9;
let STMT_ROLLBACK: u8 = 10;
let STMT_SELECT_EXPR: u8 = 11;
let STMT_EXPLAIN: u8 = 12;
let STMT_SET: u8 = 13;
let STMT_VACUUM: u8 = 14;
let STMT_ALTER_ADD_COL: u8 = 15;
let STMT_ALTER_RENAME: u8 = 16;
let STMT_CHECKPOINT: u8 = 17;
let STMT_SHOW_STATS: u8 = 18;
let STMT_DESCRIBE: u8 = 19;
let STMT_SAVEPOINT: u8 = 20;
let STMT_ROLLBACK_TO: u8 = 21;
let STMT_RELEASE_SP: u8 = 22;
let STMT_TRUNCATE: u8 = 23;

let JOIN_INNER: u8 = 0;
let JOIN_LEFT: u8 = 1;
let JOIN_RIGHT: u8 = 2;
let JOIN_FULL: u8 = 3;

let VAL_INT: u8 = 1;
let VAL_TEXT: u8 = 2;
let VAL_BOOL: u8 = 3;
let VAL_NULL: u8 = 4;
let VAL_FLOAT: u8 = 5;

let OP_EQ: u8 = 1;
let OP_NEQ: u8 = 2;
let OP_LT: u8 = 3;
let OP_LTE: u8 = 4;
let OP_GT: u8 = 5;
let OP_GTE: u8 = 6;
let OP_IS_NULL: u8 = 7;
let OP_IS_NOT_NULL: u8 = 8;
let OP_LIKE: u8 = 9;
let OP_IN: u8 = 10;
let OP_NOT_IN: u8 = 11;
let OP_BETWEEN: u8 = 12;

let LOGIC_AND: u8 = 1;
let LOGIC_OR: u8 = 2;

let AGG_NONE: u8 = 0;
let AGG_COUNT_STAR: u8 = 1;
let AGG_COUNT: u8 = 2;
let AGG_SUM: u8 = 3;
let AGG_AVG: u8 = 4;
let AGG_MIN: u8 = 5;
let AGG_MAX: u8 = 6;

let MAX_TEXT: i64 = 256;
let MAX_PREDS: i64 = 8;
let MAX_SETS: i64 = 16;

struct Value {
    kind: u8,
    int_val: i64,
    float_val: f64,
    bool_val: bool,
    text: u8[256],
    text_len: i64,
}

struct NameBuf {
    data: u8[64],
    len: i64,
}

struct Predicate {
    col_name: u8[64],
    col_len: i64,
    op: u8,
    val: Value,
    // For BETWEEN lo AND hi
    val_hi: Value,
    // For IN (v1, v2, ...) / NOT IN (...)
    list_vals: Value[8],
    list_count: i64,
}

struct WhereClause {
    has_where: bool,
    preds: Predicate[8],
    logic: u8[8],   // logic[i] joins preds[i-1] and preds[i] (LOGIC_AND / LOGIC_OR)
    pred_count: i64,
}

let ARITH_NONE: u8 = 0;
let ARITH_ADD: u8 = 1;
let ARITH_SUB: u8 = 2;
let ARITH_MUL: u8 = 3;
let ARITH_DIV: u8 = 4;

struct SetAssign {
    col_name: u8[64],
    col_len: i64,
    val: Value,
    arith_op: u8,
    arith_col: u8[64],
    arith_col_len: i64,
}

struct ColSpec {
    name: u8[64],
    name_len: i64,
    col_type: u8,
    flags: u8,
    has_fk: bool,
    fk_table: u8[64],
    fk_table_len: i64,
    fk_col: u8[64],
    fk_col_len: i64,
    fk_on_delete: u8,
    has_default: bool,
    default_val: Value,
}

struct Statement {
    kind: u8,
    table_name: u8[64],
    table_len: i64,
    // CREATE / DROP flags
    if_not_exists: bool,
    if_exists: bool,
    // CREATE TABLE
    col_specs: ColSpec[16],
    col_spec_count: i64,
    // INSERT (optional explicit column list + ON CONFLICT DO NOTHING)
    insert_cols: NameBuf[16],
    insert_col_count: i64,
    values: Value[16],
    value_count: i64,
    on_conflict_nothing: bool,
    // SELECT
    select_all: bool,
    select_distinct: bool,
    select_cols: NameBuf[16],
    select_col_count: i64,
    // INNER / LEFT / RIGHT / FULL JOIN
    has_join: bool,
    join_type: u8,
    join_table: u8[64],
    join_table_len: i64,
    join_left_col: u8[64],
    join_left_len: i64,
    join_right_col: u8[64],
    join_right_len: i64,
    // Aggregate + optional GROUP BY + HAVING
    agg_kind: u8,
    agg_col: u8[64],
    agg_col_len: i64,
    has_group_by: bool,
    group_col: u8[64],
    group_col_len: i64,
    has_having: bool,
    having_op: u8,
    having_val: Value,
    // Literal SELECT (no FROM)
    expr_is_version: bool,
    expr_is_uuidv7: bool,
    expr_val: Value,
    // EXPLAIN wrapper
    is_explain: bool,
    has_order_by: bool,
    order_col: u8[64],
    order_col_len: i64,
    order_desc: bool,
    has_limit: bool,
    limit_val: i64,
    has_offset: bool,
    offset_val: i64,
    // ALTER TABLE RENAME TO
    new_table_name: u8[64],
    new_table_len: i64,
    // UPDATE (multi-column SET)
    set_assigns: SetAssign[16],
    set_count: i64,
    // Shared
    where_clause: WhereClause,
}

fn empty_value() -> Value {
    return Value { kind: VAL_INT, int_val: 0, float_val: 0.0, bool_val: false, text: [0; 256], text_len: 0 };
}

fn null_value() -> Value {
    return Value { kind: VAL_NULL, int_val: 0, float_val: 0.0, bool_val: false, text: [0; 256], text_len: 0 };
}

fn int_value(iv: i64) -> Value {
    return Value { kind: VAL_INT, int_val: iv, float_val: 0.0, bool_val: false, text: [0; 256], text_len: 0 };
}

fn float_value(fv: f64) -> Value {
    return Value { kind: VAL_FLOAT, int_val: 0, float_val: fv, bool_val: false, text: [0; 256], text_len: 0 };
}

fn bool_value(bv: bool) -> Value {
    return Value { kind: VAL_BOOL, int_val: if bv { 1 } else { 0 }, float_val: 0.0, bool_val: bv, text: [0; 256], text_len: 0 };
}

fn empty_name() -> NameBuf {
    return NameBuf { data: [0; 64], len: 0 };
}

fn empty_pred() -> Predicate {
    return Predicate {
        col_name: [0; 64],
        col_len: 0,
        op: OP_EQ,
        val: empty_value(),
        val_hi: empty_value(),
        list_vals: [empty_value(); 8],
        list_count: 0,
    };
}

fn empty_set_assign() -> SetAssign {
    return SetAssign {
        col_name: [0; 64],
        col_len: 0,
        val: empty_value(),
        arith_op: ARITH_NONE,
        arith_col: [0; 64],
        arith_col_len: 0,
    };
}

fn empty_col_spec() -> ColSpec {
    return ColSpec {
        name: [0; 64],
        name_len: 0,
        col_type: 0,
        flags: 0,
        has_fk: false,
        fk_table: [0; 64],
        fk_table_len: 0,
        fk_col: [0; 64],
        fk_col_len: 0,
        fk_on_delete: 0,
        has_default: false,
        default_val: null_value(),
    };
}

fn empty_stmt() -> Statement {
    return Statement {
        kind: STMT_NONE,
        table_name: [0; 64],
        table_len: 0,
        if_not_exists: false,
        if_exists: false,
        col_specs: [empty_col_spec(); 16],
        col_spec_count: 0,
        insert_cols: [empty_name(); 16],
        insert_col_count: 0,
        values: [empty_value(); 16],
        value_count: 0,
        on_conflict_nothing: false,
        select_all: false,
        select_distinct: false,
        select_cols: [empty_name(); 16],
        select_col_count: 0,
        has_join: false,
        join_type: JOIN_INNER,
        join_table: [0; 64],
        join_table_len: 0,
        join_left_col: [0; 64],
        join_left_len: 0,
        join_right_col: [0; 64],
        join_right_len: 0,
        agg_kind: AGG_NONE,
        agg_col: [0; 64],
        agg_col_len: 0,
        has_group_by: false,
        group_col: [0; 64],
        group_col_len: 0,
        has_having: false,
        having_op: OP_EQ,
        having_val: empty_value(),
        expr_is_version: false,
        expr_is_uuidv7: false,
        expr_val: empty_value(),
        is_explain: false,
        has_order_by: false,
        order_col: [0; 64],
        order_col_len: 0,
        order_desc: false,
        has_limit: false,
        limit_val: 0,
        has_offset: false,
        offset_val: 0,
        new_table_name: [0; 64],
        new_table_len: 0,
        set_assigns: [empty_set_assign(); 16],
        set_count: 0,
        where_clause: WhereClause {
            has_where: false,
            preds: [empty_pred(); 8],
            logic: [LOGIC_AND; 8],
            pred_count: 0,
        },
    };
}
