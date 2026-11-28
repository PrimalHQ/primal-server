(* Broadcast signed events to Nostr relays, mirroring Julia App.broadcast_event_to_relays_async
   (app_ext.jl:2333): one WebSocket per relay, send ["EVENT", e], read the first reply (the
   relay's ["OK", id, accepted, message]), close. Every relay is attempted concurrently and each
   attempt is bounded end-to-end (connect + TLS + send + read) by [timeout]; failures are reported
   per relay, never raised. Used by the importer's import listener (reply broadcasting), event
   rebroadcasting and Studio broadcasting. *)

open Eio.Std

type response = {
  url : string;
  reply : string option; (* the relay's first text frame, if any *)
  error : string option; (* connect/handshake/timeout failure *)
}

let max_relay_url = 2048

(* a host name (letters, digits, '-', '_' and dots, no empty label, the last one not a number),
   an IPv4 address, or an IPv6 address in brackets *)
let plausible_host (h : string) : bool =
  let n = String.length h in
  if n = 0 then false
  else if h.[0] = '[' then
    let a = String.sub h 1 (max 0 (n - 2)) in
    h.[n - 1] = ']' && a <> "" && String.for_all (function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' | ':' | '.' -> true | _ -> false) a && Result.is_ok (Ipaddr.V6.of_string a)
  else if Result.is_ok (Ipaddr.V4.of_string h) then true
  else
    let labels = String.split_on_char '.' (if h.[n - 1] = '.' then String.sub h 0 (n - 1) else h) in
    n <= 253
    && String.for_all (function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' -> true | _ -> false) h
    && List.for_all (fun l -> l <> "" && String.length l <= 63) labels
    && not (String.for_all (function '0' .. '9' -> true | _ -> false) (List.nth labels (List.length labels - 1)))

(* ws://host[:port][/path] or wss://… -> (tls, host, port, path). The URL may come from a client
   or from an event, and its host and path are written into the handshake request as they are:
   None for one over [max_relay_url] bytes, one with a byte below 0x21 (control characters, CR,
   LF, space) or 0x7f anywhere inside it, a host that is not [plausible_host], or a port outside
   1..65535. *)
let parse_relay_url (u : string) : (bool * string * int * string) option =
  let u = String.trim u in
  let lower = String.lowercase_ascii u in
  let prefixed p = String.length lower >= String.length p && String.sub lower 0 (String.length p) = p in
  let tls, rest =
    if String.length u > max_relay_url || String.exists (fun c -> Char.code c < 0x21 || Char.code c = 0x7f) u then (true, "")
    else if prefixed "wss://" then (true, String.sub u 6 (String.length u - 6))
    else if prefixed "ws://" then (false, String.sub u 5 (String.length u - 5))
    else (true, "")
  in
  if rest = "" then None
  else
    let authority, path =
      match String.index_opt rest '/' with
      | Some i -> (String.sub rest 0 i, String.sub rest i (String.length rest - i))
      | None -> (rest, "/")
    in
    let default_port = if tls then 443 else 80 in
    let n = String.length authority in
    (* the port: the authority from position [i] on, up to five digits *)
    let port_from i =
      let s = String.sub authority i (n - i) in
      if s <> "" && String.length s <= 5 && String.for_all (function '0' .. '9' -> true | _ -> false) s then Some (int_of_string s) else None
    in
    let host, port =
      if n > 0 && authority.[0] = '[' then
        (* [v6] or [v6]:port *)
        match String.index_opt authority ']' with
        | Some i -> (String.sub authority 0 (i + 1), if i = n - 1 then Some default_port else if authority.[i + 1] = ':' then port_from (i + 2) else None)
        | None -> (authority, None)
      else
        match String.rindex_opt authority ':' with
        | Some i -> (String.sub authority 0 i, port_from (i + 1))
        | None -> (authority, Some default_port)
    in
    match port with Some port when port >= 1 && port <= 65535 && plausible_host host -> Some (tls, host, port, path) | _ -> None

(* ~public_only:true for a relay URL from untrusted input (a client's request, an event): public
   destinations only (Ws_client.connect, Http.two_way_public). *)
let send_one ~net ~clock ?proxy ?(public_only = false) ~timeout ~url (payload : string) : response =
  match parse_relay_url url with
  | None -> { url; reply = None; error = Some "invalid relay url" }
  | Some (tls, host, port, path) -> (
      try
        Switch.run @@ fun sw ->
        match
          Eio.Time.with_timeout clock timeout (fun () ->
              let ws = Ws_client.connect ~tls ?proxy ~public_only ~sw ~net ~clock ~host ~port ~path () in
              Ws_client.send_text ws payload;
              let r = match Ws_client.recv ws with `Msg m -> Some m | `Closed -> None in
              Ws_client.close ws;
              Ok r)
        with
        | Ok reply -> { url; reply; error = None }
        | Error `Timeout -> { url; reply = None; error = Some "timeout" }
      with
      | Eio.Cancel.Cancelled _ as e -> raise e
      | exn -> { url; reply = None; error = Some (Printexc.to_string exn) })

(* [event_json] is the serialized event (Nostr.to_string). With ~public_only:true every relay but
   the [trusted] ones (the operator's own, from the configuration) is sent to as
   [send_one ~public_only:true]. *)
let broadcast ~net ~clock ?proxy ?(public_only = false) ?(trusted = []) ?(timeout = 15.0) ?(max_fibers = 16) ~(relays : string list)
    (event_json : string) : response list =
  let payload = Printf.sprintf "[\"EVENT\",%s]" event_json in
  Fiber.List.map ~max_fibers (fun url -> send_one ~net ~clock ?proxy ~public_only:(public_only && not (List.mem url trusted)) ~timeout ~url payload) relays

(* A relay accepted the event: ["OK", <id>, true, ...]. *)
let accepted (r : response) : bool =
  match r.reply with
  | Some m -> (
      try
        match Yojson.Safe.from_string m with
        | `List (`String "OK" :: _ :: `Bool true :: _) -> true
        | _ -> false
      with _ -> false)
  | None -> false

let accepted_count (rs : response list) : int = List.length (List.filter accepted rs)

(* JSON summary in the shape of Julia's EVENT_BROADCAST_RESPONSES entries: [(url, reply)...]. *)
let to_json (rs : response list) : Yojson.Safe.t =
  `List
    (List.map
       (fun r ->
         `Assoc
           [
             ("url", `String r.url);
             ("reply", match r.reply with Some m -> `String m | None -> `Null);
             ("error", match r.error with Some e -> `String e | None -> `Null);
           ])
       rs)
