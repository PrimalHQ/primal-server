(* Pure-logic tests for the importer's import rules (importer/lib/lean.ml and the pure parts around it). *)

module L = Primal_importer.Lean
module Cfg = Primal_importer.Config
module ES = Primal_importer.Event_syncer

let parse s = match Yojson.Safe.from_string s with `Assoc kv -> L.of_config kv | _ -> Error "not an object"

let ok s =
  match parse s with Ok l -> l | Error e -> Alcotest.failf "unexpected error for %s: %s" s e

let is_error s = match parse s with Ok _ -> false | Error _ -> true

let test_lean_parse () =
  Alcotest.(check bool) "{} = default" true (ok "{}" = L.default);
  Alcotest.(check bool) "nulls = default" true (ok {|{"kind_allowlist": null, "hooks_expire_days": null}|} = L.default);
  Alcotest.(check int) "default allowlist" 18 (L.IS.cardinal L.default.kind_allowlist);
  Alcotest.(check (list int)) "default keep" [ 30023 ] L.default.keep_versions_kinds;
  let l = ok {|{"kind_allowlist": [0, 3, 10002, 30023], "keep_versions_kinds": [30023, 30311], "hooks_expire_days": 7, "other": 1}|} in
  Alcotest.(check (list int)) "keep" [ 30023; 30311 ] l.keep_versions_kinds;
  Alcotest.(check int) "expire days" 7 l.hooks_expire_days;
  Alcotest.(check int) "allowlist" 4 (L.IS.cardinal l.kind_allowlist);
  Alcotest.(check bool) "the retired lean object" true (is_error {|{"lean": {"enabled": true}}|});
  Alcotest.(check bool) "lean null too" true (is_error {|{"lean": null}|});
  Alcotest.(check bool) "list of non-ints" true (is_error {|{"kind_allowlist": ["0"]}|});
  Alcotest.(check bool) "zero days" true (is_error {|{"hooks_expire_days": 0}|})

let test_media_url_limit () =
  Alcotest.(check bool) "2048 bytes pass" false (Primal_common.Media_url.too_long (String.make 2048 'a'));
  Alcotest.(check bool) "2049 bytes refused" true (Primal_common.Media_url.too_long (String.make 2049 'a'))

let test_lean_contact_list_versions () =
  let l = ok {|{"contact_list_versions": 30}|} in
  Alcotest.(check int) "contact list versions" 30 l.contact_list_versions;
  Alcotest.(check bool) "kind 3 keeps versions" true (L.keeps_versions l 3);
  Alcotest.(check bool) "kind 0 doesn't" false (L.keeps_versions l 0);
  Alcotest.(check bool) "0: kind 3 doesn't" false (L.keeps_versions (ok {|{"contact_list_versions": 0}|}) 3);
  Alcotest.(check bool) "negative" true (is_error {|{"contact_list_versions": -1}|});
  Alcotest.(check bool) "not an int" true (is_error {|{"contact_list_versions": true}|})

(* A complete importer config as the deploy writes it. *)
let base_config =
  {|{"firehose_host": "127.0.0.1", "firehose_port": 9017, "num_workers": 4, "queue_capacity": 10000,
     "proxy": null, "event_sync_enabled": false, "event_sync_remotes": [], "event_sync_interval": 60,
     "event_sync_overlap": 600, "event_sync_backfill": null, "pushgateway_enabled": false,
     "pushgateway_host": "127.0.0.1", "pushgateway_port": 9091, "pushgateway_job": "j",
     "pushgateway_stats_file": "/tmp/s.json", "pushgateway_interval": 15,
     "push_notifications_enabled": false, "push_notification_sender_bin": "x",
     "push_notifications_period": 5, "push_notifications_log": false, "push_intake_host": "0.0.0.0",
     "push_intake_ports": [], "verification_enabled": true, "verify_zappers": true, "trusted_zappers": [],
     "disable_trustrank": false, "import_reporting": false, "reporting_whitelist": [],
     "download_media": false, "download_previews": false,
     "cache_db": {"host": "h", "port": 5432, "user": "u", "database": "d"},
     "membership_db": {"host": "h", "port": 5432, "user": "u", "database": "m"},
     "humaness_threshold": null, "import_listener_enabled": false, "import_listener_host": "0.0.0.0",
     "import_listener_port": 12018, "expire_scores_enabled": false,
     "content_moderation_rules_enabled": true, "default_settings_file": null,
     "relay_broadcast_timeout": 15, "poll_vote_import_enabled": true}|}

let with_key k v =
  match Yojson.Safe.from_string base_config with
  | `Assoc l -> `Assoc (l @ [ (k, Yojson.Safe.from_string v) ])
  | _ -> assert false

let test_config () =
  let c = Cfg.of_json (Yojson.Safe.from_string base_config) in
  Alcotest.(check bool) "no rule keys = default" true (c.Cfg.cs.Primal_importer.Cache_storage.lean = L.default);
  let c = Cfg.of_json (with_key "keep_versions_kinds" "[30023, 10003]") in
  Alcotest.(check (list int)) "top-level key" [ 30023; 10003 ] c.Cfg.cs.Primal_importer.Cache_storage.lean.L.keep_versions_kinds;
  Alcotest.(check bool) "the retired lean object is a config error" true
    (match Cfg.of_json (with_key "lean" {|{"enabled": true}|}) with
    | _ -> false
    | exception Cfg.Config_error _ -> true)

let test_kind_allowlist () =
  let l = ok {|{"kind_allowlist": [0, 10002, 30023]}|} in
  List.iter
    (fun (k, want) -> Alcotest.(check bool) (Printf.sprintf "kind %d" k) want (L.kind_allowed l k))
    [ (0, true); (3, false); (1, true); (7, true); (9735, true); (10000, false); (10002, true);
      (30023, true); (30078, false); (39089, false); (20001, true) (* not governed: accepted_kind decides *) ];
  Alcotest.(check bool) "default allowlist" true
    (List.for_all (fun (k, want) -> L.kind_allowed L.default k = want) [ (0, true); (3, true); (10002, true); (10001, false); (30078, false) ])

let test_newer () =
  let a = String.make 32 '\001' and b = String.make 32 '\002' in
  Alcotest.(check bool) "greater created_at" true (L.newer ~created_at:11 ~id:b ~old_created_at:10 ~old_id:a);
  Alcotest.(check bool) "smaller created_at" false (L.newer ~created_at:9 ~id:a ~old_created_at:10 ~old_id:b);
  Alcotest.(check bool) "tie, lower id wins" true (L.newer ~created_at:10 ~id:a ~old_created_at:10 ~old_id:b);
  Alcotest.(check bool) "tie, higher id loses" false (L.newer ~created_at:10 ~id:b ~old_created_at:10 ~old_id:a);
  Alcotest.(check bool) "same event" false (L.newer ~created_at:10 ~id:a ~old_created_at:10 ~old_id:a)

(* Apply a diff to a multiset of rows and compare with what delete-all + reinsert would leave. *)
let apply_diff existing (d : L.bookmark_diff) =
  let rows = if d.del_nonplain then List.filter (fun (id, plain) -> id <> None && plain) existing else existing in
  let rows = List.filter (fun (id, _) -> match id with Some i -> not (List.mem i d.del_ids) | None -> true) rows in
  List.sort compare (rows @ List.map (fun i -> (Some i, true)) d.ins)

let check_diff name existing desired =
  let d = L.bookmark_diff ~existing ~desired in
  let want = List.sort compare (List.map (fun i -> (Some i, true)) desired) in
  Alcotest.(check bool) name true (apply_diff existing d = want);
  d

let test_bookmark_diff () =
  let p x = (Some x, true) in
  let d = check_diff "add one" [ p "a"; p "b" ] [ "a"; "b"; "c" ] in
  Alcotest.(check (list string)) "add one: one insert" [ "c" ] d.ins;
  Alcotest.(check (list string)) "add one: no delete" [] d.del_ids;
  let d = check_diff "remove one" [ p "a"; p "b"; p "c" ] [ "a"; "c" ] in
  Alcotest.(check (list string)) "remove one: one delete" [ "b" ] d.del_ids;
  Alcotest.(check (list string)) "remove one: no insert" [] d.ins;
  let d = check_diff "unchanged" [ p "a"; p "b" ] [ "b"; "a" ] in
  Alcotest.(check bool) "unchanged: nothing" true (d.ins = [] && d.del_ids = [] && not d.del_nonplain);
  ignore (check_diff "duplicate tag" [ p "a" ] [ "a"; "a" ]);
  ignore (check_diff "duplicate rows shrink" [ p "a"; p "a"; p "a" ] [ "a"; "b" ]);
  let d = check_diff "non-plain rows" [ (Some "a", false); (None, true); p "b" ] [ "a"; "b" ] in
  Alcotest.(check bool) "non-plain deleted" true d.del_nonplain;
  ignore (check_diff "empty list" [ p "a"; p "b" ] []);
  ignore (check_diff "from nothing" [] [ "x"; "y" ])

let test_ttl () =
  let t = L.Ttl.create ~max:3 ~ttl:10.0 () in
  let calls = ref 0 in
  let get ~now k = L.Ttl.find_or_add ~now t k (fun () -> incr calls; k * 10) in
  Alcotest.(check int) "computed" 10 (get ~now:0.0 1);
  Alcotest.(check int) "cached" 10 (get ~now:5.0 1);
  Alcotest.(check int) "one call" 1 !calls;
  ignore (get ~now:11.0 1);
  Alcotest.(check int) "expired: recomputed" 2 !calls;
  (match L.Ttl.find_or_add ~now:12.0 t 7 (fun () -> failwith "db down") with
  | _ -> Alcotest.fail "expected the failure"
  | exception Failure _ -> ());
  ignore (get ~now:12.0 7);
  Alcotest.(check int) "a failure is not cached" 3 !calls;
  ignore (get ~now:12.0 2);
  ignore (get ~now:12.0 3);
  ignore (get ~now:12.0 4);
  (* the table reached max: dropped whole, then refilled *)
  ignore (get ~now:12.0 1);
  Alcotest.(check int) "reset at max" 7 !calls

let test_superseded () =
  L.Superseded.add ~now:100.0 "id1";
  Alcotest.(check bool) "member" true (L.Superseded.mem ~now:200.0 "id1");
  Alcotest.(check bool) "expired" false (L.Superseded.mem ~now:(100.0 +. L.Superseded.ttl +. 1.0) "id1");
  Alcotest.(check bool) "other" false (L.Superseded.mem ~now:200.0 "id2")

let test_syncer_helpers () =
  Alcotest.(check string) "bytea array literal" {|{"\\x0102","\\xff"}|} (ES.bytea_array [ "\001\002"; "\255" ]);
  Alcotest.(check (list (list int))) "chunks" [ [ 1; 2 ]; [ 3; 4 ]; [ 5 ] ] (ES.chunks 2 [ 1; 2; 3; 4; 5 ]);
  Alcotest.(check (list (list int))) "no chunks" [] (ES.chunks 2 []);
  let l = ok {|{"kind_allowlist": [0, 3]}|} in
  Alcotest.(check bool) "wanted note" true (ES.wanted_kind l 1);
  Alcotest.(check bool) "unaccepted kind" false (ES.wanted_kind l 20001);
  Alcotest.(check bool) "blocked kind" false (ES.wanted_kind L.default 29333);
  Alcotest.(check bool) "not allowlisted" false (ES.wanted_kind l 30078)

(* the LNURL endpoint is a user's (lud16 / lud06): one that is not at a public destination is not
   connected to *)
let test_lnurl_public_only () =
  Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.clock env and net = Eio.Stdenv.net env in
  Eio.Switch.run @@ fun sw ->
  let sock = Eio.Net.listen ~sw ~backlog:8 ~reuse_addr:true net (`Tcp (Eio.Net.Ipaddr.V4.loopback, 0)) in
  let port = match Eio.Net.listening_addr sock with `Tcp (_, p) -> p | _ -> assert false in
  let accepted = ref 0 in
  Eio.Fiber.fork_daemon ~sw (fun () ->
      while true do
        Eio.Net.accept_fork ~sw sock ~on_error:ignore (fun _ _ -> incr accepted)
      done;
      `Stop_daemon);
  let endpoint content = Option.bind (Primal_importer.Lnurl.build_url content) Http.parse_url in
  List.iter
    (fun lud16 ->
      match endpoint (Yojson.Safe.to_string (`Assoc [ ("lud16", `String lud16) ])) with
      | None -> ()
      | Some u -> Alcotest.(check (option string)) lud16 None (Primal_importer.Lnurl.timed_get ~net ~clock ~timeout:5.0 u))
    [ Printf.sprintf "name@127.0.0.1:%d" port; Printf.sprintf "name@localhost:%d" port; "name@192.168.1.20"; "name@169.254.169.254"; "name@10.0.0.1:8443";
      Printf.sprintf "a HTTP/1.1\r\nX-A: b@127.0.0.1:%d" port; "a b@public.example" ];
  Eio.Time.sleep clock 0.05;
  Alcotest.(check int) "never connected" 0 !accepted

