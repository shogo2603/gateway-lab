-- チェックインは「オフィス（The Orient Square）から300m以内」だけ。何回Runしても大丈夫。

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
