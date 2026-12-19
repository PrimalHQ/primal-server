(* Pure-logic tests for primal_common (no database beyond the compile-time schema check). *)

open Primal_common
module N = Nostr

let h = Hex_util.decode_exn

let test_hex () =
  let raw = h "deadbeef" in
  Alcotest.(check string) "roundtrip" "deadbeef" (Hex_util.encode raw)

(* Test vector lifted from Julia src/secp256k1.jl. *)
let test_schnorr_verify () =
  let msg = h "01a36e30a4117ba974f786c9135c198116d4bb100c516bc59fac48948ecb5abf" in
  let pk = h "932fedb11d131b720362372e8248ecd79cb72e16aecba31b0650e4c2ff21ed00" in
  let sg =
    h
      "20c8a626e8b2f70a86938af2fca509a69910111dc735525e15e0ec36e020a12529e7d3116e60126c135f8345353acc9c82a00bfea394007a625d5ecccc0741cc"
  in
  Alcotest.(check bool)
    "valid sig verifies" true
    (Secp256k1.verify ~msg_hash:msg ~serialized_pubkey:pk ~signature:sg);
  let bad = Bytes.of_string sg in
  Bytes.set bad 0 (Char.chr (Char.code (Bytes.get bad 0) lxor 1));
  Alcotest.(check bool)
    "tampered sig fails" false
    (Secp256k1.verify ~msg_hash:msg ~serialized_pubkey:pk ~signature:(Bytes.to_string bad))

let read_events path =
  let ic = open_in path in
  let rec loop acc =
    match input_line ic with
    | line ->
        let line = String.trim line in
        if line = "" then loop acc else loop (N.of_json (Yojson.Safe.from_string line) :: acc)
    | exception End_of_file ->
        close_in ic;
        List.rev acc
  in
  loop []

(* For real events from the DB, our NIP-01 canonicalization must reproduce the exact id a real
   client computed, and the Schnorr signature must verify. *)
let test_real_events () =
  let events = read_events "events.jsonl" in
  Alcotest.(check bool) "have fixtures" true (events <> []);
  List.iteri
    (fun i e ->
      Alcotest.(check string)
        (Printf.sprintf "event %d id canonicalization" i)
        (Hex_util.encode e.N.id)
        (Hex_util.encode (N.id_of e));
      Alcotest.(check bool) (Printf.sprintf "event %d verifies" i) true (N.verify e))
    events

(* Canonical LNURL (lud06) test vector from the LUD-06 spec. *)
let test_bech32_lnurl () =
  let lnurl =
    "LNURL1DP68GURN8GHJ7UM9WFMXJCM99E3K7MF0V9CXJ0M385EKVCENXC6R2C35XVUKXEFCV5MKVV34X5EKZD3EV56NYD3HXQURZEPEXEJXXEPNXSCRVWFNV9NXZCN9XQ6XYEFHVGCXXCMYXYMNSERXFQ5FNS"
  in
  let expected =
    "https://service.com/api?q=3fc3645b439ce8e7f2553a69e5267081d96dcd340693afabe04be7b0ccd178df"
  in
  Alcotest.(check (option string)) "lud06 decode" (Some expected) (Bech32.lnurl_decode lnurl);
  Alcotest.(check (option string))
    "lud06 decode (lowercase)" (Some expected)
    (Bech32.lnurl_decode (String.lowercase_ascii lnurl))

(* Canonical NIP-19 npub vector. *)
let test_nip19_npub () =
  let npub = "npub180cvv07tjdrrgpa0j7j7tmnyl2yr6yr7l8j4s3evf6u64th6gkwsyjh6w6" in
  let expected = "3bf0c63fcb93463407af97a5e5ee64fa883d107ef9e558472c4eb9aaaefa459d" in
  match Bech32.nip19_decode npub with
  | Some (Bech32.Npub pk) -> Alcotest.(check string) "npub pubkey" expected (Hex_util.encode pk)
  | _ -> Alcotest.fail "npub did not decode to Npub"

(* NIP-22 comments: parent tag values and "made on the article itself" (real tag shapes seen on the
   cache hosts, 2026-12-01). *)
