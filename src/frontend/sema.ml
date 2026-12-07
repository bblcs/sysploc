type sema_error = Parser.error

module Env = Map.Make (String)
module StrSet = Set.Make (String)

type func_info = { params : Tast.ty list; ret : Tast.ty; is_extern : bool }
type func_env = func_info Env.t
type var_info = { decl_type : Ast.decltype; ty : Tast.ty }
type var_env = var_info Env.t

let err pos msg = { Parser.pos; msg }

let ty_of_ast_value = function
  | Ast.TyInt8 -> Tast.Int8
  | Ast.TyInt16 -> Tast.Int16
  | Ast.TyInt32 -> Tast.Int32
  | Ast.TyInt64 -> Tast.Int64
  | Ast.TyBool -> Tast.Bool
  | Ast.TyString -> Tast.String
  | Ast.TyError -> Tast.Error

let ty_of_ast_return = function
  | Ast.RetVoid -> Tast.Void
  | Ast.RetValue t -> ty_of_ast_value t

let rec materialize target (e : Tast.expr) : Tast.expr =
  if e.ty <> Tast.UntypedInt then e
  else
    let node =
      match e.node with
      | Tast.IntLit _ as n -> n
      | Tast.UnaryMinus inner -> Tast.UnaryMinus (materialize target inner)
      | Tast.BinOp (l, op, r) ->
          Tast.BinOp (materialize target l, op, materialize target r)
      | other -> other
    in
    { e with node; ty = target }

let default_if_untyped (e : Tast.expr) =
  if e.ty = Tast.UntypedInt then materialize Tast.Int64 e else e

let expect_type ~pos (expected : Tast.ty) (e : Tast.expr) =
  match (expected, e.ty) with
  | Tast.Error, _ -> (default_if_untyped e, [])
  | _, Tast.Error -> (e, [])
  | t, Tast.UntypedInt when Tast.is_int t -> (materialize t e, [])
  | t1, t2 when t1 = t2 -> (e, [])
  | exp, got ->
      ( default_if_untyped e,
        [
          err pos
            (Format.sprintf "Type mismatch: expected %s, got %s"
               (Tast.string_of_ty exp) (Tast.string_of_ty got));
        ] )

let check_duplicate_params (params : Ast.param list) =
  let _, errs =
    List.fold_left
      (fun (seen, errs) (p : Ast.param) ->
        if StrSet.mem p.name.node seen then
          ( seen,
            errs
            @ [ err p.name.pos ("Duplicate parameter name: " ^ p.name.node) ] )
        else (StrSet.add p.name.node seen, errs))
      (StrSet.empty, []) params
  in
  errs

let collect_funcs (program : Ast.program) =
  List.fold_left
    (fun (fenv, errs) (decl : Ast.top_decl) ->
      match decl.node with
      | Ast.ExternDecl (name, params, ret_ty)
      | Ast.FuncDecl (name, params, ret_ty, _) ->
          let is_extern =
            match decl.node with Ast.ExternDecl _ -> true | _ -> false
          in
          let param_errs = check_duplicate_params params in
          let param_tys =
            List.map (fun (p : Ast.param) -> ty_of_ast_value p.ty.node) params
          in
          let ret = ty_of_ast_return ret_ty.node in
          let dup_errs, next_fenv =
            if Env.mem name.node fenv then
              ([ err name.pos ("Function redefinition: " ^ name.node) ], fenv)
            else
              ([], Env.add name.node { params = param_tys; ret; is_extern } fenv)
          in
          (next_fenv, errs @ dup_errs @ param_errs)
      | Ast.ErrorDecl -> (fenv, errs))
    (Env.empty, []) program

let check_main fenv =
  match Env.find_opt "main" fenv with
  | None -> [ err Parser.eof_loc "Missing required 'main' function" ]
  | Some { is_extern = true; _ } ->
      [ err Parser.eof_loc "'main' must be defined, not extern" ]
  | Some { params; _ } when params <> [] ->
      [ err Parser.eof_loc "'main' function must take no parameters" ]
  | Some { ret; _ }
    when not (Tast.is_int ret || ret = Tast.Void || ret = Tast.Error) ->
      [
        err Parser.eof_loc
          ("'main' must return an integer type or Void, got "
         ^ Tast.string_of_ty ret);
      ]
  | Some _ -> []

let mk_expr pos ty node : Tast.expr = { node; ty; pos }

