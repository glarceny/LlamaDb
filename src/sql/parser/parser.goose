// LlamaDB SQL — Recursive-Descent Parser (flat AST output)
namespace sql_parser;

struct Parser {
    pos: i64,
    err: u8[128],
    err_len: i64,
    has_err: bool,
}

fn cur(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_lexer::Token {
    if p.pos < toks.len {
        return toks[p.pos];
    }
    return sql_lexer::make_tok(sql_lexer::TOK_EOF, "", 0);
}

fn advance(p: Parser&, toks: const sql_lexer::Token[:]) {
    if p.pos < toks.len { p.pos = p.pos + 1; }
}

fn fail(p: Parser&, msg: const u8[:]) -> bool {
    if !p.has_err {
        p.err_len = catalog::copy_name(p.err[0..128], msg);
        p.has_err = true;
    }
    return false;
}

fn is_kw(p: Parser&, toks: const sql_lexer::Token[:], kw: const u8[:]) -> bool {
    let t = cur(p, toks);
    return t.kind == sql_lexer::TOK_IDENT && catalog::str_eq_ci(t.text[0..t.text_len], kw);
}

fn eat_kw(p: Parser&, toks: const sql_lexer::Token[:], kw: const u8[:]) -> bool {
    if is_kw(p, toks, kw) {
        advance(p, toks);
        return true;
    }
    return false;
}

fn expect_kw(p: Parser&, toks: const sql_lexer::Token[:], kw: const u8[:], msg: const u8[:]) -> bool {
    if eat_kw(p, toks, kw) { return true; }
    return fail(p, msg);
}

fn parse_value(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Value, bool {
    let t = cur(p, toks);
    if t.kind == sql_lexer::TOK_INT {
        advance(p, toks);
        return sql_ast::Value { kind: sql_ast::VAL_INT, int_val: t.int_val, bool_val: false, text: [0; 128], text_len: 0 }, true;
    }
    if t.kind == sql_lexer::TOK_STR {
        advance(p, toks);
        var v = sql_ast::empty_value();
        v.kind = sql_ast::VAL_TEXT;
        v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], t.text[0..t.text_len]);
        return v, true;
    }
    if is_kw(p, toks, "TRUE") {
        advance(p, toks);
        return sql_ast::Value { kind: sql_ast::VAL_BOOL, int_val: 1, bool_val: true, text: [0; 128], text_len: 0 }, true;
    }
    if is_kw(p, toks, "FALSE") {
        advance(p, toks);
        return sql_ast::Value { kind: sql_ast::VAL_BOOL, int_val: 0, bool_val: false, text: [0; 128], text_len: 0 }, true;
    }
    fail(p, "expected literal value (INT, TEXT, TRUE, or FALSE)");
    return sql_ast::empty_value(), false;
}

fn parse_where(p: Parser&, toks: const sql_lexer::Token[:], st: sql_ast::Statement&) -> bool {
    if !eat_kw(p, toks, "WHERE") { return true; }
    let col_t = cur(p, toks);
    if col_t.kind != sql_lexer::TOK_IDENT {
        return fail(p, "expected column name after WHERE");
    }
    st.where_clause.has_where = true;
    st.where_clause.col_len = catalog::copy_name(st.where_clause.col_name[0..64], col_t.text[0..col_t.text_len]);
    advance(p, toks);

    let op_t = cur(p, toks);
    var op: u8 = 0;
    if op_t.kind == sql_lexer::TOK_EQ { op = sql_ast::OP_EQ; }
    else if op_t.kind == sql_lexer::TOK_NEQ { op = sql_ast::OP_NEQ; }
    else if op_t.kind == sql_lexer::TOK_LT { op = sql_ast::OP_LT; }
    else if op_t.kind == sql_lexer::TOK_LTE { op = sql_ast::OP_LTE; }
    else if op_t.kind == sql_lexer::TOK_GT { op = sql_ast::OP_GT; }
    else if op_t.kind == sql_lexer::TOK_GTE { op = sql_ast::OP_GTE; }
    else { return fail(p, "expected comparison operator (=, !=, <, <=, >, >=)"); }
    st.where_clause.op = op;
    advance(p, toks);

    let val, ok = parse_value(p, toks);
    if !ok { return false; }
    st.where_clause.val = val;
    return true;
}

