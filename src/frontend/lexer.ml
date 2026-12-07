type t = { source : char Seq.t; pos : Loc.pos }

let make source = { source = String.to_seq source; pos = { line = 0; col = 0 } }

let peek lex =
  match lex.source () with Seq.Nil -> None | Seq.Cons (c, _) -> Some c

(** Gets a character from the source and sets new position *)
let eat lex =
  match lex.source () with
  | Seq.Nil -> (None, lex)
  | Seq.Cons (c, next_seq) ->
      let next_pos =
        Loc.
          {
            line = (if c = '\n' then 1 else 0) + lex.pos.line;
            col = (if c = '\n' then 0 else lex.pos.col + 1);
          }
      in
      (Some c, { source = next_seq; pos = next_pos })

let advance lex = snd (eat lex)
let is_whitespace = function ' ' | '\t' | '\r' | '\n' -> true | _ -> false

let rec skip_whitespace lex =
  match peek lex with
  | Some c when is_whitespace c -> skip_whitespace (advance lex)
  | _ -> lex

let is_numeric = function '0' .. '9' -> true | _ -> false
let char_to_num64 c = Int64.of_int (int_of_char c - int_of_char '0')

let rec read_num acc lex =
  match peek lex with
  | Some c when is_numeric c ->
      let next_lex = advance lex in
      let num = char_to_num64 c in
      read_num (Int64.add (Int64.mul acc 10L) num) next_lex
  | _ -> (acc, lex)

let lex_num lex =
  match peek lex with Some '0' -> (0L, advance lex) | _ -> read_num 0L lex

let is_id_char = function
  | 'a' .. 'z' | 'A' .. 'Z' | '_' | '0' .. '9' -> true
  | _ -> false

let rec read_sym acc lex =
  match peek lex with
  | Some c when is_id_char c -> read_sym (c :: acc) (advance lex)
  | _ -> (acc, lex)

let lex_sym lex =
  let s_list, new_lex = read_sym [] lex in
  let s = s_list |> List.rev |> List.to_seq |> String.of_seq in
  let tok =
    match s with
    | "val" -> Token.Val
    | "var" -> Token.Var
    | "def" -> Token.Def
    | "extern" -> Token.Extern
    | "return" -> Token.Ret
    | "if" -> Token.If
    | "else" -> Token.Else
    | "while" -> Token.While
    | "break" -> Token.Break
    | "continue" -> Token.Cont
    | "true" -> Token.True
    | "false" -> Token.False
    | "Int8" -> Token.Int8
    | "Int16" -> Token.Int16
    | "Int32" -> Token.Int32
    | "Int64" -> Token.Int64
    | "Bool" -> Token.Bool
    | "String" -> Token.String
    | "Void" -> Token.Void
    | "cast" -> Token.Cast
    | _ -> Token.Id s
  in
  (tok, new_lex)

let lex_string lex =
  let buf = Buffer.create 32 in
  let rec loop cur =
    match peek cur with
    | None -> (Token.Err "Unterminated string", cur)
    | Some '"' -> (Token.Str (Buffer.contents buf), advance cur)
    | Some '\\' -> (
        let after_bs = advance cur in
        match peek after_bs with
        | Some 'n' ->
            Buffer.add_char buf '\n';
            loop (advance after_bs)
        | Some 't' ->
            Buffer.add_char buf '\t';
            loop (advance after_bs)
        | Some '\\' ->
            Buffer.add_char buf '\\';
            loop (advance after_bs)
        | Some '"' ->
            Buffer.add_char buf '"';
            loop (advance after_bs)
        | None -> (Token.Err "Unterminated string", after_bs)
        | Some _ -> (Token.Err "Invalid escape sequence", after_bs))
    | Some c ->
        Buffer.add_char buf c;
        loop (advance cur)
  in
  loop (advance lex)

let rec skip_line_comment lex =
  match peek lex with
  | None -> lex
  | Some '\n' -> advance lex
  | Some _ -> skip_line_comment (advance lex)

type block_comment = Closed | Unclosed

let rec skip_block_comment lex =
  match peek lex with
  | None -> (Unclosed, lex)
  | Some '*' -> (
      let after_star = advance lex in
      match peek after_star with
      | Some '/' -> (Closed, advance after_star)
      | _ -> skip_block_comment after_star)
  | Some _ -> skip_block_comment (advance lex)

let rec next lex =
  let skipped = skip_whitespace lex in
  let yield typ ?(next_lex = advance skipped) () =
    (Token.{ kind = typ; pos = skipped.pos }, next_lex)
  in
  let yield_if_next exp match_tok default_tok =
    let next_lex = advance skipped in
    match peek next_lex with
    | Some c when c = exp -> yield match_tok ~next_lex:(advance next_lex) ()
    | _ -> yield default_tok ()
  in
  let require_next exp match_tok bad =
    let next_lex = advance skipped in
    match peek next_lex with
    | Some c when c = exp -> yield match_tok ~next_lex:(advance next_lex) ()
    | _ -> yield (Token.ErrInvalidChar bad) ()
  in
  match peek skipped with
  | None -> (Token.{ kind = Token.EOF; pos = skipped.pos }, skipped)
  | Some '(' -> yield Token.LParen ()
  | Some ')' -> yield Token.RParen ()
  | Some '{' -> yield Token.LBrace ()
  | Some '}' -> yield Token.RBrace ()
  | Some '=' -> yield_if_next '=' Token.Eq Token.Assign
  | Some '!' -> yield_if_next '=' Token.Ne Token.Not
  | Some '<' -> yield_if_next '=' Token.Le Token.Lt
  | Some '>' -> yield_if_next '=' Token.Ge Token.Gt
  | Some '&' -> require_next '&' Token.And '&'
  | Some '|' -> require_next '|' Token.Or '|'
  | Some ',' -> yield Token.Comma ()
  | Some ';' -> yield Token.Semi ()
  | Some ':' -> yield Token.Colon ()
  | Some '+' -> yield Token.Plus ()
  | Some '-' -> yield Token.Minus ()
  | Some '*' -> yield Token.Mult ()
  | Some '"' ->
      let tok, new_lex = lex_string skipped in
      yield tok ~next_lex:new_lex ()
  | Some '/' -> (
      let post_slash_lex = advance skipped in
      match peek post_slash_lex with
      | Some '/' -> next (skip_line_comment skipped)
      | Some '*' -> (
          let comment, new_lex = skip_block_comment (advance post_slash_lex) in
          match comment with
          | Unclosed ->
              yield (Token.Err "Unterminated multi-line comment")
                ~next_lex:new_lex ()
          | Closed -> next new_lex)
      | _ -> yield Token.Div ())
  | Some c when is_numeric c ->
      let n, new_lex = lex_num skipped in
      yield (Token.Num n) ~next_lex:new_lex ()
  | Some c when is_id_char c ->
      let sym, new_lex = lex_sym skipped in
      yield sym ~next_lex:new_lex ()
  | Some c -> yield (Token.ErrInvalidChar c) ()