let rec check_expr fenv env (expr : Ast.expr) : Tast.expr * sema_error list =
  match expr.Ast.node with
  | Ast.IntLit n -> (mk_expr expr.pos Tast.UntypedInt (Tast.IntLit n), [])
  | Ast.BoolLit b -> (mk_expr expr.pos Tast.Bool (Tast.BoolLit b), [])
  | Ast.StringLit s -> (mk_expr expr.pos Tast.String (Tast.StringLit s), [])
  | Ast.ErrorExpr -> (mk_expr expr.pos Tast.Error Tast.ErrorExpr, [])
  | Ast.Id name -> (
      match Env.find_opt name env with
      | Some { ty; _ } -> (mk_expr expr.pos ty (Tast.Id name), [])
      | None ->
          ( mk_expr expr.pos Tast.Error Tast.ErrorExpr,
            [ err expr.pos ("Undeclared identifier: " ^ name) ] ))
  | Ast.UnaryMinus e -> (
      let te, errs = check_expr fenv env e in
      match te.ty with
      | Tast.Error -> (mk_expr expr.pos Tast.Error Tast.ErrorExpr, errs)
      | Tast.UntypedInt ->
          (mk_expr expr.pos Tast.UntypedInt (Tast.UnaryMinus te), errs)
      | t when Tast.is_int t -> (mk_expr expr.pos t (Tast.UnaryMinus te), errs)
      | t ->
          ( mk_expr expr.pos Tast.Error Tast.ErrorExpr,
            errs
            @ [
                err expr.pos
                  ("Unary '-' requires an integer operand, got "
                 ^ Tast.string_of_ty t);
              ] ))
  | Ast.UnaryNot e ->
      let te, e_errs = check_expr fenv env e in
      let te, c_errs = expect_type ~pos:expr.pos Tast.Bool te in
      (mk_expr expr.pos Tast.Bool (Tast.UnaryNot te), e_errs @ c_errs)
  | Ast.BinOp (lhs, op, rhs) -> check_binop fenv env expr.pos lhs op rhs
  | Ast.Cast (dst_node, inner) -> (
      let dst = ty_of_ast_value dst_node.node in
      let te, errs = check_expr fenv env inner in
      match (te.ty, dst) with
      | Tast.Error, _ | _, Tast.Error ->
          (mk_expr expr.pos dst Tast.ErrorExpr, errs)
      | Tast.UntypedInt, d when Tast.is_int d || d = Tast.Bool ->
          let te = materialize Tast.Int64 te in
          (mk_expr expr.pos d (Tast.Cast (d, te)), errs)
      | s, d
        when (Tast.is_int s && Tast.is_int d)
             || (s = Tast.Bool && Tast.is_int d)
             || (Tast.is_int s && d = Tast.Bool)
             || (s = Tast.Bool && d = Tast.Bool) ->
          (mk_expr expr.pos d (Tast.Cast (d, te)), errs)
      | s, d ->
          ( mk_expr expr.pos Tast.Error Tast.ErrorExpr,
            errs
            @ [
                err expr.pos
                  (Format.sprintf "Cannot cast from %s to %s"
                     (Tast.string_of_ty s) (Tast.string_of_ty d));
              ] ))
  | Ast.Call (callee, args) -> (
      match callee.node with
      | Ast.Id fn_name -> (
          match Env.find_opt fn_name fenv with
          | None ->
              let _, arg_errs = check_args_untyped fenv env args in
              ( mk_expr expr.pos Tast.Error Tast.ErrorExpr,
                err callee.pos ("Call to undeclared function: " ^ fn_name)
                :: arg_errs )
          | Some { params; ret; _ } ->
              let got = List.length args in
              let expected = List.length params in
              if got <> expected then
                let _, arg_errs = check_args_untyped fenv env args in
                ( mk_expr expr.pos ret Tast.ErrorExpr,
                  err expr.pos
                    (Format.sprintf
                       "Function '%s' expects %d argument(s), got %d" fn_name
                       expected got)
                  :: arg_errs )
              else
                let targs_rev, arg_errs =
                  List.fold_left2
                    (fun (acc, errs) param_ty arg ->
                      let targ, e1 = check_expr fenv env arg in
                      let targ, e2 = expect_type ~pos:arg.pos param_ty targ in
                      (targ :: acc, errs @ e1 @ e2))
                    ([], []) params args
                in
                ( mk_expr expr.pos ret (Tast.Call (fn_name, List.rev targs_rev)),
                  arg_errs ))
      | Ast.ErrorExpr ->
          let _, arg_errs = check_args_untyped fenv env args in
          (mk_expr expr.pos Tast.Error Tast.ErrorExpr, arg_errs)
      | _ ->
          let _, callee_errs = check_expr fenv env callee in
          let _, arg_errs = check_args_untyped fenv env args in
          ( mk_expr expr.pos Tast.Error Tast.ErrorExpr,
            callee_errs
            @ [ err callee.pos "Expression is not callable" ]
            @ arg_errs ))