fn parse_create_table(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_CREATE_TABLE;
    if !expect_kw(p, toks, "TABLE", "expected TABLE after CREATE") { return st, false; }
    let name_t = cur(p, toks);
    if name_t.kind != sql_lexer::TOK_IDENT {
        fail(p, "expected table name");
        return st, false;
    }
    st.table_len = catalog::copy_name(st.table_name[0..64], name_t.text[0..name_t.text_len]);
    advance(p, toks);

    if cur(p, toks).kind != sql_lexer::TOK_LPAREN {
        fail(p, "expected '(' after table name");
        return st, false;
    }
    advance(p, toks);

    while cur(p, toks).kind != sql_lexer::TOK_RPAREN && cur(p, toks).kind != sql_lexer::TOK_EOF {
        if st.col_spec_count >= catalog::MAX_COLS {
            fail(p, "too many columns (max 16)");
            return st, false;
        }
        let ct = cur(p, toks);
        if ct.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected column name");
            return st, false;
        }
        var spec = sql_ast::empty_col_spec();
        spec.name_len = catalog::copy_name(spec.name[0..64], ct.text[0..ct.text_len]);
        advance(p, toks);

        if eat_kw(p, toks, "INT") || eat_kw(p, toks, "INTEGER") || eat_kw(p, toks, "BIGINT") {
            spec.col_type = catalog::COL_INT;
        } else if eat_kw(p, toks, "TEXT") || eat_kw(p, toks, "VARCHAR") || eat_kw(p, toks, "STRING") {
            spec.col_type = catalog::COL_TEXT;
        } else if eat_kw(p, toks, "BOOL") || eat_kw(p, toks, "BOOLEAN") {
            spec.col_type = catalog::COL_BOOL;
        } else {
            fail(p, "expected column type (INT, TEXT, or BOOL)");
            return st, false;
        }
        st.col_specs[st.col_spec_count] = spec;
        st.col_spec_count = st.col_spec_count + 1;

        if cur(p, toks).kind == sql_lexer::TOK_COMMA {
            advance(p, toks);
        } else {
            break;
        }
    }
    if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
        fail(p, "expected ')' after column definitions");
        return st, false;
    }
    advance(p, toks);
    if st.col_spec_count == 0 {
        fail(p, "table must have at least one column");
        return st, false;
    }
    return st, true;
}

fn parse_insert(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_INSERT;
    if !expect_kw(p, toks, "INTO", "expected INTO after INSERT") { return st, false; }
    let name_t = cur(p, toks);
    if name_t.kind != sql_lexer::TOK_IDENT {
        fail(p, "expected table name");
        return st, false;
    }
    st.table_len = catalog::copy_name(st.table_name[0..64], name_t.text[0..name_t.text_len]);
    advance(p, toks);

    if !expect_kw(p, toks, "VALUES", "expected VALUES in INSERT") { return st, false; }
    if cur(p, toks).kind != sql_lexer::TOK_LPAREN {
        fail(p, "expected '(' after VALUES");
        return st, false;
    }
    advance(p, toks);

    while cur(p, toks).kind != sql_lexer::TOK_RPAREN && cur(p, toks).kind != sql_lexer::TOK_EOF {
        if st.value_count >= catalog::MAX_COLS {
            fail(p, "too many values (max 16)");
            return st, false;
        }
        let v, ok = parse_value(p, toks);
        if !ok { return st, false; }
        st.values[st.value_count] = v;
        st.value_count = st.value_count + 1;
        if cur(p, toks).kind == sql_lexer::TOK_COMMA {
            advance(p, toks);
        } else {
            break;
        }
    }
    if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
        fail(p, "expected ')' after VALUES list");
        return st, false;
    }
    advance(p, toks);
    return st, true;
}

fn parse_agg(p: Parser&, toks: const sql_lexer::Token[:], st: sql_ast::Statement&) -> bool, bool {
    var ak: u8 = sql_ast::AGG_NONE;
    if eat_kw(p, toks, "COUNT") { ak = sql_ast::AGG_COUNT; }
    else if eat_kw(p, toks, "SUM") { ak = sql_ast::AGG_SUM; }
    else if eat_kw(p, toks, "AVG") { ak = sql_ast::AGG_AVG; }
    else if eat_kw(p, toks, "MIN") { ak = sql_ast::AGG_MIN; }
    else if eat_kw(p, toks, "MAX") { ak = sql_ast::AGG_MAX; }
    else { return false, true; }

    if cur(p, toks).kind != sql_lexer::TOK_LPAREN {
        fail(p, "expected '(' after aggregate function");
        return true, false;
    }
    advance(p, toks);
    if ak == sql_ast::AGG_COUNT && cur(p, toks).kind == sql_lexer::TOK_STAR {
        st.agg_kind = sql_ast::AGG_COUNT_STAR;
        advance(p, toks);
    } else {
        let ct = cur(p, toks);
        if ct.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected column name inside aggregate function");
            return true, false;
        }
        st.agg_kind = ak;
        st.agg_col_len = catalog::copy_name(st.agg_col[0..64], ct.text[0..ct.text_len]);
        advance(p, toks);
    }
    if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
        fail(p, "expected ')' after aggregate argument");
        return true, false;
    }
    advance(p, toks);
    return true, true;
}

