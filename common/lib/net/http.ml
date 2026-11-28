(* Minimal HTTP(S) client over Eio + tls-eio, optionally tunnelled through a SOCKS5 proxy:
   [https_get] (written for LNURL pay endpoints, small JSON), [plain_request] and [request]
   (below). cohttp-eio is not in nixpkgs 25.11, so this is hand-rolled. A RNG must be installed
   in the calling domain (Mirage_crypto_rng_unix.use_default ()). *)

open Eio.Std

type url = { scheme : string; host : string; port : int; path : string }

(* Parse http(s)://host[:port][/path]. Returns None if it is not a well-formed http(s) URL. *)
let parse_url (u : string) : url option =
  let split_first sep s =
    match String.index_opt s sep with
    | Some i -> Some (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1))
    | None -> None
  in
  match Str_util.split_on_substring u "://" with
  | None -> None
  | Some (sc, rest) ->
      let scheme = String.lowercase_ascii sc in
      if scheme <> "http" && scheme <> "https" then None
      else
        let authority, path =
          match String.index_opt rest '/' with
          | Some i -> (String.sub rest 0 i, String.sub rest i (String.length rest - i))
          | None -> (rest, "/")
        in
        let host, port =
          match split_first ':' authority with
          | Some (h, p) -> (h, try int_of_string p with _ -> if scheme = "https" then 443 else 80)
          | None -> (authority, if scheme = "https" then 443 else 80)
        in
        if host = "" then None else Some { scheme; host; port; path }

(* Resolve via pure-Eio DNS (Dns_eio), NOT getaddrinfo: libc getaddrinfo runs in a systhread
   Eio cannot cancel, so a wedged nscd/resolver would escape the request timeout and hang the
   fiber (the 2026-07-11 incident). IP literals skip DNS entirely. *)
(* Resolved addresses are cached for [dns_ttl] seconds (mutex-protected, shared by every domain):
   without it every request sent its own UDP query to the nameserver, and on the media host
   (resolver 8.8.8.8, no local cache) hundreds of fibers doing that at once were rate-limited into
   5 s timeouts, making each CDN round trip cost seconds (2026-10-05). *)
let dns_ttl = 120.0
let dns_cache : (string, Eio.Net.Ipaddr.v4v6 * float) Hashtbl.t = Hashtbl.create 64
let dns_mutex = Mutex.create ()

let resolve ~net ~clock ~sw ~host ~port : Eio.Net.Sockaddr.stream =
  match Ipaddr.of_string host with
  | Ok ip -> `Tcp (Eio.Net.Ipaddr.of_raw (Ipaddr.to_octets ip), port)
  | Error _ -> (
      let now = Unix.gettimeofday () in
      let cached = Mutex.protect dns_mutex (fun () -> match Hashtbl.find_opt dns_cache host with Some (ip, exp) when exp > now -> Some ip | _ -> None) in
      match cached with
      | Some ip -> `Tcp (ip, port)
      | None -> (
          match Dns_eio.resolve_v4 ~net ~clock ~sw host with
          | Ok ip ->
              let eip = Eio.Net.Ipaddr.of_raw (Ipaddr.V4.to_octets ip) in
              Mutex.protect dns_mutex (fun () -> Hashtbl.replace dns_cache host (eip, now +. dns_ttl));
              `Tcp (eip, port)
          | Error (`Msg m) -> failwith (Printf.sprintf "http: cannot resolve %s:%d: %s" host port m)))

(* Whether [ip] is a public unicast address, for connections whose target comes from untrusted
   input. IPv4: not unspecified, private (RFC 1918), CGNAT, loopback, link-local, IETF/benchmark/
   documentation, multicast or reserved. IPv6: only global unicast (2000::/3) outside documentation;
   loopback, unique-local, link-local and v4-mapped addresses are all outside it. *)
let is_public_ip (ip : Eio.Net.Ipaddr.v4v6) : bool =
  let s = (ip :> string) in
  let b i = Char.code s.[i] in
  match String.length s with
  | 4 ->
      let a = b 0 and c = b 1 and d = b 2 in
      not
        (a = 0 || a = 10 || a = 127 || a >= 224
        || (a = 100 && c land 0xc0 = 64)
        || (a = 169 && c = 254)
        || (a = 172 && c land 0xf0 = 16)
        || (a = 192 && c = 168)
        || (a = 192 && c = 0 && (d = 0 || d = 2))
        || (a = 198 && c land 0xfe = 18)
        || (a = 198 && c = 51 && d = 100)
        || (a = 203 && c = 0 && d = 113))
  | 16 -> b 0 land 0xe0 = 0x20 && not (b 0 = 0x20 && b 1 = 0x01 && b 2 = 0x0d && b 3 = 0xb8)
  | _ -> false

