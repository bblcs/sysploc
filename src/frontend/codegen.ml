open Llvm
module Env = Map.Make (String)

type var_entry = llvalue * lltype
type env = var_entry Env.t
type func_entry = llvalue * lltype * Tast.ty

type t = {
  context : llcontext;
  the_module : llmodule;
  builder : llbuilder;
  funcs : func_entry Env.t;
}

type loop_ctx = { cond_bb : llbasicblock; end_bb : llbasicblock }

let llvm_func_name name = if name = "main" then "__sysploc_main" else name

let lltype_of_ty ctx = function
  | Tast.Int8 -> i8_type ctx
  | Tast.Int16 -> i16_type ctx
  | Tast.Int32 -> i32_type ctx
  | Tast.Int64 | Tast.UntypedInt | Tast.Error -> i64_type ctx
  | Tast.Bool -> i1_type ctx
  | Tast.String -> pointer_type ctx
  | Tast.Void -> void_type ctx

let dummy_val state ty =
  match ty with
  | Tast.Void -> undef (i64_type state.context)
  | Tast.String -> const_null (pointer_type state.context)
  | _ -> const_int (lltype_of_ty state.context ty) 0

let get_strcmp state =
  let ptr_t = pointer_type state.context in
  let strcmp_t = function_type (i32_type state.context) [| ptr_t; ptr_t |] in
  let strcmp_f =
    match lookup_function "strcmp" state.the_module with
    | Some f -> f
    | None -> declare_function "strcmp" strcmp_t state.the_module
  in
  (strcmp_f, strcmp_t)

let build_entry_alloca state func ll_ty name =
  let entry_bb = entry_block func in
  let tmp_builder = builder_at state.context (instr_begin entry_bb) in
  build_alloca ll_ty name tmp_builder

let rec codegen_expr state env (expr : Tast.expr) =
  match expr.node with
  | Tast.IntLit n ->
      let ll_ty = lltype_of_ty state.context expr.ty in
      const_of_int64 ll_ty n true
  | Tast.BoolLit b -> const_int (i1_type state.context) (if b then 1 else 0)
  | Tast.StringLit s -> build_global_stringptr s "str" state.builder
  | Tast.Id name -> (
      match Env.find_opt name env with
      | Some (ptr, ll_ty) -> build_load ll_ty ptr name state.builder
      | None -> dummy_val state expr.ty)
  | Tast.UnaryMinus e ->
      let e_val = codegen_expr state env e in
      build_neg e_val "" state.builder
  | Tast.UnaryNot e ->
      let e_val = codegen_expr state env e in
      build_not e_val "" state.builder
  | Tast.BinOp (lhs, ((Ast.And | Ast.Or) as op), rhs) ->
      let func = block_parent (insertion_block state.builder) in
      let lhs_val = codegen_expr state env lhs in
      let rhs_bb = append_block state.context "logic_rhs" func in
      let merge_bb = append_block state.context "logic_merge" func in
      let lhs_end_bb = insertion_block state.builder in

      if op = Ast.And then
        ignore (build_cond_br lhs_val rhs_bb merge_bb state.builder)
      else ignore (build_cond_br lhs_val merge_bb rhs_bb state.builder);

      position_at_end rhs_bb state.builder;
      let rhs_val = codegen_expr state env rhs in
      let rhs_end_bb = insertion_block state.builder in
      ignore (build_br merge_bb state.builder);

      position_at_end merge_bb state.builder;
      build_phi
        [ (lhs_val, lhs_end_bb); (rhs_val, rhs_end_bb) ]
        "" state.builder
  | Tast.BinOp (lhs, ((Ast.Eq | Ast.Ne) as op), rhs) when lhs.ty = Tast.String
    ->
      let lhs_val = codegen_expr state env lhs in
      let rhs_val = codegen_expr state env rhs in
      let strcmp_f, strcmp_t = get_strcmp state in
      let cmp_res =
        build_call strcmp_t strcmp_f [| lhs_val; rhs_val |] "strcmp"
          state.builder
      in
      let zero32 = const_int (i32_type state.context) 0 in
      let pred = if op = Ast.Eq then Icmp.Eq else Icmp.Ne in
      build_icmp pred cmp_res zero32 "" state.builder
  | Tast.BinOp (lhs, op, rhs) -> (
      let lhs_val = codegen_expr state env lhs in
      let rhs_val = codegen_expr state env rhs in
      match op with
      | Ast.Add -> build_add lhs_val rhs_val "" state.builder
      | Ast.Sub -> build_sub lhs_val rhs_val "" state.builder
      | Ast.Mul -> build_mul lhs_val rhs_val "" state.builder
      | Ast.Div -> build_sdiv lhs_val rhs_val "" state.builder
      | Ast.Eq -> build_icmp Icmp.Eq lhs_val rhs_val "" state.builder
      | Ast.Ne -> build_icmp Icmp.Ne lhs_val rhs_val "" state.builder
      | Ast.Lt -> build_icmp Icmp.Slt lhs_val rhs_val "" state.builder
      | Ast.Gt -> build_icmp Icmp.Sgt lhs_val rhs_val "" state.builder
      | Ast.Le -> build_icmp Icmp.Sle lhs_val rhs_val "" state.builder
      | Ast.Ge -> build_icmp Icmp.Sge lhs_val rhs_val "" state.builder
      | Ast.And | Ast.Or -> failwith "unreachable")
  | Tast.Cast (dst_ty, inner) -> (
      let v = codegen_expr state env inner in
      let dst_llty = lltype_of_ty state.context dst_ty in
      match (inner.ty, dst_ty) with
      | s, d when s = d -> v
      | Tast.Bool, d when Tast.is_int d ->
          build_zext v dst_llty "" state.builder
      | s, Tast.Bool when Tast.is_int s ->
          let zero = const_int (lltype_of_ty state.context s) 0 in
          build_icmp Icmp.Ne v zero "" state.builder
      | s, d when Tast.is_int s && Tast.is_int d ->
          let sw = Tast.int_width s and dw = Tast.int_width d in
          if sw < dw then build_sext v dst_llty "" state.builder
          else if sw > dw then build_trunc v dst_llty "" state.builder
          else v
      | _ -> dummy_val state dst_ty)
  | Tast.Call (name, args) -> (
      match Env.find_opt name state.funcs with
      | Some (callee_f, callee_t, _) ->
          let arg_vals =
            args |> List.map (codegen_expr state env) |> Array.of_list
          in
          build_call callee_t callee_f arg_vals "" state.builder
      | None -> dummy_val state expr.ty)
  | Tast.ErrorExpr -> dummy_val state expr.ty

