(* LNURL zapper verification, mirroring Julia src/cache_storage.jl:1271-1289.

   To confirm a zap receipt is genuine, we look up the *zapped* user's metadata, derive their
   LNURL-pay endpoint from lud16 / lud06, GET it (through the SOCKS5 proxy if configured), and
   check that the endpoint's advertised nostrPubkey equals the zap receipt's author. Any failure
   (missing metadata, bad URL, network error, mismatch) returns false. *)

(* Build the LNURL-pay URL from a metadata event's JSON content. lud16 ("name@domain") maps to
   https://domain/.well-known/lnurlp/name; lud06 is a bech32 "lnurl" that decodes to the URL. *)
let build_url (content : string) : string option =
  match Yojson.Safe.from_string content with
  | `Assoc kv -> (
      match List.assoc_opt "lud16" kv with
      | Some (`String lud16) when String.trim lud16 <> "" -> (
          match String.split_on_char '@' (String.trim lud16) with
          | [ name; domain ] when name <> "" && domain <> "" ->
              Some (Printf.sprintf "https://%s/.well-known/lnurlp/%s" domain name)
          | _ -> None)
      | _ -> (
          match List.assoc_opt "lud06" kv with
          | Some (`String lud06) when lud06 <> "" -> Bech32.lnurl_decode lud06
          | _ -> None))
  | _ -> None
  | exception _ -> None

(* Extract the raw 32-byte nostrPubkey from an LNURL-pay JSON response. *)
let extract_nostr_pubkey (body : string) : string option =
  match Yojson.Safe.from_string body with
  | `Assoc kv -> (
      match List.assoc_opt "nostrPubkey" kv with
      | Some (`String h) when String.length h = 64 -> Hex_util.decode_opt h
      | _ -> None)
  | _ -> None
  | exception _ -> None

(* GET the endpoint with fetch accounting: outcome counters on [stats] (ok / fail / timeout —
   a [None] whose elapsed time reached the deadline is counted as a timeout) and a warn line for
   any fetch slower than 5s, so a degrading LNURL provider is visible before it hurts. The
   endpoint is the zapped user's (lud16 / lud06): public destinations only, with or without the
   proxy. *)
let timed_get ~net ~clock ?proxy ?timeout ?stats (u : Http.url) : string option =
  let deadline = Option.value timeout ~default:10.0 in
  let t0 = Unix.gettimeofday () in
  let body = Http.https_get ~net ~clock ?proxy ~public_only:true ?timeout u in
  let dt = Unix.gettimeofday () -. t0 in
  (match stats with
  | Some st -> (
      match body with
      | Some _ -> Stats.lnurl_ok st
      | None -> if dt >= deadline *. 0.95 then Stats.lnurl_timeout st else Stats.lnurl_fail st)
  | None -> ());
  if dt > 5.0 then
    Printf.eprintf "lnurl: slow fetch (%.1fs%s) https://%s%s\n%!" dt
      (if body = None then ", failed" else "")
      u.Http.host u.Http.path;
  body

(* The zapped user's LNURL-pay endpoint, from their latest metadata event (None: no metadata,
   no lud16/lud06, or a malformed URL). *)
let endpoint_url (est : Cache_storage.est) ~(zapped_pk : string) : Http.url option =
  match Cache_storage.get_meta_data_event est zapped_pk with
  | None -> None
  | Some md -> Option.bind (build_url md.content) Http.parse_url

let verify ~net ~clock ?proxy ?timeout ?stats (est : Cache_storage.est) ~(zapped_pk : string)
    ~(zapper_pubkey : string) : bool =
  match endpoint_url est ~zapped_pk with
  | None -> false
  | Some u -> (
      match timed_get ~net ~clock ?proxy ?timeout ?stats u with
      | None -> false
      | Some body -> (
          match extract_nostr_pubkey body with
          | Some pk -> pk = zapper_pubkey
          | None -> false))