(* {1 Public destinations only} — for a host that comes from untrusted input (a relay URL sent by
   a client or found in an event), see [two_way_public]. *)

(* The part that needs no resolution: an IP literal (IPv6 ones with or without the URL's brackets)
   must be a public address; anything else must read as a host name (so nothing a resolver
   could take for an address in another spelling: 127.1, 0x7f000001, a zone id), with a last label
   that can be a top-level domain (not starting with a digit), and not localhost or under it. *)
let public_host (host : string) : bool =
  match Ipaddr.of_string host with
  | Ok ip -> is_public_ip (Eio.Net.Ipaddr.of_raw (Ipaddr.to_octets ip))
  | Error _ ->
      let h = String.lowercase_ascii host in
      let h = if String.ends_with ~suffix:"." h then String.sub h 0 (String.length h - 1) else h in
      let last = match String.rindex_opt h '.' with Some i -> String.sub h (i + 1) (String.length h - i - 1) | None -> h in
      String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' -> true | _ -> false) h
      && last <> ""
      && (not (last.[0] >= '0' && last.[0] <= '9'))
      && last <> "localhost"

(* [addrs] are all the addresses a name resolved to: the one to connect to, if every one of them
   is public (a name with a public and a private record is refused, whichever comes first). *)
let public_address (addrs : Eio.Net.Ipaddr.v4v6 list) : Eio.Net.Ipaddr.v4v6 option =
  match addrs with a :: _ when List.for_all is_public_ip addrs -> Some a | _ -> None

let not_public host = failwith (Printf.sprintf "http: %s: not a public address" host)

(* [resolve] for a direct connection to public destinations only: the address returned is the
   one that was checked, so the caller connects to it and nothing is resolved a second time. Its
   own cache (the names are untrusted input, so it is bounded), same lifetime as [resolve]'s. *)
let public_cache : (string, Eio.Net.Ipaddr.v4v6 * float) Hashtbl.t = Hashtbl.create 64
let public_cache_max = 4096

let resolve_public ~net ~clock ~sw ~host ~port : Eio.Net.Sockaddr.stream =
  if not (public_host host) then not_public host;
  match Ipaddr.of_string host with
  | Ok ip -> `Tcp (Eio.Net.Ipaddr.of_raw (Ipaddr.to_octets ip), port)
  | Error _ -> (
      let now = Unix.gettimeofday () in
      let cached = Mutex.protect dns_mutex (fun () -> match Hashtbl.find_opt public_cache host with Some (ip, exp) when exp > now -> Some ip | _ -> None) in
      match cached with
      | Some ip -> `Tcp (ip, port)
      | None -> (
          match Dns_eio.resolve_v4_all ~net ~clock ~sw host with
          | Ok ips -> (
              match public_address (List.map (fun ip -> Eio.Net.Ipaddr.of_raw (Ipaddr.V4.to_octets ip)) ips) with
              | Some eip ->
                  Mutex.protect dns_mutex (fun () ->
                      if Hashtbl.length public_cache >= public_cache_max then Hashtbl.reset public_cache;
                      Hashtbl.replace public_cache host (eip, now +. dns_ttl));
                  `Tcp (eip, port)
              | None -> not_public host)
          | Error (`Msg m) -> failwith (Printf.sprintf "http: cannot resolve %s:%d: %s" host port m)))

(* De-chunk an HTTP/1.1 chunked body. *)
let dechunk (s : string) : string =
  let buf = Buffer.create (String.length s) in
  let n = String.length s in
  let i = ref 0 in
  (try
     while !i < n do
       let j = ref !i in
       while !j < n && s.[!j] <> '\r' do incr j done;
       let line = String.sub s !i (!j - !i) in
       let hex = match String.index_opt line ';' with Some k -> String.sub line 0 k | None -> line in
       let size = int_of_string ("0x" ^ String.trim hex) in
       i := !j + 2 (* skip CRLF *);
       if size = 0 then raise Exit;
       if !i + size > n then raise Exit;
       Buffer.add_substring buf s !i size;
       i := !i + size + 2 (* skip chunk data + trailing CRLF *)
     done
   with _ -> ());
  Buffer.contents buf

(* Split headers/body and de-chunk if needed; returns the response body. *)
let extract_body (raw : string) : string =
  match Str_util.split_on_substring raw "\r\n\r\n" with
  | None -> raw
  | Some (headers, body) ->
      let lower = String.lowercase_ascii headers in
      let chunked =
        match Str_util.find_substring lower "transfer-encoding:" with
        | None -> false
        | Some i ->
            let eol = match String.index_from_opt lower i '\r' with Some e -> e | None -> String.length lower in
            Str_util.find_substring (String.sub lower i (eol - i)) "chunked" <> None
      in
      if chunked then dechunk body else body

type conn = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] r

