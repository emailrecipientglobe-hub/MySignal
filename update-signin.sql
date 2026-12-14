-- My Signal database update v5: let everyone who already signed up sign in.
-- Run once in Supabase → SQL Editor, after turning off "Confirm email".
-- 1) Marks existing accounts as confirmed (turning the setting off does not do this for accounts made before).
update auth.users set email_confirmed_at = now()
where email_confirmed_at is null and email is not null;
-- 2) Makes sure every account has a profile (name) and settings row.
insert into public.profiles (id, name, role)
select u.id, left(coalesce(nullif(trim(u.raw_user_meta_data->>'name'), ''), split_part(u.email, '@', 1), 'Member'), 40), 'member'
from auth.users u where not exists (select 1 from public.profiles p where p.id = u.id)
on conflict (id) do nothing;
insert into public.user_settings (user_id)
select p.id from public.profiles p where not exists (select 1 from public.user_settings s where s.user_id = p.id)
on conflict do nothing;