fn parse_select(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_SELECT;
    // Literal SELECT without FROM: SELECT VERSION() | SELECT 1 | SELECT 'hi'
    if is_kw(p, toks, "VERSION") {
        advance(p, toks);
        if cur(p, toks).kind == sql_lexer::TOK_LPAREN {
            advance(p, toks);
            if cur(p, toks).kind == sql_lexer::TOK_RPAREN { advance(p, toks); }
        }
        st.kind = sql_ast::STMT_SELECT_EXPR;
        st.expr_is_version = true;
        return st, true;
    }
    if cur(p, toks).kind == sql_lexer::TOK_INT || cur(p, toks).kind == sql_lexer::TOK_STR || is_kw(p, toks, "TRUE") || is_kw(p, toks, "FALSE") {
        let v, vok = parse_value(p, toks);
        if !vok { return st, false; }
        st.kind = sql_ast::STMT_SELECT_EXPR;
        st.expr_val = v;
        return st, true;
    }
    if cur(p, toks).kind == sql_lexer::TOK_STAR {
        st.select_all = true;
        advance(p, toks);
    } else {
        let was_agg, aok = parse_agg(p, toks, st);
        if !aok { return st, false; }
        if !was_agg {
            while true {
                if st.select_col_count >= catalog::MAX_COLS {
                    fail(p, "too many columns in SELECT (max 16)");
                    return st, false;
                }
                let ct = cur(p, toks);
                if ct.kind != sql_lexer::TOK_IDENT {
                    fail(p, "expected column name or '*' in SELECT");
                    return st, false;
                }
                var nb = sql_ast::empty_name();
                nb.len = catalog::copy_name(nb.data[0..64], ct.text[0..ct.text_len]);
                st.select_cols[st.select_col_count] = nb;
                st.select_col_count = st.select_col_count + 1;
                advance(p, toks);
                if cur(p, toks).kind == sql_lexer::TOK_COMMA {
                    advance(p, toks);
                } else {
                    break;
                }
            }
        }
    }
    if !expect_kw(p, toks, "FROM", "expected FROM in SELECT") { return st, false; }
    let name_t = cur(p, toks);
    if name_t.kind != sql_lexer::TOK_IDENT {
        fail(p, "expected table name after FROM");
        return st, false;
    }
    st.table_len = catalog::copy_name(st.table_name[0..64], name_t.text[0..name_t.text_len]);
    advance(p, toks);

    if !parse_where(p, toks, st) { return st, false; }

    if eat_kw(p, toks, "ORDER") {
        if !expect_kw(p, toks, "BY", "expected BY after ORDER") { return st, false; }
        let oc = cur(p, toks);
        if oc.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected column name after ORDER BY");
            return st, false;
        }
        st.has_order_by = true;
        st.order_col_len = catalog::copy_name(st.order_col[0..64], oc.text[0..oc.text_len]);
        advance(p, toks);
        if eat_kw(p, toks, "DESC") { st.order_desc = true; }
        else { eat_kw(p, toks, "ASC"); }
    }

    if eat_kw(p, toks, "LIMIT") {
        let lt = cur(p, toks);
        if lt.kind != sql_lexer::TOK_INT || lt.int_val < 0 {
            fail(p, "expected non-negative integer after LIMIT");
            return st, false;
        }
        st.has_limit = true;
        st.limit_val = lt.int_val;
        advance(p, toks);
    }

    return st, true;
}

