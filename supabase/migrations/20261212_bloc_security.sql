-- Lock bloc chats (and every chat room) to the people who belong there.
--
-- Before this:
--   * any signed-in user could read every bloc chat in every committee
--     ("read relevant messages" allowed recipient_group ilike 'bloc_%'), so
--     other committees' bloc messages showed up as notifications and opened;
--   * anyone could post into any room, and the announcements rule let anyone
--     insert a message under someone else's name;
--   * anyone could add anyone to any bloc, and read every bloc's members.
-- After this, people can only read and post in their own committee's room,
-- blocs they're in (chairs: their committee's blocs), and their own DMs with
-- people in their committee. Admins (Secretariat) keep access everywhere.

-- ── helpers (security definer: they check membership without tripping RLS) ──
create or replace function public.bloc_room_ok(p_room text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.blocs b
    where 'bloc_' || b.id = p_room
      and b.committee = public.my_committee()
      and (public.is_chair()
           or exists (select 1 from public.bloc_members m where m.bloc_id = b.id and m.user_id = auth.uid()))
  );
$$;

-- DM rooms are dm_<user id>_<user id>; both people must exist and share a committee.
create or replace function public.dm_room_ok(p_room text) returns boolean
language sql stable security definer set search_path = public as $$
  select split_part(p_room, '_', 4) = ''
     and auth.uid()::text in (split_part(p_room, '_', 2), split_part(p_room, '_', 3))
     and exists (
       select 1 from public.users a join public.users b on a.committee = b.committee
       where a.id::text = split_part(p_room, '_', 2) and b.id::text = split_part(p_room, '_', 3)
     );
$$;

-- Who may add whom to a bloc: the bloc must be in your committee, you must have
-- made it or already be in it, and the person added must be in that committee.
alter table public.blocs add column if not exists created_by uuid default auth.uid() references public.users(id) on delete set null;

create or replace function public.can_add_bloc_member(p_bloc integer, p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.blocs b
    where b.id = p_bloc
      and b.committee = public.my_committee()
      and (b.created_by = auth.uid()
           or exists (select 1 from public.bloc_members m where m.bloc_id = b.id and m.user_id = auth.uid()))
      and exists (select 1 from public.users u where u.id = p_user and u.committee = b.committee)
  );
$$;

grant execute on function public.bloc_room_ok(text), public.dm_room_ok(text), public.can_add_bloc_member(integer, uuid) to authenticated;

-- ── blocs ──
drop policy if exists "insert blocs" on public.blocs;
drop policy if exists "create blocs in your committee" on public.blocs;
create policy "create blocs in your committee" on public.blocs for insert to authenticated
  with check (committee = public.my_committee() and created_by = auth.uid());

-- ── bloc members ──
drop policy if exists "insert bloc members" on public.bloc_members;
drop policy if exists "add bloc members from your committee" on public.bloc_members;
create policy "add bloc members from your committee" on public.bloc_members for insert to authenticated
  with check (public.can_add_bloc_member(bloc_id, user_id));

drop policy if exists "read bloc members" on public.bloc_members;
drop policy if exists "read your committee's bloc members" on public.bloc_members;
create policy "read your committee's bloc members" on public.bloc_members for select to authenticated
  using (public.is_admin() or exists (select 1 from public.blocs b where b.id = bloc_id and b.committee = public.my_committee()));

-- ── messages: sending ──
drop policy if exists "Authenticated users can send messages" on public.messages;
drop policy if exists "insert own messages" on public.messages;
drop policy if exists "Only admins can post announcements" on public.messages;
drop policy if exists "send to your own rooms" on public.messages;
create policy "send to your own rooms" on public.messages for insert to authenticated
  with check (
    sender_id = auth.uid() and (
      (recipient_group = '__announcements__' and public.is_admin())
      or (recipient_group <> '__announcements__' and (
            public.is_admin()
            or recipient_group = public.my_committee()
            or (recipient_group like 'bloc\_%' and public.bloc_room_ok(recipient_group))
            or (recipient_group like 'dm\_%' and public.dm_room_ok(recipient_group))
         ))
    )
  );

-- ── messages: reading ──
-- "Committee and bloc members can read messages" (committee room, your blocs,
-- chairs' committee blocs, your DMs) and "Everyone can read announcements" stay.
-- This one let anyone read every bloc in every committee:
drop policy if exists "read relevant messages" on public.messages;
