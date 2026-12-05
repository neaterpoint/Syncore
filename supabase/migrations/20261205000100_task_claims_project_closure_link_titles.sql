begin;

alter table public.project
    add column if not exists closed_at timestamptz;

do $$
begin
    if exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'link'
          and column_name = 'source_platform'
    ) and not exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'link'
          and column_name = 'title'
    ) then
        alter table public.link rename column source_platform to title;
    elsif not exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'link'
          and column_name = 'title'
    ) then
        alter table public.link add column title varchar(200);
    end if;

    if exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'link'
          and column_name = 'lid'
    ) and not exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'link'
          and column_name = 'id'
    ) then
        alter table public.link rename column lid to id;
    end if;
end;
$$;

do $$
begin
    if exists (
        select 1
        from information_schema.columns
        where table_schema = 'public'
          and table_name = 'link'
          and column_name = 'source_platform'
    ) then
        execute $migration$
            update public.link
            set title = coalesce(nullif(btrim(title), ''), nullif(btrim(source_platform), ''))
            where title is null or btrim(title) = ''
        $migration$;

        alter table public.link drop column source_platform;
    end if;
end;
$$;

update public.link
set title = left(
    coalesce(
        nullif(btrim(title), ''),
        nullif(split_part(split_part(regexp_replace(url, '^https?://', '', 'i'), '/', 1), '?', 1), ''),
        'Resource'
    ),
    200
)
where title is null or btrim(title) = '';

alter table public.link
    alter column title type varchar(200),
    alter column title set not null;

do $$
begin
    if not exists (
        select 1
        from pg_constraint
        where conrelid = 'public.link'::regclass
          and conname = 'link_title_length_check'
    ) then
        alter table public.link
            add constraint link_title_length_check
            check (length(btrim(title)) between 1 and 200);
    end if;
end;
$$;

alter table public.project enable row level security;
alter table public.project_member enable row level security;
alter table public.link enable row level security;
alter table public.task enable row level security;

drop policy if exists "Owners can update their projects" on public.project;
create policy "Owners can update open projects"
    on public.project for update to authenticated
    using (
        closed_at is null
        and public.has_project_role(pid, array['owner'])
    )
    with check (
        closed_at is null
        and public.has_project_role(pid, array['owner'])
    );

drop policy if exists "Owners can delete their projects" on public.project;
create policy "Owners can delete open projects"
    on public.project for delete to authenticated
    using (
        closed_at is null
        and public.has_project_role(pid, array['owner'])
    );

drop policy if exists "Users can leave projects and admins can remove members" on public.project_member;
create policy "Users can leave open projects and admins can remove members"
    on public.project_member for delete to authenticated
    using (
        exists (
            select 1
            from public.project
            where project.pid = project_member.pid
              and project.closed_at is null
        )
        and (
            (uid = auth.uid() and role <> 'owner')
            or (uid <> auth.uid() and public.has_project_role(pid, array['owner', 'admin']))
        )
    );

drop policy if exists "Members can add project links" on public.link;
create policy "Members can add links to open projects"
    on public.link for insert to authenticated
    with check (
        created_by_uid = auth.uid()
        and public.is_project_member(pid)
        and exists (
            select 1 from public.project
            where project.pid = link.pid and project.closed_at is null
        )
    );

drop policy if exists "Authors and admins can update project links" on public.link;
create policy "Authors and admins can update links in open projects"
    on public.link for update to authenticated
    using (
        (created_by_uid = auth.uid()
         or public.has_project_role(pid, array['owner', 'admin']))
        and exists (
            select 1 from public.project
            where project.pid = link.pid and project.closed_at is null
        )
    )
    with check (
        public.is_project_member(pid)
        and exists (
            select 1 from public.project
            where project.pid = link.pid and project.closed_at is null
        )
    );

drop policy if exists "Authors and admins can delete project links" on public.link;
create policy "Authors and admins can delete links in open projects"
    on public.link for delete to authenticated
    using (
        (created_by_uid = auth.uid()
         or public.has_project_role(pid, array['owner', 'admin']))
        and exists (
            select 1 from public.project
            where project.pid = link.pid and project.closed_at is null
        )
    );

drop policy if exists "Members can create project tasks" on public.task;
create policy "Members can create tasks in open projects"
    on public.task for insert to authenticated
    with check (
        created_by_uid = auth.uid()
        and public.is_project_member(pid)
        and exists (
            select 1 from public.project
            where project.pid = task.pid and project.closed_at is null
        )
    );

