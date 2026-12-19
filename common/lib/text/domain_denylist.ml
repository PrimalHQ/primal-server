(* The domain deny-list (config domain_denylist; not in Julia): scam link domains, kept by the admins
   in the membership DB's blocked_domains table. A note (or profile) whose text names one is dropped
   at import, before anything is stored, so no notification or push comes from it; its author is
   blocked too unless established (Cache_storage_ext.domain_denylist_check).

   The text is folded first, since scam notes write the domain with lookalike letters (Cyrillic р
   for p), fullwidth or mathematical letters, zero-width characters, odd dots or "[.]". The folding
   and the matching here are pure; the list is read from the membership DB and cached. *)

(* {1 folding} *)

(* one Unicode scalar folded to ASCII: Some "" drops it, None keeps a placeholder *)
let fold_cp (cp : int) : string option =
  let chr c = Some (String.make 1 (Char.chr c)) in
  let letter off = chr (Char.code 'a' + off) in
  if cp < 0x80 then chr (Char.code (Char.lowercase_ascii (Char.chr cp)))
  else
    match cp with
    (* invisible: zero-width space/joiners, word joiner, BOM, soft hyphen, Mongolian vowel separator,
       combining marks (accents over Latin letters) *)
    | 0x200B | 0x200C | 0x200D | 0x2060 | 0xFEFF | 0x00AD | 0x180E -> Some ""
    | c when c >= 0x0300 && c <= 0x036F -> Some ""
    (* dots *)
    | 0x3002 | 0xFF61 | 0x2024 | 0xFE52 | 0x00B7 | 0x2219 | 0x22C5 -> Some "."
    (* spaces *)
    | 0x00A0 | 0x1680 | 0x202F | 0x205F | 0x3000 -> Some " "
    | c when c >= 0x2000 && c <= 0x200A -> Some " "
    (* fullwidth ASCII *)
    | c when c >= 0xFF01 && c <= 0xFF5E -> chr (Char.code (Char.lowercase_ascii (Char.chr (c - 0xFEE0))))
    (* mathematical alphanumerics: 13 alphabets of 52 letters, then the digits *)
    | c when c >= 0x1D400 && c <= 0x1D6A3 ->
        let o = (c - 0x1D400) mod 52 in
        letter (if o < 26 then o else o - 26)
    | c when c >= 0x1D7CE && c <= 0x1D7FF -> chr (Char.code '0' + ((c - 0x1D7CE) mod 10))
    (* circled and parenthesized letters *)
    | c when c >= 0x24B6 && c <= 0x24CF -> letter (c - 0x24B6)
    | c when c >= 0x24D0 && c <= 0x24E9 -> letter (c - 0x24D0)
    | c when c >= 0x249C && c <= 0x24B5 -> letter (c - 0x249C)
    | c when c >= 0x1F130 && c <= 0x1F149 -> letter (c - 0x1F130) (* squared *)
    | c when c >= 0x1F150 && c <= 0x1F169 -> letter (c - 0x1F150) (* negative circled *)
    | c when c >= 0x1F170 && c <= 0x1F189 -> letter (c - 0x1F170) (* negative squared *)
    | c when c >= 0x1F1E6 && c <= 0x1F1FF -> letter (c - 0x1F1E6) (* regional indicators *)
    (* Latin-1 and Latin Extended-A letters with accents *)
    | 0xE0 | 0xE1 | 0xE2 | 0xE3 | 0xE4 | 0xE5 | 0xC0 | 0xC1 | 0xC2 | 0xC3 | 0xC4 | 0xC5 | 0x101 | 0x103 | 0x105 -> Some "a"
    | 0xE7 | 0xC7 | 0x107 | 0x109 | 0x10B | 0x10D -> Some "c"
    | 0xE8 | 0xE9 | 0xEA | 0xEB | 0xC8 | 0xC9 | 0xCA | 0xCB | 0x113 | 0x115 | 0x117 | 0x119 | 0x11B -> Some "e"
    | 0xEC | 0xED | 0xEE | 0xEF | 0xCC | 0xCD | 0xCE | 0xCF | 0x129 | 0x12B | 0x12D | 0x12F | 0x131 -> Some "i"
    | 0xF1 | 0xD1 | 0x144 | 0x146 | 0x148 -> Some "n"
    | 0xF2 | 0xF3 | 0xF4 | 0xF5 | 0xF6 | 0xF8 | 0xD2 | 0xD3 | 0xD4 | 0xD5 | 0xD6 | 0xD8 | 0x14D | 0x14F | 0x151 -> Some "o"
    | 0xF9 | 0xFA | 0xFB | 0xFC | 0xD9 | 0xDA | 0xDB | 0xDC | 0x169 | 0x16B | 0x16D | 0x16F | 0x171 | 0x173 -> Some "u"
    | 0xFD | 0xFF | 0xDD | 0x177 -> Some "y"
    | 0x13A | 0x13C | 0x13E | 0x140 | 0x142 | 0x1C0 -> Some "l"
    | 0x15B | 0x15D | 0x15F | 0x161 -> Some "s"
    | 0x17A | 0x17C | 0x17E -> Some "z"
    | 0x11D | 0x11F | 0x121 | 0x123 | 0x261 -> Some "g"
    | 0x251 -> Some "a"
    (* Cyrillic lookalikes *)
    | 0x430 | 0x410 -> Some "a"
    | 0x432 | 0x412 | 0x44C -> Some "b"
    | 0x441 | 0x421 -> Some "c"
    | 0x501 -> Some "d"
    | 0x435 | 0x415 | 0x450 | 0x451 | 0x400 | 0x401 -> Some "e"
    | 0x4BB | 0x41D | 0x43D | 0x4BA -> Some "h"
    | 0x456 | 0x406 | 0x457 | 0x407 | 0x4CF | 0x4C0 -> Some "i"
    | 0x458 | 0x408 -> Some "j"
    | 0x43A | 0x41A -> Some "k"
    | 0x43C | 0x41C -> Some "m"
    | 0x43E | 0x41E -> Some "o"
    | 0x440 | 0x420 -> Some "p"
    | 0x51B -> Some "q"
    | 0x455 | 0x405 -> Some "s"
    | 0x442 | 0x422 -> Some "t"
    | 0x443 | 0x423 | 0x45E | 0x40E | 0x4AF -> Some "y"
    | 0x445 | 0x425 -> Some "x"
    | 0x51D | 0x51C -> Some "w"
    | 0x475 | 0x474 -> Some "v"
    (* Greek lookalikes *)
    | 0x3B1 | 0x391 | 0x3AC -> Some "a"
    | 0x392 | 0x3B2 -> Some "b"
    | 0x3B5 | 0x395 | 0x3AD -> Some "e"
    | 0x397 -> Some "h"
    | 0x3B9 | 0x399 | 0x3AF | 0x3CA -> Some "i"
    | 0x3BA | 0x39A -> Some "k"
    | 0x39C -> Some "m"
    | 0x3BD | 0x39D -> Some "n"
    | 0x3BF | 0x39F | 0x3CC -> Some "o"
    | 0x3C1 | 0x3A1 -> Some "p"
    | 0x3C4 | 0x3A4 -> Some "t"
    | 0x3C5 | 0x3A5 | 0x3CD | 0x3B3 -> Some "y"
    | 0x3C7 | 0x3A7 -> Some "x"
    | 0x396 -> Some "z"
    (* small capitals *)
    | 0x1D00 -> Some "a" | 0x299 -> Some "b" | 0x1D04 -> Some "c" | 0x1D05 -> Some "d" | 0x1D07 -> Some "e"
    | 0x262 -> Some "g" | 0x29C -> Some "h" | 0x26A -> Some "i" | 0x1D0A -> Some "j" | 0x1D0B -> Some "k"
    | 0x29F -> Some "l" | 0x1D0D -> Some "m" | 0x274 -> Some "n" | 0x1D0F -> Some "o" | 0x1D18 -> Some "p"
    | 0x280 -> Some "r" | 0xA731 -> Some "s" | 0x1D1B -> Some "t" | 0x1D1C -> Some "u" | 0x1D20 -> Some "v"
    | 0x1D21 -> Some "w" | 0x28F -> Some "y" | 0x1D22 -> Some "z"
    | _ -> None

