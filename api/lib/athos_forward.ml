(* Forwarding of push-token registrations to Athos (primal-docs prod/contract-push-athos.md,
   "Forwarded registrations"). Athos owns the device tokens it sends to; until the apps register
   with it themselves, every regular registration the API stores in notification_tokens is
   forwarded to it.

   [enqueue] is called by update_push_notification_token after its membership transaction has
   committed, in whatever domain served the request; it only notes (platform, token). [run], one
   main-domain fiber, reads each noted token's CURRENT rows (so retries and out-of-order calls end
   in the last committed state) and POSTs them, up to 500 per call, to
   <url>/push/forwarded-registrations: a registration states the token's whole pubkey set, an
   empty set removes the token. A client's call never waits for Athos. No answer, a 429 or a 5xx
   is retried up to 3 times (2, 4, 8 s), re-reading the rows each time; a 400 is our bug and is
   logged, not retried. A registration still lost lands on the app's next launch (the 3.5 apps
   re-register at launch). The remote-signer registrations (update_push_notification_token_for_nip46)
   are never forwarded. *)

let enabled = Atomic.make false

type pending = { attempts : int; not_before : float }

let mutex = Mutex.create ()
let pending : (string * string, pending) Hashtbl.t = Hashtbl.create 64

(* Counters for the API's Pushgateway push ([metrics]). *)
let stored = Atomic.make 0
let removed = Atomic.make 0
let ignored = Atomic.make 0
let truncated = Atomic.make 0
let failed = Atomic.make 0
let skipped = Atomic.make 0

let metrics () : (string * string * string) list =
  if not (Atomic.get enabled) then []
  else
    List.map
      (fun (name, a) -> (name, "counter", string_of_int (Atomic.get a)))
      [
        ("primal_api_athos_forward_stored_total", stored);
        ("primal_api_athos_forward_removed_total", removed);
        ("primal_api_athos_forward_ignored_total", ignored);
        ("primal_api_athos_forward_truncated_total", truncated);
        ("primal_api_athos_forward_failed_total", failed);
        ("primal_api_athos_forward_skipped_total", skipped);
      ]

let log fmt = Printf.ksprintf (fun s -> Printf.printf "%s [primal-api] athos forward: %s\n%!" (Procinfo.timestamp ()) s) fmt

(* A new registration of a token replaces a pending retry of it: its rows are read afresh anyway. *)
let enqueue ~(platform : string) ~(token : string) : unit =
  if Atomic.get enabled then begin
    Mutex.lock mutex;
    Hashtbl.replace pending (platform, token) { attempts = 0; not_before = 0. };
    Mutex.unlock mutex
  end

(* Up to [n] due entries, taken off the table. *)
let take_due ~(now : float) (n : int) : ((string * string) * pending) list =
  Mutex.lock mutex;
  let due = Hashtbl.fold (fun k p acc -> if p.not_before <= now then (k, p) :: acc else acc) pending [] in
  let due = List.filteri (fun i _ -> i < n) due in
  List.iter (fun (k, _) -> Hashtbl.remove pending k) due;
  Mutex.unlock mutex;
  due

(* Put a failed entry back for another try, unless a newer registration is already pending. *)
let retry ~(now : float) ((platform, _) as k) (p : pending) (why : string) : unit =
  if p.attempts >= 3 then begin
    Atomic.incr failed;
    log "%s registration given up after %d tries: %s" platform (p.attempts + 1) why
  end
  else begin
    Mutex.lock mutex;
    if not (Hashtbl.mem pending k) then
      Hashtbl.replace pending k { attempts = p.attempts + 1; not_before = now +. (2. ** float_of_int (p.attempts + 1)) };
    Mutex.unlock mutex
  end

let push_service = function "ios" -> Some "apns" | "android" -> Some "fcm" | _ -> None

(* The registration for a token's current rows: (pubkey raw, environment) list, in row order. *)
let registration ~(service : string) ~(token : string) (rows : (string * string option) list) : Yojson.Safe.t =
  let pubkeys =
    List.fold_left (fun acc (pk, _) -> let h = Hex_util.encode pk in if List.mem h acc then acc else acc @ [ h ]) [] rows
  in
  let sandbox = service = "apns" && List.exists (fun (_, env) -> env = Some "sandbox") rows in
  `Assoc
    ([ ("token", `String token); ("pushService", `String service) ]
    @ (if sandbox then [ ("environment", `String "sandbox") ] else [])
    @ [ ("pubkeys", `List (List.map (fun h -> `String h) pubkeys)) ])