let rec codegen_stmt state env loop_ctx (stmt : Tast.stmt) =
  if block_terminator (insertion_block state.builder) <> None then env
  else
    match stmt with
    | Tast.Decl (var_name, ty, init_expr) ->
        let init_val = codegen_expr state env init_expr in
        let ll_ty = lltype_of_ty state.context ty in
        let func = block_parent (insertion_block state.builder) in
        let alloca = build_entry_alloca state func ll_ty var_name in
        ignore (build_store init_val alloca state.builder);
        Env.add var_name (alloca, ll_ty) env
    | Tast.Assignment (name, e) ->
        let new_val = codegen_expr state env e in
        (match Env.find_opt name env with
        | Some (var_ptr, _) ->
            ignore (build_store new_val var_ptr state.builder)
        | None -> ());
        env
    | Tast.Ret None ->
        ignore (build_ret_void state.builder);
        env
    | Tast.Ret (Some e) ->
        let ret_val = codegen_expr state env e in
        ignore (build_ret ret_val state.builder);
        env
    | Tast.Expr e ->
        ignore (codegen_expr state env e);
        env
    | Tast.Block body ->
        ignore
          (List.fold_left (fun e s -> codegen_stmt state e loop_ctx s) env body);
        env
    | Tast.If (cond, then_bod, else_bod) ->
        let cond_bool = codegen_expr state env cond in

        let func = block_parent (insertion_block state.builder) in
        let then_bb = append_block state.context "then" func in
        let merge_bb = append_block state.context "if_merge" func in
        let else_bb =
          match else_bod with
          | Some _ -> append_block state.context "else" func
          | None -> merge_bb
        in

        ignore (build_cond_br cond_bool then_bb else_bb state.builder);

        position_at_end then_bb state.builder;
        ignore (codegen_stmt state env loop_ctx then_bod);
        if block_terminator (insertion_block state.builder) = None then
          ignore (build_br merge_bb state.builder);

        (match else_bod with
        | Some e ->
            position_at_end else_bb state.builder;
            ignore (codegen_stmt state env loop_ctx e);
            if block_terminator (insertion_block state.builder) = None then
              ignore (build_br merge_bb state.builder)
        | None -> ());

        position_at_end merge_bb state.builder;
        env
    | Tast.While (cond, body) ->
        let func = block_parent (insertion_block state.builder) in
        let cond_bb = append_block state.context "while_cond" func in
        let body_bb = append_block state.context "while_body" func in
        let end_bb = append_block state.context "while_end" func in

        ignore (build_br cond_bb state.builder);
        position_at_end cond_bb state.builder;

        let cond_bool = codegen_expr state env cond in
        ignore (build_cond_br cond_bool body_bb end_bb state.builder);

        position_at_end body_bb state.builder;
        let new_loop_ctx = Some { cond_bb; end_bb } in
        ignore (codegen_stmt state env new_loop_ctx body);
        if block_terminator (insertion_block state.builder) = None then
          ignore (build_br cond_bb state.builder);

        position_at_end end_bb state.builder;
        env
    | Tast.Break ->
        (match loop_ctx with
        | Some ctx -> ignore (build_br ctx.end_bb state.builder)
        | None -> ());
        env
    | Tast.Continue ->
        (match loop_ctx with
        | Some ctx -> ignore (build_br ctx.cond_bb state.builder)
        | None -> ());
        env
    | Tast.ErrorStmt -> env

