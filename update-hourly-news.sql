-- My Signal update: latest news every hour (version 4)
-- Run in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.
-- Each hourly check uses 4 GNews requests (96 a day, under the free plan's 100):
-- World, Technology and Business every hour, plus one country's local news in turn.

create or replace function private.fetch_news() returns int
language plpgsql security definer set search_path = public, private, extensions as $$
declare api_key text; r record; rid bigint; n int := 0; slot int := extract(hour from now() at time zone 'utc')::int % 4;
begin
  select v into api_key from private.config where k = 'gnews_key';
  if api_key is null or api_key = '' then return 0; end if;
  for r in
    select x.cat, x.q, x.region from (values
      ('Global', 'category=world', ''),
      ('Online', 'category=technology', ''),
      ('Work',   'category=business', '')) as x(cat, q, region)
    union all
    select 'Local', l.q, l.region from (values
      (0, 'category=nation&country=gb', 'United Kingdom'),
      (1, 'category=nation&country=us', 'United States'),
      (2, 'category=nation&country=sa', 'Saudi Arabia'),
      (3, 'category=nation&country=au', 'Australia')) as l(i, q, region)
    where l.i = slot
  loop
    rid := net.http_get(
      url := 'https://gnews.io/api/v4/top-headlines?lang=en&max=10&' || r.q || '&apikey=' || api_key,
      timeout_milliseconds := 15000);
    insert into private.news_requests (id, cat, region) values (rid, r.cat, r.region) on conflict do nothing;
    n := n + 1;
  end loop;
  insert into private.config (k, v) values ('last_fetch', now()::text) on conflict (k) do update set v = excluded.v;
  return n;
end $$;

create or replace function public.news_status() returns jsonb
language plpgsql security definer set search_path = public, private as $$
begin
  if not public.is_admin() then raise exception 'Administrator permission required'; end if;
  return jsonb_build_object(
    'configured', exists (select 1 from private.config where k = 'gnews_key'),
    'last_fetch', (select v from private.config where k = 'last_fetch'),
    'last_added', (select v from private.config where k = 'last_added'),
    'last_error', (select v from private.config where k = 'last_error'),
    'schedule', 'hourly');
end $$;

revoke all on function private.fetch_news() from public, anon, authenticated;
revoke all on function public.news_status() from public, anon;
grant execute on function public.news_status() to authenticated;

-- Check for news every hour, at 7 minutes past
select cron.schedule('er-fetch-news', '7 * * * *', 'select private.fetch_news()');
