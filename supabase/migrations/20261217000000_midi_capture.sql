create table public.midi_sessions (
    owner_id uuid not null references auth.users(id),
    source_id uuid not null,
    id bigint not null,
    device text not null,
    first_ns bigint not null,
    last_ns bigint not null check (last_ns >= first_ns),
    primary key (owner_id, source_id, id)
);

create table public.midi_connections (
    owner_id uuid not null references auth.users(id),
    source_id uuid not null,
    id bigint not null,
    device text not null,
    endpoint_uid integer,
    opened_ns bigint not null,
    closed_ns bigint,
    end_reason text,
    primary key (owner_id, source_id, id)
);

create table public.midi_events (
    owner_id uuid not null,
    source_id uuid not null,
    id bigint not null,
    session_id bigint not null,
    connection_id bigint not null,
    received_ns bigint not null,
    raw bytea not null,
    type text not null,
    channel integer,
    note integer,
    velocity integer,
    controller integer,
    value integer,
    primary key (owner_id, source_id, id),
    foreign key (owner_id, source_id, session_id)
        references public.midi_sessions (owner_id, source_id, id),
    foreign key (owner_id, source_id, connection_id)
        references public.midi_connections (owner_id, source_id, id)
);

create index midi_events_session on public.midi_events (owner_id, source_id, session_id, id);

alter table public.midi_sessions enable row level security;
alter table public.midi_connections enable row level security;
alter table public.midi_events enable row level security;

revoke all on public.midi_sessions, public.midi_connections, public.midi_events
    from public, anon, authenticated, service_role;
grant select on public.midi_sessions, public.midi_connections, public.midi_events
    to authenticated;
grant select, insert, update on public.midi_sessions, public.midi_connections, public.midi_events
    to service_role;

create policy read_own_midi_sessions on public.midi_sessions
    for select to authenticated using (owner_id = (select auth.uid()));
create policy read_own_midi_connections on public.midi_connections
    for select to authenticated using (owner_id = (select auth.uid()));
create policy read_own_midi_events on public.midi_events
    for select to authenticated using (owner_id = (select auth.uid()));

create function public.ingest_midi_batch(
    p_owner uuid, p_source uuid, p_session jsonb, p_connections jsonb, p_events jsonb
)
returns integer
language plpgsql
security invoker
set search_path = ''
as $$
declare
    session_id bigint := (p_session->>'id')::bigint;
    batch_size integer := jsonb_array_length(p_events);
begin
    if session_id is null or batch_size is null or batch_size not between 1 and 500
        or jsonb_array_length(p_connections) not between 1 and batch_size then
        raise exception 'Invalid MIDI batch';
    end if;

    insert into public.midi_sessions as current_session
        (owner_id, source_id, id, device, first_ns, last_ns)
    values (p_owner, p_source, session_id, p_session->>'device',
            (p_session->>'first_ns')::bigint, (p_session->>'last_ns')::bigint)
    on conflict (owner_id, source_id, id) do update
        set first_ns = least(current_session.first_ns, excluded.first_ns),
            last_ns = greatest(current_session.last_ns, excluded.last_ns);

    insert into public.midi_connections as current_connection
        (owner_id, source_id, id, device, endpoint_uid, opened_ns, closed_ns, end_reason)
    select p_owner, p_source, id, device, endpoint_uid, opened_ns, closed_ns, end_reason
    from jsonb_to_recordset(p_connections) as c(
        id bigint, device text, endpoint_uid integer, opened_ns bigint, closed_ns bigint, end_reason text
    )
    on conflict (owner_id, source_id, id) do update
        set closed_ns = coalesce(current_connection.closed_ns, excluded.closed_ns),
            end_reason = coalesce(current_connection.end_reason, excluded.end_reason);

    insert into public.midi_events
        (owner_id, source_id, id, session_id, connection_id, received_ns,
         raw, type, channel, note, velocity, controller, value)
    select p_owner, p_source, id, session_id, connection_id, received_ns,
           decode(raw_hex, 'hex'), type, channel, note, velocity, controller, value
    from jsonb_to_recordset(p_events) as e(
        id bigint, connection_id bigint, received_ns bigint, raw_hex text, type text,
        channel integer, note integer, velocity integer, controller integer, value integer
    )
    on conflict (owner_id, source_id, id) do nothing;

    return batch_size;
end;
$$;

revoke execute on function public.ingest_midi_batch(uuid, uuid, jsonb, jsonb, jsonb)
    from public, anon, authenticated;
grant execute on function public.ingest_midi_batch(uuid, uuid, jsonb, jsonb, jsonb)
    to service_role;
