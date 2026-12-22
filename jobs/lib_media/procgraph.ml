(* The processing graph: processing_nodes / processing_edges as processing_graph.jl and
   processing_graph.rs use them. A node is (mod, func, args, kwargs) with the id of Pgj.node_id;
   @pn runs it inline (recording the ancestry edge from the current node), @pnd stores it for a
   scheduler to pick up; a run records started_at, then result or the exception, finished_at,
   keeps the node's extra (E() root fields and extralog's log entries), and deletes the binary
   cache files its arguments referenced. Handlers are registered per (mod, func); a node whose func
   has no handler is never claimed. *)

open Eio.Std

let log fmt = Printf.ksprintf (fun s -> Printf.printf "%s [media] %s\n%!" (Procinfo.timestamp ()) s) fmt

type ctx = {
  cfg : Media_config.t;
  cache : Postgres.pool; (* the media host's cache DB: processing tables, media tables *)
  mem : Postgres.pool; (* membership DB *)
  net : Eio_unix.Net.t;
  clock : float Eio.Time.clock_ty r;
  proc_mgr : Eio_unix.Process.mgr_ty r;
  domain_mgr : Eio.Domain_manager.ty r; (* the scheduler's worker domains *)
  verbose : bool;
}

type node = { id : string (* 32 raw bytes *); mod_ : string; func : string; args : Pgj.t; kwargs : Pgj.t }

let id_hex (n : node) = Hex_util.encode n.id

type handler = ctx -> node -> Pgj.t
let registry : (string * string, handler) Hashtbl.t = Hashtbl.create 32
let register ~(mod_ : string) ~(func : string) (h : handler) : unit = Hashtbl.replace registry (mod_, func) h
let find_handler ~mod_ ~func : handler option = match Hashtbl.find_opt registry (mod_, func) with Some h -> Some h | None -> ( match List.find_opt (fun ((_, f), _) -> f = func) (List.of_seq (Hashtbl.to_seq registry)) with Some (_, h) -> Some h | None -> None)
let registered_funcs () : string list = List.sort_uniq compare (List.map snd (List.of_seq (Hashtbl.to_seq_keys registry)))

exception Node_error of string
let fail fmt = Printf.ksprintf (fun s -> raise (Node_error s)) fmt

(* the fiber-local ancestry stack (Julia task_local_storage :processing_graph_stack) *)
let parent_key : node Fiber.key = Fiber.create_key ()
let current_parent () : node option = Fiber.get parent_key
let with_parent (n : node) f = Fiber.with_binding parent_key n f

(* {1 SQL} *)
let q (ctx : ctx) sql params = Postgres.use ctx.cache (fun dbh -> Postgres.query dbh sql params)
let qm (ctx : ctx) sql params = Postgres.use ctx.mem (fun dbh -> Postgres.query dbh sql params)
let hexp (raw : string) = Some (Hex_util.encode raw)
let js (v : Pgj.t) = Some (Pgj.to_string v)
let ts_now () = let t = Unix.gettimeofday () in let tm = Unix.gmtime t in Printf.sprintf "%04d-%02d-%02d %02d:%02d:%02d.%06d" (tm.Unix.tm_year + 1900) (tm.Unix.tm_mon + 1) tm.Unix.tm_mday tm.Unix.tm_hour tm.Unix.tm_min tm.Unix.tm_sec (int_of_float ((t -. Float.of_int (int_of_float t)) *. 1e6))
let parse_json (s : string option) : Pgj.t = match s with Some s -> ( try Yojson.Safe.from_string s with _ -> `Null) | None -> `Null

(* processing_graph.jl update_node: the upsert that creates a node or resets it *)
let upsert_node (ctx : ctx) (n : node) ?(result : Pgj.t option) ?(exception_ = false) ?(started_at : string option) ?(finished_at : string option) ?(extra : Pgj.t option) () : unit =
  ignore
    (q ctx
       "insert into processing_nodes (id, created_at, updated_at, mod, func, args, kwargs, result, exception, started_at, finished_at, extra) \
        values (decode($1,'hex'), now(), now(), $2, $3, $4::jsonb, $5::jsonb, $6::jsonb, $7::boolean, $8::timestamp, $9::timestamp, $10::jsonb) \
        on conflict (id) do update set updated_at = now(), mod = excluded.mod, func = excluded.func, args = excluded.args, kwargs = excluded.kwargs, result = excluded.result, exception = excluded.exception, \
        started_at = excluded.started_at, finished_at = excluded.finished_at, extra = excluded.extra"
       [ hexp n.id; Some n.mod_; Some n.func; js n.args; js n.kwargs; Option.map Pgj.to_string result; Some (if exception_ then "t" else "f"); started_at; finished_at; Option.map Pgj.to_string extra ])

let get_extra (ctx : ctx) (id : string) : Pgj.t =
  match q ctx "select extra::text from processing_nodes where id = decode($1,'hex')" [ hexp id ] with [ e ] :: _ -> parse_json e | _ -> `Null

let set_extra (ctx : ctx) (id : string) (extra : Pgj.t) : unit = ignore (q ctx "update processing_nodes set extra = $2::jsonb where id = decode($1,'hex')" [ hexp id; js extra ])

(* E(; k=v, ...): root-level extra fields *)
let extra_merge (ctx : ctx) (id : string) (kvs : (string * Pgj.t) list) : unit =
  let extra = match get_extra ctx id with `Assoc f -> f | _ -> [] in
  let extra = List.fold_left (fun acc (k, v) -> (k, v) :: List.remove_assoc k acc) extra kvs in
  set_extra ctx id (`Assoc (List.rev extra))

(* extralog((; ...)): append a NamedTuple-wrapped entry to extra.log *)
let extralog (ctx : ctx) (id : string) (kvs : (string * Pgj.t) list) : unit =
  try
    let extra = match get_extra ctx id with `Assoc f -> f | _ -> [] in
    let logs = match List.assoc_opt "log" extra with Some (`List l) -> l | _ -> [] in
    let extra = ("log", `List (logs @ [ Pgj.namedtuple kvs ])) :: List.remove_assoc "log" extra in
    set_extra ctx id (`Assoc extra)
  with exn -> log "extralog %s: %s" (Hex_util.encode id) (Printexc.to_string exn)

let elog ctx (n : node) kvs = extralog ctx n.id kvs
let e_root ctx (n : node) kvs = extra_merge ctx n.id kvs

let subnode (ctx : ctx) ~(parent : string) ~(child : string) : unit =
  ignore (q ctx "insert into processing_edges (type, id1, id2, created_at, updated_at, extra) values ('ancestry', decode($1,'hex'), decode($2,'hex'), now(), now(), null) on conflict (type, id1, id2) do update set updated_at = excluded.updated_at" [ hexp parent; hexp child ])

let make_node ~mod_ ~func ~args ~kwargs : node = { id = Hex_util.decode_exn (Pgj.node_id ~mod_ ~func ~args ~kwargs); mod_; func; args; kwargs }

(* {1 execution} *)
let error_json (msg : string) : Pgj.t = `Assoc [ ("error", `String msg) ]

(* The binary cache files a value refers to (what Pgj.cleanup_binary_cache deletes of it). *)
let rec cached_payloads (v : Pgj.t) : string list =
  match v with
  | `Assoc f -> (
      match List.assoc_opt "_ty" f with
      | Some (`String "Vector{UInt8}") -> ( match List.assoc_opt "_cache_sha256" f with Some (`String hh) -> [ hh ] | _ -> [])
      | Some (`String "Tuple") -> ( match List.assoc_opt "_v" f with Some (`List l) -> List.concat_map cached_payloads l | _ -> [])
      | Some _ -> []
      | None -> List.concat_map (fun (_, x) -> cached_payloads x) f)
  | `List l -> List.concat_map cached_payloads l
  | _ -> []

(* The files a finished node deletes: its arguments', but not those its parent, still running, was
   given too. The files are named by content, so an upload and its analysis subnodes share one: with
   it gone, the upload could not run again after a stop. The parent deletes it when it finishes. *)
let payloads_to_delete ~(parent : node option) (n : node) : string list =
  let of_node (m : node) = cached_payloads m.args @ cached_payloads m.kwargs in
  let keep = match parent with Some p -> of_node p | None -> [] in
  List.filter (fun h -> not (List.mem h keep)) (List.sort_uniq compare (of_node n))

(* run a node whose row exists (started_at already set by the caller or set here) *)
let execute_node (ctx : ctx) (n : node) : (Pgj.t, string) result =
  let started = ts_now () in
  (try ignore (q ctx "update processing_nodes set updated_at = now(), started_at = $2::timestamp, finished_at = null, result = null, exception = false where id = decode($1,'hex')" [ hexp n.id; Some started ]) with _ -> ());
  let finish (res : (Pgj.t, string) result) =
    (* stopping: handlers that catch every exception come here cancelled. The node stays started and
       unfinished, with its payload, for the next start's reset_stuck *)
    Eio.Fiber.check ();
    let result, exc = match res with Ok v -> (v, false) | Error m -> (error_json m, true) in
    (try ignore (q ctx "update processing_nodes set updated_at = now(), result = $2::jsonb, exception = $3::boolean, finished_at = $4::timestamp where id = decode($1,'hex')" [ hexp n.id; js result; Some (if exc then "t" else "f"); Some (ts_now ()) ])
     with exn -> log "finish %s: %s" (id_hex n) (Printexc.to_string exn));
    List.iter
      (fun hh -> Pgj.cleanup_binary_cache ~dir:ctx.cfg.binary_data_cache_dir (`Assoc [ ("_ty", `String "Vector{UInt8}"); ("_cache_sha256", `String hh) ]))
      (payloads_to_delete ~parent:(current_parent ()) n);
    res
  in
  match find_handler ~mod_:n.mod_ ~func:n.func with
  | None -> finish (Error (Printf.sprintf "no handler for %s.%s" n.mod_ n.func))
  | Some h -> (
      match with_parent n (fun () -> h ctx n) with
      | v -> finish (Ok v)
      | exception Eio.Cancel.Cancelled e -> raise (Eio.Cancel.Cancelled e)
      | exception Node_error m -> finish (Error m)
      | exception exn -> finish (Error (Printexc.to_string exn)))

(* @pn: create (or reset) the node, link it to the current node, run it now *)
let pn (ctx : ctx) ~mod_ ~func ~args ~kwargs : node * (Pgj.t, string) result =
  let n = make_node ~mod_ ~func ~args ~kwargs in
  upsert_node ctx n ();
  (match current_parent () with Some p -> (try subnode ctx ~parent:p.id ~child:n.id with _ -> ()) | None -> ());
  (n, execute_node ctx n)

(* @pnd: store the node for a scheduler, link it to the current node *)
let pnd (ctx : ctx) ~mod_ ~func ~args ~kwargs : node =
  let n = make_node ~mod_ ~func ~args ~kwargs in
  upsert_node ctx n ();
  (match current_parent () with Some p -> (try subnode ctx ~parent:p.id ~child:n.id with _ -> ()) | None -> ());
  n

(* How far back (created_at) unfinished nodes of [func] are looked for: an upload can wait for days
   behind a backlog, and nothing schedules it again; the others' queues are large and short. *)
let unfinished_window (func : string) : string = if func = "import_upload_3" then "14 days" else "2 days"

(* the scheduler's claim: oldest pending node of [func], marked started atomically *)
let claim_where (ctx : ctx) (func : string) ~(from : string) (params : string option list) : (node * string) option =
  match
    q ctx
      (Printf.sprintf
         "update processing_nodes set started_at = now(), updated_at = now() \
          where id = (%s) and started_at is null and finished_at is null \
          returning encode(id,'hex'), coalesce(mod,''), args::text, kwargs::text, created_at::text"
         from)
      (Some func :: params)
  with
  | [ Some id; Some mod_; args; kwargs; created ] :: _ -> Some ({ id = Hex_util.decode_exn id; mod_; func; args = parse_json args; kwargs = parse_json kwargs }, Option.value created ~default:"")
  | _ -> None

let claim_pending (ctx : ctx) (func : string) : (node * string) option =
  claim_where ctx func ~from:"select id from processing_nodes where func = $1 and started_at is null and finished_at is null order by created_at limit 1 for update skip locked" []

(* The claim of an upload: the oldest one of an uploader with fewer than [max_running] running, so
   that one key's thousands of uploads don't hold everybody else's back; when only such uploaders
   wait (among the oldest 50,000), the oldest of all. *)
let claim_upload_fair (ctx : ctx) (func : string) ~(max_running : int) : (node * string) option =
  let uploader = "args->'_v'->1->>'_v'" in
  match
    claim_where ctx func
      ~from:
        (Printf.sprintf
           "with busy as materialized (select %s as pk from processing_nodes where func = $1 and started_at is not null and finished_at is null and created_at > now() - interval '%s' group by 1 having count(*) >= $2::int), \
            oldest as (select id, created_at, %s as pk from processing_nodes where func = $1 and started_at is null and finished_at is null order by created_at limit 50000) \
            select id from oldest where not exists (select 1 from busy where busy.pk = oldest.pk) order by created_at limit 1"
           uploader (unfinished_window func) uploader)
      [ Some (string_of_int max_running) ]
  with
  | Some _ as r -> r
  | None -> claim_pending ctx func

let load_node (ctx : ctx) (id_hex : string) : node option =
  match q ctx "select coalesce(mod,''), func, args::text, kwargs::text from processing_nodes where id = decode($1,'hex')" [ Some id_hex ] with
  | [ Some mod_; Some func; args; kwargs ] :: _ -> Some { id = Hex_util.decode_exn id_hex; mod_; func; args = parse_json args; kwargs = parse_json kwargs }
  | _ -> None

let pending_count (ctx : ctx) (func : string) : int =
  match q ctx "select count(*) from processing_nodes where func = $1 and started_at is null and finished_at is null and created_at > now() - $2::interval" [ Some func; Some (unfinished_window func) ] with [ Some c ] :: _ -> int_of_string c | _ -> 0

(* The scheduler's start: a node that is started and unfinished was running when the process
   stopped or died, and becomes pending again, but at most [cfg.max_stuck_resets] times: a node
   whose run takes the process down with it (an input the role cannot hold in memory) would
   otherwise be run again at every start for two days. The count is the node's extra.stuck_resets;
   a node that has used it up is finished as failed instead, and the binary cache files of its
   arguments are deleted as after a run. Returns the number of nodes reset and the ids of the
   ones given up. Without the pool's 30 s statement timeout: right after a start, on an index with
   many dead entries, it can take longer, and a cancelled statement here ended the process. *)
let reset_stuck (ctx : ctx) (func : string) : int * string list =
  let q ctx sql params =
    Postgres.use ctx.cache (fun dbh ->
        Postgres.exec dbh "begin";
        match
          Postgres.exec dbh "set local statement_timeout = '600s'";
          let r = Postgres.query dbh sql params in
          Postgres.exec dbh "commit";
          r
        with
        | r -> r
        | exception e ->
            (try Postgres.exec dbh "rollback" with _ -> ());
            raise e)
  in
  let stuck = Printf.sprintf "created_at >= now() - interval '%s' and func = $1 and started_at is not null and finished_at is null" (unfinished_window func) in
  let resets = "(case when jsonb_typeof(extra) = 'object' and extra ->> 'stuck_resets' ~ '^[0-9]{1,6}$' then (extra ->> 'stuck_resets')::int else 0 end)" in
  let given_up =
    q ctx
      (Printf.sprintf "update processing_nodes set updated_at = now(), finished_at = now(), exception = true, result = $3::jsonb where %s and %s >= $2::int returning encode(id,'hex'), args::text, kwargs::text" stuck resets)
      [ Some func; Some (string_of_int ctx.cfg.max_stuck_resets); js (error_json (Printf.sprintf "started %d times without finishing; not run again" (ctx.cfg.max_stuck_resets + 1))) ]
    |> List.filter_map (function
         | [ Some id; args; kwargs ] ->
             List.iter (fun a -> try Pgj.cleanup_binary_cache ~dir:ctx.cfg.binary_data_cache_dir (parse_json a) with _ -> ()) [ args; kwargs ];
             Some id
         | _ -> None)
  in
  let reset =
    match
      q ctx
        (Printf.sprintf
           "with u as (update processing_nodes set started_at = null, extra = jsonb_set(case when jsonb_typeof(extra) = 'object' then extra else '{}'::jsonb end, '{stuck_resets}', to_jsonb(%s + 1)) where %s returning 1) select count(*) from u"
           resets stuck)
        [ Some func ]
    with
    | [ Some c ] :: _ -> int_of_string c
    | _ -> 0
  in
  (reset, given_up)