and check_args_untyped fenv env args =
  let targs_rev, errs =
    List.fold_left
      (fun (acc, errs) arg ->
        let targ, e = check_expr fenv env arg in
        (default_if_untyped targ :: acc, errs @ e))
      ([], []) args
  in
  (List.rev targs_rev, errs)

and check_binop fenv env pos lhs op rhs =
  let tl, l_errs = check_expr fenv env lhs in
  let tr, r_errs = check_expr fenv env rhs in
  let base_errs = l_errs @ r_errs in
  match op with
  | Ast.Add | Ast.Sub | Ast.Mul | Ast.Div -> (
      match (tl.ty, tr.ty) with
      | Tast.Error, _ | _, Tast.Error ->
          (mk_expr pos Tast.Error Tast.ErrorExpr, base_errs)
      | Tast.UntypedInt, Tast.UntypedInt ->
          (mk_expr pos Tast.UntypedInt (Tast.BinOp (tl, op, tr)), base_errs)
      | Tast.UntypedInt, t when Tast.is_int t ->
          (mk_expr pos t (Tast.BinOp (materialize t tl, op, tr)), base_errs)
      | t, Tast.UntypedInt when Tast.is_int t ->
          (mk_expr pos t (Tast.BinOp (tl, op, materialize t tr)), base_errs)
      | t1, t2 when Tast.is_int t1 && t1 = t2 ->
          (mk_expr pos t1 (Tast.BinOp (tl, op, tr)), base_errs)
      | t1, t2 ->
          ( mk_expr pos Tast.Error Tast.ErrorExpr,
            base_errs
            @ [
                err pos
                  (Format.sprintf
                     "Operator '%s' requires matching integer operands, got %s \
                      and %s"
                     (Ast.string_of_binop op) (Tast.string_of_ty t1)
                     (Tast.string_of_ty t2));
              ] ))
  | Ast.Lt | Ast.Gt | Ast.Le | Ast.Ge -> (
      match (tl.ty, tr.ty) with
      | Tast.Error, _ | _, Tast.Error ->
          (mk_expr pos Tast.Bool Tast.ErrorExpr, base_errs)
      | Tast.UntypedInt, Tast.UntypedInt ->
          ( mk_expr pos Tast.Bool
              (Tast.BinOp
                 (materialize Tast.Int64 tl, op, materialize Tast.Int64 tr)),
            base_errs )
      | Tast.UntypedInt, t when Tast.is_int t ->
          ( mk_expr pos Tast.Bool (Tast.BinOp (materialize t tl, op, tr)),
            base_errs )
      | t, Tast.UntypedInt when Tast.is_int t ->
          ( mk_expr pos Tast.Bool (Tast.BinOp (tl, op, materialize t tr)),
            base_errs )
      | t1, t2 when Tast.is_int t1 && t1 = t2 ->
          (mk_expr pos Tast.Bool (Tast.BinOp (tl, op, tr)), base_errs)
      | t1, t2 ->
          ( mk_expr pos Tast.Bool Tast.ErrorExpr,
            base_errs
            @ [
                err pos
                  (Format.sprintf
                     "Comparison '%s' requires matching integer operands, got \
                      %s and %s"
                     (Ast.string_of_binop op) (Tast.string_of_ty t1)
                     (Tast.string_of_ty t2));
              ] ))
  | Ast.Eq | Ast.Ne -> (
      match (tl.ty, tr.ty) with
      | Tast.Error, _ | _, Tast.Error ->
          (mk_expr pos Tast.Bool Tast.ErrorExpr, base_errs)
      | Tast.Void, _ | _, Tast.Void ->
          ( mk_expr pos Tast.Bool Tast.ErrorExpr,
            base_errs @ [ err pos "Cannot compare Void values" ] )
      | Tast.UntypedInt, Tast.UntypedInt ->
          ( mk_expr pos Tast.Bool
              (Tast.BinOp
                 (materialize Tast.Int64 tl, op, materialize Tast.Int64 tr)),
            base_errs )
      | Tast.UntypedInt, t when Tast.is_int t ->
          ( mk_expr pos Tast.Bool (Tast.BinOp (materialize t tl, op, tr)),
            base_errs )
      | t, Tast.UntypedInt when Tast.is_int t ->
          ( mk_expr pos Tast.Bool (Tast.BinOp (tl, op, materialize t tr)),
            base_errs )
      | t1, t2 when t1 = t2 ->
          (mk_expr pos Tast.Bool (Tast.BinOp (tl, op, tr)), base_errs)
      | t1, t2 ->
          ( mk_expr pos Tast.Bool Tast.ErrorExpr,
            base_errs
            @ [
                err pos
                  (Format.sprintf
                     "Equality '%s' requires operands of the same type, got %s \
                      and %s"
                     (Ast.string_of_binop op) (Tast.string_of_ty t1)
                     (Tast.string_of_ty t2));
              ] ))
  | Ast.And | Ast.Or ->
      let tl, le = expect_type ~pos:lhs.pos Tast.Bool tl in
      let tr, re = expect_type ~pos:rhs.pos Tast.Bool tr in
      (mk_expr pos Tast.Bool (Tast.BinOp (tl, op, tr)), base_errs @ le @ re)

