-- あいてる？ 用の設定。Supabase の SQL Editor に貼って Run するだけ（何度流しても大丈夫）。
--
-- 守り方：
--   ・テーブルには、ブラウザ（anon / publishable key）から直接さわれない（RLS を有効にして許可を何も出さない）。
--   ・ブラウザが使えるのは下の関数だけ。どの関数も「グループID」が必要で、そのグループの中身しか読み書きできない。
--   ・グループIDは推測できない 20 文字のランダム文字列。グループの一覧を取る方法はない。

create table if not exists aiteru_groups (
  id         text primary key,
  title      text not null check (char_length(title) between 1 and 30),
  start_day  date not null,
  end_day    date not null,
  created_at timestamptz not null default now(),
  check (end_day >= start_day and end_day - start_day <= 92)
);

create table if not exists aiteru_members (
  id         uuid primary key default gen_random_uuid(),
  group_id   text not null references aiteru_groups(id) on delete cascade,
  name       text not null check (char_length(name) between 1 and 12),
  color      text not null,
  mode       text not null default 'free' check (mode in ('free','busy')), -- free=空いてる日を入れる / busy=ダメな日を入れる
  created_at timestamptz not null default now(),
  unique (group_id, name)
);

create table if not exists aiteru_marks (
  group_id  text not null references aiteru_groups(id) on delete cascade,
  member_id uuid not null references aiteru_members(id) on delete cascade,
  day       date not null,
  slots     smallint not null check (slots between 1 and 7), -- 1=朝 2=昼 4=夜 の足し算
  primary key (member_id, day)
);
create index if not exists aiteru_marks_group on aiteru_marks(group_id);

alter table aiteru_groups  enable row level security;
alter table aiteru_members enable row level security;
alter table aiteru_marks   enable row level security;
revoke all on aiteru_groups, aiteru_members, aiteru_marks from anon, authenticated;

-- ===== 関数（ブラウザから呼べるのはこれだけ） =====

create or replace function aiteru_color(n int) returns text language sql immutable as $$
  select (array['#ff6b6b','#4d96ff','#ffb020','#22b07d','#a66cff','#ff7ac6','#00b8d9','#8d6e63'])[(n % 8) + 1]
$$;

create or replace function aiteru_create_group(p_title text, p_start date, p_end date, p_names text[])
returns text language plpgsql security definer set search_path = public as $$
declare gid text; n text; i int := 0;
begin
  if p_names is null or array_length(p_names, 1) not between 1 and 20 then raise exception 'members'; end if;
  gid := substr(replace(gen_random_uuid()::text, '-', ''), 1, 20);
  insert into aiteru_groups(id, title, start_day, end_day) values (gid, left(trim(p_title), 30), p_start, p_end);
  foreach n in array p_names loop
    if trim(n) <> '' then
      insert into aiteru_members(group_id, name, color, created_at) values (gid, left(trim(n), 12), aiteru_color(i), now() + i * interval '1 millisecond') on conflict do nothing;
      i := i + 1;
    end if;
  end loop;
  return gid;
end $$;

create or replace function aiteru_get(p_gid text)
returns json language sql stable security definer set search_path = public as $$
  select case when g.id is null then null else json_build_object(
    'group',   json_build_object('id', g.id, 'title', g.title, 'start_day', g.start_day, 'end_day', g.end_day),
    'members', coalesce((select json_agg(json_build_object('id', m.id, 'name', m.name, 'color', m.color, 'mode', m.mode) order by m.created_at, m.name)
                         from aiteru_members m where m.group_id = g.id), '[]'::json),
    'marks',   coalesce((select json_agg(json_build_object('member_id', k.member_id, 'day', k.day, 'slots', k.slots))
                         from aiteru_marks k where k.group_id = g.id), '[]'::json)
  ) end
  from (select 1) x left join aiteru_groups g on g.id = p_gid
$$;

create or replace function aiteru_add_member(p_gid text, p_name text)
returns json language plpgsql security definer set search_path = public as $$
declare cnt int; r aiteru_members;
begin
  if not exists (select 1 from aiteru_groups where id = p_gid) then raise exception 'group'; end if;
  select count(*) into cnt from aiteru_members where group_id = p_gid;
  if cnt >= 20 then raise exception 'too many'; end if;
  insert into aiteru_members(group_id, name, color) values (p_gid, left(trim(p_name), 12), aiteru_color(cnt)) returning * into r;
  return json_build_object('id', r.id, 'name', r.name, 'color', r.color, 'mode', r.mode);
end $$;

create or replace function aiteru_rename(p_gid text, p_title text)
returns void language sql security definer set search_path = public as $$
  update aiteru_groups set title = left(trim(p_title), 30) where id = p_gid
$$;

create or replace function aiteru_set_mode(p_gid text, p_mid uuid, p_mode text)
returns void language sql security definer set search_path = public as $$
  update aiteru_members set mode = p_mode where id = p_mid and group_id = p_gid
$$;

create or replace function aiteru_set_mark(p_gid text, p_mid uuid, p_day date, p_slots int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from aiteru_members m join aiteru_groups g on g.id = m.group_id
                 where m.id = p_mid and g.id = p_gid and p_day between g.start_day and g.end_day) then
    raise exception 'not allowed';
  end if;
  if p_slots is null or p_slots <= 0 then
    delete from aiteru_marks where member_id = p_mid and day = p_day;
  else
    insert into aiteru_marks(group_id, member_id, day, slots) values (p_gid, p_mid, p_day, least(p_slots, 7))
    on conflict (member_id, day) do update set slots = excluded.slots;
  end if;
end $$;

revoke all on function aiteru_color(int), aiteru_create_group(text,date,date,text[]), aiteru_get(text),
  aiteru_add_member(text,text), aiteru_rename(text,text), aiteru_set_mode(text,uuid,text),
  aiteru_set_mark(text,uuid,date,int) from public;
grant execute on function aiteru_create_group(text,date,date,text[]), aiteru_get(text),
  aiteru_add_member(text,text), aiteru_rename(text,text), aiteru_set_mode(text,uuid,text),
  aiteru_set_mark(text,uuid,date,int) to anon, authenticated;

-- 自分の入力をまとめて置きかえる（入れ方の切りかえ・全部リセット・元に戻す を1回で済ませる）
create or replace function aiteru_replace_marks(p_gid text, p_mid uuid, p_mode text, p_marks json)
returns void language plpgsql security definer set search_path = public as $$
declare g aiteru_groups;
begin
  select gr.* into g from aiteru_groups gr join aiteru_members m on m.group_id = gr.id where gr.id = p_gid and m.id = p_mid;
  if g.id is null then raise exception 'not allowed'; end if;
  if p_mode in ('free','busy') then update aiteru_members set mode = p_mode where id = p_mid; end if;
  delete from aiteru_marks where member_id = p_mid;
  insert into aiteru_marks(group_id, member_id, day, slots)
    select p_gid, p_mid, x.day, x.slots from json_to_recordset(coalesce(p_marks, '[]'::json)) as x(day date, slots int)
    where x.slots between 1 and 7 and x.day between g.start_day and g.end_day
    on conflict (member_id, day) do update set slots = excluded.slots;
end $$;
revoke all on function aiteru_replace_marks(text,uuid,text,json) from public;
grant execute on function aiteru_replace_marks(text,uuid,text,json) to anon, authenticated;