(* Phases are recorded via Phases so a wedged request shows WHERE it is stuck (dns / connect /
   socks / tls / read) in the per-second stuck-slot report and the watchdog dump. *)
let two_way_of_proxy ~sw ~net ~clock ~proxy ~host ~port : conn =
  match proxy with
  | Some (ph, pp) ->
      Phases.phase "https:dns";
      let addr = resolve ~net ~clock ~sw ~host:ph ~port:pp in
      Phases.phase "https:connect";
      let f = Eio.Net.connect ~sw net addr in
      Phases.phase "https:socks";
      Socks5.connect (f :> _ Eio.Flow.two_way) ~dest_host:host ~dest_port:port;
      (f :> conn)
  | None ->
      Phases.phase "https:dns";
      let addr = resolve ~net ~clock ~sw ~host ~port in
      Phases.phase "https:connect";
      (Eio.Net.connect ~sw net addr :> conn)

(* [two_way_of_proxy] to public destinations only, for a [host] from untrusted input: an IP
   literal must be a public address and localhost names are refused, with or without a proxy
   ([public_host]); without one the name is resolved here, every address it has must be public,
   and the connection goes to the address that was checked ([resolve_public]; TLS and the Host
   header still carry the name). A SOCKS proxy resolves names itself: it has to be one that cannot
   reach internal networks. Raises Failure for a refused host. *)
let two_way_public ~sw ~net ~clock ~proxy ~host ~port : conn =
  if not (public_host host) then not_public host;
  match proxy with
  | Some _ -> two_way_of_proxy ~sw ~net ~clock ~proxy ~host ~port
  | None ->
      Phases.phase "https:dns";
      let addr = resolve_public ~net ~clock ~sw ~host ~port in
      Phases.phase "https:connect";
      (Eio.Net.connect ~sw net addr :> conn)

