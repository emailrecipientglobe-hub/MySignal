-- My Signal update: Feedback (version 3)
-- Run in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.

create table if not exists public.feedback (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  author uuid references auth.users(id) on delete set null,
  kind text not null default 'idea' check (kind in ('idea','problem','praise','other')),
  body text not null check (char_length(body) between 3 and 1000),
  page text check (page is null or char_length(page) <= 60),
  status text not null default 'new' check (status in ('new','done'))
);
create index if not exists feedback_created_idx on public.feedback (created_at desc);
-- Row level security with no policies: nobody can read or write the table directly.
-- Visitors can only send feedback, and only administrators can read it, through the functions below.
alter table public.feedback enable row level security;
revoke all on table public.feedback from anon, authenticated;

create or replace function public.send_feedback(fb_kind text, fb_body text, fb_page text default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  b text := btrim(coalesce(fb_body, ''));
begin
  if fb_kind is null or fb_kind not in ('idea','problem','praise','other') then
    raise exception 'Please choose a type of feedback';
  end if;
  if char_length(b) < 3 then raise exception 'Please write a little more'; end if;
  if char_length(b) > 1000 then raise exception 'Please keep your feedback under 1000 characters'; end if;
  if auth.uid() is not null then
    if (select count(*) from public.feedback f where f.author = auth.uid() and f.created_at > now() - interval '1 hour') >= 5 then
      raise exception 'You have sent a lot of feedback recently. Please try again later.';
    end if;
  elsif (select count(*) from public.feedback f where f.author is null and f.created_at > now() - interval '1 hour') >= 30 then
    raise exception 'We are getting a lot of feedback right now. Please try again later.';
  end if;
  insert into public.feedback (author, kind, body, page) values (auth.uid(), fb_kind, b, left(fb_page, 60));
  return true;
end $$;

create or replace function public.list_feedback()
returns table (id bigint, created_at timestamptz, kind text, body text, page text, status text, author_name text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.is_admin() then raise exception 'Administrator permission required'; end if;
  return query
    select f.id, f.created_at, f.kind, f.body, f.page, f.status, p.name
    from public.feedback f left join public.profiles p on p.id = f.author
    order by f.created_at desc
    limit 300;
end $$;

create or replace function public.set_feedback_status(fb_id bigint, new_status text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Administrator permission required'; end if;
  if new_status not in ('new','done') then raise exception 'Unknown status'; end if;
  update public.feedback set status = new_status where id = fb_id;
end $$;

create or replace function public.delete_feedback(fb_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Administrator permission required'; end if;
  delete from public.feedback where id = fb_id;
end $$;

revoke all on function public.send_feedback(text, text, text), public.list_feedback(), public.set_feedback_status(bigint, text), public.delete_feedback(bigint) from public;
grant execute on function public.send_feedback(text, text, text) to anon, authenticated;
grant execute on function public.list_feedback(), public.set_feedback_status(bigint, text), public.delete_feedback(bigint) to authenticated;