let rec check_stmt fenv ret_ty env loops (stmt : Ast.statement) :
    Tast.stmt * var_env * sema_error list =
  match stmt.node with
  | Ast.Decl (name, ty_node, expr, decl_type) ->
      let declared_ty = ty_of_ast_value ty_node.node in
      let te, e_errs = check_expr fenv env expr in
      let te, c_errs = expect_type ~pos:stmt.pos declared_ty te in
      let decl_errs =
        if Env.mem name.node env then
          [ err stmt.pos ("Variable redefinition: " ^ name.node) ]
        else []
      in
      let next_env = Env.add name.node { decl_type; ty = declared_ty } env in
      ( Tast.Decl (name.node, declared_ty, te),
        next_env,
        e_errs @ c_errs @ decl_errs )
  | Ast.Assignment (name, expr) -> (
      let te, e_errs = check_expr fenv env expr in
      match Env.find_opt name.node env with
      | None ->
          ( Tast.ErrorStmt,
            env,
            e_errs
            @ [
                err stmt.pos ("Assignment to undeclared variable: " ^ name.node);
              ] )
      | Some { decl_type = Ast.Const; ty } ->
          let te, c_errs = expect_type ~pos:stmt.pos ty te in
          ( Tast.Assignment (name.node, te),
            env,
            e_errs @ c_errs
            @ [
                err stmt.pos ("Assignment to immutable variable: " ^ name.node);
              ] )
      | Some { decl_type = Ast.Mut; ty } ->
          let te, c_errs = expect_type ~pos:stmt.pos ty te in
          (Tast.Assignment (name.node, te), env, e_errs @ c_errs))
  | Ast.Ret None ->
      let errs =
        if ret_ty = Tast.Void || ret_ty = Tast.Error then []
        else
          [
            err stmt.pos
              ("Non-Void function must return a value of type "
             ^ Tast.string_of_ty ret_ty);
          ]
      in
      (Tast.Ret None, env, errs)
  | Ast.Ret (Some expr) ->
      let te, e_errs = check_expr fenv env expr in
      if ret_ty = Tast.Void then
        ( Tast.Ret None,
          env,
          e_errs @ [ err stmt.pos "Void function cannot return a value" ] )
      else
        let te, c_errs = expect_type ~pos:stmt.pos ret_ty te in
        (Tast.Ret (Some te), env, e_errs @ c_errs)
  | Ast.Expr expr ->
      let te, e_errs = check_expr fenv env expr in
      let te = default_if_untyped te in
      (Tast.Expr te, env, e_errs)
  | Ast.Block body ->
      let tstmts, errs = check_stmt_list fenv ret_ty env loops body in
      (Tast.Block tstmts, env, errs)
  | Ast.If (cond, then_bod, else_bod) ->
      let tc, c_errs = check_expr fenv env cond in
      let tc, cb_errs = expect_type ~pos:cond.pos Tast.Bool tc in
      let t_then, _, then_errs = check_stmt fenv ret_ty env loops then_bod in
      let t_else, else_errs =
        match else_bod with
        | Some eb ->
            let te, _, ee = check_stmt fenv ret_ty env loops eb in
            (Some te, ee)
        | None -> (None, [])
      in
      ( Tast.If (tc, t_then, t_else),
        env,
        c_errs @ cb_errs @ then_errs @ else_errs )
  | Ast.While (cond, body) ->
      let tc, c_errs = check_expr fenv env cond in
      let tc, cb_errs = expect_type ~pos:cond.pos Tast.Bool tc in
      let t_body, _, body_errs = check_stmt fenv ret_ty env (loops + 1) body in
      (Tast.While (tc, t_body), env, c_errs @ cb_errs @ body_errs)
  | Ast.Break ->
      let errs =
        if loops > 0 then [] else [ err stmt.pos "Break outside of loop" ]
      in
      (Tast.Break, env, errs)
  | Ast.Continue ->
      let errs =
        if loops > 0 then [] else [ err stmt.pos "Continue outside of loop" ]
      in
      (Tast.Continue, env, errs)
  | Ast.ErrorStmt -> (Tast.ErrorStmt, env, [])