drop policy if exists "Members can update project tasks" on public.task;
create policy "Assignees can update their tasks in open projects"
    on public.task for update to authenticated
    using (
        assigned_uid = auth.uid()
        and exists (
            select 1 from public.project
            where project.pid = task.pid and project.closed_at is null
        )
    )
    with check (
        assigned_uid = auth.uid()
        and exists (
            select 1 from public.project
            where project.pid = task.pid and project.closed_at is null
        )
    );

drop policy if exists "Creators and admins can delete project tasks" on public.task;
create policy "Assignees can delete tasks in open projects"
    on public.task for delete to authenticated
    using (
        exists (
            select 1 from public.project
            where project.pid = task.pid and project.closed_at is null
        )
        and (
            assigned_uid = auth.uid()
            or (assigned_uid is null and created_by_uid = auth.uid())
        )
    );

revoke update (title, description, due_at, assigned_uid) on public.task from authenticated;
grant update (url, title) on public.link to authenticated;

create or replace function public.claim_project_task(target_pid uuid, target_tid uuid)
returns boolean
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
    if auth.uid() is null or not public.is_project_member(target_pid) then
        raise exception 'You must be a project member to claim a task.';
    end if;

    update public.task
    set assigned_uid = auth.uid()
    where pid = target_pid
      and tid = target_tid
      and assigned_uid is null
      and status <> 'done'
      and exists (
          select 1 from public.project
          where project.pid = target_pid and project.closed_at is null
      );

    return found;
end;
$$;

create or replace function public.close_project(target_pid uuid)
returns timestamptz
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    project_closed_at timestamptz;
begin
    if auth.uid() is null
       or not (
           exists (
               select 1 from public.project
               where pid = target_pid and owner_uid = auth.uid()
           )
           or public.has_project_role(target_pid, array['admin'])
       ) then
        raise exception 'Only a project owner or admin can close this project.';
    end if;

    update public.project
    set closed_at = coalesce(closed_at, now())
    where pid = target_pid
    returning closed_at into project_closed_at;

    if project_closed_at is null then
        raise exception 'The project could not be found.';
    end if;

    return project_closed_at;
end;
$$;

create or replace function public.create_project_invite(
    target_pid uuid,
    invite_expires_at timestamptz default null
)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    invite_code text;
begin
    if auth.uid() is null
       or not public.has_project_role(target_pid, array['owner', 'admin']) then
        raise exception 'Only project owners and admins can create invite codes.';
    end if;

    if exists (
        select 1 from public.project
        where pid = target_pid and closed_at is not null
    ) then
        raise exception 'Closed projects cannot create invite codes.';
    end if;

    if invite_expires_at is not null and invite_expires_at <= now() then
        raise exception 'Invite expiration must be in the future.';
    end if;

    invite_code := upper(encode(extensions.gen_random_bytes(24), 'hex'));

    insert into public.project_invite (pid, code_hash, expires_at)
    values (
        target_pid,
        encode(extensions.digest(convert_to(lower(invite_code), 'UTF8'), 'sha256'), 'hex'),
        invite_expires_at
    );

    return invite_code;
end;
$$;

create or replace function public.join_project_with_invite(
    invite_code text,
    member_nickname text
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
    current_uid uuid := auth.uid();
    target_pid uuid;
begin
    if current_uid is null then
        raise exception 'Sign in is required to join a project.';
    end if;

    if invite_code is null or length(btrim(invite_code)) < 16 then
        raise exception 'The invite code is invalid or expired.';
    end if;

    if member_nickname is null or length(btrim(member_nickname)) not between 1 and 80 then
        raise exception 'Project nickname must be between 1 and 80 characters.';
    end if;

    select invite.pid into target_pid
    from public.project_invite as invite
    join public.project as project on project.pid = invite.pid
    where invite.code_hash = encode(
              extensions.digest(convert_to(lower(btrim(invite_code)), 'UTF8'), 'sha256'),
              'hex'
          )
      and invite.revoked_at is null
      and (invite.expires_at is null or invite.expires_at > now())
      and project.closed_at is null
    limit 1
    for update of invite;

    if target_pid is null then
        raise exception 'The invite code is invalid or expired.';
    end if;

    insert into public.project_member (pid, uid, nickname, role)
    values (target_pid, current_uid, btrim(member_nickname), 'member')
    on conflict (pid, uid) do update
        set nickname = excluded.nickname;

    return target_pid;
end;
$$;

revoke all on function public.claim_project_task(uuid, uuid) from public, anon;
revoke all on function public.close_project(uuid) from public, anon;
grant execute on function public.claim_project_task(uuid, uuid) to authenticated;
grant execute on function public.close_project(uuid) to authenticated;
grant execute on function public.create_project_invite(uuid, timestamptz) to authenticated;
grant execute on function public.join_project_with_invite(text, text) to authenticated;

commit;