(* The Athos notify size rule (contract-push-athos.md, "The size of a push") and the body cut. *)
let test_athos_size () =
  let module PN = Primal_importer.Push_notifications in
  Alcotest.(check int) "contract example: Hi/GM/{k:v}" 17 (PN.item_bytes ~title:"Hi" ~body:"GM" ~data:[ ("k", "v") ]);
  Alcotest.(check int) "e-acute is 2 bytes + quotes" 4 (PN.json_string_bytes "\xc3\xa9");
  Alcotest.(check int) "escapes" (2 + 2 + 2 + 2 + 6) (PN.json_string_bytes "\"\\\n\001");
  Alcotest.(check int) "empty data counts 0" 4 (PN.item_bytes ~title:"" ~body:"" ~data:[]);
  Alcotest.(check string) "utf8 prefix stops before a split char" "a" (PN.utf8_prefix "a\xc3\xa9" 2);
  PN.body_max_bytes := 1500;
  let data = [ ("user_pubkey", String.make 64 'a'); ("link", "https://primal.net/e/note1xyz") ] in
  Alcotest.(check string) "short body untouched" "hello" (PN.fit_body ~title:"t" ~data "hello");
  let long = String.concat "" (List.init 2000 (fun _ -> "\xc3\xa9")) in
  let b = PN.fit_body ~title:"t" ~data long in
  Alcotest.(check bool) "cut to the body limit" true (String.length b <= 1500);
  Alcotest.(check bool) "ends with an ellipsis" true (String.ends_with ~suffix:"\xe2\x80\xa6" b);
  Alcotest.(check bool) "valid utf-8" true (String.is_valid_utf_8 b);
  (* a body of control characters measures 6x its bytes: cut further to fit 3500 *)
  PN.body_max_bytes := 3000;
  let b = PN.fit_body ~title:"t" ~data (String.make 3000 '\001') in
  Alcotest.(check bool) "fits 3500" true (PN.item_bytes ~title:"t" ~body:b ~data <= PN.max_item_bytes);
  Alcotest.(check bool) "close to it" true (PN.item_bytes ~title:"t" ~body:b ~data > PN.max_item_bytes - 12);
  let huge = [ ("x", String.make 4000 'x') ] in
  Alcotest.(check string) "title+data alone too large: empty body" "" (PN.fit_body ~title:"t" ~data:huge "body");
  PN.body_max_bytes := 1500;
  (* a picture stored inline as a data: URL is dropped, a normal image URL kept *)
  let base = [ ("user_pubkey", String.make 64 'a'); ("link", "https://primal.net/e/note1xyz") ] in
  let url = "https://m.primal.net/abc.jpg" and inline = "data:image/png;base64," ^ String.make 12879 'A' in
  Alcotest.(check (list (pair string string))) "inline picture dropped" base
    (PN.fit_images ~title:"t" (base @ [ ("initiator_image", inline) ]));
  Alcotest.(check (list (pair string string))) "image URLs kept"
    (base @ [ ("initiator_image", url); ("content_image", url) ])
    (PN.fit_images ~title:"t" (base @ [ ("initiator_image", url); ("content_image", url) ]));
  let fat = base @ [ ("x", String.make 3400 'x'); ("content_image", url) ] in
  Alcotest.(check bool) "still too large: images dropped" false (List.mem_assoc "content_image" (PN.fit_images ~title:"t" fat))

