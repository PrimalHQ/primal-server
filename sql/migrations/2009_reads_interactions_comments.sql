-- reads_interactions (2007): the comments (NIP-22, kind 1111) in an article's thread are interactions
-- of their authors with the article, next to the kind 1/6/7 `e` tags. The reads feed's
-- `scope:myfollowsinteractions` (api advsearch.ml) verifies a candidate article by a follow's
-- basic_tags `e` tag or, now, by a follow's comment found through a_tags (the article's address:
-- a comment's uppercase A root, since 4002, or its lowercase a parent).
-- Kept complete by the code that writes a_tags (jobs dag.ml a_tags node: the comment's author with
-- every stored version of the article) and by the reads node storing a new version (the comments
-- that reached the address before it).
-- Existing data, here: one row per (comment author, article version), from the kind 1111 a_tags
-- rows naming an article (~tens of thousands per cache DB; a_tags by its (ref_kind, ref_pubkey,
-- ref_identifier) index is not usable for kind alone, so this reads a_tags once).
-- Comments the a_tags node records between this file and the restart of jobs on the new code are
-- not added by the old code: re-running this statement by hand afterwards adds them.
-- Idempotent (on conflict do nothing).
insert into reads_interactions (pubkey, eid)
select distinct ce.pubkey, rv.eid
from a_tags_1_7d98c5333f at
join event ce on ce.id = at.eid
join reads_versions rv on rv.pubkey = at.ref_pubkey and rv.identifier = at.ref_identifier
where at.kind = 1111 and at.ref_kind = 30023
on conflict do nothing;