let test_nip22_comments () =
  let tg l = List.map (fun s -> `String s) l in
  let pk = "b7ed68b062de6b4a12e51fd5285c1e1e0ed0e5128cda93ab11b4150b55ed32fc" in
  let address = "30023:" ^ pk ^ ":argumentation-ethics-in-lean" in
  let id1 = String.make 64 'a' and id2 = String.make 64 'b' in
  let check name want tags = Alcotest.(check bool) name want (Nostr.comment_on_address tags ~address) in
  (* top-level, the usual form: A, a, E, K, e (version), k *)
  check "A a E K e k30023" true
    [ tg [ "A"; address; "wss://nos.lol/" ]; tg [ "a"; address; "wss://nos.lol/" ]; tg [ "E"; id1 ]; tg [ "K"; "30023" ];
      tg [ "e"; id1; "wss://nos.lol/"; pk ]; tg [ "k"; "30023" ] ];
  (* top-level with only the a tag (two fields) and no k *)
  check "A a2 (no k)" true [ tg [ "A"; address ]; tg [ "a"; address ] ];
  (* the a tag's pubkey in uppercase hex *)
  check "a with uppercase pubkey" true [ tg [ "a"; "30023:" ^ String.uppercase_ascii pk ^ ":argumentation-ethics-in-lean" ] ];
  (* top-level with only e (version) and k *)
  check "A K e k30023" true [ tg [ "A"; address ]; tg [ "K"; "30023" ]; tg [ "e"; id1; ""; pk ]; tg [ "k"; "30023" ] ];
  (* a comment on a comment: same root, parent kind 1111 *)
  check "comment on a comment" false [ tg [ "A"; address ]; tg [ "K"; "30023" ]; tg [ "e"; id2; ""; pk ]; tg [ "k"; "1111" ] ];
  (* the root tags alone are not the parent *)
  check "root tags only" false [ tg [ "A"; address ]; tg [ "K"; "30023" ] ];
  (* another article's a tag *)
  check "other address" false [ tg [ "a"; "30023:" ^ pk ^ ":other" ] ];
  (* an identifier with colons *)
  let address2 = "30023:" ^ pk ^ ":a:b" in
  Alcotest.(check bool) "identifier with colons" true (Nostr.comment_on_address [ tg [ "a"; address2 ] ] ~address:address2);
  Alcotest.(check (option string)) "last e" (Some id2) (Nostr.last_tag_value [ tg [ "e"; id1 ]; tg [ "E"; "x" ]; tg [ "e"; id2 ] ] "e");
  Alcotest.(check (option string)) "no e" None (Nostr.last_tag_value [ tg [ "E"; id1 ]; tg [ "e" ] ] "e")

(* Phase slots: registration, stuck detection, domain-implicit phase. *)
let test_phases () =
  let s = Phases.new_slot "test-slot" in
  Phases.set_slot s "working";
  let p, _ = Phases.slot_state s in
  Alcotest.(check string) "phase recorded" "working" p;
  Alcotest.(check bool) "not stuck yet" true
    (List.for_all (fun (n, _, _) -> n <> "test-slot") (Phases.stuck_slots ~min_age:60.0));
  Alcotest.(check bool) "stuck at min_age 0" true
    (List.exists (fun (n, p, _) -> n = "test-slot" && p = "working")
       (Phases.stuck_slots ~min_age:0.0));
  Phases.set_domain_slot s;
  Phases.phase "idle";
  let p, _ = Phases.slot_state s in
  Alcotest.(check string) "implicit domain slot" "idle" p

(* Nostr.to_json must round-trip through of_json and preserve the id. *)
let test_event_json_roundtrip () =
  let events = read_events "events.jsonl" in
  List.iteri
    (fun i e ->
      let e2 = N.of_json (N.to_json e) in
      Alcotest.(check bool) (Printf.sprintf "event %d roundtrip" i) true (e = e2);
      Alcotest.(check string) (Printf.sprintf "event %d id" i) (N.id_hex e) (Hex_util.encode (N.id_of e2)))
    events

let relay_url_t = Alcotest.(option (pair (pair bool string) (pair int string)))
let pr u = Option.map (fun (a, b, c, d) -> ((a, b), (c, d))) (Relay_broadcast.parse_relay_url u)

let test_relay_url () =
  Alcotest.check relay_url_t "wss default" (Some ((true, "relay.primal.net"), (443, "/"))) (pr "wss://relay.primal.net");
  Alcotest.check relay_url_t "ws with port and path" (Some ((false, "10.0.0.5"), (7777, "/x"))) (pr "ws://10.0.0.5:7777/x");
  Alcotest.check relay_url_t "trailing slash" (Some ((true, "nos.lol"), (443, "/"))) (pr "wss://nos.lol/");
  Alcotest.check relay_url_t "http rejected" None (pr "https://x.y")

(* relay URLs from untrusted input: what goes into the handshake request is a plain host, port and
   path, or the URL is refused *)
let test_relay_url_untrusted () =
  let ok name expected u = Alcotest.check relay_url_t name (Some expected) (pr u) and no name u = Alcotest.check relay_url_t name None (pr u) in
  ok "path" ((true, "relay.example"), (443, "/path")) "wss://relay.example/path";
  ok "port" ((false, "relay.example"), (8080, "/")) "ws://relay.example:8080";
  ok "query kept" ((true, "relay.example"), (443, "/?a=b&c=d")) "wss://relay.example/?a=b&c=d";
  ok "scheme case, ends trimmed" ((true, "Relay.Example"), (443, "/")) " \tWSS://Relay.Example\r\n";
  ok "underscore, trailing dot" ((false, "my_relay.example."), (80, "/")) "ws://my_relay.example.";
  ok "ipv4" ((false, "203.0.113.7"), (7777, "/")) "ws://203.0.113.7:7777";
  ok "ipv6" ((true, "[2001:db8::1]"), (443, "/")) "wss://[2001:db8::1]";
  ok "ipv6 with port and path" ((false, "[2001:db8::1]"), (7777, "/x")) "ws://[2001:db8::1]:7777/x";
  (* a control character or a space anywhere inside the URL *)
  let base = "wss://relay.example:444/some/path?x=1" in
  List.iter
    (fun c ->
      for i = 1 to String.length base - 1 do
        no (Printf.sprintf "%S at %d" c i) (String.sub base 0 i ^ c ^ String.sub base i (String.length base - i))
      done)
    [ "\r"; "\n"; "\r\n"; " "; "\t"; "\000"; "\x0b"; "\x1f"; "\x7f" ];
  List.iter (fun c -> no (Printf.sprintf "leading %S" c) (c ^ base); no (Printf.sprintf "trailing %S" c) (base ^ c)) [ "\000"; "\x1f"; "\x7f" ];
  no "request in the path" "ws://203.0.113.7:8080/a HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}";
  no "header in the host" "ws://relay.example\r\nX-A: b/";
  (* hosts *)
  List.iter
    (fun u -> no u u)
    [ "wss://"; "wss:///path"; "wss://:443/path"; "ws://[]/"; "ws://[::1/"; "ws://[::1]x/"; "ws://[::1]:/"; "ws://[relay.example]/"; "wss://user@relay.example/";
      "wss://user:pw@relay.example/"; "wss://relay..example/"; "wss://.relay.example/"; "wss://relay.example?x=1"; "wss://relay.example#x"; "ws://127.1/";
      "ws://2130706433/"; "ws://0x7f.0.0.1/"; "ws://1.2.3.4.5/"; "wss://rel%61y.example/"; "wss://r\xc3\xa9lay.example/"; "wss://" ^ String.make 64 'a' ^ ".example/";
      "wss://" ^ String.concat "." (List.init 64 (fun _ -> "abc")) ^ "/" ];
  (* ports *)
  List.iter (fun p -> no ("port " ^ p) ("ws://relay.example:" ^ p ^ "/")) [ ""; "0"; "65536"; "-1"; "+80"; "0x50"; "80a"; "8_0"; "123456" ];
  ok "port 65535" ((false, "relay.example"), (65535, "/")) "ws://relay.example:65535/";
  (* length *)
  let long n = "wss://relay.example/" ^ String.make (n - 20) 'a' in
  Alcotest.(check bool) "2048 bytes" true (pr (long 2048) <> None);
  no "2049 bytes" (long 2049)

(* Ws_client.connect's own check, for callers that do not go through parse_relay_url *)
let test_ws_request_safe () =
  let safe ?(headers = []) host path = Ws_client.request_safe ~host ~path ~headers in
  Alcotest.(check bool) "plain" true (safe "relay.example" "/v1?x=1");
  Alcotest.(check bool) "headers" true (safe ~headers:[ ("Sec-WebSocket-Protocol", "a, b") ] "relay.example" "/");
  List.iter
    (fun c ->
      Alcotest.(check bool) (Printf.sprintf "host %S" c) false (safe ("relay.example" ^ c ^ "x") "/");
      Alcotest.(check bool) (Printf.sprintf "path %S" c) false (safe "relay.example" ("/a" ^ c ^ "b"));
      Alcotest.(check bool) (Printf.sprintf "header value %S" c) false (safe ~headers:[ ("X-A", "b" ^ c ^ "X-C: d") ] "relay.example" "/");
      Alcotest.(check bool) (Printf.sprintf "header name %S" c) false (safe ~headers:[ ("X-A" ^ c, "b") ] "relay.example" "/"))
    [ "\r"; "\n"; "\r\n"; "\000"; "\t"; "\x7f" ];
  Alcotest.(check bool) "space in host" false (safe "relay.example x" "/");
  Alcotest.(check bool) "space in path" false (safe "relay.example" "/a HTTP/1.1");
  Alcotest.(check bool) "empty host" false (safe "" "/");
  Alcotest.(check bool) "empty path" false (safe "relay.example" "");
  Alcotest.(check bool) "colon in header name" false (safe ~headers:[ ("X-A:X-B", "d") ] "relay.example" "/")

(* public destinations only: the checks that need no network *)
let test_public_host () =
  let public h = Alcotest.(check bool) h true (Http.public_host h) and refused h = Alcotest.(check bool) h false (Http.public_host h) in
  List.iter public
    [ "1.1.1.1"; "8.8.8.8"; "100.63.255.255"; "172.32.0.1"; "[2606:4700::1111]"; "2606:4700::1111"; "relay.example"; "Relay.Example."; "my_relay.example"; "1.relay.example"; "xn--e1afmkfd.xn--p1ai";
      "localhost.example"; "notlocalhost" ];
  List.iter refused
    [ "127.0.0.1"; "127.255.255.254"; "0.0.0.0"; "10.1.2.3"; "172.16.0.1"; "172.31.255.255"; "192.168.1.20"; "169.254.169.254"; "100.64.0.1"; "224.0.0.1"; "255.255.255.255";
      "[::1]"; "::1"; "[::]"; "[fe80::1]"; "[fd00::1]"; "[fc00::1]"; "[::ffff:127.0.0.1]"; "[::ffff:192.168.1.20]"; "[::ffff:8.8.8.8]"; "[ff02::1]";
      "localhost"; "LOCALHOST"; "localhost."; "x.localhost"; "a.b.LocalHost."; "";
      (* not names, and not addresses as written here *)
      "127.1"; "2130706433"; "0x7f000001"; "0177.0.0.1"; "127.0.0.1."; "relay.example.1"; "[::1"; "::1]"; "fe80::1%eth0"; "relay.example:80"; "relay.example/x"; "a b.example"; "relay.example\r\n"; "." ];
  let ip s = Eio.Net.Ipaddr.of_raw (Ipaddr.to_octets (Ipaddr.of_string_exn s)) in
  let addr = Alcotest.(option string) and pa l = Option.map (fun (a : Eio.Net.Ipaddr.v4v6) -> Ipaddr.to_string (Ipaddr.of_octets_exn (a :> string))) (Http.public_address (List.map ip l)) in
  Alcotest.check addr "one public" (Some "1.1.1.1") (pa [ "1.1.1.1" ]);
  Alcotest.check addr "all public: the first" (Some "8.8.8.8") (pa [ "8.8.8.8"; "1.1.1.1" ]);
  Alcotest.check addr "public then private" None (pa [ "1.1.1.1"; "192.168.1.20" ]);
  Alcotest.check addr "private then public" None (pa [ "127.0.0.1"; "1.1.1.1" ]);
  Alcotest.check addr "link-local" None (pa [ "169.254.169.254" ]);
  Alcotest.check addr "no address" None (pa [])

(* public destinations only, at a loopback listener that counts its connections: a refused relay
   is never connected to, directly or through the proxy, and a relay that is not refused goes to
   the proxy when there is one *)
let test_public_only_connect () =
  let open Eio.Std in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env and net = Eio.Stdenv.net env in
  Switch.run @@ fun sw ->
  let sock = Eio.Net.listen ~sw ~backlog:8 ~reuse_addr:true net (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0)) in
  let port = match Eio.Net.listening_addr sock with `Tcp (_, p) -> p | _ -> assert false in
  let accepted = ref 0 in
  Fiber.fork_daemon ~sw (fun () ->
      while true do
        Eio.Net.accept_fork ~sw sock ~on_error:ignore (fun _ _ -> incr accepted)
      done;
      `Stop_daemon);
  let send ?proxy ?public_only url = Relay_broadcast.send_one ~net ~clock ?proxy ?public_only ~timeout:5.0 ~url "[\"EVENT\",{}]" in
  let failed (r : Relay_broadcast.response) = r.error <> None in
  let here = Printf.sprintf "ws://127.0.0.1:%d/" port in
  List.iter
    (fun url -> Alcotest.(check bool) ("refused: " ^ url) true (failed (send ~public_only:true url)))
    [ here; Printf.sprintf "ws://localhost:%d/" port; Printf.sprintf "ws://x.localhost:%d/" port; Printf.sprintf "ws://[::1]:%d/" port; Printf.sprintf "ws://[::ffff:127.0.0.1]:%d/" port;
      "ws://192.168.1.20:7777/"; "ws://169.254.169.254/"; "ws://10.0.0.1/" ];
  Alcotest.(check int) "no connection for a refused relay" 0 !accepted;
  let proxy = ("127.0.0.1", port) in
  List.iter (fun url -> Alcotest.(check bool) ("refused in front of the proxy: " ^ url) true (failed (send ~proxy ~public_only:true url))) [ here; "ws://localhost/"; "ws://[fd00::1]/"; "ws://192.168.1.20/" ];
  Alcotest.(check int) "no connection to the proxy for a refused relay" 0 !accepted;
  (* the injected request never leaves, whatever the caller asked for *)
  Alcotest.(check bool) "control characters" true (failed (send (here ^ "a HTTP/1.1\r\nHost: x\r\n\r\nx")));
  (match Ws_client.connect ~sw ~net ~clock ~host:"127.0.0.1" ~port ~path:"/a HTTP/1.1\r\nX-A: b" () with
  | _ -> Alcotest.fail "connected with a CRLF in the path"
  | exception Ws_client.Handshake_failed _ -> ());
  Alcotest.(check int) "no connection for an unsafe request" 0 !accepted;
  (* a name is the proxy's to resolve (here the proxy is no proxy at all: the attempt fails there) *)
  Alcotest.(check bool) "public relay through the proxy" true (failed (send ~proxy ~public_only:true "ws://relay.example:7777/"));
  Alcotest.(check int) "the proxy was connected to" 1 !accepted;
  (* off by default: the daemons' own connections to internal addresses *)
  Alcotest.(check bool) "internal relay, guard off" true (failed (send here));
  Alcotest.(check int) "connected" 2 !accepted

(* Http.request sends the same bytes whether the body goes out with the head (small bodies) or
   after it (large ones) *)
let test_http_request_body () =
  let open Eio.Std in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env and net = Eio.Stdenv.net env in
  Switch.run @@ fun sw ->
  let sock = Eio.Net.listen ~sw ~backlog:4 ~reuse_addr:true net (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0)) in
  let port = match Eio.Net.listening_addr sock with `Tcp (_, p) -> p | _ -> assert false in
  let got = ref "" in
  Fiber.fork_daemon ~sw (fun () ->
      while true do
        Eio.Net.accept_fork ~sw sock ~on_error:ignore (fun flow _ ->
            let r = Eio.Buf_read.of_flow ~max_size:(8 * 1024 * 1024) flow in
            let rec head acc = match Eio.Buf_read.line r with "" -> List.rev acc | l -> head (l :: acc) in
            let lines = head [] in
            let n = List.fold_left (fun n l -> match String.split_on_char ':' l with [ k; v ] when String.lowercase_ascii k = "content-length" -> int_of_string (String.trim v) | _ -> n) 0 lines in
            got := String.concat "\r\n" lines ^ "\r\n\r\n" ^ Eio.Buf_read.take n r;
            Eio.Flow.copy_string "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok" flow)
      done;
      `Stop_daemon);
  List.iter
    (fun size ->
      let body = String.init size (fun i -> Char.chr (32 + (i mod 95))) in
      let r = Http.request ~net ~clock ~meth:"PUT" ~headers:[ ("X-A", "b") ] ~body (Printf.sprintf "http://127.0.0.1:%d/p?q=1" port) in
      Alcotest.(check (option (pair int string))) (Printf.sprintf "answer, %d bytes" size) (Some (200, "ok")) (Option.map (fun (r : Http.response) -> (r.status, r.body)) r);
      let expected = Printf.sprintf "PUT /p?q=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\nContent-Length: %d\r\nX-A: b\r\nAccept: */*\r\n\r\n%s" size body in
      Alcotest.(check bool) (Printf.sprintf "request, %d bytes" size) true (!got = expected))
    [ 0; 5; Http.large_body; Http.large_body + 1; 3 * Http.large_body ]

(* Http.request / https_get with ~public_only (URLs from untrusted input): a URL that does not
   lead to a public destination is not fetched, directly or in front of the proxy, and neither is
   a redirect to one. [internal] stands for a service of the local network; the proxy is a SOCKS5
   stub that records each CONNECT and answers the request itself. *)
let test_http_public_only () =
  let open Eio.Std in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env and net = Eio.Stdenv.net env in
  Switch.run @@ fun sw ->
  let listen () =
    let sock = Eio.Net.listen ~sw ~backlog:8 ~reuse_addr:true net (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0)) in
    (sock, match Eio.Net.listening_addr sock with `Tcp (_, p) -> p | _ -> assert false)
  in
  let secret = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nsecret" in
  let internal, iport = listen () in
  let internal_hits = ref 0 in
  Fiber.fork_daemon ~sw (fun () ->
      while true do
        Eio.Net.accept_fork ~sw internal ~on_error:ignore (fun flow _ ->
            incr internal_hits;
            let r = Eio.Buf_read.of_flow ~max_size:65536 flow in
            let rec head () = if Eio.Buf_read.line r <> "" then head () in
            head ();
            Eio.Flow.copy_string secret flow)
      done;
      `Stop_daemon);
  let proxy_sock, pport = listen () in
  let connects = ref [] in
  Fiber.fork_daemon ~sw (fun () ->
      while true do
        Eio.Net.accept_fork ~sw proxy_sock ~on_error:ignore (fun flow _ ->
            let r = Eio.Buf_read.of_flow ~max_size:65536 flow in
            ignore (Eio.Buf_read.take 3 r);
            Eio.Flow.copy_string "\x05\x00" flow;
            ignore (Eio.Buf_read.take 4 r);
            let host = Eio.Buf_read.take (Char.code (Eio.Buf_read.any_char r)) r in
            ignore (Eio.Buf_read.take 2 r);
            connects := host :: !connects;
            Eio.Flow.copy_string "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00" flow;
            let rec head () = if Eio.Buf_read.line r <> "" then head () in
            head ();
            (* a public name answers with a redirect to the internal service; the internal address,
               if the proxy is asked for it, with the service's answer *)
            Eio.Flow.copy_string
              (if host = "127.0.0.1" then secret else Printf.sprintf "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:%d/secret\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" iport)
              flow)
      done;
      `Stop_daemon);
  let proxy = ("127.0.0.1", pport) in
  let get ?proxy ?public_only url = Option.map (fun (r : Http.response) -> (r.status, r.body)) (Http.request ~net ~clock ?proxy ?public_only ~timeout:5.0 url) in
  let answer = Alcotest.(option (pair int string)) in
  let untouched name = Eio.Time.sleep clock 0.02; Alcotest.(check (pair int (list string))) name (0, []) (!internal_hits, !connects) in
  let here = Printf.sprintf "http://127.0.0.1:%d/secret" iport in
  (* direct: loopback, the local network, link-local, this host's names, addresses in other spellings *)
  List.iter
    (fun url -> Alcotest.check answer ("direct: " ^ url) None (get ~public_only:true url))
    [ here; Printf.sprintf "http://localhost:%d/secret" iport; Printf.sprintf "http://x.localhost:%d/" iport; "http://192.168.1.20/"; "http://10.0.0.1:8080/x"; "http://172.16.0.1/";
      "http://169.254.169.254/latest/meta-data/"; "http://100.64.0.1/"; "http://0.0.0.0/"; Printf.sprintf "http://2130706433:%d/" iport; Printf.sprintf "http://0x7f000001:%d/" iport;
      Printf.sprintf "http://127.1:%d/" iport; Printf.sprintf "http://user@127.0.0.1:%d/" iport; "http://[::1]/" ];
  untouched "direct: nothing was connected to";
  (* in front of the proxy: the same hosts never reach it, nor does a URL that would add to the
     request line *)
  List.iter
    (fun url -> Alcotest.check answer ("proxy: " ^ url) None (get ~proxy ~public_only:true url))
    [ here; "http://localhost/"; "http://192.168.1.20/"; "http://169.254.169.254/"; "http://public.example/a HTTP/1.1\r\nX-A: b"; "http://public.example/a\tb"; "http://public.example:0/"; "http://public.example:70000/" ];
  untouched "proxy: nothing was connected to";
  let u = { Http.scheme = "https"; host = "127.0.0.1"; port = iport; path = "/secret" } in
  List.iter
    (fun (name, u, proxy) -> Alcotest.(check (option string)) ("https_get: " ^ name) None (Http.https_get ~net ~clock ?proxy ~public_only:true ~timeout:5.0 u))
    [ ("loopback", u, None); ("localhost", { u with host = "localhost" }, None); ("local network", { u with host = "192.168.1.20" }, None); ("loopback, proxy", u, Some proxy);
      ("path", { u with host = "public.example"; path = "/a b" }, Some proxy) ];
  untouched "https_get: nothing was connected to";
  (* a public name goes to the proxy; its redirect to the internal service is not followed *)
  Alcotest.check answer "redirect to an internal address" None (get ~proxy ~public_only:true "http://public.example/page");
  Eio.Time.sleep clock 0.02;
  Alcotest.(check (pair int (list string))) "one CONNECT, for the public name" (0, [ "public.example" ]) (!internal_hits, !connects);
  (* off by default (the daemons' own requests): the same redirect is followed, the service reached *)
  connects := [];
  Alcotest.check answer "guard off: the redirect is followed" (Some (200, "secret")) (get ~proxy "http://public.example/page");
  Alcotest.(check (list string)) "two CONNECTs" [ "127.0.0.1"; "public.example" ] !connects;
  Alcotest.check answer "guard off, direct" (Some (200, "secret")) (get here);
  Alcotest.(check int) "the internal service was reached" 1 !internal_hits

let test_procinfo () =
  Alcotest.(check string) "hms" "01:01:05" (Procinfo.fmt_hms 3665);
  Alcotest.(check string) "bytes K" "1K" (Procinfo.fmt_bytes 1024);
  Alcotest.(check string) "bytes M" "2M" (Procinfo.fmt_bytes (2 * 1048576));
  Alcotest.(check bool) "rss > 0" true (Procinfo.read_rss_bytes () > 0)

let test_schnorr_sign () =
  let seckey = String.init 32 (fun i -> Char.chr ((i * 37 + 11) land 0xff)) in
  let e = Nostr.create ~seckey ~created_at:1_700_000_000 ~kind:1 ~tags:[ [ `String "t"; `String "x" ] ] ~content:"hello" in
  Alcotest.(check int) "pubkey length" 32 (String.length e.Nostr.pubkey);
  Alcotest.(check bool) "verifies" true (Nostr.verify e);
  Alcotest.(check bool) "tampered content fails" false (Nostr.verify { e with Nostr.content = "hello!" });
  let e2 = Nostr.create ~seckey ~created_at:1_700_000_000 ~kind:1 ~tags:[ [ `String "t"; `String "x" ] ] ~content:"hello" in
  Alcotest.(check string) "deterministic id" (Nostr.id_hex e) (Nostr.id_hex e2)

let test_s3_presign () =
  let p = { S3.name = "aws"; endpoint = "https://s3.amazonaws.com"; region = "us-east-1"; bucket = "examplebucket"; bucket2 = None; access_key = "AKIAIOSFODNN7EXAMPLE"; secret_key = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"; domain = None } in
  (* 2013-05-24T00:00:00Z; the documented example uses virtual-hosted addressing, so the signature
     below is computed for the host/path we send and checked for shape and determinism *)
  let now = 1369353600.0 in
  let url = S3.presign_get ~expires:86400 ~now p ~bucket:"examplebucket" ~key:"test.txt" in
  Alcotest.(check bool) "path style" true (String.starts_with ~prefix:"https://s3.amazonaws.com/examplebucket/test.txt?" url);
  Alcotest.(check bool) "has signature" true (Str_util.find_substring url "&X-Amz-Signature=" <> None);
  Alcotest.(check string) "deterministic" url (S3.presign_get ~expires:86400 ~now p ~bucket:"examplebucket" ~key:"test.txt");
  (* the documented vector itself: virtual-hosted host and key path *)
  let date, amz_date = S3.amz_dates now in
  Alcotest.(check string) "amz date" "20130524T000000Z" amz_date;
  let scope = date ^ "/us-east-1/s3/aws4_request" in
  let query = [ ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"); ("X-Amz-Credential", p.S3.access_key ^ "/" ^ scope); ("X-Amz-Date", amz_date); ("X-Amz-Expires", "86400"); ("X-Amz-SignedHeaders", "host") ] in
  let canonical_request = String.concat "\n" [ "GET"; "/test.txt"; S3.canonical_query query; "host:examplebucket.s3.amazonaws.com\n"; "host"; "UNSIGNED-PAYLOAD" ] in
  let sts = S3.string_to_sign ~amz_date ~scope ~canonical_request in
  let signature = Digestif.SHA256.(to_hex (hmac_string ~key:(S3.signing_key ~secret:p.S3.secret_key ~date ~region:"us-east-1" ~service:"s3") sts)) in
  Alcotest.(check string) "aws documented signature" "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404" signature

let test_langid () =
  let det s = match Langid.detect s with Some (c, p) -> (c, p) | None -> ("", 0.0) in
  let c, p = det "This is a reasonably long English sentence about the weather and the sea, written for a test." in
  Alcotest.(check string) "english" "eng" c;
  Alcotest.(check bool) "english confident" true (p > 0.5);
  let c, _ = det "Это довольно длинное предложение на русском языке о погоде и море, написанное для теста." in
  Alcotest.(check string) "russian" "rus" c;
  let c, p = det "これは日本語の文章です。天気と海についての長めの文です。" in
  Alcotest.(check string) "japanese" "jpn" c;
  Alcotest.(check bool) "japanese confidence" true (p >= 0.5);
  Alcotest.(check bool) "empty" true (Langid.detect "" = None);
  Alcotest.(check bool) "digits only" true (Langid.detect "12345 67890 !!!" = None)

let nip44_padding () =
  List.iter (fun (n, p) -> Alcotest.(check int) (string_of_int n) p (Nip44.calc_padded_len n))
    [ (16, 32); (32, 32); (33, 64); (37, 64); (45, 64); (49, 64); (64, 64); (65, 96); (100, 128); (111, 128); (200, 224); (250, 256); (320, 320); (383, 384); (384, 384); (400, 448); (500, 512); (512, 512); (515, 640); (700, 768); (800, 896); (900, 1024); (1020, 1024); (65536, 65536) ]

(* nip44.vectors.json get_conversation_key[0] *)
let nip44_conversation_key () =
  let sec1 = Hex_util.decode_exn "315e59ff51cb9209768cf7da80791ddcaae56ac9775eb25b6dee1234bc5d2268" and pub2 = Hex_util.decode_exn "c2f9d9948dc8c7c38321e4b85c8558872eafa0641cd269db76848a6073e69133" in
  match Nip44.conversation_key ~seckey:sec1 ~pubkey:pub2 with
  | Some k -> Alcotest.(check string) "conversation key" "3dfef0ce2a4d80a25e7a328accf73448ef67096f65f79588e358d9a0eb9013f1" (Hex_util.encode k)
  | None -> Alcotest.fail "ecdh failed"

let nip44_roundtrip () =
  Mirage_crypto_rng_unix.use_default ();
  let sk1 = String.init 32 (fun i -> Char.chr (i + 1)) and sk2 = String.init 32 (fun i -> Char.chr (100 - i)) in
  let pk1 = Option.get (Secp256k1.pubkey_of_seckey sk1) and pk2 = Option.get (Secp256k1.pubkey_of_seckey sk2) in
  let k12 = Option.get (Nip44.conversation_key ~seckey:sk1 ~pubkey:pk2) and k21 = Option.get (Nip44.conversation_key ~seckey:sk2 ~pubkey:pk1) in
  Alcotest.(check string) "symmetric" (Hex_util.encode k12) (Hex_util.encode k21);
  List.iter (fun msg -> match Nip44.decrypt ~conversation_key:k21 (Nip44.encrypt ~conversation_key:k12 msg) with Ok m -> Alcotest.(check string) "roundtrip" msg m | Error e -> Alcotest.fail e) [ "a"; "hello, nostr"; String.make 1000 'x'; "{\"kind\":1,\"content\":\"\xc5\xa1\"}" ]

(* Regression: httpun-ws delivered only the first two of N frames that arrived in one socket read
   (the rest waited for the peer's next bytes); patched in flake.nix. Four frames in ONE write to
   an echo session must all come back. *)
let test_ws_burst () =
  let open Eio.Std in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env and net = Eio.Stdenv.net env in
  Switch.run @@ fun sw ->
  let fd = Listen.bind ~host:"127.0.0.1" ~port:0 () in
  let port = Listen.port_of_fd fd in
  let echo (s : Http_server.ws_session) =
    let rec loop () =
      match s.ws_recv () with
      | `Text m -> s.ws_send_text m; loop ()
      | `Binary m -> s.ws_send_binary m; loop ()
      | `Closed -> ()
    in
    loop ()
  in
  let svc =
    Http_server.default_service "echo"
      [ { Http_server.meth = `GET; pattern = []; handler = (fun _ -> Http_server.Ws (None, echo)) } ]
  in
  let stop, resolve_stop = Promise.create () in
  Fiber.fork ~sw (fun () -> Http_server.serve_on ~sw ~clock ~stop svc (Listen.import ~sw fd));
  let flow = Eio.Net.connect ~sw net (`Tcp (Eio.Net.Ipaddr.V4.loopback, port)) in
  let masked payload =
    let n = String.length payload in
    let mask = "\x01\x02\x03\x04" in
    let hdr =
      if n < 126 then Printf.sprintf "\x81%c" (Char.chr (0x80 lor n))
      else Printf.sprintf "\x81\xfe%c%c" (Char.chr (n lsr 8)) (Char.chr (n land 0xff))
    in
    hdr ^ mask ^ String.init n (fun i -> Char.chr (Char.code payload.[i] lxor Char.code mask.[i mod 4]))
  in
  let msgs = List.init 4 (fun i -> Printf.sprintf "{\"n\":%d,\"pad\":\"%s\"}" i (String.make (200 * (i + 1)) 'x')) in
  Eio.Flow.copy_string
    "GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: AAAAAAAAAAAAAAAAAAAAAA==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    flow;
  let r = Eio.Buf_read.of_flow ~max_size:(1 lsl 20) flow in
  let status = Eio.Buf_read.line r in
  Alcotest.(check bool) "101" true (String.length status > 12 && String.sub status 9 3 = "101");
  let rec skip () = if Eio.Buf_read.line r <> "" then skip () in
  skip ();
  (* the four frames in ONE write *)
  Eio.Flow.copy_string (String.concat "" (List.map masked msgs)) flow;
  let read_frame () =
    let h = Eio.Buf_read.take 2 r in
    let len = Char.code h.[1] land 0x7f in
    let len =
      if len = 126 then (
        let e = Eio.Buf_read.take 2 r in
        (Char.code e.[0] lsl 8) lor Char.code e.[1])
      else len
    in
    Eio.Buf_read.take len r
  in
  let got = ref [] in
  (match
     Eio.Time.with_timeout clock 3.0 (fun () ->
         for _ = 1 to 4 do got := read_frame () :: !got done;
         Ok ())
   with
  | Ok () -> ()
  | Error `Timeout -> ());
  Alcotest.(check (list string)) "all four frames of one write are answered" msgs (List.rev !got);
  Eio.Flow.shutdown flow `All;
  Promise.resolve resolve_stop ()

(* Regression: a client that stops reading. Its outbound queue fills while the writer waits for a
   flush; the writer then gives up, nothing takes from the queue any more, and a sender blocked
   on it waited forever (the API's broadcast loop stopped for every connection). Sends must
   return once the writer has given up, and ws_try_send_text must never wait. *)
let test_ws_stalled_client () =
  let open Eio.Std in
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env and net = Eio.Stdenv.net env in
  let checked = ref false in
  let run () =
    Switch.run @@ fun sw ->
    let fd = Listen.bind ~host:"127.0.0.1" ~port:0 () in
    let port = Listen.port_of_fd fd in
    let session, resolve_session = Promise.create () in
    let hold (s : Http_server.ws_session) =
      Promise.resolve resolve_session s;
      let rec loop () = match s.ws_recv () with `Closed -> () | _ -> loop () in
      loop ()
    in
    let svc =
      {
        (Http_server.default_service "stall"
           [ { Http_server.meth = `GET; pattern = []; handler = (fun _ -> Http_server.Ws (None, hold)) } ])
        with
        ws_limits = { Http_server.default_ws_limits with outbound_queue = 2; send_stall_s = 0.2 };
      }
    in
    let stop, resolve_stop = Promise.create () in
    Fiber.fork ~sw (fun () -> Http_server.serve_on ~sw ~clock ~stop svc (Listen.import ~sw fd));
    let flow = Eio.Net.connect ~sw net (`Tcp (Eio.Net.Ipaddr.V4.loopback, port)) in
    Eio.Flow.copy_string
      "GET / HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: AAAAAAAAAAAAAAAAAAAAAA==\r\nSec-WebSocket-Version: 13\r\n\r\n"
      flow;
    let r = Eio.Buf_read.of_flow ~max_size:(1 lsl 20) flow in
    let status = Eio.Buf_read.line r in
    Alcotest.(check bool) "101" true (String.length status > 12 && String.sub status 9 3 = "101");
    let rec skip () = if Eio.Buf_read.line r <> "" then skip () in
    skip ();
    (* from here on the client reads nothing: 40 MB is more than the loopback buffers hold *)
    let s = Promise.await session in
    let frame = String.make (1 lsl 20) 'x' in
    let sent = Eio.Time.with_timeout clock 3.0 (fun () -> for _ = 1 to 40 do s.ws_send_text frame done; Ok ()) in
    Alcotest.(check bool) "blocking sends return after the stall" true (sent = Ok ());
    let t0 = Eio.Time.now clock in
    let queued = ref 0 in
    for _ = 1 to 40 do if s.ws_try_send_text frame then incr queued done;
    Alcotest.(check bool) "try_send does not wait" true (Eio.Time.now clock -. t0 < 0.5);
    Alcotest.(check int) "try_send reports the drops" 0 !queued;
    checked := true;
    (* a close with unread data resets the connection, which ends the server's blocked write *)
    Eio.Resource.close flow;
    Promise.resolve resolve_stop ()
  in
  (* the stalled connection's teardown is not under test: cut off after 5 s *)
  (match Eio.Time.with_timeout clock 5.0 (fun () -> run (); Ok ()) with Ok () | Error `Timeout -> ());
  Alcotest.(check bool) "checks done within 5 s" true !checked

(* Ws_client.reader_capacity reads eio's private Buf_read record (its first field, the buffer): a new
   eio that changes the record fails here, not as a zero (or worse) in the fetcher's memory stats. *)
let test_reader_capacity () =
  Eio_main.run @@ fun _env ->
  let long = String.make 300 'x' in
  let r = Eio.Buf_read.of_flow ~initial_size:64 ~max_size:4096 (Eio.Flow.string_source (long ^ "\nend\n")) in
  let f = Obj.field (Obj.repr r) 0 in
  Alcotest.(check bool) "the first field is the buffer (a custom block)" true (Obj.is_block f && Obj.tag f = Obj.custom_tag);
  Alcotest.(check int) "initial size" 64 (Ws_client.reader_capacity r);
  Alcotest.(check string) "a line longer than the buffer" long (Eio.Buf_read.line r);
  let c = Ws_client.reader_capacity r in
  Alcotest.(check bool) (Printf.sprintf "grown to fit it (%d)" c) true (c >= 300 && c <= 4096);
  Alcotest.(check string) "next line" "end" (Eio.Buf_read.line r)

let () =
  Alcotest.run "primal_common"
    [ ("nip44", [ Alcotest.test_case "padding" `Quick nip44_padding; Alcotest.test_case "conversation key" `Quick nip44_conversation_key; Alcotest.test_case "roundtrip" `Quick nip44_roundtrip ]);
      ("hex_util", [ Alcotest.test_case "roundtrip" `Quick test_hex ]);
      ("secp256k1", [ Alcotest.test_case "schnorr verify" `Quick test_schnorr_verify; Alcotest.test_case "schnorr sign" `Quick test_schnorr_sign ]);
      ( "bech32",
        [
          Alcotest.test_case "lnurl lud06" `Quick test_bech32_lnurl;
          Alcotest.test_case "nip19 npub" `Quick test_nip19_npub;
        ] );
      ("nip22", [ Alcotest.test_case "comments" `Quick test_nip22_comments ]);
      ( "nostr",
        [
          Alcotest.test_case "real events" `Quick test_real_events;
          Alcotest.test_case "json roundtrip" `Quick test_event_json_roundtrip;
        ] );
      ( "relay_broadcast",
        [ Alcotest.test_case "parse url" `Quick test_relay_url; Alcotest.test_case "untrusted url" `Quick test_relay_url_untrusted; Alcotest.test_case "request safe" `Quick test_ws_request_safe;
          Alcotest.test_case "public host" `Quick test_public_host; Alcotest.test_case "public only" `Quick test_public_only_connect ] );
      ("http", [ Alcotest.test_case "request body" `Quick test_http_request_body; Alcotest.test_case "public only" `Quick test_http_public_only ]);
      ("s3", [ Alcotest.test_case "sigv4 presign" `Quick test_s3_presign ]);
      ("langid", [ Alcotest.test_case "detect" `Quick test_langid ]);
      ("phases", [ Alcotest.test_case "slots" `Quick test_phases ]);
      ("procinfo", [ Alcotest.test_case "formatting" `Quick test_procinfo ]);
      ("ws_client", [ Alcotest.test_case "reader capacity" `Quick test_reader_capacity ]);
      ( "http_server",
        [ Alcotest.test_case "ws burst" `Quick test_ws_burst; Alcotest.test_case "ws stalled client" `Quick test_ws_stalled_client ] );
    ]