let test_athos_config () =
  let base = {|{"mode":"athos","url":"https://account.primal.net/internal/v1","secret":"s"}|} in
  let parse a = Primal_importer.Config.athos_of_json (Yojson.Safe.from_string (Printf.sprintf {|{"athos_push":%s}|} a)) in
  (match parse base with
  | Some { mode = Primal_importer.Config.Athos; body_max_bytes = 1500; _ } -> ()
  | _ -> Alcotest.fail "athos mode, default body limit");
  Alcotest.(check bool) "absent = None" true (Primal_importer.Config.athos_of_json (`Assoc []) = None);
  Alcotest.(check bool) "null = None" true (parse "null" = None);
  Alcotest.(check bool) "bad mode refused" true
    (match parse {|{"mode":"both","url":"https://x","secret":"s"}|} with exception Primal_importer.Config.Config_error _ -> true | _ -> false)

(* the nip05 guard's config and its pure parts (the verdict reads the DBs) *)
let test_nip05_guard () =
  let module X = Primal_importer.Cache_storage_ext in
  let module CS = Primal_importer.Cache_storage in
  let c = Cfg.of_json (Yojson.Safe.from_string base_config) in
  Alcotest.(check bool) "absent = off" true (c.Cfg.cs.CS.nip05_guard = None);
  Alcotest.(check bool) "absent: the listener grants no human status" false c.Cfg.import_listener_grants_human;
  Alcotest.(check bool) "null = off" true ((Cfg.of_json (with_key "nip05_guard" "null")).Cfg.cs.CS.nip05_guard = None);
  let g = (Cfg.of_json (with_key "nip05_guard" {|{"domain": "Primal.net", "protected_names": ["Primal"], "new_since": 1796083200}|})).Cfg.cs.CS.nip05_guard in
  Alcotest.(check bool) "parsed, lowercased" true
    (g = Some { CS.domain = "primal.net"; protected_names = [ "primal" ]; new_since = 1796083200 });
  Alcotest.(check bool) "an address is no domain" true
    (match Cfg.of_json (with_key "nip05_guard" {|{"domain": "a@primal.net", "protected_names": [], "new_since": 0}|}) with
    | _ -> false
    | exception Cfg.Config_error _ -> true);
  Alcotest.(check bool) "grants_human true" true (Cfg.of_json (with_key "import_listener_grants_human" "true")).Cfg.import_listener_grants_human;
  Alcotest.(check (option string)) "nip05 lowercased" (Some "primal@primal.net") (X.nip05_of_content {|{"name":"x","nip05":" Primal@Primal.NET "}|});
  Alcotest.(check (option string)) "no nip05" None (X.nip05_of_content {|{"name":"x"}|});
  Alcotest.(check (option string)) "not json" None (X.nip05_of_content "nope");
  let local = X.nip05_local ~domain:"primal.net" in
  Alcotest.(check (option string)) "local part" (Some "primal") (local "primal@primal.net");
  Alcotest.(check (option string)) "underscore" (Some "_") (local "_@primal.net");
  Alcotest.(check (option string)) "other domain" None (local "primal@primal.network");
  Alcotest.(check (option string)) "subdomain" None (local "primal@x.primal.net.evil");
  Alcotest.(check (option string)) "bare domain" None (local "@primal.net");
  Alcotest.(check (option string)) "lookalike domain" None (local "primal@pr\xd1\x96mal.net")

(* the domain deny-list's folding and matching (the list itself is read from the membership DB) *)
let test_domain_denylist () =
  let module D = Primal_common.Domain_denylist in
  let module CS = Primal_importer.Cache_storage in
  let doms = [ "primalcheck.com"; "primal.help" ] in
  let hit name want text = Alcotest.(check (option string)) name want (D.find doms text) in
  hit "plain link" (Some "primalcheck.com") "You're listed on wSATS Airdrop. https://primalcheck.com/eligibility/";
  hit "no scheme" (Some "primalcheck.com") "go to primalcheck.com/eligibility";
  hit "uppercase" (Some "primalcheck.com") "PrimalCheck.COM";
  hit "subdomain" (Some "primalcheck.com") "https://claim.primalcheck.com";
  hit "cyrillic p" (Some "primalcheck.com") "\xd1\x80rimalcheck.com";
  hit "cyrillic a, o, c" (Some "primalcheck.com") "prim\xd0\xb0l\xd1\x81heck.\xd1\x81\xd0\xbem";
  hit "greek iota" (Some "primalcheck.com") "pr\xce\xb9malcheck.com";
  hit "fullwidth" (Some "primalcheck.com") "\xef\xbd\x90\xef\xbd\x92imalcheck\xef\xbc\x8ecom";
  hit "math bold" (Some "primal.help") "\xf0\x9d\x90\xa9rimal.help";
  hit "zero-width inside" (Some "primalcheck.com") "primal\xe2\x80\x8bcheck.com";
  hit "ideographic dot" (Some "primal.help") "primal\xe3\x80\x82help";
  hit "[.]" (Some "primal.help") "primal[.]help";
  hit "(dot)" (Some "primalcheck.com") "primalcheck(dot)com";
  hit "blanks around the dot" (Some "primalcheck.com") "primalcheck . com";
  hit "accented" (Some "primal.help") "pr\xc3\xafmal.help";
  hit "end of sentence" (Some "primal.help") "see primal.help.";
  hit "other domain, longer name" None "myprimalcheck.com";
  hit "other domain, hyphen" None "not-primalcheck.com";
  hit "other domain, longer tld" None "primalcheck.community";
  hit "other domain, more labels" None "primal.help.example";
  hit "not a domain" None "primal help";
  hit "nothing" None "gm";
  Alcotest.(check (option string)) "empty list" None (D.find [] "primalcheck.com");
  Alcotest.(check (option string)) "invalid utf-8" (Some "primal.help") (D.find doms "\xff\xfe primal.help");
  let canon name want s = Alcotest.(check (option string)) name want (D.canonical s) in
  canon "plain" (Some "primalcheck.com") "primalcheck.com";
  canon "url" (Some "primalcheck.com") "https://www.PrimalCheck.com:443/eligibility/";
  canon "wildcard" (Some "primal.help") "*.primal.help";
  canon "no dot" None "localhost";
  canon "bad char" None "primal_check.com";
  canon "empty label" None "primal..help";
  canon "leading hyphen" None "-primal.help";
  let c = Cfg.of_json (Yojson.Safe.from_string base_config) in
  Alcotest.(check bool) "absent = off" true (c.Cfg.cs.CS.domain_denylist = None);
  let d = (Cfg.of_json (with_key "domain_denylist" {|{"kinds": [0, 1], "established_days": 30, "refresh_s": 60}|})).Cfg.cs.CS.domain_denylist in
  Alcotest.(check bool) "parsed" true (d = Some { CS.kinds = [ 0; 1 ]; established_days = 30; refresh_s = 60.0 });
  Alcotest.(check bool) "refresh under 1 s refused" true
    (match Cfg.of_json (with_key "domain_denylist" {|{"kinds": [1], "established_days": 30, "refresh_s": 0}|}) with
    | _ -> false
    | exception Cfg.Config_error _ -> true)

(* the kinds whose content mentions notify and are indexed: notes, articles, reposts and NIP-22
   comments; reactions, DMs and metadata don't *)
let test_mention_kinds () =
  List.iter
    (fun (k, want) -> Alcotest.(check bool) (Printf.sprintf "kind %d" k) want (Primal_importer.Cache_storage_ext.mention_kind k))
    [ (1, true); (30023, true); (6, true); (1111, true); (0, false); (4, false); (7, false); (9735, false) ]

let () =
  Alcotest.run "importer"
    [
      ( "lean",
        [
          Alcotest.test_case "parse" `Quick test_lean_parse;
          Alcotest.test_case "contact list versions" `Quick test_lean_contact_list_versions;
          Alcotest.test_case "media url limit" `Quick test_media_url_limit;
          Alcotest.test_case "config" `Quick test_config;
          Alcotest.test_case "kind allowlist" `Quick test_kind_allowlist;
          Alcotest.test_case "newer" `Quick test_newer;
          Alcotest.test_case "bookmark diff" `Quick test_bookmark_diff;
          Alcotest.test_case "ttl cache" `Quick test_ttl;
          Alcotest.test_case "superseded" `Quick test_superseded;
          Alcotest.test_case "syncer helpers" `Quick test_syncer_helpers;
          Alcotest.test_case "nip05 guard" `Quick test_nip05_guard;
          Alcotest.test_case "domain denylist" `Quick test_domain_denylist;
          Alcotest.test_case "mention kinds" `Quick test_mention_kinds;
        ] );
      ("lnurl", [ Alcotest.test_case "public only" `Quick test_lnurl_public_only ]);
      ("athos", [ Alcotest.test_case "size rule and body cut" `Quick test_athos_size; Alcotest.test_case "config" `Quick test_athos_config ]);
    ]
