// LlamaDB SQL — Recursive-Descent Parser (flat AST output)
// Supports: CREATE/DROP/SHOW TABLES, PK/UNIQUE/NOT NULL, INSERT (with column list),
// SELECT (qualified table.col, INNER JOIN, WHERE AND/OR/IS NULL/IS NOT NULL/LIKE,
// aggregates, GROUP BY, ORDER BY, LIMIT), multi-column UPDATE, DELETE, VACUUM,
// EXPLAIN, BEGIN/COMMIT/ROLLBACK, SELECT VERSION()/literal, SET.
namespace sql_parser;

struct Parser {
    pos: i64,
    err: u8[128],
    err_len: i64,
    has_err: bool,
}

fn cur(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_lexer::Token {
    if p.pos < toks.len { return toks[p.pos]; }
    return sql_lexer::make_tok(sql_lexer::TOK_EOF, "", 0);
}

fn peek(p: Parser&, toks: const sql_lexer::Token[:], offset: i64) -> sql_lexer::Token {
    if p.pos + offset < toks.len { return toks[p.pos + offset]; }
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

// Parses `col` or `table.col` into a single 64-byte buffer.
fn parse_col_ref(p: Parser&, toks: const sql_lexer::Token[:], dst: u8[:]) -> i64, bool {
    let t = cur(p, toks);
    if t.kind != sql_lexer::TOK_IDENT { return 0, false; }
    var n = catalog::copy_name(dst, t.text[0..t.text_len]);
    advance(p, toks);
    if cur(p, toks).kind == sql_lexer::TOK_DOT {
        advance(p, toks);
        let t2 = cur(p, toks);
        if t2.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected column name after '.'");
            return 0, false;
        }
        if n < dst.len {
            dst[n] = '.';
            n = n + 1;
        }
        var k: i64 = 0;
        while k < t2.text_len && n < dst.len {
            dst[n] = t2.text[k];
            n = n + 1;
            k = k + 1;
        }
        advance(p, toks);
    }
    return n, true;
}

fn parse_value(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Value, bool {
    let t = cur(p, toks);
    if t.kind == sql_lexer::TOK_INT {
        advance(p, toks);
        return sql_ast::int_value(t.int_val), true;
    }
    if t.kind == sql_lexer::TOK_FLOAT {
        advance(p, toks);
        return sql_ast::float_value(t.float_val), true;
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
        return sql_ast::bool_value(true), true;
    }
    if is_kw(p, toks, "FALSE") {
        advance(p, toks);
        return sql_ast::bool_value(false), true;
    }
    if is_kw(p, toks, "NULL") {
        advance(p, toks);
        return sql_ast::null_value(), true;
    }
    if is_kw(p, toks, "UUIDV7") {
        advance(p, toks);
        if cur(p, toks).kind == sql_lexer::TOK_LPAREN {
            advance(p, toks);
            if cur(p, toks).kind == sql_lexer::TOK_RPAREN { advance(p, toks); }
        }
        var ubuf: u8[36] = [0; 36];
        let ulen = pal_crypto::uuidv7(ubuf[0..36]);
        if ulen != 36 { fail(p, "failed to generate UUIDv7"); return sql_ast::empty_value(), false; }
        var v = sql_ast::empty_value();
        v.kind = sql_ast::VAL_TEXT;
        v.text_len = catalog::copy_name(v.text[0..sql_ast::MAX_TEXT], ubuf[0..36]);
        return v, true;
    }
    fail(p, "expected literal value (INT, TEXT, TRUE, FALSE, or NULL)");
    return sql_ast::empty_value(), false;
}

fn parse_where(p: Parser&, toks: const sql_lexer::Token[:], st: sql_ast::Statement&) -> bool {
    if !eat_kw(p, toks, "WHERE") { return true; }
    st.where_clause.has_where = true;
    while true {
        if st.where_clause.pred_count >= sql_ast::MAX_PREDS {
            return fail(p, "too many WHERE predicates (max 8)");
        }
        var pred = sql_ast::empty_pred();
        let clen, cok = parse_col_ref(p, toks, pred.col_name[0..64]);
        if !cok {
            return fail(p, "expected column name in WHERE clause");
        }
        pred.col_len = clen;

        if eat_kw(p, toks, "IS") {
            if eat_kw(p, toks, "NOT") {
                if !expect_kw(p, toks, "NULL", "expected NULL after IS NOT") { return false; }
                pred.op = sql_ast::OP_IS_NOT_NULL;
            } else {
                if !expect_kw(p, toks, "NULL", "expected NULL after IS") { return false; }
                pred.op = sql_ast::OP_IS_NULL;
            }
            pred.val = sql_ast::null_value();
        } else if eat_kw(p, toks, "LIKE") {
            pred.op = sql_ast::OP_LIKE;
            let val, vok = parse_value(p, toks);
            if !vok { return false; }
            pred.val = val;
        } else if eat_kw(p, toks, "BETWEEN") {
            pred.op = sql_ast::OP_BETWEEN;
            let lo_v, lok = parse_value(p, toks);
            if !lok { return false; }
            if !expect_kw(p, toks, "AND", "expected AND in BETWEEN clause") { return false; }
            let hi_v, hok = parse_value(p, toks);
            if !hok { return false; }
            pred.val = lo_v;
            pred.val_hi = hi_v;
        } else if eat_kw(p, toks, "IN") || (is_kw(p, toks, "NOT") && peek(p, toks, 1).kind == sql_lexer::TOK_IDENT && catalog::str_eq_ci(peek(p, toks, 1).text[0..peek(p, toks, 1).text_len], "IN")) {
            if eat_kw(p, toks, "NOT") {
                eat_kw(p, toks, "IN");
                pred.op = sql_ast::OP_NOT_IN;
            } else {
                pred.op = sql_ast::OP_IN;
            }
            if cur(p, toks).kind != sql_lexer::TOK_LPAREN {
                return fail(p, "expected '(' after IN");
            }
            advance(p, toks);
            while cur(p, toks).kind != sql_lexer::TOK_RPAREN && cur(p, toks).kind != sql_lexer::TOK_EOF {
                if pred.list_count >= 8 { return fail(p, "too many items in IN list (max 8)"); }
                let lv, vok = parse_value(p, toks);
                if !vok { return false; }
                pred.list_vals[pred.list_count] = lv;
                pred.list_count = pred.list_count + 1;
                if cur(p, toks).kind == sql_lexer::TOK_COMMA { advance(p, toks); }
                else { break; }
            }
            if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
                return fail(p, "expected ')' after IN list");
            }
            advance(p, toks);
        } else {
            let op_t = cur(p, toks);
            var op: u8 = 0;
            if op_t.kind == sql_lexer::TOK_EQ { op = sql_ast::OP_EQ; }
            else if op_t.kind == sql_lexer::TOK_NEQ { op = sql_ast::OP_NEQ; }
            else if op_t.kind == sql_lexer::TOK_LT { op = sql_ast::OP_LT; }
            else if op_t.kind == sql_lexer::TOK_LTE { op = sql_ast::OP_LTE; }
            else if op_t.kind == sql_lexer::TOK_GT { op = sql_ast::OP_GT; }
            else if op_t.kind == sql_lexer::TOK_GTE { op = sql_ast::OP_GTE; }
            else { return fail(p, "expected comparison operator (=, !=, <, <=, >, >=, LIKE, IS NULL)"); }
            pred.op = op;
            advance(p, toks);
            let val, vok = parse_value(p, toks);
            if !vok { return false; }
            pred.val = val;
        }

        let idx = st.where_clause.pred_count;
        st.where_clause.preds[idx] = pred;
        st.where_clause.pred_count = idx + 1;

        if eat_kw(p, toks, "AND") {
            if st.where_clause.pred_count < sql_ast::MAX_PREDS {
                st.where_clause.logic[st.where_clause.pred_count] = sql_ast::LOGIC_AND;
            }
        } else if eat_kw(p, toks, "OR") {
            if st.where_clause.pred_count < sql_ast::MAX_PREDS {
                st.where_clause.logic[st.where_clause.pred_count] = sql_ast::LOGIC_OR;
            }
        } else {
            break;
        }
    }
    return true;
}

fn parse_create_table(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_CREATE_TABLE;
    if !expect_kw(p, toks, "TABLE", "expected TABLE after CREATE") { return st, false; }
    if eat_kw(p, toks, "IF") {
        if !expect_kw(p, toks, "NOT", "expected NOT after IF") { return st, false; }
        if !expect_kw(p, toks, "EXISTS", "expected EXISTS after IF NOT") { return st, false; }
        st.if_not_exists = true;
    }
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
        // Optional table-level constraint: FOREIGN KEY (col) REFERENCES parent(pcol) [ON DELETE ...]
        if eat_kw(p, toks, "FOREIGN") {
            if !expect_kw(p, toks, "KEY", "expected KEY after FOREIGN") { return st, false; }
            if cur(p, toks).kind != sql_lexer::TOK_LPAREN { fail(p, "expected '(' after FOREIGN KEY"); return st, false; }
            advance(p, toks);
            let lc = cur(p, toks);
            if lc.kind != sql_lexer::TOK_IDENT { fail(p, "expected local column name in FOREIGN KEY"); return st, false; }
            var local_idx: i64 = -1;
            for si in st.col_spec_count {
                if catalog::str_eq_ci(st.col_specs[si].name[0..st.col_specs[si].name_len], lc.text[0..lc.text_len]) {
                    local_idx = si;
                }
            }
            if local_idx < 0 { fail(p, "unknown local column in FOREIGN KEY"); return st, false; }
            advance(p, toks);
            if cur(p, toks).kind != sql_lexer::TOK_RPAREN { fail(p, "expected ')' after FOREIGN KEY column"); return st, false; }
            advance(p, toks);
            if !expect_kw(p, toks, "REFERENCES", "expected REFERENCES after FOREIGN KEY (...)") { return st, false; }
            let rt = cur(p, toks);
            if rt.kind != sql_lexer::TOK_IDENT { fail(p, "expected referenced table name"); return st, false; }
            st.col_specs[local_idx].has_fk = true;
            st.col_specs[local_idx].fk_table_len = catalog::copy_name(st.col_specs[local_idx].fk_table[0..64], rt.text[0..rt.text_len]);
            advance(p, toks);
            if cur(p, toks).kind != sql_lexer::TOK_LPAREN { fail(p, "expected '(' after referenced table"); return st, false; }
            advance(p, toks);
            let rc = cur(p, toks);
            if rc.kind != sql_lexer::TOK_IDENT { fail(p, "expected referenced column name"); return st, false; }
            st.col_specs[local_idx].fk_col_len = catalog::copy_name(st.col_specs[local_idx].fk_col[0..64], rc.text[0..rc.text_len]);
            advance(p, toks);
            if cur(p, toks).kind != sql_lexer::TOK_RPAREN { fail(p, "expected ')' after referenced column"); return st, false; }
            advance(p, toks);
            st.col_specs[local_idx].fk_on_delete = catalog::FK_ON_DELETE_RESTRICT;
            if eat_kw(p, toks, "ON") {
                if !expect_kw(p, toks, "DELETE", "expected DELETE after ON") { return st, false; }
                if eat_kw(p, toks, "CASCADE") {
                    st.col_specs[local_idx].fk_on_delete = catalog::FK_ON_DELETE_CASCADE;
                } else if eat_kw(p, toks, "RESTRICT") {
                    st.col_specs[local_idx].fk_on_delete = catalog::FK_ON_DELETE_RESTRICT;
                } else if eat_kw(p, toks, "NO") {
                    if !expect_kw(p, toks, "ACTION", "expected ACTION after NO") { return st, false; }
                    st.col_specs[local_idx].fk_on_delete = catalog::FK_ON_DELETE_RESTRICT;
                } else {
                    fail(p, "expected CASCADE, RESTRICT, or NO ACTION after ON DELETE");
                    return st, false;
                }
            }
            if cur(p, toks).kind == sql_lexer::TOK_COMMA {
                advance(p, toks);
                continue;
            }
            break;
        }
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

        if eat_kw(p, toks, "INT") || eat_kw(p, toks, "INTEGER") || eat_kw(p, toks, "BIGINT") || eat_kw(p, toks, "INT4") || eat_kw(p, toks, "INT8") || eat_kw(p, toks, "SMALLINT") {
            spec.col_type = catalog::COL_INT;
        } else if eat_kw(p, toks, "SERIAL") || eat_kw(p, toks, "BIGSERIAL") || eat_kw(p, toks, "SMALLSERIAL") {
            spec.col_type = catalog::COL_INT;
            spec.flags = spec.flags | catalog::FLAG_SERIAL | catalog::FLAG_NOT_NULL;
        } else if eat_kw(p, toks, "FLOAT") || eat_kw(p, toks, "FLOAT8") || eat_kw(p, toks, "DOUBLE") || eat_kw(p, toks, "REAL") || eat_kw(p, toks, "NUMERIC") || eat_kw(p, toks, "DECIMAL") {
            spec.col_type = catalog::COL_FLOAT;
        } else if eat_kw(p, toks, "TEXT") || eat_kw(p, toks, "VARCHAR") || eat_kw(p, toks, "CHAR") || eat_kw(p, toks, "STRING") || eat_kw(p, toks, "UUID") || eat_kw(p, toks, "TIMESTAMP") || eat_kw(p, toks, "TIMESTAMPTZ") || eat_kw(p, toks, "JSON") || eat_kw(p, toks, "JSONB") {
            spec.col_type = catalog::COL_TEXT;
        } else if eat_kw(p, toks, "BOOL") || eat_kw(p, toks, "BOOLEAN") {
            spec.col_type = catalog::COL_BOOL;
        } else {
            fail(p, "expected column type (INT, FLOAT, TEXT, BOOL, UUID, TIMESTAMP, or JSON)");
            return st, false;
        }

        // Optional column constraints: PRIMARY KEY, UNIQUE, NOT NULL
        while true {
            if eat_kw(p, toks, "PRIMARY") {
                if !expect_kw(p, toks, "KEY", "expected KEY after PRIMARY") { return st, false; }
                spec.flags = spec.flags | catalog::FLAG_PRIMARY_KEY | catalog::FLAG_UNIQUE | catalog::FLAG_NOT_NULL;
            } else if eat_kw(p, toks, "UNIQUE") {
                spec.flags = spec.flags | catalog::FLAG_UNIQUE;
            } else if eat_kw(p, toks, "NOT") {
                if !expect_kw(p, toks, "NULL", "expected NULL after NOT") { return st, false; }
                spec.flags = spec.flags | catalog::FLAG_NOT_NULL;
            } else if eat_kw(p, toks, "DEFAULT") {
                let dv, dok = parse_value(p, toks);
                if !dok { return st, false; }
                spec.has_default = true;
                spec.default_val = dv;
            } else if eat_kw(p, toks, "REFERENCES") {
                let rt = cur(p, toks);
                if rt.kind != sql_lexer::TOK_IDENT { fail(p, "expected referenced table name"); return st, false; }
                spec.has_fk = true;
                spec.fk_table_len = catalog::copy_name(spec.fk_table[0..64], rt.text[0..rt.text_len]);
                advance(p, toks);
                if cur(p, toks).kind != sql_lexer::TOK_LPAREN { fail(p, "expected '(' after referenced table"); return st, false; }
                advance(p, toks);
                let rc = cur(p, toks);
                if rc.kind != sql_lexer::TOK_IDENT { fail(p, "expected referenced column name"); return st, false; }
                spec.fk_col_len = catalog::copy_name(spec.fk_col[0..64], rc.text[0..rc.text_len]);
                advance(p, toks);
                if cur(p, toks).kind != sql_lexer::TOK_RPAREN { fail(p, "expected ')' after referenced column"); return st, false; }
                advance(p, toks);
                spec.fk_on_delete = catalog::FK_ON_DELETE_RESTRICT;
                if eat_kw(p, toks, "ON") {
                    if !expect_kw(p, toks, "DELETE", "expected DELETE after ON") { return st, false; }
                    if eat_kw(p, toks, "CASCADE") {
                        spec.fk_on_delete = catalog::FK_ON_DELETE_CASCADE;
                    } else if eat_kw(p, toks, "RESTRICT") {
                        spec.fk_on_delete = catalog::FK_ON_DELETE_RESTRICT;
                    } else if eat_kw(p, toks, "NO") {
                        if !expect_kw(p, toks, "ACTION", "expected ACTION after NO") { return st, false; }
                        spec.fk_on_delete = catalog::FK_ON_DELETE_RESTRICT;
                    } else {
                        fail(p, "expected CASCADE, RESTRICT, or NO ACTION after ON DELETE");
                        return st, false;
                    }
                }
            } else {
                break;
            }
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

    // Optional explicit column list: INSERT INTO t (a, b) VALUES (...)
    if cur(p, toks).kind == sql_lexer::TOK_LPAREN {
        advance(p, toks);
        while cur(p, toks).kind != sql_lexer::TOK_RPAREN && cur(p, toks).kind != sql_lexer::TOK_EOF {
            if st.insert_col_count >= catalog::MAX_COLS {
                fail(p, "too many columns in INSERT (max 16)");
                return st, false;
            }
            let ct = cur(p, toks);
            if ct.kind != sql_lexer::TOK_IDENT {
                fail(p, "expected column name in INSERT column list");
                return st, false;
            }
            var nb = sql_ast::empty_name();
            nb.len = catalog::copy_name(nb.data[0..64], ct.text[0..ct.text_len]);
            st.insert_cols[st.insert_col_count] = nb;
            st.insert_col_count = st.insert_col_count + 1;
            advance(p, toks);
            if cur(p, toks).kind == sql_lexer::TOK_COMMA { advance(p, toks); }
            else { break; }
        }
        if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
            fail(p, "expected ')' after INSERT column list");
            return st, false;
        }
        advance(p, toks);
    }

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
        if cur(p, toks).kind == sql_lexer::TOK_COMMA { advance(p, toks); }
        else { break; }
    }
    if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
        fail(p, "expected ')' after VALUES list");
        return st, false;
    }
    advance(p, toks);
    // Optional: ON CONFLICT DO NOTHING
    if eat_kw(p, toks, "ON") {
        if !expect_kw(p, toks, "CONFLICT", "expected CONFLICT after ON") { return st, false; }
        if !expect_kw(p, toks, "DO", "expected DO after ON CONFLICT") { return st, false; }
        if !expect_kw(p, toks, "NOTHING", "expected NOTHING after ON CONFLICT DO") { return st, false; }
        st.on_conflict_nothing = true;
    }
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
        let alen, aok = parse_col_ref(p, toks, st.agg_col[0..64]);
        if !aok {
            fail(p, "expected column name inside aggregate function");
            return true, false;
        }
        st.agg_kind = ak;
        st.agg_col_len = alen;
    }
    if cur(p, toks).kind != sql_lexer::TOK_RPAREN {
        fail(p, "expected ')' after aggregate argument");
        return true, false;
    }
    advance(p, toks);
    return true, true;
}

