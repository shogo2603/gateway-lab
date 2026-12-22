-- =====================================================================
-- Gateway LAB オフィス留学 — Supabase の初期設定
-- Supabase の「SQL Editor」に全部貼り付けて「Run」を押してください。
-- 何度実行しても大丈夫です。
--
-- ★ 1か所だけ変えてください：すぐ下の 'owner@example.com' を
--   国分さんがアプリの登録に使うメールアドレスにします。
--   このメールで登録した人が「オーナー」になります。
-- =====================================================================

create or replace function public.gl_owner_email() returns text
language sql immutable as $$ select lower('owner@example.com') $$;

create table if not exists public.docs (
  path       text primary key,
  col        text not null default '',
  uid        text,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
create index if not exists docs_col_idx on public.docs (col);
create index if not exists docs_uid_idx on public.docs (uid);
alter table public.docs enable row level security;

-- ---------- helpers ----------
create or replace function public.gl_role() returns text
language sql stable security definer set search_path = public as $$
  select data->>'role' from public.docs where path = 'members/' || auth.uid()::text
$$;
create or replace function public.gl_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.gl_role() in ('staff','owner'), false)
$$;
create or replace function public.gl_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.gl_role() = 'owner', false)
$$;

create or replace function public.gl_my_email() returns text
language sql stable security definer set search_path = public, auth as $$
  select lower(email) from auth.users where id = auth.uid()
$$;
-- true when I am (or may become) the owner
create or replace function public.gl_am_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select public.gl_owner() or (
    public.gl_my_email() = public.gl_owner_email()
    and not exists (select 1 from public.docs where col = 'members' and data->>'role' = 'owner'))
$$;

create or replace function public.jsonb_deep_merge(a jsonb, b jsonb) returns jsonb
language plpgsql immutable as $$
declare k text; r jsonb;
begin
  if a is null or jsonb_typeof(a) <> 'object' or jsonb_typeof(b) <> 'object' then return b; end if;
  r := a;
  for k in select jsonb_object_keys(b) loop
    if r ? k and jsonb_typeof(r->k) = 'object' and jsonb_typeof(b->k) = 'object' then
      r := jsonb_set(r, array[k], public.jsonb_deep_merge(r->k, b->k));
    else
      r := r || jsonb_build_object(k, b->k);
    end if;
  end loop;
  return r;
end $$;

-- keep protected keys as they were (n = new, o = old)
create or replace function public.jsonb_keep(n jsonb, o jsonb, keys text[]) returns jsonb
language sql immutable as $$
  select (n - keys) || coalesce((select jsonb_object_agg(k, o->k) from unnest(keys) k where o ? k), '{}'::jsonb)
$$;

create or replace function public.gl_dist(lat1 float8, lng1 float8, lat2 float8, lng2 float8) returns float8
language sql immutable as $$
  select 2 * 6371000 * asin(sqrt(power(sin(radians(lat2 - lat1) / 2), 2)
    + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)))
$$;

