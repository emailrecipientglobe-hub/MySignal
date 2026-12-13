-- My Signal update: YouTube videos, Deeper Dive and YouTube sign-in (version 2)
-- Run in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.

create extension if not exists http with schema extensions;

create table if not exists private.yt_cache (k text primary key, data jsonb not null, at timestamptz not null default now());
create table if not exists private.yt_usage (day date primary key, searches int not null default 0, units int not null default 0);

-- Save or remove the YouTube key (administrators only). The key stays in the private schema.
create or replace function public.set_youtube_key(new_key text) returns void
language plpgsql security definer set search_path = public, private as $$
begin
  if not public.is_admin() then raise exception 'Administrator permission required'; end if;
  if coalesce(trim(new_key), '') = '' then delete from private.config where k = 'youtube_key';
  else insert into private.config (k, v) values ('youtube_key', trim(new_key)) on conflict (k) do update set v = excluded.v;
  end if;
  delete from private.yt_cache where true;
end $$;

-- Save or remove the Google sign-in client ID used for "Connect YouTube" (administrators only).
-- A client ID is public by design: it is shown to every visitor's browser.
create or replace function public.set_google_client(new_id text) returns void
language plpgsql security definer set search_path = public, private as $$
begin
  if not public.is_admin() then raise exception 'Administrator permission required'; end if;
  if coalesce(trim(new_id), '') = '' then delete from private.config where k = 'google_client_id';
  elsif trim(new_id) !~ '^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$' then raise exception 'That doesn''t look like a Google client ID. It ends with .apps.googleusercontent.com';
  else insert into private.config (k, v) values ('google_client_id', trim(new_id)) on conflict (k) do update set v = excluded.v;
  end if;
end $$;

-- Is YouTube connected? Administrators also see today's usage.
create or replace function public.yt_status() returns jsonb
language plpgsql security definer set search_path = public, private as $$
declare u private.yt_usage;
begin
  select * into u from private.yt_usage where day = (now() at time zone 'America/Los_Angeles')::date;
  return jsonb_build_object(
    'v', 2,
    'configured', exists (select 1 from private.config where k = 'youtube_key'),
    'client_id', (select v from private.config where k = 'google_client_id'),
    'searches_today', case when public.is_admin() then coalesce(u.searches, 0) end,
    'daily_limit', 90);
end $$;

-- One call to the YouTube Data API, with a daily cap (search calls have their own limit of 100 a day).
create or replace function private.yt_get(p_path text, p_params text, p_search boolean) returns jsonb
language plpgsql security definer set search_path = public, private, extensions as $$
declare
  v_key text;
  v_day date := (now() at time zone 'America/Los_Angeles')::date;
  u private.yt_usage;
  r extensions.http_response;
begin
  select v into v_key from private.config where k = 'youtube_key';
  if v_key is null then raise exception 'YouTube is not connected yet'; end if;
  insert into private.yt_usage (day) values (v_day) on conflict (day) do nothing;
  select * into u from private.yt_usage where day = v_day for update;
  if (p_search and u.searches >= 90) or u.units >= 9000 then
    raise exception 'Video search has reached today''s limit. Please try again tomorrow.';
  end if;
  update private.yt_usage
     set searches = searches + case when p_search then 1 else 0 end,
         units = units + case when p_search then 0 else 1 end
   where day = v_day;
  r := extensions.http_get('https://www.googleapis.com/youtube/v3/' || p_path || '?' || p_params || '&key=' || extensions.urlencode(v_key));
  if r.status <> 200 then raise exception 'YouTube could not answer right now (error %)', r.status; end if;
  return r.content::jsonb;
end $$;

-- Details (category, channel, views, likes) for videos, 50 at a time
create or replace function private.yt_videos(p_ids text[]) returns jsonb
language plpgsql security definer set search_path = public, private as $$
declare j jsonb; v_all jsonb := '[]'::jsonb; i int := 1; n int := coalesce(array_length(p_ids, 1), 0);
begin
  while i <= n loop
    j := private.yt_get('videos', 'part=snippet,statistics&maxResults=50&id=' || array_to_string(p_ids[i:least(i + 49, n)], ','), false);
    v_all := v_all || coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', it ->> 'id',
               'title', it -> 'snippet' ->> 'title',
               'channel', it -> 'snippet' ->> 'channelTitle',
               'channelId', it -> 'snippet' ->> 'channelId',
               'categoryId', it -> 'snippet' ->> 'categoryId',
               'thumb', it -> 'snippet' -> 'thumbnails' -> 'medium' ->> 'url',
               'published', it -> 'snippet' ->> 'publishedAt',
               'views', coalesce((it -> 'statistics' ->> 'viewCount')::bigint, 0),
               'likes', (it -> 'statistics' ->> 'likeCount')::bigint))
        from jsonb_array_elements(coalesce(j -> 'items', '[]'::jsonb)) it), '[]'::jsonb);
    i := i + 50;
  end loop;
  return v_all;