let short (s : string) : string = if String.length s > 300 then String.sub s 0 300 ^ "..." else s

let run ~net ~clock ~(url : string) ~(secret : string) () : unit =
  let endpoint =
    (if String.ends_with ~suffix:"/" url then String.sub url 0 (String.length url - 1) else url) ^ "/push/forwarded-registrations"
  in
  let headers = [ ("Authorization", "Bearer " ^ secret); ("Content-Type", "application/json"); ("Accept", "application/json") ] in
  log "on (%s)" endpoint;
  (* one round: the due tokens, read and sent; never raises (the fiber must not end the daemon) *)
  let round () =
    let now = Unix.gettimeofday () in
    match take_due ~now 500 with
    | [] -> ()
    | due -> (
        (* each due token with its current rows; a DB failure puts the token back *)
        let regs =
          List.filter_map
            (fun (((platform, token) as k), p) ->
              match push_service platform with
              | None ->
                  Atomic.incr skipped;
                  log "platform %S skipped" platform;
                  None
              | Some service -> (
                  match Db.with_membership ~clock (fun m -> Queries_mem.notification_token_rows m ~platform ~token) with
                  | rows -> Some (k, p, registration ~service ~token rows)
                  | exception (Eio.Cancel.Cancelled _ as e) -> raise e
                  | exception exn ->
                      retry ~now k p ("membership DB: " ^ Printexc.to_string exn);
                      None))
            due
        in
        match regs with
        | [] -> ()
        | _ -> (
            let body = Yojson.Safe.to_string (`Assoc [ ("registrations", `List (List.map (fun (_, _, r) -> r) regs)) ]) in
            let n = List.length regs in
            let r =
              try Http.request ~net ~clock ~timeout:5.0 ~meth:"POST" ~headers ~body ~max_redirects:0 endpoint with
              | Eio.Cancel.Cancelled _ as e -> raise e
              | _ -> None
            in
            match r with
            | Some { Http.status = 200; body = answer; _ } -> (
                match Yojson.Safe.Util.member "results" (Yojson.Safe.from_string answer) with
                | `List results when List.length results = n ->
                    List.iter
                      (fun res ->
                        let str k = match Yojson.Safe.Util.member k res with `String s -> s | _ -> "" in
                        (match str "status" with
                        | "stored" -> Atomic.incr stored
                        | "removed" -> Atomic.incr removed
                        | "ignored" -> Atomic.incr ignored
                        | s -> log "unknown status %S" s);
                        if str "reason" = "truncated" then Atomic.incr truncated)
                      results
                | _ | (exception _) ->
                    ignore (Atomic.fetch_and_add failed n);
                    log "unexpected answer to %d registrations: %s" n (short answer))
            | Some { Http.status = (429 | 502 | 503 | 504 | 500) as status; _ } ->
                List.iter (fun (k, p, _) -> retry ~now k p ("status " ^ string_of_int status)) regs
            | None -> List.iter (fun (k, p, _) -> retry ~now k p "no answer (timeout or connection)") regs
            | Some { Http.status; body = answer; _ } ->
                (* 400: a malformed batch (our bug; Athos never quotes the token), 401: the secret *)
                ignore (Atomic.fetch_and_add failed n);
                log "%d registrations refused, status %d: %s" n status (short answer)))
  in
  while true do
    Eio.Time.sleep clock 1.0;
    try round () with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | exn -> log "round failed: %s" (Printexc.to_string exn)
  done
