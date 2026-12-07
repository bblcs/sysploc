type ty =
  | Int8
  | Int16
  | Int32
  | Int64
  | Bool
  | String
  | Void
  | UntypedInt
  | Error

let is_int = function Int8 | Int16 | Int32 | Int64 -> true | _ -> false

let int_width = function
  | Int8 -> 8
  | Int16 -> 16
  | Int32 -> 32
  | Int64 -> 64
  | _ -> failwith "not a concrete integer type"

let string_of_ty = function
  | Int8 -> "Int8"
  | Int16 -> "Int16"
  | Int32 -> "Int32"
  | Int64 -> "Int64"
  | Bool -> "Bool"
  | String -> "String"
  | Void -> "Void"
  | UntypedInt -> "{integer}"
  | Error -> "<error>"

type param = { name : string; ty : ty }

type expr_node =
  | IntLit of int64
  | BoolLit of bool
  | StringLit of string
  | Id of string
  | UnaryMinus of expr
  | UnaryNot of expr
  | BinOp of expr * Ast.binop * expr
  | Call of string * expr list
  | Cast of ty * expr
  | ErrorExpr

and expr = { node : expr_node; ty : ty; pos : Loc.pos }

type stmt =
  | Ret of expr option
  | Decl of string * ty * expr
  | Assignment of string * expr
  | Expr of expr
  | Block of stmt list
  | If of expr * stmt * stmt option
  | While of expr * stmt
  | Break
  | Continue
  | ErrorStmt

type top_decl =
  | ExternDecl of string * param list * ty
  | FuncDecl of string * param list * ty * stmt

type program = top_decl list
