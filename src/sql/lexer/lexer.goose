// LlamaDB SQL — Lexer / Tokenizer (flat fixed-size tokens, zero heap alloc)
namespace sql_lexer;

let TOK_EOF: u8 = 0;
let TOK_IDENT: u8 = 1;
let TOK_INT: u8 = 2;
let TOK_STR: u8 = 3;
let TOK_LPAREN: u8 = 4;
let TOK_RPAREN: u8 = 5;
let TOK_COMMA: u8 = 6;
let TOK_SEMI: u8 = 7;
let TOK_STAR: u8 = 8;
let TOK_EQ: u8 = 9;
let TOK_NEQ: u8 = 10;
let TOK_LT: u8 = 11;
let TOK_LTE: u8 = 12;
let TOK_GT: u8 = 13;
let TOK_GTE: u8 = 14;
let TOK_ERROR: u8 = 15;
let TOK_DOT: u8 = 16;
let TOK_FLOAT: u8 = 17;
let TOK_PLUS: u8 = 18;
let TOK_MINUS: u8 = 19;
let TOK_SLASH: u8 = 20;

let MAX_TOK_TEXT: i64 = 256;

struct Token {
    kind: u8,
    text: u8[256],
    text_len: i64,
    int_val: i64,
    float_val: f64,
}

fn make_tok(kind: u8, s: const u8[:], iv: i64) -> Token {
    var t = Token { kind: kind, text: [0; 256], text_len: 0, int_val: iv, float_val: 0.0 };
    t.text_len = catalog::copy_name(t.text[0..MAX_TOK_TEXT], s);
    return t;
}

