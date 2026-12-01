-- a_tags: the uppercase A tag (NIP-22 root of the thread) of the comments (kind 1111) stored so far.
-- From this version on the jobs DAG's a_tags node (jobs/lib/dag.ml a_tags_node) records a comment's
-- A next to every a tag, so an article's comments, the comments on comments included, are found by
-- its address (the API's long_form_content_thread_view takes the ones made on the article itself).
-- The rows of the events imported before are added here: ~0.7-1.1 M comments per cache DB, read
-- through event_kind. An A naming the same address as the comment's a makes no second row (the
-- unique key has no tag name). Same filters as the node (fewer than 50 tags, a kind of at most 18
-- digits, so the cast cannot overflow, a 64-hex pubkey). Comments imported between this file and
-- the restart of jobs on the new code: the node of the old code skips their A; re-running this
-- statement by hand afterwards adds them.
-- Idempotent (on conflict do nothing).
insert into a_tags_1_7d98c5333f (eid, kind, created_at, ref_kind, ref_pubkey, ref_identifier, ref_arg4, imported_at)
select id, kind, created_at, split_part(t->>1, ':', 1)::int8, decode(split_part(t->>1, ':', 2), 'hex'),
       split_part(t->>1, ':', 3), coalesce(t->>4, ''), imported_at
from (select id, kind, created_at, jsonb_array_elements(tags) as t, imported_at from event
      where kind = 1111 and jsonb_array_length(tags) < 50) a
where t->>0 = 'A' and split_part(t->>1, ':', 1) ~ '^[0-9]{1,18}$' and split_part(t->>1, ':', 2) ~* '^[0-9a-f]{64}$'
on conflict do nothing;