fn parse_update(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_UPDATE;
    let name_t = cur(p, toks);
    if name_t.kind != sql_lexer::TOK_IDENT {
        fail(p, "expected table name after UPDATE");
        return st, false;
    }
    st.table_len = catalog::copy_name(st.table_name[0..64], name_t.text[0..name_t.text_len]);
    advance(p, toks);

    if !expect_kw(p, toks, "SET", "expected SET in UPDATE") { return st, false; }
    let col_t = cur(p, toks);
    if col_t.kind != sql_lexer::TOK_IDENT {
        fail(p, "expected column name after SET");
        return st, false;
    }
    st.set_col_len = catalog::copy_name(st.set_col[0..64], col_t.text[0..col_t.text_len]);
    advance(p, toks);

    if cur(p, toks).kind != sql_lexer::TOK_EQ {
        fail(p, "expected '=' in SET clause");
        return st, false;
    }
    advance(p, toks);

    let v, ok = parse_value(p, toks);
    if !ok { return st, false; }
    st.set_val = v;

    if !parse_where(p, toks, st) { return st, false; }
    return st, true;
}

fn parse_delete(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_DELETE;
    if !expect_kw(p, toks, "FROM", "expected FROM after DELETE") { return st, false; }
    let name_t = cur(p, toks);
    if name_t.kind != sql_lexer::TOK_IDENT {
        fail(p, "expected table name after DELETE FROM");
        return st, false;
    }
    st.table_len = catalog::copy_name(st.table_name[0..64], name_t.text[0..name_t.text_len]);
    advance(p, toks);
    if !parse_where(p, toks, st) { return st, false; }
    return st, true;
}

fn parse(sql: const u8[:]) -> sql_ast::Statement, u8[>..], bool {
    let toks, lok = sql_lexer::tokenize(sql);
    if !lok {
        var em: u8[>..] = [];
        if toks.len > 0 {
            let last = toks[toks.len - 1];
            for i in last.text_len { em.push(last.text[i]); }
        } else {
            em.append("lexer error");
        }
        return sql_ast::empty_stmt(), em, false;
    }
    var p = Parser { pos: 0, err: [0; 128], err_len: 0, has_err: false };
    var st = sql_ast::empty_stmt();
    var ok = false;

    if eat_kw(p, toks, "CREATE") { st, ok = parse_create_table(p, toks); }
    else if eat_kw(p, toks, "DROP") {
        if !expect_kw(p, toks, "TABLE", "expected TABLE after DROP") {
            var e: u8[>..] = [];
            for i in p.err_len { e.push(p.err[i]); }
            return st, e, false;
        }
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected table name");
            var e: u8[>..] = [];
            for i in p.err_len { e.push(p.err[i]); }
            return st, e, false;
        }
        st.kind = sql_ast::STMT_DROP_TABLE;
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        ok = true;
    }
    else if eat_kw(p, toks, "SHOW") {
        if !expect_kw(p, toks, "TABLES", "expected TABLES after SHOW") {
            var e: u8[>..] = [];
            for i in p.err_len { e.push(p.err[i]); }
            return st, e, false;
        }
        st.kind = sql_ast::STMT_SHOW_TABLES;
        ok = true;
    }
    else if eat_kw(p, toks, "INSERT") { st, ok = parse_insert(p, toks); }
    else if eat_kw(p, toks, "SELECT") { st, ok = parse_select(p, toks); }
    else if eat_kw(p, toks, "EXPLAIN") {
        if !expect_kw(p, toks, "SELECT", "expected SELECT after EXPLAIN") {
            var e: u8[>..] = [];
            for i in p.err_len { e.push(p.err[i]); }
            return st, e, false;
        }
        st, ok = parse_select(p, toks);
        st.is_explain = true;
    }
    else if eat_kw(p, toks, "SET") { st.kind = sql_ast::STMT_SET; ok = true; }
    else if eat_kw(p, toks, "UPDATE") { st, ok = parse_update(p, toks); }
    else if eat_kw(p, toks, "DELETE") { st, ok = parse_delete(p, toks); }
    else if eat_kw(p, toks, "BEGIN") { st.kind = sql_ast::STMT_BEGIN; ok = true; }
    else if eat_kw(p, toks, "COMMIT") { st.kind = sql_ast::STMT_COMMIT; ok = true; }
    else if eat_kw(p, toks, "ROLLBACK") { st.kind = sql_ast::STMT_ROLLBACK; ok = true; }
    else { fail(p, "unknown SQL statement"); ok = false; }

    if ok && cur(p, toks).kind == sql_lexer::TOK_SEMI {
        advance(p, toks);
    }
    var em: u8[>..] = [];
    for i in p.err_len { em.push(p.err[i]); }
    return st, em, ok;
}
