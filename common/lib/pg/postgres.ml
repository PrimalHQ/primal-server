(* PostgreSQL access layer, mirroring Julia src/postgres.jl + psql2.jl.

   PGOCaml is functorized over a THREAD interface; we instantiate it with a NATIVE Eio
   adapter (`type 'a t = 'a`, direct style) so that DB I/O suspends the running fiber
   instead of blocking the domain. The [%pgsql] ppx resolves its generated runtime calls
   against the [PGOCaml] module defined here.

   Eio resources are bound to the domain that created them, so connections must be created
   and used within the same domain. The worker pool therefore keeps a per-domain pool
   (see Worker_pool); nothing here is shared across domains. *)

open Eio.Std

type net_t = [ `Generic | `Unix ] Eio.Net.ty r

(* Ambient Eio capabilities for the CURRENT DOMAIN. The worker pool runs each worker in its
   own domain (Eio.Domain_manager.run); since switches and sockets are domain-local, these are
   held in domain-local storage and [set_env] must be called once inside each domain before it
   opens connections. The [net] capability itself is shareable across domains — only the socket
   it creates (and the switch holding it) must be domain-local. *)
let net_key : net_t option Domain.DLS.key = Domain.DLS.new_key (fun () -> None)
let sw_key : Switch.t option Domain.DLS.key = Domain.DLS.new_key (fun () -> None)

let set_env ~(net : _ Eio.Net.t) ~sw =
  Domain.DLS.set net_key (Some (net :> net_t));
  Domain.DLS.set sw_key (Some sw)

let get_net () =
  match Domain.DLS.get net_key with Some n -> n | None -> failwith "Postgres: Eio env not set"

let get_sw () =
  match Domain.DLS.get sw_key with Some s -> s | None -> failwith "Postgres: Eio switch not set"

(* A connection's byte channels: one Eio socket, a buffered reader, and an output buffer
   flushed on demand (mirrors the in/out channels PGOCaml expects). *)
type conn_io = {
  flow : Eio_unix.Net.stream_socket_ty r;
  reader : Eio.Buf_read.t;
  out : Buffer.t;
}

module Eio_thread = struct
  type 'a t = 'a

  let return x = x
  let ( >>= ) x f = f x
  let fail = raise

  let catch f handler =
    try f () with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | e -> handler e

  type in_channel = conn_io
  type out_channel = conn_io

  let open_connection (sockaddr : Unix.sockaddr) : in_channel * out_channel =
    let addr = Eio_unix.Net.sockaddr_of_unix_stream sockaddr in
    (* eio_linux's [Eio.Net.connect] registers the new socket on the switch BEFORE connect(2)
       and does not release it when connect fails, so connecting directly on the domain-lifetime
       switch leaks one fd per refused attempt — a down DB host retried every event_syncer cycle
       exhausted the fd table in ~27h and broke all outbound sockets (LNURL zap verification,
       pushgateway) until restart. Connect under a short-lived switch, so a failed attempt's fd
       is released with it, and keep the established socket by dup(2)-ing it onto the domain
       switch. *)
    let sock =
      Switch.run @@ fun tmp_sw ->
      let sock = Eio.Net.connect ~sw:tmp_sw (get_net ()) addr in
      let dup =
        Eio_unix.Fd.use_exn "dup" (Eio_unix.Net.fd (sock :> Eio_unix.Net.stream_socket_ty r))
          (fun fd -> Unix.dup ~cloexec:true fd)
      in
      Eio_unix.Net.import_socket_stream ~sw:(get_sw ()) ~close_unix:true dup
    in
    let flow = (sock :> Eio_unix.Net.stream_socket_ty r) in
    let reader =
      Eio.Buf_read.of_flow (flow :> Eio.Flow.source_ty r) ~max_size:(64 * 1024 * 1024)
    in
    let c = { flow; reader; out = Buffer.create 4096 } in
    (c, c)

  let output_char oc c = Buffer.add_char oc.out c
  let output_string oc s = Buffer.add_string oc.out s

  let output_binary_int oc i =
    Buffer.add_char oc.out (Char.chr ((i lsr 24) land 0xff));
    Buffer.add_char oc.out (Char.chr ((i lsr 16) land 0xff));
    Buffer.add_char oc.out (Char.chr ((i lsr 8) land 0xff));
    Buffer.add_char oc.out (Char.chr (i land 0xff))

  let flush oc =
    if Buffer.length oc.out > 0 then begin
      Eio.Flow.copy_string (Buffer.contents oc.out) (oc.flow :> Eio.Flow.sink_ty r);
      Buffer.clear oc.out
    end

  let input_char ic = Eio.Buf_read.any_char ic.reader

  let input_binary_int ic =
    let s = Eio.Buf_read.take 4 ic.reader in
    let b k = Char.code s.[k] in
    (b 0 lsl 24) lor (b 1 lsl 16) lor (b 2 lsl 8) lor b 3

  let really_input ic buf pos len =
    let s = Eio.Buf_read.take len ic.reader in
    Bytes.blit_string s 0 buf pos len

  let close_in ic = ( try Eio.Flow.close ic.flow with _ -> () )