(* [s] (UTF-8) folded to lowercase ASCII; an unknown non-ASCII character (and invalid UTF-8)
   becomes '~', which separates words like punctuation. *)
let fold (s : string) : string =
  let b = Buffer.create (String.length s) in
  let n = String.length s in
  let byte i = Char.code s.[i] in
  let cont i = i < n && byte i land 0xC0 = 0x80 in
  let rec go i =
    if i < n then begin
      let c = byte i in
      let cp, len =
        if c < 0x80 then (c, 1)
        else if c land 0xE0 = 0xC0 && cont (i + 1) then (((c land 0x1F) lsl 6) lor (byte (i + 1) land 0x3F), 2)
        else if c land 0xF0 = 0xE0 && cont (i + 1) && cont (i + 2) then
          (((c land 0x0F) lsl 12) lor ((byte (i + 1) land 0x3F) lsl 6) lor (byte (i + 2) land 0x3F), 3)
        else if c land 0xF8 = 0xF0 && cont (i + 1) && cont (i + 2) && cont (i + 3) then
          ( ((c land 0x07) lsl 18) lor ((byte (i + 1) land 0x3F) lsl 12) lor ((byte (i + 2) land 0x3F) lsl 6)
            lor (byte (i + 3) land 0x3F),
            4 )
        else (-1, 1)
      in
      (match if cp < 0 then None else fold_cp cp with Some r -> Buffer.add_string b r | None -> Buffer.add_char b '~');
      go (i + len)
    end
  in
  go 0;
  Buffer.contents b

(* the first index >= [from] where [sub] occurs in [s] (no Str: its match state is global) *)
let index_from (s : string) (from : int) (sub : string) : int option =
  let n = String.length s and k = String.length sub in
  let rec at i j = j = k || (s.[i + j] = sub.[j] && at i (j + 1)) in
  let rec go i = if i + k > n then None else if at i 0 then Some i else go (i + 1) in
  if k = 0 then None else go from

