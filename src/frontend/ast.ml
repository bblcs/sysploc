type 'a ast_node = { node : 'a; pos : Loc.pos }
type ident = string ast_node

type value_type =
  | TyInt8
  | TyInt16
  | TyInt32
  | TyInt64
  | TyBool
  | TyString
  | TyError

type return_type = RetVoid | RetValue of value_type
type type_expr = value_type ast_node
type ret_type_expr = return_type ast_node
type param = { name : ident; ty : type_expr }

let string_of_value_type = function
  | TyInt8 -> "Int8"
  | TyInt16 -> "Int16"
  | TyInt32 -> "Int32"
  | TyInt64 -> "Int64"
  | TyBool -> "Bool"
  | TyString -> "String"
  | TyError -> "Error"

let string_of_return_type = function
  | RetVoid -> "Void"
  | RetValue t -> string_of_value_type t

type binop = Add | Sub | Mul | Div | And | Or | Eq | Ne | Lt | Gt | Le | Ge

let string_of_binop = function
  | Add -> "+"
  | Sub -> "-"
  | Mul -> "*"
  | Div -> "/"
  | And -> "&&"
  | Or -> "||"
  | Eq -> "=="
  | Ne -> "!="
  | Lt -> "<"
  | Gt -> ">"
  | Le -> "<="
  | Ge -> ">="

type expr_node =
  | IntLit of int64
  | BoolLit of bool
  | StringLit of string
  | Id of string
  | UnaryMinus of expr
  | UnaryNot of expr
  | BinOp of expr * binop * expr
  | Call of expr * expr list
  | Cast of type_expr * expr
  | ErrorExpr

and expr = expr_node ast_node

type decltype = Const | Mut [@@deriving show]

let string_of_decltype = function Const -> "const" | Mut -> "mut"

type statement_node =
  | Ret of expr option
  | Decl of ident * type_expr * expr * decltype
  | Assignment of ident * expr
  | Expr of expr
  | Block of statement list
  | If of expr * statement * statement option
  | While of expr * statement
  | Break
  | Continue
  | ErrorStmt

and statement = statement_node ast_node

type top_decl_node =
  | ExternDecl of ident * param list * ret_type_expr
  | FuncDecl of ident * param list * ret_type_expr * statement
  | ErrorDecl

and top_decl = top_decl_node ast_node

type program = top_decl list

let rec repeat s n = if n = 0 then s else s ^ repeat s (n - 1)

let rec str_expr (expr : expr) ident =
  let space = repeat "  " ident in
  match expr.node with
  | IntLit n -> Format.sprintf "%sIntLit(%Ld)\n" space n
  | BoolLit b ->
      let msg = if b then "true" else "false" in
      Format.sprintf "%sBoolLit(%s)\n" space msg
  | StringLit s -> Format.sprintf "%sStringLit(%S)\n" space s
  | Id s -> Format.sprintf "%sId(%s)\n" space s
  | UnaryMinus e ->
      Format.sprintf "%sUnaryMinus of\n%s" space (str_expr e (ident + 1))
  | UnaryNot e ->
      Format.sprintf "%sUnaryNot of\n%s" space (str_expr e (ident + 1))
  | BinOp (lhs, op, rhs) ->
      Format.sprintf "%sBinOp %s of\n%s%s" space (string_of_binop op)
        (str_expr lhs (ident + 1))
        (str_expr rhs (ident + 1))
  | Call (callee, args) ->
      let args =
        String.concat "" (List.map (fun a -> str_expr a (ident + 1)) args)
      in
      Format.sprintf "%sCall of\n%s%s" space (str_expr callee (ident + 1)) args
  | Cast (ty, e) ->
      Format.sprintf "%sCast<%s> of\n%s" space
        (string_of_value_type ty.node)
        (str_expr e (ident + 1))
  | ErrorExpr -> Format.sprintf "%sErrorExpr\n" space

let rec str_stmt stmt ident =
  let space = repeat "  " ident in
  match stmt.node with
  | Ret None -> Format.sprintf "%sRet\n" space
  | Ret (Some e) -> Format.sprintf "%sRet of\n%s" space (str_expr e (ident + 1))
  | Decl (name, ty, e, typ) ->
      Format.sprintf "%sDecl %s %s: %s of\n%s" space (string_of_decltype typ)
        name.node
        (string_of_value_type ty.node)
        (str_expr e (ident + 1))
  | Assignment (name, e) ->
      Format.sprintf "%sAssignment of %s of\n%s" space name.node
        (str_expr e (ident + 1))
  | Expr e ->
      Format.sprintf "%sExprStatement of\n%s" space (str_expr e (ident + 1))
  | Block body ->
      Format.sprintf "%sBlock of\n%s" space
        (String.concat "\n" (List.map (fun st -> str_stmt st (ident + 1)) body))
  | If (cond, mainbod, elsebod) ->
      let else_str =
        match elsebod with
        | Some eb -> Format.sprintf "%sElse\n%s" space (str_stmt eb (ident + 1))
        | None -> ""
      in
      Format.sprintf "%sIf\n%s%s%s" space
        (str_expr cond (ident + 1))
        (str_stmt mainbod (ident + 1))
        else_str
  | While (cond, body) ->
      Format.sprintf "%sWhile\n%s%s" space
        (str_expr cond (ident + 1))
        (str_stmt body (ident + 1))
  | Break -> Format.sprintf "%sBreak\n" space
  | Continue -> Format.sprintf "%sContinue\n" space
  | ErrorStmt -> Format.sprintf "%sErrorStmt\n" space