let declare_top_decls context the_module (prog : Tast.program) =
  List.fold_left
    (fun funcs decl ->
      match decl with
      | Tast.ExternDecl (name, params, ret_ty) ->
          let param_ts =
            params
            |> List.map (fun (p : Tast.param) -> lltype_of_ty context p.ty)
            |> Array.of_list
          in
          let fn_t = function_type (lltype_of_ty context ret_ty) param_ts in
          let fn_v = declare_function name fn_t the_module in
          Env.add name (fn_v, fn_t, ret_ty) funcs
      | Tast.FuncDecl (name, params, ret_ty, _) ->
          let param_ts =
            params
            |> List.map (fun (p : Tast.param) -> lltype_of_ty context p.ty)
            |> Array.of_list
          in
          let fn_t = function_type (lltype_of_ty context ret_ty) param_ts in
          let ir_name = llvm_func_name name in
          let fn_v = declare_function ir_name fn_t the_module in
          Env.add name (fn_v, fn_t, ret_ty) funcs)
    Env.empty prog

let codegen_func state decl =
  match decl with
  | Tast.ExternDecl _ -> ()
  | Tast.FuncDecl (name, params, ret_ty, body) ->
      let func, _, _ = Env.find name state.funcs in
      let entry = append_block state.context "entry" func in
      position_at_end entry state.builder;
      let init_env =
        params
        |> List.mapi (fun i p -> (i, p))
        |> List.fold_left
             (fun env (i, (p : Tast.param)) ->
               let arg_val = param func i in
               set_value_name p.name arg_val;
               let ll_ty = lltype_of_ty state.context p.ty in
               let alloca =
                 build_entry_alloca state func ll_ty (p.name ^ ".addr")
               in
               ignore (build_store arg_val alloca state.builder);
               Env.add p.name (alloca, ll_ty) env)
             Env.empty
      in
      ignore (codegen_stmt state init_env None body);
      if block_terminator (insertion_block state.builder) = None then
        if ret_ty = Tast.Void then ignore (build_ret_void state.builder)
        else ignore (build_unreachable state.builder)

let codegen_program (prog : Tast.program) =
  let context = global_context () in
  let the_module = create_module context "main" in
  let builder = builder context in
  let funcs = declare_top_decls context the_module prog in
  let state = { context; the_module; builder; funcs } in

  List.iter (codegen_func state) prog;

  (match Env.find_opt "main" state.funcs with
  | Some (main_f, main_t, ret_ty) ->
      let i32_t = i32_type state.context in
      let c_main_t = function_type i32_t [||] in
      let c_main_f = declare_function "main" c_main_t state.the_module in
      let c_main_entry = append_block state.context "entry" c_main_f in
      position_at_end c_main_entry state.builder;
      let exit_code =
        match ret_ty with
        | Tast.Void ->
            ignore (build_call main_t main_f [||] "" state.builder);
            const_int i32_t 0
        | Tast.Int32 -> build_call main_t main_f [||] "user_ret" state.builder
        | Tast.Int64 ->
            let r = build_call main_t main_f [||] "user_ret" state.builder in
            build_trunc r i32_t "exit_code" state.builder
        | Tast.Int8 | Tast.Int16 ->
            let r = build_call main_t main_f [||] "user_ret" state.builder in
            build_sext r i32_t "exit_code" state.builder
        | _ -> const_int i32_t 0
      in
      ignore (build_ret exit_code state.builder)
  | None -> ());

  state.the_module