let replace_all (s : string) (a : string) (r : string) : string =
  let b = Buffer.create (String.length s) in
  let rec go i =
    match index_from s i a with
    | None -> Buffer.add_substring b s i (String.length s - i)
    | Some j ->
        Buffer.add_substring b s i (j - i);
        Buffer.add_string b r;
        go (j + String.length a)
  in
  go 0;
  Buffer.contents b

let is_blank c = c = ' ' || c = '\t' || c = '\n' || c = '\r'

(* written-out dots: "[.]", "(.)", "{.}", "[dot]", "(dot)", and blanks around a dot *)
let normalize_dots (s : string) : string =
  let s =
    List.fold_left
      (fun s (a, r) -> replace_all s a r)
      s
      [ ("[.]", "."); ("(.)", "."); ("{.}", "."); ("[dot]", "."); ("(dot)", ".") ]
  in
  (* drop blanks next to a dot *)
  let n = String.length s in
  let b = Buffer.create n in
  String.iteri
    (fun i c ->
      if is_blank c then begin
        let rec next_nonblank j = if j < n && is_blank s.[j] then next_nonblank (j + 1) else j in
        let rec prev_nonblank j = if j >= 0 && is_blank s.[j] then prev_nonblank (j - 1) else j in
        let nx = next_nonblank i and pv = prev_nonblank i in
        if not ((nx < n && s.[nx] = '.') || (pv >= 0 && s.[pv] = '.')) then Buffer.add_char b c
      end
      else Buffer.add_char b c)
    s;
  Buffer.contents b

(* lowercase ASCII text of [content] as it is matched *)
let normalize (content : string) : string = normalize_dots (fold content)

(* {1 matching} *)

let is_label_char c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-'

(* [domain] (lowercase, no scheme) occurs in [text] as a whole host name or as its parent domain:
   the character before is not part of a label ('.' is: a subdomain), and the name does not go on
   (no label character after it, nor a dot and another label). *)
let occurs ~(text : string) (domain : string) : bool =
  let n = String.length text and k = String.length domain in
  let rec from i =
    if k = 0 || i + k > n then false
    else
      match index_from text i domain with
      | None -> false
      | Some j ->
          let left_ok = j = 0 || not (is_label_char text.[j - 1]) in
          let e = j + k in
          let right_ok =
            e >= n || ((not (is_label_char text.[e])) && not (text.[e] = '.' && e + 1 < n && is_label_char text.[e + 1]))
          in
          if left_ok && right_ok then true else from (j + 1)
  in
  from 0

(* the first listed domain [content] names *)
let find (domains : string list) (content : string) : string option =
  if domains = [] then None
  else
    let text = normalize content in
    List.find_opt (occurs ~text) domains

(* An admin-entered domain as stored: lowercase, without scheme, path, port or a leading "www."
   or "*."; None unless it looks like a host name (labels of [a-z0-9-], at least one dot). *)
let canonical (s : string) : string option =
  let s = String.lowercase_ascii (String.trim s) in
  let s = match index_from s 0 "://" with Some i -> String.sub s (i + 3) (String.length s - i - 3) | None -> s in
  let s = match String.index_opt s '/' with Some i -> String.sub s 0 i | None -> s in
  let s = match String.index_opt s ':' with Some i -> String.sub s 0 i | None -> s in
  let strip p s = if String.starts_with ~prefix:p s then String.sub s (String.length p) (String.length s - String.length p) else s in
  let s = strip "*." (strip "www." s) in
  let labels = String.split_on_char '.' s in
  if List.length labels >= 2
     && List.for_all (fun l -> l <> "" && String.for_all is_label_char l && l.[0] <> '-' && l.[String.length l - 1] <> '-') labels
  then Some s
  else None

(* {1 the list} (membership DB blocked_domains, read raw: the table is not in the cache schema the
   [%pgsql] checks use). Shared by all worker domains, read again every [refresh_s]; a failed read
   keeps the last list. *)

let mu = Mutex.create ()
let cached : (float * string list) option ref = ref None

let load (mem_dbh : Postgres.dbh) : string list =
  Postgres.query mem_dbh "select domain from blocked_domains" []
  |> List.filter_map (function Some d :: _ -> canonical d | _ -> None)
  |> List.sort_uniq compare

let domains ~(refresh_s : float) (mem_dbh : Postgres.dbh) : string list =
  let now = Unix.gettimeofday () in
  match Mutex.protect mu (fun () -> !cached) with
  | Some (exp, l) when exp > now -> l
  | prev ->
      let l =
        try load mem_dbh
        with
        | Eio.Cancel.Cancelled _ as ex -> raise ex
        | ex when Postgres.is_connection_error ex -> raise ex
        | ex ->
            Printf.eprintf "domain denylist: reading blocked_domains: %s\n%!" (Printexc.to_string ex);
            (match prev with Some (_, l) -> l | None -> [])
      in
      Mutex.protect mu (fun () -> cached := Some (now +. refresh_s, l));
      l
