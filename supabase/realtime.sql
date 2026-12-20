-- 同期番号だけを配信する。本人限定の既存ポリシーが前提。
begin;
do $$
begin
  if not exists (select 1 from pg_class where oid='public.sync_meta'::regclass and relrowsecurity)
    or not exists (select 1 from pg_policies where schemaname='public' and tablename='sync_meta'
    and policyname='sync_meta_select' and qual='(user_id = auth.uid())')
    or exists (select 1 from pg_policies where schemaname='public' and tablename='sync_meta' and policyname<>'sync_meta_select' and cmd in ('ALL','SELECT'))
  then raise exception 'Check sync_meta RLS'; end if;
  if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='sync_meta')
  then alter publication supabase_realtime add table public.sync_meta; end if;
end $$;
commit;