end $$;

-- Quick video results for a search (cached for 24 hours so the daily limit lasts)
create or replace function public.yt_search(q text) returns jsonb
language plpgsql security definer set search_path = public, private as $$
declare v_q text; v_k text; v_hit jsonb; j jsonb; v_ids text[]; v_items jsonb;
begin
  v_q := left(regexp_replace(trim(coalesce(q, '')), '\s+', ' ', 'g'), 80);
  if length(v_q) < 2 then return '[]'::jsonb; end if;
  v_k := 's2:' || lower(v_q);
  select c.data into v_hit from private.yt_cache c where c.k = v_k and c.at > now() - interval '24 hours';
  if v_hit is not null then return v_hit; end if;
  j := private.yt_get('search', 'part=id&type=video&maxResults=15&safeSearch=strict&q=' || extensions.urlencode(v_q), true);
  v_ids := array(select it -> 'id' ->> 'videoId' from jsonb_array_elements(coalesce(j -> 'items', '[]'::jsonb)) it
                 where it -> 'id' ->> 'videoId' is not null);
  v_items := private.yt_videos(v_ids);
  -- keep YouTube's relevance order
  select coalesce(jsonb_agg(x.v order by x.o), '[]'::jsonb) into v_items
    from (select v, array_position(v_ids, v ->> 'id') as o from jsonb_array_elements(v_items) v) x;
  insert into private.yt_cache (k, data) values (v_k, v_items)
  on conflict (k) do update set data = excluded.data, at = now();
  return v_items;
end $$;

-- Deeper Dive: search a few related questions and return every video found with its audience numbers.
-- The app then ranks them, filters topics and personalises them on the visitor's own device.
create or replace function public.yt_dive(q text) returns jsonb
language plpgsql security definer set search_path = public, private as $$
declare
  v_q text; v_k text; v_hit jsonb; v_topic text; v_queries text[]; v_one text;
  j jsonb; v_ids text[] := '{}'; v_items jsonb; v_out jsonb;
begin
  v_q := left(regexp_replace(trim(coalesce(q, '')), '\s+', ' ', 'g'), 80);
  if length(v_q) < 2 then raise exception 'Please type at least 2 letters'; end if;
  v_k := 'd2:' || lower(v_q);
  select c.data into v_hit from private.yt_cache c where c.k = v_k and c.at > now() - interval '24 hours';
  if v_hit is not null then return v_hit; end if;

  if v_q ~* '(youtube|channel)' then
    v_topic := trim(regexp_replace(v_q, '(youtube|channels?|videos?)', '', 'gi'));
    v_queries := array[
      'how to grow a ' || case when v_topic = '' then '' else v_topic || ' ' end || 'youtube channel',
      case when v_topic = '' then 'youtube' else v_topic || ' youtube' end || ' tips for beginners',
      v_q];
  else
    v_queries := array[v_q, v_q || ' explained', v_q || ' news'];
  end if;

  foreach v_one in array v_queries loop
    j := private.yt_get('search', 'part=id&type=video&maxResults=20&safeSearch=strict&q=' || extensions.urlencode(v_one), true);
    v_ids := v_ids || array(select it -> 'id' ->> 'videoId' from jsonb_array_elements(coalesce(j -> 'items', '[]'::jsonb)) it
                            where it -> 'id' ->> 'videoId' is not null);
  end loop;
  v_ids := array(select x from unnest(v_ids) with ordinality t(x, o) group by x order by min(o) limit 60);
  v_items := private.yt_videos(v_ids);
  v_out := jsonb_build_object('checked', jsonb_array_length(v_items), 'queries', to_jsonb(v_queries), 'items', v_items);

  insert into private.yt_cache (k, data) values (v_k, v_out)
  on conflict (k) do update set data = excluded.data, at = now();
  return v_out;
end $$;

revoke all on function public.set_youtube_key(text), public.set_google_client(text), public.yt_status(), public.yt_search(text), public.yt_dive(text) from public;
revoke all on function private.yt_get(text, text, boolean), private.yt_videos(text[]) from public, anon, authenticated;
grant execute on function public.set_youtube_key(text), public.set_google_client(text) to authenticated;
grant execute on function public.yt_status(), public.yt_search(text), public.yt_dive(text) to anon, authenticated;
