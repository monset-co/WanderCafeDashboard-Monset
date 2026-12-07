-- Menu photos, edited from Inventory › Details and shown on the website's menu.
--   * products.image_path: the photo's file in the public menu-photos bucket, e.g. 'nw01-m4x2k9a.webp'.
--     Its thumbnail sits beside it as 'nw01-m4x2k9a-sm.webp'. Every upload gets a new name, so the
--     website can cache a photo forever. null = no uploaded photo (the website uses its built-in one).
--   * the dashboard shrinks photos in the browser before upload (≤ 800 px, plus a 256 px thumbnail),
--     so each one is tens of KB, not the phone's full-size original.
--   * anyone can view (the website menu); only managers and admins can upload, replace or remove.
--   * photo changes appear in the item's History like other edits.

alter table public.products add column if not exists image_path text;
alter table public.products drop constraint if exists products_image_path_check;
alter table public.products add constraint products_image_path_check
  check (image_path is null or image_path ~ '^[a-z0-9-]+\.(webp|jpg)$');
grant update (image_path) on public.products to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('menu-photos', 'menu-photos', true, 1048576, array['image/webp', 'image/jpeg'])
on conflict (id) do update set public = true, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Managers read menu photos" on storage.objects;
drop policy if exists "Managers add menu photos" on storage.objects;
drop policy if exists "Managers change menu photos" on storage.objects;
drop policy if exists "Managers remove menu photos" on storage.objects;
create policy "Managers read menu photos" on storage.objects
  for select to authenticated using (bucket_id = 'menu-photos' and public.is_manager());
create policy "Managers add menu photos" on storage.objects
  for insert to authenticated with check (bucket_id = 'menu-photos' and public.is_manager());
create policy "Managers change menu photos" on storage.objects
  for update to authenticated using (bucket_id = 'menu-photos' and public.is_manager())
  with check (bucket_id = 'menu-photos' and public.is_manager());
create policy "Managers remove menu photos" on storage.objects
  for delete to authenticated using (bucket_id = 'menu-photos' and public.is_manager());

-- log photo changes in the item's History
create or replace function public.log_product_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  f text;
begin
  if tg_op = 'INSERT' then
    insert into public.product_changes (product_id, field, new_value, changed_by)
    values (new.id, 'created', new.name, auth.uid());
    return new;
  end if;
  foreach f in array array['name', 'code', 'category', 'kind', 'unit', 'unit_cost', 'selling_price', 'reorder_level', 'is_active', 'image_path'] loop
    if (to_jsonb(old) ->> f) is distinct from (to_jsonb(new) ->> f) then
      insert into public.product_changes (product_id, field, old_value, new_value, changed_by)
      values (new.id, f, to_jsonb(old) ->> f, to_jsonb(new) ->> f, auth.uid());
    end if;
  end loop;
  return new;
end $$;

notify pgrst, 'reload schema';