end

module PGOCaml = PGOCaml_generic.Make (Eio_thread)

(* PGOCaml's connection phantom type IS the type of its private data; the [%pgsql] ppx
   stores its prepared-statement cache there as a (string, bool) Hashtbl.t. The dbh type
   must therefore expose that, or queries fail to type-check. *)
type dbh = (string, bool) Hashtbl.t PGOCaml.t

(* {1 Connection settings} (mirror Julia connection selectors :p0 / :membership)
   For the dev tools; the daemons take their connections from their configs. *)

type conninfo = { host : string; port : int; user : string; database : string }

let getenv_opt = Sys.getenv_opt

(* Cache DB (Julia's :p0), from the PG* variables (the dev shell sets them); the fallbacks apply
   only when they are unset. *)
let cache_conninfo () =
  {
    host = Option.value (getenv_opt "PGHOST") ~default:"127.0.0.1";
    port = int_of_string (Option.value (getenv_opt "PGPORT") ~default:"54017");
    user = Option.value (getenv_opt "PGUSER") ~default:"pr";
    database = Option.value (getenv_opt "PGDATABASE") ~default:"primal_importer_ref";
  }

(* Membership DB (Julia's :membership: filterlist / human_override). Defaults to the
   cache conninfo so that, on a staging box where everything lives in one DB, no extra env is
   needed; override with PGMEMBERSHIP* to point at a separate server. *)
let membership_conninfo () =
  let c = cache_conninfo () in
  {
    host = Option.value (getenv_opt "PGMEMBERSHIPHOST") ~default:c.host;
    port = (match getenv_opt "PGMEMBERSHIPPORT" with Some p -> int_of_string p | None -> c.port);
    user = Option.value (getenv_opt "PGMEMBERSHIPUSER") ~default:c.user;
    database = Option.value (getenv_opt "PGMEMBERSHIPDATABASE") ~default:c.database;
  }

(* Execute one parameterless SQL statement (utility statements go through the extended
   protocol fine). *)
let exec (dbh : dbh) (sql : string) : unit =
  PGOCaml.prepare dbh ~query:sql ();
  ignore (PGOCaml.execute dbh ~params:[] ());
  PGOCaml.close_statement dbh ()

(* Every connection gets a [statement_timeout]: an unresponsive/wedged server must not hold a
   worker fiber forever (the DB-side analogue of the LNURL http timeout — a timed-out query
   raises, the job errors, the worker moves on). 30s is far above any legitimate importer query;
   raise per-connection where genuinely long statements are expected. [application_name] makes
   our backends identifiable in pg_stat_activity: by default the executable's name (primal_apid,
   primal_jobsd, primal_importerd, ...; [set_application_name] overrides it for the process; before
   2026-12-01 every daemon's connections were labelled primal-ocaml-importer). Setup failures are
   fatal for the connection (silently missing the timeout would quietly reopen the hang-forever
   hole). *)
let default_application_name =
  Atomic.make (Filename.remove_extension (Filename.basename Sys.executable_name))
let set_application_name (name : string) : unit = Atomic.set default_application_name name

let connect ?(statement_timeout_ms = 30_000) ?application_name (ci : conninfo) : dbh =
  let application_name = match application_name with Some n -> n | None -> Atomic.get default_application_name in
  (* a quote would end the SQL literal: names are ours, but keep the statement well-formed *)
  let application_name = String.map (fun c -> if c = '\'' then '_' else c) application_name in
  let dbh = PGOCaml.connect ~host:ci.host ~port:ci.port ~user:ci.user ~database:ci.database () in
  (try
     exec dbh (Printf.sprintf "set statement_timeout = %d" statement_timeout_ms);
     exec dbh (Printf.sprintf "set application_name = '%s'" application_name)
   with exn ->
     (try PGOCaml.close dbh with _ -> ());
     raise exn);
  dbh

let close (dbh : dbh) = PGOCaml.close dbh

(* True for exceptions that mean the connection itself is gone (Postgres restart, network reset,
   broken pipe) rather than a query/logic error. On these the handle is unusable and the caller
   must reconnect before issuing further queries. The Eio adapter surfaces a lost socket as
   [Eio.Net.E (Connection_reset _)] on a write (the "Broken pipe" seen in the log) or on a read, as
   [Connection_failure _] when a fresh connect can't reach the server, and as [End_of_file] when the
   backend closes the read side cleanly (e.g. a graceful `pg_ctl stop`). *)
let is_connection_error : exn -> bool = function
  | End_of_file -> true
  | Eio.Io (Eio.Net.E (Eio.Net.Connection_reset _ | Eio.Net.Connection_failure _), _) -> true
  | Unix.Unix_error
      ( ( Unix.EPIPE | Unix.ECONNRESET | Unix.ECONNREFUSED | Unix.ECONNABORTED | Unix.ENOTCONN
        | Unix.ETIMEDOUT | Unix.EHOSTUNREACH | Unix.ENETUNREACH | Unix.ENETDOWN | Unix.EHOSTDOWN ),
        _,
        _ ) ->
      true
  | _ -> false

(* {1 Bounded connection pool} (exclusive lease per in-flight query; per domain).

   [size] leases at most (a semaphore); a lease takes the most recently returned idle connection
   or connects lazily. The lease count is invariant, so the pool can neither deadlock nor
   overcommit while the server is down: takers just see connect errors until it returns.

   Idle connections are closed after [idle_close_s] (default 300 s). Until 2026-12-01 the slots
   were a FIFO queue whose connections were never closed: every lease rotated through all of them,
   so a pool kept the most it ever held concurrently, for its whole life (the API's 8 domains x 12
   on cache2, 175 of 184 local connections idle), and a rolling restart doubled that while the old
   generation drained (293 of 300, the importer refused on start). Now the newest idle connection
   is reused first, so the ones the load does not need age at the bottom of the stack and are
   closed when a lease is taken or returned; [drain_all] (a draining daemon) closes the idle ones
   at once and the rest within seconds of their last use. *)
type pool = {
  sem : Eio.Semaphore.t; (* free leases *)
  mu : Mutex.t; (* guards [idle]; held only for list operations, never across IO *)
  mutable idle : (dbh * float) list; (* idle connections, most recently returned first, with that time *)
  idle_close_s : float Atomic.t;
  owner : Domain.id; (* the domain that made it: only that domain closes its connections *)
  ci : conninfo;
  statement_timeout_ms : int;
}

exception Pool_timeout

(* every pool of the process, for [drain_all] *)
let pools : pool list Atomic.t = Atomic.make []

let rec register p = let l = Atomic.get pools in if not (Atomic.compare_and_set pools l (p :: l)) then register p

let make_pool ?(statement_timeout_ms = 30_000) ?(idle_close_s = 300.) ~size (ci : conninfo) : pool =
  let p = { sem = Eio.Semaphore.make size; mu = Mutex.create (); idle = []; idle_close_s = Atomic.make idle_close_s; owner = Domain.self (); ci; statement_timeout_ms } in
  register p;
  p

let close_quietly (dbh : dbh) = Eio.Cancel.protect (fun () -> try PGOCaml.close dbh with _ -> ())

(* the idle connections unused for longer than idle_close_s, taken off the list (the list is
   newest first, so they are its tail) *)
let take_stale (p : pool) ~(now : float) : dbh list =
  let limit = now -. Atomic.get p.idle_close_s in
  Mutex.protect p.mu (fun () ->
      let keep, stale = List.partition (fun (_, t) -> t >= limit) p.idle in
      p.idle <- keep;
      List.map fst stale)

let reap (p : pool) : unit = List.iter close_quietly (take_stale p ~now:(Unix.gettimeofday ()))

let pop_idle (p : pool) : dbh option =
  Mutex.protect p.mu (fun () -> match p.idle with (d, _) :: rest -> p.idle <- rest; Some d | [] -> None)

let push_idle (p : pool) (d : dbh) : unit =
  let now = Unix.gettimeofday () in
  Mutex.protect p.mu (fun () -> p.idle <- (d, now) :: p.idle)

(* return a healthy connection and its lease *)
let give_back (p : pool) (d : dbh) : unit =
  push_idle p d;
  Eio.Semaphore.release p.sem;
  reap p

(* A draining daemon: every connection closes [drain_idle_s] after its last use (by the next lease
   or [reaper] of its domain), so the old generation of a rolling restart gives its connections back
   while its last clients finish instead of keeping them until it exits. Only sets the timeout: a
   connection is closed by its own domain, never from here. *)
let drain_all ?(drain_idle_s = 3.) () : unit = List.iter (fun p -> Atomic.set p.idle_close_s drain_idle_s) (Atomic.get pools)

(* Reaps this domain's pools every [every] seconds (a pool with no leases would otherwise keep its
   idle connections); run as a daemon fiber in each domain that makes pools. *)
let reaper ~clock ?(every = 5.) () : 'a =
  let me = Domain.self () in
  let rec loop () =
    Eio.Time.sleep clock every;
    List.iter (fun p -> if p.owner = me then reap p) (Atomic.get pools);
    loop ()
  in
  loop ()

(* connections currently open idle in each pool, for tests and status *)
let idle_count (p : pool) : int = Mutex.protect p.mu (fun () -> List.length p.idle)

(* [acquire] = (clock, seconds) bounds ONLY the wait for a free slot and its lazy connect, never
   [f]: a timeout wrapped around the callback (as Db.with_cache did until 2026-10-08) cancels any
   long-running lease — the media purge's S3 round trips were cut off after 15 s with a
   Cancelled Not_first. *)
let use ?acquire (p : pool) (f : dbh -> 'a) : 'a =
  let take () =
    Eio.Semaphore.acquire p.sem;
    reap p;
    match pop_idle p with
    | Some d -> d
    | None -> (
        match connect ~statement_timeout_ms:p.statement_timeout_ms p.ci with
        | d -> d
        | exception e ->
            Eio.Semaphore.release p.sem;
            raise e)
  in
  let dbh =
    match acquire with
    | None -> take ()
    | Some (clock, timeout) -> (
        (* with_timeout is Fiber.first, and both sides can succeed: the take can get a connection
           (or connect) while the timer's result is already chosen, and Fiber.first then drops the
           later result. That connection was out of the stream for good, one slot less each time,
           until no slot was left (jobs' API pool, 2026-11-10: every lease a Pool_timeout). Both
           fibers have finished when with_timeout returns, so a connection taken by a losing take
           is in [got]: put it back. *)
        let got = ref None in
        match
          Eio.Time.with_timeout clock timeout (fun () ->
              let d = take () in
              got := Some d;
              Ok d)
        with
        | Ok d -> d
        | Error `Timeout ->
            (match !got with Some d -> give_back p d | None -> ());
            raise Pool_timeout)
  in
  match f dbh with
  | v ->
      give_back p dbh;
      v
  | exception (PGOCaml.PostgreSQL_Error _ as e) ->
      (* Server-reported statement error: the protocol re-synced, the connection is reusable. *)
      give_back p dbh;
      raise e
  | exception e ->
      (* Anything else — cancellation mid-query, socket failure — can leave the wire poisoned
         while session state (advisory locks) is still held. Never recycle such a connection:
         close it so the server releases its locks, and give back only the lease (the next taker
         connects). Cancel.protect because this cleanup must perform IO inside a possibly-cancelled
         fiber. *)
      close_quietly dbh;
      Eio.Semaphore.release p.sem;
      raise e

(* Low-level ping that exercises the Eio THREAD adapter without the [%pgsql] ppx (so it
   does not depend on the compile-time reference schema). *)
let ping (dbh : dbh) : string option list list =
  PGOCaml.prepare dbh ~query:"select 1" ();
  let rows = PGOCaml.execute dbh ~params:[] () in
  PGOCaml.close_statement dbh ();
  rows

(* Run an arbitrary SQL statement WITHOUT the compile-time [%pgsql] schema check, returning rows as
   text [string option] cells. For tables that live only in the membership DB (e.g. app_settings,
   notification_settings) and so are absent from the primal1 schema the ppx checks against. Params
   are text — for bytea columns use [decode($n,'hex')] in the SQL and pass the hex string. The
   connection must be used by only one fiber at a time (as with [%pgsql]). *)
let query (dbh : dbh) (sql : string) (params : string option list) : string option list list =
  PGOCaml.prepare dbh ~query:sql ();
  let rows = PGOCaml.execute dbh ~params () in
  PGOCaml.close_statement dbh ();
  rows