and check_stmt_list fenv ret_ty env loops stmts =
  let rec walk acc env errs = function
    | [] -> (List.rev acc, errs)
    | s :: rest ->
        let ts, next_env, s_errs = check_stmt fenv ret_ty env loops s in
        walk (ts :: acc) next_env (errs @ s_errs) rest
  in
  walk [] env [] stmts

let rec always_returns (stmt : Ast.statement) =
  match stmt.node with
  | Ast.Ret _ -> true
  | Ast.Block stmts -> block_always_returns stmts
  | Ast.If (_, then_bod, Some else_bod) ->
      always_returns then_bod && always_returns else_bod
  | Ast.If (_, _, None) -> false
  | Ast.While _ -> false
  | Ast.Decl _ | Ast.Assignment _ | Ast.Expr _ | Ast.Break | Ast.Continue
  | Ast.ErrorStmt ->
      false

and block_always_returns = function
  | [] -> false
  | stmt :: rest -> (
      if always_returns stmt then true
      else
        match stmt.node with
        | Ast.Break | Ast.Continue -> false
        | _ -> block_always_returns rest)

let init_param_env (params : Ast.param list) : var_env =
  List.fold_left
    (fun env (p : Ast.param) ->
      Env.add p.name.node
        { decl_type = Ast.Mut; ty = ty_of_ast_value p.ty.node }
        env)
    Env.empty params

let convert_params (params : Ast.param list) : Tast.param list =
  List.map
    (fun (p : Ast.param) ->
      Tast.{ name = p.name.node; ty = ty_of_ast_value p.ty.node })
    params

let check_decl fenv (decl : Ast.top_decl) :
    Tast.top_decl option * sema_error list =
  match decl.node with
  | Ast.ErrorDecl -> (None, [])
  | Ast.ExternDecl (name, params, ret_ty) ->
      let tparams = convert_params params in
      let ret = ty_of_ast_return ret_ty.node in
      (Some (Tast.ExternDecl (name.node, tparams, ret)), [])
  | Ast.FuncDecl (name, params, ret_ty, body) ->
      let tparams = convert_params params in
      let ret = ty_of_ast_return ret_ty.node in
      let var_env = init_param_env params in
      let tbody, _, body_errs = check_stmt fenv ret var_env 0 body in
      let ret_errs =
        if ret = Tast.Void || ret = Tast.Error || always_returns body then []
        else
          [
            err decl.pos
              ("Function '" ^ name.node
             ^ "' does not return on all control-flow paths");
          ]
      in
      ( Some (Tast.FuncDecl (name.node, tparams, ret, tbody)),
        body_errs @ ret_errs )

let sema (program : Ast.program) : Tast.program * sema_error list =
  let fenv, decl_errs = collect_funcs program in
  let main_errs = check_main fenv in
  let tdecls_rev, body_errs =
    List.fold_left
      (fun (acc, errs) decl ->
        let td_opt, e = check_decl fenv decl in
        let acc = match td_opt with Some td -> td :: acc | None -> acc in
        (acc, errs @ e))
      ([], []) program
  in
  (List.rev tdecls_rev, decl_errs @ main_errs @ body_errs)