-- mark a check-in / check-out as "at the office" (server-side, so it can't be faked by editing the page)
create or replace function public.gl_near(part jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s jsonb; d float8;
begin
  if part is null or part->>'lat' is null then return part - 'dist' || jsonb_build_object('near', null); end if;
  select data into s from public.docs where path = 'office/settings';
  if s is null or s->>'lat' is null then return part || jsonb_build_object('near', null); end if;
  d := public.gl_dist((part->>'lat')::float8, (part->>'lng')::float8, (s->>'lat')::float8, (s->>'lng')::float8);
  return part || jsonb_build_object('dist', round(d), 'near', d <= coalesce((s->>'radius')::float8, 200) + least(coalesce((part->>'acc')::float8, 0), 150));
end $$;

-- ---------- the guard: who owns each document, and what people may change ----------
create or replace function public.gl_guard() returns trigger
language plpgsql security invoker set search_path = public as $$
declare me text := auth.uid()::text; staff boolean := public.gl_staff(); id text; c text;
  nowms bigint := (extract(epoch from now()) * 1000)::bigint;
begin
  new.col := regexp_replace(new.path, '/[^/]+$', '');
  id := regexp_replace(new.path, '^.*/', '');
  c := new.col;
  new.uid := case
    when c in ('members','prep','pres','level','survey','apps') then id
    when c ~ '^apps/[^/]+/files$' then split_part(c, '/', 2)
    when c = 'att' then split_part(id, '_', 2)
    when c = 'reports' then split_part(id, '_w', 1)
    when c in ('sos','photos') then new.data->>'uid'
    else null end;
  new.updated_at := now();

  if c = 'att' then
    -- server clock for check-in / check-out time, and the office check
    if tg_op = 'INSERT' or old.data->'in' is null then
      if new.data->'in' is not null then new.data := jsonb_set(new.data, '{in}', public.gl_near(new.data->'in') || jsonb_build_object('at', nowms)); end if;
    else
      new.data := jsonb_set(new.data, '{in}', old.data->'in');
    end if;
    if new.data->'out' is not null and (tg_op = 'INSERT' or old.data->'out' is null) then
      new.data := jsonb_set(new.data, '{out}', public.gl_near(new.data->'out') || jsonb_build_object('at', nowms));
    elsif tg_op = 'UPDATE' and old.data->'out' is not null then
      new.data := jsonb_set(new.data, '{out}', old.data->'out');
    end if;
  end if;

  -- the SQL Editor (postgres) may do anything; signed-in people are limited below
  if current_user <> 'authenticated' then return new; end if;
  if pg_column_size(new.data) > 600000 then raise exception 'too large'; end if;

  if c = 'members' then
    if pg_column_size(new.data) > 20000 then raise exception 'too large'; end if;
    if tg_op = 'INSERT' and new.uid = me and public.gl_am_owner() then
      new.data := jsonb_set(new.data, '{role}', '"owner"');
    elsif tg_op = 'INSERT' then
      if not staff and coalesce(new.data->>'role','') not in ('participant','online') then
        raise exception 'role not allowed';
      end if;
      if not staff then new.data := new.data - array['cert','certDate','fee','arrival']; end if;
    else
      if not staff then new.data := public.jsonb_keep(new.data, old.data, array['role','cert','certDate','fee','arrival','swp','start','end']);
      elsif not public.gl_owner() then new.data := public.jsonb_keep(new.data, old.data, array['role']);
      end if;
    end if;
  elsif not staff then
    if c = 'missions' then
      -- participants may only tick their own box
      new.data := old.data || jsonb_build_object('doneBy',
        coalesce(old.data->'doneBy', '{}'::jsonb) || jsonb_build_object(me, new.data->'doneBy'->me));
    elsif c = 'att' then
      new.data := public.jsonb_keep(new.data, coalesce(old.data, '{}'::jsonb), array['fb','fbBy']);
    elsif c = 'prep' then
      new.data := public.jsonb_keep(new.data, coalesce(old.data, '{}'::jsonb), array['ok']);
    elsif c in ('reports','pres') then
      new.data := public.jsonb_keep(new.data, coalesce(old.data, '{}'::jsonb), array['fb','fbBy']);
    elsif c = 'sos' and tg_op = 'UPDATE' then
      new.data := public.jsonb_keep(new.data, old.data, array['resolved','by']);
    end if;
  end if;
  return new;
end $$;

drop trigger if exists gl_guard on public.docs;
create trigger gl_guard before insert or update on public.docs for each row execute function public.gl_guard();

-- merge a patch into a document (used by the app's "update")
create or replace function public.doc_merge(p_path text, p_patch jsonb) returns void
language plpgsql security invoker set search_path = public as $$
begin
  update public.docs set data = public.jsonb_deep_merge(data, p_patch) where path = p_path;
  if not found then raise exception 'not found: %', p_path; end if;
end $$;

-- ---------- who may read / write ----------
drop policy if exists gl_read on public.docs;
drop policy if exists gl_insert on public.docs;
drop policy if exists gl_update on public.docs;
drop policy if exists gl_delete on public.docs;

create policy gl_read on public.docs for select to authenticated using (
  case
    when col in ('missions','office') then true
    when col = 'members' then uid = auth.uid()::text or public.gl_staff() or data->>'role' in ('staff','owner','team')
    when col = 'apps' or col like 'apps/%' then uid = auth.uid()::text or public.gl_owner()
    when col = 'photos' then uid = auth.uid()::text or public.gl_staff() or data->>'public' = 'true'
    else uid = auth.uid()::text or public.gl_staff()
  end);

create policy gl_insert on public.docs for insert to authenticated with check (
  case
    when col in ('missions','office') then public.gl_staff()
    when col = 'apps' or col like 'apps/%' then uid = auth.uid()::text
    when col in ('members','att','prep','pres','level','survey','reports','sos','photos')
      then uid = auth.uid()::text or public.gl_staff()
    else false
  end);

create policy gl_update on public.docs for update to authenticated using (
  case
    when col = 'missions' then true
    when col = 'office' then public.gl_staff()
    when col = 'apps' or col like 'apps/%' then uid = auth.uid()::text
    when col = 'sos' then public.gl_staff() or uid = auth.uid()::text
    else uid = auth.uid()::text or public.gl_staff()
  end);

create policy gl_delete on public.docs for delete to authenticated using (
  case
    when col = 'apps' or col like 'apps/%' then uid = auth.uid()::text or public.gl_owner()
    when col = 'photos' then uid = auth.uid()::text or public.gl_staff()
    when col = 'members' then public.gl_owner()
    else public.gl_staff()
  end);

grant select, insert, update, delete on public.docs to authenticated;
grant execute on function public.doc_merge(text, jsonb) to authenticated;
grant usage on schema public to authenticated;
grant execute on function public.gl_am_owner(), public.gl_role(), public.gl_staff(), public.gl_owner(),
  public.gl_my_email(), public.gl_owner_email(), public.jsonb_deep_merge(jsonb, jsonb),
  public.jsonb_keep(jsonb, jsonb, text[]), public.gl_dist(float8, float8, float8, float8), public.gl_near(jsonb) to authenticated;
revoke all on public.docs from anon;

-- live updates (Realtime)
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'docs') then
    alter publication supabase_realtime add table public.docs;
  end if;
end $$;

-- おわり。「Success. No rows returned」と出ればOKです。

-- オフィスの位置（The Orient Square）と はんい 300m。すでに位置を登録していたら、その位置はそのまま。
insert into public.docs (path, data)
values ('office/settings', '{"lat": 14.5853, "lng": 121.0613, "radius": 300}'::jsonb)
on conflict (path) do update set data = case
  when public.docs.data ? 'lat' then public.docs.data || '{"radius": 300}'::jsonb
  else public.docs.data || excluded.data end;

-- オフィスからの距離（GPSのずれは最大100mまで考える）
create or replace function public.gl_near(part jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s jsonb; d float8; la float8; ln float8; r float8;
begin
  if part is null or part->>'lat' is null then return part - 'dist' || jsonb_build_object('near', null); end if;
  select data into s from public.docs where path = 'office/settings';
  la := coalesce((s->>'lat')::float8, 14.5853); ln := coalesce((s->>'lng')::float8, 121.0613);
  r := coalesce((s->>'radius')::float8, 300);
  d := public.gl_dist((part->>'lat')::float8, (part->>'lng')::float8, la, ln);
  return part || jsonb_build_object('dist', round(d), 'near', d <= r + least(coalesce((part->>'acc')::float8, 0), 100));
end $$;

-- 参加者（マニラでの参加）は、はんいの外ではチェックインできない
create or replace function public.gl_office_check() returns trigger
language plpgsql security invoker set search_path = public as $$
begin
  if current_user = 'authenticated' and new.col = 'att'
     and new.data->'in' is not null and (tg_op = 'INSERT' or old.data->'in' is null)
     and coalesce(public.gl_role(), 'participant') = 'participant'
     and coalesce((new.data->'in'->>'near')::boolean, false) = false then
    raise exception 'not at office';
  end if;
  return new;
end $$;
drop trigger if exists gl_office_check on public.docs;
create trigger gl_office_check before insert or update on public.docs for each row execute function public.gl_office_check();
