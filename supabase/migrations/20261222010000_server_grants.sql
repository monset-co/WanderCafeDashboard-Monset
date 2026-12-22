-- The dashboard's own server routes (/api/notify, /api/staff) use the service key, but this project doesn't
-- auto-grant tables to it: role lookups failed as "No access", so no push was ever sent and no login could
-- be added. Only what those routes use. Run once in Supabase > SQL Editor. Safe to run again.
grant usage on schema public to service_role;
grant select on public.profiles, public.announcements, public.push_subscriptions to service_role;
grant update (full_name, role) on public.profiles to service_role;
grant delete on public.push_subscriptions to service_role;

notify pgrst, 'reload schema';