fn is_space(c: u8) -> bool {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

fn is_alpha(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

fn is_digit(c: u8) -> bool {
    return c >= '0' && c <= '9';
}

fn is_alnum(c: u8) -> bool {
    return is_alpha(c) || is_digit(c);
}

fn tokenize(input: const u8[:]) -> Token[>..], bool {
    var toks: Token[>..] = [];
    var i: i64 = 0;
    let n = input.len;

    while i < n {
        let c = input[i];
        if is_space(c) {
            i = i + 1;
            continue;
        }
        // Line comment: -- ...
        if c == '-' && i + 1 < n && input[i + 1] == '-' {
            i = i + 2;
            while i < n && input[i] != '\n' { i = i + 1; }
            continue;
        }
        if c == '(' { toks.push(make_tok(TOK_LPAREN, "(", 0)); i = i + 1; continue; }
        if c == ')' { toks.push(make_tok(TOK_RPAREN, ")", 0)); i = i + 1; continue; }
        if c == ',' { toks.push(make_tok(TOK_COMMA, ",", 0)); i = i + 1; continue; }
        if c == ';' { toks.push(make_tok(TOK_SEMI, ";", 0)); i = i + 1; continue; }
        if c == '.' { toks.push(make_tok(TOK_DOT, ".", 0)); i = i + 1; continue; }
        if c == '*' { toks.push(make_tok(TOK_STAR, "*", 0)); i = i + 1; continue; }
        if c == '+' { toks.push(make_tok(TOK_PLUS, "+", 0)); i = i + 1; continue; }
        if c == '/' { toks.push(make_tok(TOK_SLASH, "/", 0)); i = i + 1; continue; }
        if c == '-' && (i + 1 >= n || !is_digit(input[i + 1])) {
            toks.push(make_tok(TOK_MINUS, "-", 0));
            i = i + 1;
            continue;
        }
        if c == '=' { toks.push(make_tok(TOK_EQ, "=", 0)); i = i + 1; continue; }
        if c == '!' && i + 1 < n && input[i + 1] == '=' {
            toks.push(make_tok(TOK_NEQ, "!=", 0));
            i = i + 2;
            continue;
        }
        if c == '<' {
            if i + 1 < n && input[i + 1] == '=' {
                toks.push(make_tok(TOK_LTE, "<=", 0));
                i = i + 2;
            } else if i + 1 < n && input[i + 1] == '>' {
                toks.push(make_tok(TOK_NEQ, "<>", 0));
                i = i + 2;
            } else {
                toks.push(make_tok(TOK_LT, "<", 0));
                i = i + 1;
            }
            continue;
        }
        if c == '>' {
            if i + 1 < n && input[i + 1] == '=' {
                toks.push(make_tok(TOK_GTE, ">=", 0));
                i = i + 2;
            } else {
                toks.push(make_tok(TOK_GT, ">", 0));
                i = i + 1;
            }
            continue;
        }
        // String literal '...' (supports '' escape)
        if c == '\'' {
            i = i + 1;
            var t = Token { kind: TOK_STR, text: [0; 256], text_len: 0, int_val: 0, float_val: 0.0 };
            var closed = false;
            while i < n {
                if input[i] == '\'' {
                    if i + 1 < n && input[i + 1] == '\'' {
                        if t.text_len >= MAX_TOK_TEXT {
                            toks.push(make_tok(TOK_ERROR, "string literal exceeds 256 byte limit", 0));
                            return toks, false;
                        }
                        t.text[t.text_len] = '\'';
                        t.text_len = t.text_len + 1;
                        i = i + 2;
                    } else {
                        i = i + 1;
                        closed = true;
                        break;
                    }
                } else {
                    if t.text_len >= MAX_TOK_TEXT {
                        toks.push(make_tok(TOK_ERROR, "string literal exceeds 256 byte limit", 0));
                        return toks, false;
                    }
                    t.text[t.text_len] = input[i];
                    t.text_len = t.text_len + 1;
                    i = i + 1;
                }
            }
            if !closed {
                toks.push(make_tok(TOK_ERROR, "unterminated string literal", 0));
                return toks, false;
            }
            toks.push(t);
            continue;
        }
        // Integer or floating-point literal (including negative numbers)
        if is_digit(c) || (c == '-' && i + 1 < n && is_digit(input[i + 1])) {
            var neg = false;
            var t = Token { kind: TOK_INT, text: [0; 256], text_len: 0, int_val: 0, float_val: 0.0 };
            if c == '-' {
                neg = true;
                t.text[0] = c;
                t.text_len = 1;
                i = i + 1;
            }
            var val: i64 = 0;
            var fval: f64 = 0.0;
            var overflow = false;
            while i < n && is_digit(input[i]) {
                let d: i64 = input[i] - '0';
                let max_div: i64 = 922337203685477580;
                let max_rem: i64 = if neg { 8 } else { 7 };
                if val > max_div || (val == max_div && d > max_rem) {
                    overflow = true;
                } else {
                    val = val * 10 + d;
                }
                fval = fval * 10.0 + d;
                if t.text_len < MAX_TOK_TEXT {
                    t.text[t.text_len] = input[i];
                    t.text_len = t.text_len + 1;
                }
                i = i + 1;
            }
            // Check for fractional part ('.' followed by digit) -> TOK_FLOAT
            if i + 1 < n && input[i] == '.' && is_digit(input[i + 1]) {
                if t.text_len < MAX_TOK_TEXT {
                    t.text[t.text_len] = '.';
                    t.text_len = t.text_len + 1;
                }
                i = i + 1;
                var scale: f64 = 0.1;
                while i < n && is_digit(input[i]) {
                    let d: i64 = input[i] - '0';
                    fval = fval + d * scale;
                    scale = scale * 0.1;
                    if t.text_len < MAX_TOK_TEXT {
                        t.text[t.text_len] = input[i];
                        t.text_len = t.text_len + 1;
                    }
                    i = i + 1;
                }
                if neg { fval = 0.0 - fval; }
                t.kind = TOK_FLOAT;
                t.float_val = fval;
                toks.push(t);
                continue;
            }
            if overflow {
                toks.push(make_tok(TOK_ERROR, "integer literal out of 64-bit range", 0));
                return toks, false;
            }
            if neg { val = -val; }
            t.int_val = val;
            toks.push(t);
            continue;
        }
        // Identifier or keyword
        if is_alpha(c) {
            var t = Token { kind: TOK_IDENT, text: [0; 256], text_len: 0, int_val: 0, float_val: 0.0 };
            while i < n && is_alnum(input[i]) {
                if t.text_len < MAX_TOK_TEXT {
                    t.text[t.text_len] = input[i];
                    t.text_len = t.text_len + 1;
                }
                i = i + 1;
            }
            toks.push(t);
            continue;
        }
        toks.push(make_tok(TOK_ERROR, "unexpected character", 0));
        return toks, false;
    }

    toks.push(make_tok(TOK_EOF, "", 0));
    return toks, true;
}