let str_top_decl decl ident =
  let space = repeat "  " ident in
  let params_str params =
    String.concat ", "
      (List.map
         (fun (p : param) ->
           Format.sprintf "%s: %s" p.name.node (string_of_value_type p.ty.node))
         params)
  in
  match decl.node with
  | ExternDecl (name, params, ret) ->
      Format.sprintf "%sExternDecl %s(%s): %s\n" space name.node
        (params_str params)
        (string_of_return_type ret.node)
  | FuncDecl (name, params, ret, body) ->
      Format.sprintf "%sFuncDecl %s(%s): %s\n%s" space name.node
        (params_str params)
        (string_of_return_type ret.node)
        (str_stmt body (ident + 1))
  | ErrorDecl -> Format.sprintf "%sErrorDecl\n" space

let print_program prog =
  print_endline "Program of";
  List.iter (fun decl -> print_string (str_top_decl decl 0)) prog

let json_node pos kind elems extras =
  `Assoc
    (("line", `Int (pos.Loc.line + 1))
     :: ("column", `Int (pos.Loc.col + 1))
     :: ("kind", `String kind)
     :: extras
    @ [ ("elems", `List elems) ])

let ident_to_yojson id =
  json_node id.pos "Ident" [] [ ("value", `String id.node) ]

let param_to_yojson (p : param) =
  json_node p.name.pos "Param"
    [ ident_to_yojson p.name ]
    [ ("type", `String (string_of_value_type p.ty.node)) ]

let rec expr_to_yojson expr =
  match expr.node with
  | IntLit n ->
      json_node expr.pos "IntLiteral" []
        [ ("value", `Intlit (Int64.to_string n)) ]
  | BoolLit b -> json_node expr.pos "BoolLiteral" [] [ ("value", `Bool b) ]
  | StringLit s ->
      json_node expr.pos "StringLiteral" [] [ ("value", `String s) ]
  | Id s -> json_node expr.pos "Ident" [] [ ("value", `String s) ]
  | UnaryMinus e ->
      json_node expr.pos "Unary" [ expr_to_yojson e ] [ ("value", `String "-") ]
  | UnaryNot e ->
      json_node expr.pos "Unary" [ expr_to_yojson e ] [ ("value", `String "!") ]
  | BinOp (lhs, op, rhs) ->
      json_node expr.pos "BinOp"
        [ expr_to_yojson lhs; expr_to_yojson rhs ]
        [ ("value", `String (string_of_binop op)) ]
  | Call (callee, args) ->
      json_node expr.pos "Call"
        (expr_to_yojson callee :: List.map expr_to_yojson args)
        []
  | Cast (ty, e) ->
      json_node expr.pos "Cast"
        [ expr_to_yojson e ]
        [ ("type", `String (string_of_value_type ty.node)) ]
  | ErrorExpr -> json_node expr.pos "Error" [] []

let rec stmt_to_yojson stmt =
  match stmt.node with
  | Ret None -> json_node stmt.pos "Return" [] []
  | Ret (Some e) -> json_node stmt.pos "Return" [ expr_to_yojson e ] []
  | Decl (id, ty, e, dt) ->
      let mut = match dt with Mut -> "var" | Const -> "val" in
      json_node stmt.pos "Declare"
        [ ident_to_yojson id; expr_to_yojson e ]
        [
          ("mut", `String mut); ("type", `String (string_of_value_type ty.node));
        ]
  | Assignment (id, e) ->
      json_node stmt.pos "Assign" [ ident_to_yojson id; expr_to_yojson e ] []
  | Expr e -> expr_to_yojson e
  | Block body -> json_node stmt.pos "Block" (List.map stmt_to_yojson body) []
  | If (cond, mainbod, elsebod) ->
      let elems =
        match elsebod with
        | Some eb ->
            [ expr_to_yojson cond; stmt_to_yojson mainbod; stmt_to_yojson eb ]
        | None -> [ expr_to_yojson cond; stmt_to_yojson mainbod ]
      in
      json_node stmt.pos "If" elems []
  | While (cond, body) ->
      json_node stmt.pos "While" [ expr_to_yojson cond; stmt_to_yojson body ] []
  | Break -> json_node stmt.pos "Break" [] []
  | Continue -> json_node stmt.pos "Continue" [] []
  | ErrorStmt -> json_node stmt.pos "Error" [] []

let top_decl_to_yojson decl =
  match decl.node with
  | ExternDecl (name, params, ret) ->
      json_node decl.pos "ExternDecl"
        (ident_to_yojson name :: List.map param_to_yojson params)
        [ ("returnType", `String (string_of_return_type ret.node)) ]
  | FuncDecl (name, params, ret, body) ->
      json_node decl.pos "FuncDecl"
        ((ident_to_yojson name :: List.map param_to_yojson params)
        @ [ stmt_to_yojson body ])
        [ ("returnType", `String (string_of_return_type ret.node)) ]
  | ErrorDecl -> json_node decl.pos "Error" [] []

let program_to_yojson prog =
  let decls_json = List.map top_decl_to_yojson prog in
  let pos =
    match prog with [] -> Loc.{ line = 0; col = 0 } | start :: _ -> start.pos
  in
  json_node pos "Program" decls_json []
