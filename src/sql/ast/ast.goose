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

let AGG_NONE: u8 = 0;
let AGG_COUNT_STAR: u8 = 1;
let AGG_COUNT: u8 = 2;
let AGG_SUM: u8 = 3;
let AGG_AVG: u8 = 4;
let AGG_MIN: u8 = 5;
let AGG_MAX: u8 = 6;

let VAL_INT: u8 = 1;
let VAL_TEXT: u8 = 2;
let VAL_BOOL: u8 = 3;

let OP_EQ: u8 = 1;
let OP_NEQ: u8 = 2;
let OP_LT: u8 = 3;
let OP_LTE: u8 = 4;
let OP_GT: u8 = 5;
let OP_GTE: u8 = 6;

let MAX_TEXT: i64 = 128;

struct Value {
    kind: u8,
    int_val: i64,
    bool_val: bool,
    text: u8[128],
    text_len: i64,
}

struct NameBuf {
    data: u8[64],
    len: i64,
}

struct WhereClause {
    has_where: bool,
    col_name: u8[64],
    col_len: i64,
    op: u8,
    val: Value,
}

struct ColSpec {
    name: u8[64],
    name_len: i64,
    col_type: u8,
}

struct Statement {
    kind: u8,
    table_name: u8[64],
    table_len: i64,
    // CREATE TABLE
    col_specs: ColSpec[16],
    col_spec_count: i64,
    // INSERT
    values: Value[16],
    value_count: i64,
    // SELECT
    select_all: bool,
    select_cols: NameBuf[16],
    select_col_count: i64,
    // Aggregate (single aggregate per SELECT in current slice)
    agg_kind: u8,
    agg_col: u8[64],
    agg_col_len: i64,
    // Literal SELECT (no FROM)
    expr_is_version: bool,
    expr_val: Value,
    // EXPLAIN wrapper
    is_explain: bool,
    has_order_by: bool,
    order_col: u8[64],
    order_col_len: i64,
    order_desc: bool,
    has_limit: bool,
    limit_val: i64,
    // UPDATE
    set_col: u8[64],
    set_col_len: i64,
    set_val: Value,
    // Shared
    where_clause: WhereClause,
}

fn empty_value() -> Value {
    return Value { kind: VAL_INT, int_val: 0, bool_val: false, text: [0; 128], text_len: 0 };
}

fn empty_name() -> NameBuf {
    return NameBuf { data: [0; 64], len: 0 };
}

fn empty_col_spec() -> ColSpec {
    return ColSpec { name: [0; 64], name_len: 0, col_type: 0 };
}

fn empty_stmt() -> Statement {
    return Statement {
        kind: STMT_NONE,
        table_name: [0; 64],
        table_len: 0,
        col_specs: [empty_col_spec(); 16],
        col_spec_count: 0,
        values: [empty_value(); 16],
        value_count: 0,
        select_all: false,
        select_cols: [empty_name(); 16],
        select_col_count: 0,
        agg_kind: AGG_NONE,
        agg_col: [0; 64],
        agg_col_len: 0,
        expr_is_version: false,
        expr_val: empty_value(),
        is_explain: false,
        has_order_by: false,
        order_col: [0; 64],
        order_col_len: 0,
        order_desc: false,
        has_limit: false,
        limit_val: 0,
        set_col: [0; 64],
        set_col_len: 0,
        set_val: empty_value(),
        where_clause: WhereClause {
            has_where: false,
            col_name: [0; 64],
            col_len: 0,
            op: OP_EQ,
            val: empty_value(),
        },
    };
}
