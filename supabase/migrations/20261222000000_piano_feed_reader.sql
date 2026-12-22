do $$
begin
    if not exists (select from pg_roles where rolname = 'piano_feed_reader') then
        create role piano_feed_reader nologin noinherit;
    end if;
end;
$$;

create schema midi_feed;
revoke all on schema midi_feed from public;

-- Set this single row when provisioning the feed login for a project.
create table midi_feed.source (
    singleton boolean primary key default true check (singleton),
    owner_id uuid not null references auth.users(id),
    source_id uuid not null
);

create view midi_feed.sessions with (security_barrier = true) as
select session.id, session.first_ns, session.last_ns
from public.midi_sessions as session
join midi_feed.source using (owner_id, source_id);

create view midi_feed.events with (security_barrier = true) as
select event.id, event.session_id, event.connection_id, event.received_ns,
    event.type, event.channel, event.note, event.velocity, event.controller, event.value
from public.midi_events as event
join midi_feed.source using (owner_id, source_id);

revoke all on midi_feed.source, midi_feed.sessions, midi_feed.events from public;
grant usage on schema midi_feed to piano_feed_reader;
grant select on midi_feed.sessions, midi_feed.events to piano_feed_reader;

alter role piano_feed_reader set default_transaction_read_only = on;
alter role piano_feed_reader set statement_timeout = '5s';