fn is_agg_call(p: Parser&, toks: const sql_lexer::Token[:]) -> bool {
    let t = cur(p, toks);
    if t.kind != sql_lexer::TOK_IDENT { return false; }
    let s = t.text[0..t.text_len];
    let p1 = peek(p, toks, 1);
    if p1.kind != sql_lexer::TOK_LPAREN { return false; }
    return catalog::str_eq_ci(s, "COUNT") || catalog::str_eq_ci(s, "SUM")
        || catalog::str_eq_ci(s, "AVG") || catalog::str_eq_ci(s, "MIN") || catalog::str_eq_ci(s, "MAX");
}

fn parse_select(p: Parser&, toks: const sql_lexer::Token[:]) -> sql_ast::Statement, bool {
    var st = sql_ast::empty_stmt();
    st.kind = sql_ast::STMT_SELECT;
    if eat_kw(p, toks, "DISTINCT") {
        st.select_distinct = true;
    }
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
    if is_kw(p, toks, "UUIDV7") {
        advance(p, toks);
        if cur(p, toks).kind == sql_lexer::TOK_LPAREN {
            advance(p, toks);
            if cur(p, toks).kind == sql_lexer::TOK_RPAREN { advance(p, toks); }
        }
        st.kind = sql_ast::STMT_SELECT_EXPR;
        st.expr_is_uuidv7 = true;
        return st, true;
    }
    if cur(p, toks).kind == sql_lexer::TOK_INT || cur(p, toks).kind == sql_lexer::TOK_STR
        || is_kw(p, toks, "TRUE") || is_kw(p, toks, "FALSE") || is_kw(p, toks, "NULL") {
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
        while true {
            if is_agg_call(p, toks) {
                let _, aok = parse_agg(p, toks, st);
                if !aok { return st, false; }
            } else {
                if st.select_col_count >= catalog::MAX_COLS {
                    fail(p, "too many columns in SELECT (max 16)");
                    return st, false;
                }
                var nb = sql_ast::empty_name();
                let clen, cok = parse_col_ref(p, toks, nb.data[0..64]);
                if !cok {
                    fail(p, "expected column name or '*' in SELECT");
                    return st, false;
                }
                nb.len = clen;
                st.select_cols[st.select_col_count] = nb;
                st.select_col_count = st.select_col_count + 1;
            }
            if cur(p, toks).kind == sql_lexer::TOK_COMMA {
                advance(p, toks);
            } else {
                break;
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

    // Optional INNER / LEFT [OUTER] / RIGHT [OUTER] / FULL [OUTER] JOIN ... ON
    if eat_kw(p, toks, "INNER") {
        if !expect_kw(p, toks, "JOIN", "expected JOIN after INNER") { return st, false; }
        st.has_join = true;
        st.join_type = sql_ast::JOIN_INNER;
    } else if eat_kw(p, toks, "LEFT") {
        eat_kw(p, toks, "OUTER");
        if !expect_kw(p, toks, "JOIN", "expected JOIN after LEFT") { return st, false; }
        st.has_join = true;
        st.join_type = sql_ast::JOIN_LEFT;
    } else if eat_kw(p, toks, "RIGHT") {
        eat_kw(p, toks, "OUTER");
        if !expect_kw(p, toks, "JOIN", "expected JOIN after RIGHT") { return st, false; }
        st.has_join = true;
        st.join_type = sql_ast::JOIN_RIGHT;
    } else if eat_kw(p, toks, "FULL") {
        eat_kw(p, toks, "OUTER");
        if !expect_kw(p, toks, "JOIN", "expected JOIN after FULL") { return st, false; }
        st.has_join = true;
        st.join_type = sql_ast::JOIN_FULL;
    } else if eat_kw(p, toks, "JOIN") {
        st.has_join = true;
        st.join_type = sql_ast::JOIN_INNER;
    }
    if st.has_join {
        let jt = cur(p, toks);
        if jt.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected table name after JOIN");
            return st, false;
        }
        st.join_table_len = catalog::copy_name(st.join_table[0..64], jt.text[0..jt.text_len]);
        advance(p, toks);
        if !expect_kw(p, toks, "ON", "expected ON in JOIN clause") { return st, false; }
        let llen, lok = parse_col_ref(p, toks, st.join_left_col[0..64]);
        if !lok { fail(p, "expected left column in JOIN ON"); return st, false; }
        st.join_left_len = llen;
        if cur(p, toks).kind != sql_lexer::TOK_EQ {
            fail(p, "expected '=' in JOIN ON clause");
            return st, false;
        }
        advance(p, toks);
        let rlen, rok = parse_col_ref(p, toks, st.join_right_col[0..64]);
        if !rok { fail(p, "expected right column in JOIN ON"); return st, false; }
        st.join_right_len = rlen;
    }

    if !parse_where(p, toks, st) { return st, false; }

    if eat_kw(p, toks, "GROUP") {
        if !expect_kw(p, toks, "BY", "expected BY after GROUP") { return st, false; }
        let glen, gok = parse_col_ref(p, toks, st.group_col[0..64]);
        if !gok { fail(p, "expected column name after GROUP BY"); return st, false; }
        st.has_group_by = true;
        st.group_col_len = glen;
    }

    if eat_kw(p, toks, "HAVING") {
        // Accepts HAVING <agg_or_col> [(*|col)] <op> <val>
        if is_agg_call(p, toks) {
            advance(p, toks); // agg name
            if cur(p, toks).kind == sql_lexer::TOK_LPAREN {
                advance(p, toks);
                while cur(p, toks).kind != sql_lexer::TOK_RPAREN && cur(p, toks).kind != sql_lexer::TOK_EOF { advance(p, toks); }
                if cur(p, toks).kind == sql_lexer::TOK_RPAREN { advance(p, toks); }
            }
        } else if cur(p, toks).kind == sql_lexer::TOK_IDENT {
            advance(p, toks);
        }
        let op_t = cur(p, toks);
        var op: u8 = 0;
        if op_t.kind == sql_lexer::TOK_EQ { op = sql_ast::OP_EQ; }
        else if op_t.kind == sql_lexer::TOK_NEQ { op = sql_ast::OP_NEQ; }
        else if op_t.kind == sql_lexer::TOK_LT { op = sql_ast::OP_LT; }
        else if op_t.kind == sql_lexer::TOK_LTE { op = sql_ast::OP_LTE; }
        else if op_t.kind == sql_lexer::TOK_GT { op = sql_ast::OP_GT; }
        else if op_t.kind == sql_lexer::TOK_GTE { op = sql_ast::OP_GTE; }
        else { fail(p, "expected comparison operator in HAVING clause"); return st, false; }
        advance(p, toks);
        let hv, hok = parse_value(p, toks);
        if !hok { return st, false; }
        st.has_having = true;
        st.having_op = op;
        st.having_val = hv;
    }

    if eat_kw(p, toks, "ORDER") {
        if !expect_kw(p, toks, "BY", "expected BY after ORDER") { return st, false; }
        let olen, ook = parse_col_ref(p, toks, st.order_col[0..64]);
        if !ook { fail(p, "expected column name after ORDER BY"); return st, false; }
        st.has_order_by = true;
        st.order_col_len = olen;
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

    if eat_kw(p, toks, "OFFSET") {
        let ot = cur(p, toks);
        if ot.kind != sql_lexer::TOK_INT || ot.int_val < 0 {
            fail(p, "expected non-negative integer after OFFSET");
            return st, false;
        }
        st.has_offset = true;
        st.offset_val = ot.int_val;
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
    while true {
        if st.set_count >= sql_ast::MAX_SETS {
            fail(p, "too many SET assignments (max 16)");
            return st, false;
        }
        let col_t = cur(p, toks);
        if col_t.kind != sql_lexer::TOK_IDENT {
            fail(p, "expected column name after SET");
            return st, false;
        }
        var sa = sql_ast::empty_set_assign();
        sa.col_len = catalog::copy_name(sa.col_name[0..64], col_t.text[0..col_t.text_len]);
        advance(p, toks);

        if cur(p, toks).kind != sql_lexer::TOK_EQ {
            fail(p, "expected '=' in SET clause");
            return st, false;
        }
        advance(p, toks);

        // Support arithmetic expression: SET col = <col2> (+|-|*|/) <number>
        let rhs_t = cur(p, toks);
        if rhs_t.kind == sql_lexer::TOK_IDENT &&
           !catalog::str_eq_ci(rhs_t.text[0..rhs_t.text_len], "TRUE") &&
           !catalog::str_eq_ci(rhs_t.text[0..rhs_t.text_len], "FALSE") &&
           !catalog::str_eq_ci(rhs_t.text[0..rhs_t.text_len], "NULL") &&
           !catalog::str_eq_ci(rhs_t.text[0..rhs_t.text_len], "UUIDV7") {
            sa.arith_col_len = catalog::copy_name(sa.arith_col[0..64], rhs_t.text[0..rhs_t.text_len]);
            advance(p, toks);
            let op_t = cur(p, toks);
            if op_t.kind == sql_lexer::TOK_PLUS { sa.arith_op = sql_ast::ARITH_ADD; }
            else if op_t.kind == sql_lexer::TOK_MINUS { sa.arith_op = sql_ast::ARITH_SUB; }
            else if op_t.kind == sql_lexer::TOK_STAR { sa.arith_op = sql_ast::ARITH_MUL; }
            else if op_t.kind == sql_lexer::TOK_SLASH { sa.arith_op = sql_ast::ARITH_DIV; }
            else {
                fail(p, "expected arithmetic operator (+, -, *, /) in SET expression");
                return st, false;
            }
            advance(p, toks);
            let rv, rok = parse_value(p, toks);
            if !rok { return st, false; }
            if rv.kind != sql_ast::VAL_INT && rv.kind != sql_ast::VAL_FLOAT {
                fail(p, "expected numeric operand in SET arithmetic expression");
                return st, false;
            }
            sa.val = rv;
        } else {
            let v, ok = parse_value(p, toks);
            if !ok { return st, false; }
            sa.val = v;
        }
        st.set_assigns[st.set_count] = sa;
        st.set_count = st.set_count + 1;
        if cur(p, toks).kind == sql_lexer::TOK_COMMA { advance(p, toks); }
        else { break; }
    }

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

fn err_vec(p: Parser&) -> u8[>..] {
    var e: u8[>..] = [];
    for i in p.err_len { e.push(p.err[i]); }
    return e;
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
        if !expect_kw(p, toks, "TABLE", "expected TABLE after DROP") { return st, err_vec(p), false; }
        if eat_kw(p, toks, "IF") {
            if !expect_kw(p, toks, "EXISTS", "expected EXISTS after IF") { return st, err_vec(p), false; }
            st.if_exists = true;
        }
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected table name"); return st, err_vec(p), false; }
        st.kind = sql_ast::STMT_DROP_TABLE;
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        ok = true;
    }
    else if eat_kw(p, toks, "DESCRIBE") || eat_kw(p, toks, "DESC") {
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected table name after DESCRIBE"); return st, err_vec(p), false; }
        st.kind = sql_ast::STMT_DESCRIBE;
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        ok = true;
    }
    else if eat_kw(p, toks, "SHOW") {
        if eat_kw(p, toks, "TABLES") {
            st.kind = sql_ast::STMT_SHOW_TABLES;
            ok = true;
        } else if eat_kw(p, toks, "STATS") {
            st.kind = sql_ast::STMT_SHOW_STATS;
            ok = true;
        } else {
            fail(p, "expected TABLES or STATS after SHOW");
            return st, err_vec(p), false;
        }
    }
    else if eat_kw(p, toks, "ALTER") {
        if !expect_kw(p, toks, "TABLE", "expected TABLE after ALTER") { return st, err_vec(p), false; }
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected table name after ALTER TABLE"); return st, err_vec(p), false; }
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        if eat_kw(p, toks, "ADD") {
            eat_kw(p, toks, "COLUMN");
            let ct = cur(p, toks);
            if ct.kind != sql_lexer::TOK_IDENT { fail(p, "expected column name after ADD COLUMN"); return st, err_vec(p), false; }
            var spec = sql_ast::empty_col_spec();
            spec.name_len = catalog::copy_name(spec.name[0..64], ct.text[0..ct.text_len]);
            advance(p, toks);
            if eat_kw(p, toks, "INT") || eat_kw(p, toks, "INTEGER") || eat_kw(p, toks, "BIGINT") || eat_kw(p, toks, "INT4") || eat_kw(p, toks, "INT8") || eat_kw(p, toks, "SMALLINT") { spec.col_type = catalog::COL_INT; }
            else if eat_kw(p, toks, "FLOAT") || eat_kw(p, toks, "FLOAT8") || eat_kw(p, toks, "DOUBLE") || eat_kw(p, toks, "REAL") || eat_kw(p, toks, "NUMERIC") || eat_kw(p, toks, "DECIMAL") { spec.col_type = catalog::COL_FLOAT; }
            else if eat_kw(p, toks, "TEXT") || eat_kw(p, toks, "VARCHAR") || eat_kw(p, toks, "CHAR") || eat_kw(p, toks, "STRING") || eat_kw(p, toks, "UUID") || eat_kw(p, toks, "TIMESTAMP") || eat_kw(p, toks, "TIMESTAMPTZ") || eat_kw(p, toks, "JSON") || eat_kw(p, toks, "JSONB") { spec.col_type = catalog::COL_TEXT; }
            else if eat_kw(p, toks, "BOOL") || eat_kw(p, toks, "BOOLEAN") { spec.col_type = catalog::COL_BOOL; }
            else { fail(p, "expected column type (INT, FLOAT, TEXT, BOOL, UUID, TIMESTAMP, or JSON)"); return st, err_vec(p), false; }
            while true {
                if eat_kw(p, toks, "UNIQUE") { spec.flags = spec.flags | catalog::FLAG_UNIQUE; }
                else if eat_kw(p, toks, "NOT") {
                    if !expect_kw(p, toks, "NULL", "expected NULL after NOT") { return st, err_vec(p), false; }
                    spec.flags = spec.flags | catalog::FLAG_NOT_NULL;
                } else { break; }
            }
            st.col_specs[0] = spec;
            st.col_spec_count = 1;
            st.kind = sql_ast::STMT_ALTER_ADD_COL;
            ok = true;
        } else if eat_kw(p, toks, "RENAME") {
            if !expect_kw(p, toks, "TO", "expected TO after RENAME") { return st, err_vec(p), false; }
            let nn = cur(p, toks);
            if nn.kind != sql_lexer::TOK_IDENT { fail(p, "expected new table name"); return st, err_vec(p), false; }
            st.new_table_len = catalog::copy_name(st.new_table_name[0..64], nn.text[0..nn.text_len]);
            advance(p, toks);
            st.kind = sql_ast::STMT_ALTER_RENAME;
            ok = true;
        } else {
            fail(p, "expected ADD COLUMN or RENAME TO after ALTER TABLE");
            return st, err_vec(p), false;
        }
    }
    else if eat_kw(p, toks, "CHECKPOINT") { st.kind = sql_ast::STMT_CHECKPOINT; ok = true; }
    else if eat_kw(p, toks, "INSERT") { st, ok = parse_insert(p, toks); }
    else if eat_kw(p, toks, "SELECT") { st, ok = parse_select(p, toks); }
    else if eat_kw(p, toks, "EXPLAIN") {
        if !expect_kw(p, toks, "SELECT", "expected SELECT after EXPLAIN") { return st, err_vec(p), false; }
        st, ok = parse_select(p, toks);
        st.is_explain = true;
    }
    else if eat_kw(p, toks, "UPDATE") { st, ok = parse_update(p, toks); }
    else if eat_kw(p, toks, "DELETE") { st, ok = parse_delete(p, toks); }
    else if eat_kw(p, toks, "VACUUM") {
        st.kind = sql_ast::STMT_VACUUM;
        let nt = cur(p, toks);
        if nt.kind == sql_lexer::TOK_IDENT {
            st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
            advance(p, toks);
        }
        ok = true;
    }
    else if eat_kw(p, toks, "TRUNCATE") {
        eat_kw(p, toks, "TABLE");
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected table name after TRUNCATE"); return st, err_vec(p), false; }
        st.kind = sql_ast::STMT_TRUNCATE;
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        ok = true;
    }
    else if eat_kw(p, toks, "SET") { st.kind = sql_ast::STMT_SET; ok = true; }
    else if eat_kw(p, toks, "BEGIN") { st.kind = sql_ast::STMT_BEGIN; ok = true; }
    else if eat_kw(p, toks, "COMMIT") { st.kind = sql_ast::STMT_COMMIT; ok = true; }
    else if eat_kw(p, toks, "ROLLBACK") {
        if eat_kw(p, toks, "TO") {
            eat_kw(p, toks, "SAVEPOINT");
            let nt = cur(p, toks);
            if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected savepoint name"); return st, err_vec(p), false; }
            st.kind = sql_ast::STMT_ROLLBACK_TO;
            st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
            advance(p, toks);
        } else {
            st.kind = sql_ast::STMT_ROLLBACK;
        }
        ok = true;
    }
    else if eat_kw(p, toks, "SAVEPOINT") {
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected savepoint name"); return st, err_vec(p), false; }
        st.kind = sql_ast::STMT_SAVEPOINT;
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        ok = true;
    }
    else if eat_kw(p, toks, "RELEASE") {
        eat_kw(p, toks, "SAVEPOINT");
        let nt = cur(p, toks);
        if nt.kind != sql_lexer::TOK_IDENT { fail(p, "expected savepoint name"); return st, err_vec(p), false; }
        st.kind = sql_ast::STMT_RELEASE_SP;
        st.table_len = catalog::copy_name(st.table_name[0..64], nt.text[0..nt.text_len]);
        advance(p, toks);
        ok = true;
    }
    else { fail(p, "unknown SQL statement"); ok = false; }

    if ok && cur(p, toks).kind == sql_lexer::TOK_SEMI {
        advance(p, toks);
    }
    return st, err_vec(p), ok;
}