(* One hop of an http(s) request, [~public_only:true] when the URL comes from untrusted input (a
   user's LNURL endpoint, a link to preview, a Location answered to either): [two_way_public], and
   since [u.path] is written into the request line as it is, no control character or space in it,
   and a real port. *)
let two_way_of_url ~public_only ~sw ~net ~clock ~proxy (u : url) : conn =
  if not public_only then two_way_of_proxy ~sw ~net ~clock ~proxy ~host:u.host ~port:u.port
  else if u.port < 1 || u.port > 65535 || u.path = "" || String.exists (fun c -> Char.code c < 0x21 || Char.code c = 0x7f) u.path then
    failwith (Printf.sprintf "http: %s: not a plain url" u.host)
  else two_way_public ~sw ~net ~clock ~proxy ~host:u.host ~port:u.port

(* Wrap a connected TCP flow in a TLS client session for [host] (SNI + system CA bundle).
   Requires Mirage_crypto_rng_unix.use_default () once per domain before the first call. Shared
   with Ws_client for wss://. *)
(* The system CA bundle is parsed once per process (Ca_certs.authenticator reads and decodes it
   on every call — far too slow for the fetcher's thousands of connections); [init_tls] forces it
   on the main domain before other domains start. *)
let authenticator_cache : X509.Authenticator.t option Atomic.t = Atomic.make None

let authenticator () : X509.Authenticator.t =
  match Atomic.get authenticator_cache with
  | Some a -> a
  | None ->
      let a = match Ca_certs.authenticator () with Ok a -> a | Error (`Msg m) -> failwith m in
      Atomic.set authenticator_cache (Some a);
      a

let init_tls () : unit = let (_ : X509.Authenticator.t) = authenticator () in ()

let tls_wrap ~(host : string) (tcp : [> Eio.Flow.two_way_ty ] r) : Eio.Flow.two_way_ty r =
  let host_dn = Domain_name.host_exn (Domain_name.of_string_exn host) in
  let authenticator = authenticator () in
  let cfg =
    match Tls.Config.client ~authenticator ~peer_name:host_dn () with
    | Ok c -> c
    | Error (`Msg m) -> failwith m
  in
  (Tls_eio.client_of_flow cfg ~host:host_dn tcp :> Eio.Flow.two_way_ty r)

(* GET an https URL, returning the response body (best-effort), or None on any failure /
   timeout. [proxy] is an optional SOCKS5 (host, port). ~public_only:true for a URL from untrusted
   input: public destinations only ([two_way_of_url]); no redirect is followed here.

   The timeout covers the WHOLE request — DNS, TCP/SOCKS5 connect, TLS handshake, request write
   and response read — not just the body read. A wedged LNURL endpoint once hung every worker
   forever in the TLS handshake because only the read was bounded. DNS goes through Dns_eio (see
   [resolve]), not getaddrinfo, so a hung resolver is bounded by the deadline too. *)
let https_get ~net ~clock ?proxy ?(public_only = false) ?(timeout = 10.0) (u : url) : string option =
  if u.scheme <> "https" then None
  else
    try
      Switch.run @@ fun sw ->
      let result =
        Eio.Time.with_timeout clock timeout (fun () ->
            let tcp = two_way_of_url ~public_only ~sw ~net ~clock ~proxy u in
            Phases.phase "https:tls";
            let tls = tls_wrap ~host:u.host tcp in
            let req =
              Printf.sprintf
                "GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: primal-importer\r\nAccept: application/json\r\nConnection: close\r\n\r\n"
                u.path u.host
            in
            Eio.Flow.copy_string req (tls :> _ Eio.Flow.sink);
            Phases.phase "https:read";
            let r = Eio.Buf_read.of_flow (tls :> _ Eio.Flow.source) ~max_size:(8 * 1024 * 1024) in
            Ok (Eio.Buf_read.take_all r))
      in
      Phases.phase "idle";
      (match result with Ok raw -> Some (extract_body raw) | Error `Timeout -> None)
    with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | _ -> None


(* {1 Plain HTTP/1.1 (no TLS) request} — admin endpoints on 127.0.0.1, pushgateway-style internal
   services. Returns (status, body). Bounded by [timeout] end to end; raises on failure. *)
let plain_request ~net ~clock ?(timeout = 10.0) ?(meth = "GET") ?(body = "") ~host ~port ~path () :
    int * string =
  Switch.run @@ fun sw ->
  match
    Eio.Time.with_timeout clock timeout (fun () ->
        let addr = resolve ~net ~clock ~sw ~host ~port in
        let flow = Eio.Net.connect ~sw net addr in
        let req =
          Printf.sprintf
            "%s %s HTTP/1.1\r\nHost: %s:%d\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" meth
            path host port (String.length body) body
        in
        Eio.Flow.copy_string req (flow :> _ Eio.Flow.sink);
        let r = Eio.Buf_read.of_flow (flow :> _ Eio.Flow.source) ~max_size:(64 * 1024 * 1024) in
        let raw = Eio.Buf_read.take_all r in
        let status =
          match String.index_opt raw ' ' with
          | Some i when String.length raw >= i + 4 -> (
              match int_of_string_opt (String.sub raw (i + 1) 3) with Some c -> c | None -> 0)
          | _ -> 0
        in
        Ok (status, extract_body raw))
  with
  | Ok r -> r
  | Error `Timeout -> failwith (Printf.sprintf "http: %s %s:%d%s timed out" meth host port path)

(* {1 General request} — http or https, custom headers, redirects followed (used by the API's
   link preview and upstream forwarding). Returns None on any failure or timeout.
   ~public_only:true for a URL from untrusted input: every hop, each redirect included, is
   connected at a public destination only ([two_way_of_url]), and a hop that is refused ends the
   request with None. *)

type response = { status : int; resp_headers : (string * string) list; body : string }

let parse_response (raw : string) : response =
  match Str_util.split_on_substring raw "\r\n\r\n" with
  | None -> { status = 0; resp_headers = []; body = raw }
  | Some (head, _) ->
      let lines = String.split_on_char '\n' head |> List.map (fun l -> if String.ends_with ~suffix:"\r" l then String.sub l 0 (String.length l - 1) else l) in
      let status =
        match lines with
        | first :: _ -> ( match String.split_on_char ' ' first with _ :: code :: _ -> ( try int_of_string code with _ -> 0) | _ -> 0)
        | [] -> 0
      in
      let resp_headers =
        List.filter_map
          (fun l -> match String.index_opt l ':' with Some i -> Some (String.lowercase_ascii (String.trim (String.sub l 0 i)), String.trim (String.sub l (i + 1) (String.length l - i - 1))) | None -> None)
          (match lines with _ :: rest -> rest | [] -> [])
      in
      { status; resp_headers; body = extract_body raw }

(* Python urljoin, enough for Location and og:image values. *)
let urljoin (base : string) (ref_ : string) : string =
  if Str_util.find_substring ref_ "://" <> None then ref_
  else
    match parse_url base with
    | None -> ref_
    | Some b ->
        let origin = Printf.sprintf "%s://%s%s" b.scheme b.host (if (b.scheme = "https" && b.port = 443) || (b.scheme = "http" && b.port = 80) then "" else ":" ^ string_of_int b.port) in
        if String.length ref_ >= 2 && String.sub ref_ 0 2 = "//" then b.scheme ^ ":" ^ ref_
        else if String.length ref_ > 0 && ref_.[0] = '/' then origin ^ ref_
        else if String.length ref_ > 0 && (ref_.[0] = '?' || ref_.[0] = '#') then origin ^ (match String.index_opt b.path '?' with Some i -> String.sub b.path 0 i | None -> b.path) ^ ref_
        else
          let dir = match String.rindex_opt b.path '/' with Some i -> String.sub b.path 0 (i + 1) | None -> "/" in
          origin ^ dir ^ ref_

(* [headers] plus "Accept: */*" when they have no Accept: some hosts answer a GET without one with
   an empty 503 (nostr.build's Cloudflare front, since 2026-10-24) *)
let with_accept (headers : (string * string) list) : (string * string) list =
  if List.exists (fun (k, _) -> String.lowercase_ascii k = "accept") headers then headers else headers @ [ ("Accept", "*/*") ]

let large_body = 1024 * 1024

let request ~net ~clock ?proxy ?(public_only = false) ?(timeout = 10.0) ?(meth = "GET") ?(headers = []) ?(body = "") ?(max_redirects = 5) (url : string) : response option =
  let one (u : url) : response option =
    try
      Switch.run @@ fun sw ->
      match
        Eio.Time.with_timeout clock timeout (fun () ->
            let tcp = two_way_of_url ~public_only ~sw ~net ~clock ~proxy u in
            let flow = if u.scheme = "https" then tls_wrap ~host:u.host tcp else (tcp :> Eio.Flow.two_way_ty r) in
            let hdrs = ("Host", u.host) :: ("Connection", "close") :: ("Content-Length", string_of_int (String.length body)) :: with_accept headers in
            let head = Printf.sprintf "%s %s HTTP/1.1\r\n%s\r\n" meth u.path (String.concat "" (List.map (fun (k, v) -> k ^ ": " ^ v ^ "\r\n") hdrs)) in
            (* a large body is written after the head instead of being copied into one string with
               it: building that string held a media upload three more times in memory *)
            if String.length body > large_body then begin
              Eio.Flow.copy_string head (flow :> _ Eio.Flow.sink);
              Eio.Flow.copy_string body (flow :> _ Eio.Flow.sink)
            end
            else Eio.Flow.copy_string (head ^ body) (flow :> _ Eio.Flow.sink);
            let r = Eio.Buf_read.of_flow (flow :> _ Eio.Flow.source) ~max_size:(16 * 1024 * 1024) in
            Ok (parse_response (Eio.Buf_read.take_all r)))
      with
      | Ok r -> Some r
      | Error `Timeout -> None
    with
    | Eio.Cancel.Cancelled _ as e -> raise e
    | _ -> None
  in
  let rec go url n =
    match parse_url url with
    | None -> None
    | Some u -> (
        match one u with
        | Some r when (r.status = 301 || r.status = 302 || r.status = 303 || r.status = 307 || r.status = 308) && n < max_redirects -> (
            match List.assoc_opt "location" r.resp_headers with Some loc -> go (urljoin url loc) (n + 1) | None -> Some r)
        | r -> r)
  in
  go url 0
