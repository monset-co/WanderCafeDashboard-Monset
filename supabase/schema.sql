-- =====================================================================
-- Wander Cafe + B&B dashboard  |  Supabase schema
-- Paste the whole file into Supabase › SQL Editor › New query › Run.
-- Safe to run again. Reports group by Manila calendar days.
--
-- Modeled on CourageD POS (register, sales log, inventory, analytics) and
-- Sermon on the Mount (bookings). Money:
--   POS (products, sales)  numeric pesos, e.g. 129.00
--   rooms.rate             whole pesos per night
--   bookings               integer centavos (total, deposit, paid), the
--                          same as the website's PayMongo checkout
-- =====================================================================

create extension if not exists pgcrypto;
create extension if not exists btree_gist;

-- ---------------------------------------------------------------------
-- 1. STAFF: one profile per login, with a role.
--   admin    everything, plus staff accounts
--   manager  sales log + voids, analytics, products and prices, rooms,
--            and any booking change
--   staff    register, own receipts, stock in/out/counts, bookings
--            (add, confirm, check in/out, take payments)
--   inactive no access (new sign-ups, people who left)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text,
  role        text not null default 'inactive' check (role in ('admin', 'manager', 'staff', 'inactive')),
  created_at  timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, full_name)
  values (new.id, coalesce(new.raw_user_meta_data->>'full_name', new.email))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

create or replace function public.my_role()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.profiles where id = auth.uid()), 'inactive')
$$;
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() = 'admin'
$$;
create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() in ('admin', 'manager')
$$;
create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public as $$
  select public.my_role() in ('admin', 'manager', 'staff')
$$;
-- The website's server (service key). It has no login, so it is never "staff"; see section 12.
create or replace function public.is_service()
returns boolean language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'service_role'
$$;

-- Never lose the last admin.
create or replace function public.keep_one_admin()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.role = 'admin' and new.role <> 'admin'
     and not exists (select 1 from public.profiles where role = 'admin' and id <> old.id) then
    raise exception 'There must always be at least one admin';
  end if;
  return new;
end $$;
drop trigger if exists profiles_keep_one_admin on public.profiles;
create trigger profiles_keep_one_admin
  before update of role on public.profiles
  for each row execute function public.keep_one_admin();

-- Admin only: everyone with their login email and last sign-in (emails live in auth.users).
create or replace function public.staff_list()
returns table (id uuid, email text, full_name text, role text, created_at timestamptz, last_sign_in_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then
    raise exception 'Only an admin can manage staff';
  end if;
  return query
    select p.id, u.email::text, p.full_name, p.role, p.created_at, u.last_sign_in_at
      from public.profiles p
      join auth.users u on u.id = p.id
     order by case p.role when 'admin' then 0 when 'manager' then 1 when 'staff' then 2 else 3 end, p.full_name;
end $$;

-- ---------------------------------------------------------------------
-- 2. PRODUCTS
--   made    menu item made to order: sold, no stock count
--   good    bought ready to sell (bottled drinks, snacks): sold and counted
--   supply  ingredients and packaging (beans, milk, cups): counted, never sold
-- unit_cost of a made item is its estimated food cost, for gross profit.
-- ---------------------------------------------------------------------
create table if not exists public.products (
  id             uuid primary key default gen_random_uuid(),
  code           text not null unique,
  name           text not null check (length(trim(name)) > 0),
  category       text not null default 'Other',
  kind           text not null default 'made' check (kind in ('made', 'good', 'supply')),
  unit           text not null default 'pc',              -- pc, kg, L, pack…
  unit_cost      numeric(10,2) not null default 0 check (unit_cost >= 0),
  selling_price  numeric(10,2) not null default 0 check (selling_price >= 0),
  stock_qty      numeric(12,2) not null default 0,        -- only moves through stock_movements
  reorder_level  numeric(12,2) not null default 0,
  is_active      boolean not null default true,           -- hide instead of delete
  sort           integer not null default 0,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
-- the menu photo in the public menu-photos bucket (thumbnail beside it as <name>-sm.<ext>); section 12
alter table public.products add column if not exists image_path text;
alter table public.products drop constraint if exists products_image_path_check;
alter table public.products add constraint products_image_path_check
  check (image_path is null or image_path ~ '^[a-z0-9-]+\.(webp|jpg)$');

create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists products_updated_at on public.products;
create trigger products_updated_at
  before update on public.products
  for each row execute function public.set_updated_at();

-- Every change to a product, with who and when. Written only by the trigger.
create table if not exists public.product_changes (
  id          bigint generated always as identity primary key,
  product_id  uuid not null references public.products(id) on delete cascade,
  field       text not null,
  old_value   text,
  new_value   text,
  changed_by  uuid references auth.users(id),
  changed_at  timestamptz not null default now()
);
create index if not exists product_changes_prod_idx on public.product_changes (product_id, changed_at desc);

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
drop trigger if exists products_log_change on public.products;
create trigger products_log_change
  after insert or update on public.products
  for each row execute function public.log_product_change();

-- ---------------------------------------------------------------------
-- 3. SALES: one row per receipt, one sale_items row per line.
-- Prices and costs are copied onto the line at the moment of sale, so a
-- later price change never rewrites old reports.
-- ---------------------------------------------------------------------
create table if not exists public.sales (
  id               uuid primary key default gen_random_uuid(),
  sale_no          bigint generated always as identity unique,
  sold_at          timestamptz not null default now(),
  payment_method   text not null default 'cash'
                   check (payment_method in ('cash', 'gcash', 'maya', 'card', 'bank_transfer', 'other')),
  payment_ref      text,                                  -- GCash: last 4 digits of the reference
  subtotal         numeric(10,2) not null default 0 check (subtotal >= 0),
  discount         numeric(10,2) not null default 0 check (discount >= 0),
  total            numeric(10,2) not null default 0 check (total >= 0),
  amount_tendered  numeric(10,2),
  change_due       numeric(10,2),
  customer_name    text,
  note             text,
  status           text not null default 'completed' check (status in ('completed', 'voided')),
  voided_at        timestamptz,
  voided_by        uuid references auth.users(id),
  void_reason      text,
  staff_id         uuid references auth.users(id) default auth.uid(),
  client_ref       uuid unique,                           -- one per checkout: a retry never doubles a sale
  created_at       timestamptz not null default now()
);

-- How the order leaves the counter, and where the kitchen is with it. Orders with anything made to
-- order start 'preparing'; bottled goods only are 'completed' at once. Older sales count as completed.
alter table public.sales add column if not exists order_type   text not null default 'dine_in';
alter table public.sales add column if not exists order_status text not null default 'completed';
alter table public.sales add column if not exists completed_at timestamptz;
alter table public.sales add column if not exists completed_by uuid references auth.users(id);
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'sales_order_type_check') then
    alter table public.sales add constraint sales_order_type_check check (order_type in ('dine_in', 'take_out', 'delivery'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'sales_order_status_check') then
    alter table public.sales add constraint sales_order_status_check check (order_status in ('preparing', 'completed'));
  end if;
end $$;
create index if not exists sales_open_orders_idx on public.sales (order_status, sold_at);
-- Website pre-orders (section 12): where the sale came from, its WDO- ref, and when it's wanted.
alter table public.sales add column if not exists source   text not null default 'register';
alter table public.sales add column if not exists web_ref  text unique;
alter table public.sales add column if not exists ready_at timestamptz;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'sales_source_check') then
    alter table public.sales add constraint sales_source_check check (source in ('register', 'web'));
  end if;
end $$;

create table if not exists public.sale_items (
  id            uuid primary key default gen_random_uuid(),
  sale_id       uuid not null references public.sales(id) on delete cascade,
  product_id    uuid not null references public.products(id) on delete restrict,
  product_code  text not null,
  product_name  text not null,
  qty           integer not null check (qty > 0),
  unit_price    numeric(10,2) not null,
  unit_cost     numeric(10,2) not null,
  line_total    numeric(12,2) generated always as (qty * unit_price) stored,
  line_cost     numeric(12,2) generated always as (qty * unit_cost) stored,
  line_profit   numeric(12,2) generated always as (qty * (unit_price - unit_cost)) stored
);

-- ---------------------------------------------------------------------
-- 4. STOCK MOVEMENTS: every change to stock, signed by who made it.
--   purchase / void   stock in (positive)
--   sale / spoilage   stock out (negative)
--   adjustment        a shelf count's difference (set_stock_count only)
-- ---------------------------------------------------------------------
create table if not exists public.stock_movements (
  id             uuid primary key default gen_random_uuid(),
  product_id     uuid not null references public.products(id) on delete restrict,
  movement_type  text not null check (movement_type in ('purchase', 'sale', 'void', 'spoilage', 'adjustment')),
  qty            numeric(12,2) not null check (qty <> 0),
  unit_cost      numeric(10,2),
  supplier       text,
  note           text,
  sale_id        uuid references public.sales(id) on delete set null,
  created_by     uuid references auth.users(id) default auth.uid(),
  occurred_at    timestamptz not null default now(),
  constraint movement_direction check (
       (movement_type in ('purchase', 'void') and qty > 0)
    or (movement_type in ('sale', 'spoilage') and qty < 0)
    or (movement_type = 'adjustment')
  )
);

-- Keeps products.stock_qty in step. A delivery with a cost also sets the latest buying price.
create or replace function public.apply_stock_movement()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.products
     set stock_qty = stock_qty + new.qty,
         unit_cost = case when new.movement_type = 'purchase' and new.unit_cost is not null then new.unit_cost else unit_cost end
   where id = new.product_id and kind in ('good', 'supply');
  return new;
end $$;
drop trigger if exists stock_movements_apply on public.stock_movements;
create trigger stock_movements_apply
  after insert on public.stock_movements
  for each row execute function public.apply_stock_movement();

create index if not exists sales_sold_at_idx        on public.sales (sold_at);
create index if not exists sales_staff_idx          on public.sales (staff_id, sold_at);
create index if not exists sale_items_sale_idx      on public.sale_items (sale_id);
create index if not exists sale_items_product_idx   on public.sale_items (product_id);
create index if not exists stock_movements_prod_idx on public.stock_movements (product_id, occurred_at);

-- ---------------------------------------------------------------------
-- 5. CHECKOUT, VOID, COUNT
-- ---------------------------------------------------------------------

-- The Charge button. All or nothing. Prices come from products, never from the browser.
-- p_items: [{"product_id": "uuid", "qty": 2}, ...]
-- p_order_type: dine_in | take_out | delivery
drop function if exists public.record_sale(jsonb, text, numeric, numeric, text, text, uuid, text);
create or replace function public.record_sale(
  p_items            jsonb,
  p_payment_method   text    default 'cash',
  p_discount         numeric default 0,
  p_amount_tendered  numeric default null,
  p_customer_name    text    default null,
  p_note             text    default null,
  p_client_ref       uuid    default null,
  p_payment_ref      text    default null,
  p_order_type       text    default 'dine_in'
)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_sale_id   uuid;
  v_item      jsonb;
  v_product   public.products%rowtype;
  v_qty       integer;
  v_subtotal  numeric := 0;
  v_discount  numeric := coalesce(p_discount, 0);
  v_total     numeric;
  v_made      boolean := false;  -- anything for the kitchen to prepare?
begin
  if not (public.is_staff() or public.is_service()) then
    raise exception 'Not authorized';
  end if;

  -- A retry of a checkout that already went through gets that sale back.
  if p_client_ref is not null then
    select id into v_sale_id from public.sales where client_ref = p_client_ref;
    if found then
      return v_sale_id;
    end if;
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Cart is empty';
  end if;
  if p_payment_method = 'gcash' and coalesce(p_payment_ref, '') !~ '^\d{4}$' then
    raise exception 'Enter the last 4 digits of the GCash reference';
  end if;
  if v_discount < 0 then
    raise exception 'Discount cannot be negative';
  end if;

  if coalesce(p_order_type, '') not in ('dine_in', 'take_out', 'delivery') then
    raise exception 'Pick dine-in, take-out or delivery';
  end if;

  insert into public.sales (payment_method, payment_ref, discount, customer_name, note, staff_id, client_ref, order_type, order_status)
  values (p_payment_method, case when p_payment_method = 'gcash' then p_payment_ref end, v_discount,
          nullif(trim(p_customer_name), ''), nullif(trim(p_note), ''), auth.uid(), p_client_ref, p_order_type, 'preparing')
  returning id into v_sale_id;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'qty')::integer;
    if v_qty is null or v_qty <= 0 then
      raise exception 'Invalid quantity in cart';
    end if;

    select * into v_product from public.products
     where id = (v_item->>'product_id')::uuid and is_active
       for update;
    if not found then
      raise exception 'Product not found or hidden';
    end if;
    if v_product.kind = 'supply' then
      raise exception '% is a supply, not something on the menu', v_product.name;
    end if;
    if v_product.kind = 'good' and v_product.stock_qty < v_qty then
      raise exception 'Not enough stock for % (have %, need %)', v_product.name, v_product.stock_qty::int, v_qty;
    end if;

    insert into public.sale_items (sale_id, product_id, product_code, product_name, qty, unit_price, unit_cost)
    values (v_sale_id, v_product.id, v_product.code, v_product.name, v_qty, v_product.selling_price, v_product.unit_cost);

    if v_product.kind = 'good' then
      insert into public.stock_movements (product_id, movement_type, qty, unit_cost, sale_id, created_by)
      values (v_product.id, 'sale', -v_qty, v_product.unit_cost, v_sale_id, auth.uid());
    end if;

    v_subtotal := v_subtotal + v_qty * v_product.selling_price;
    v_made := v_made or v_product.kind = 'made';
  end loop;

  if v_discount > v_subtotal then
    raise exception 'Discount is larger than the subtotal';
  end if;
  v_total := v_subtotal - v_discount;
  if p_amount_tendered is not null and p_amount_tendered < v_total then
    raise exception 'Cash received (%) is less than the total (%)', p_amount_tendered, v_total;
  end if;

  update public.sales
     set subtotal = v_subtotal,
         total = v_total,
         amount_tendered = p_amount_tendered,
         change_due = case when p_amount_tendered is not null then p_amount_tendered - v_total end,
         order_status = case when v_made then 'preparing' else 'completed' end,
         completed_at = case when v_made then null else now() end
   where id = v_sale_id;
  return v_sale_id;
end $$;

-- Managers only. The receipt stays, marked voided; stock goes back.
-- Marks a sale voided and puts bottled goods back in stock. Internal: void_sale and deny_order check who may.
create or replace function public.void_sale_core(p_sale_id uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_status text;
  v_line   record;
begin
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'A reason is required to void a sale';
  end if;
  select status into v_status from public.sales where id = p_sale_id for update;
  if not found then
    raise exception 'Sale not found';
  end if;
  if v_status = 'voided' then
    raise exception 'This sale is already voided';
  end if;

  update public.sales
     set status = 'voided', voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_sale_id;

  for v_line in
    select si.product_id, si.qty, si.unit_cost
      from public.sale_items si join public.products p on p.id = si.product_id
     where si.sale_id = p_sale_id and p.kind = 'good'
  loop
    insert into public.stock_movements (product_id, movement_type, qty, unit_cost, sale_id, note, created_by)
    values (v_line.product_id, 'void', v_line.qty, v_line.unit_cost, p_sale_id, 'Void: ' || trim(p_reason), auth.uid());
  end loop;
end $$;
revoke all on function public.void_sale_core(uuid, text) from public, anon, authenticated;

create or replace function public.void_sale(p_sale_id uuid, p_reason text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_manager() then
    raise exception 'Only a manager can void a sale';
  end if;
  perform public.void_sale_core(p_sale_id, p_reason);
end $$;

-- "We counted 18 on the shelf." Records the difference under a row lock. Returns the difference.
create or replace function public.set_stock_count(p_product_id uuid, p_counted numeric, p_note text default null)
returns numeric
language plpgsql security definer set search_path = public as $$
declare
  v_stock numeric;
  v_kind  text;
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  if p_counted is null or p_counted < 0 then
    raise exception 'The count must be zero or more';
  end if;
  select stock_qty, kind into v_stock, v_kind from public.products where id = p_product_id for update;
  if not found then
    raise exception 'Product not found';
  end if;
  if v_kind = 'made' then
    raise exception 'Made-to-order items have no stock to count';
  end if;
  if p_counted <> v_stock then
    insert into public.stock_movements (product_id, movement_type, qty, note, created_by)
    values (p_product_id, 'adjustment', p_counted - v_stock,
            coalesce(nullif(trim(p_note), ''), 'Count: ' || v_stock || ' → ' || p_counted), auth.uid());
  end if;
  return p_counted - v_stock;
end $$;

-- ---------------------------------------------------------------------
-- 6. ROOMS AND BOOKINGS (Sermon on the Mount model, website-compatible)
-- ---------------------------------------------------------------------
create table if not exists public.rooms (
  id          text primary key check (id ~ '^[a-z0-9-]+$'),   -- same ids as the website's src/data/rooms.js
  name        text not null,
  bed         text not null default '',
  max_guests  integer not null default 2 check (max_guests between 1 and 20),
  rate        integer not null default 0 check (rate >= 0),  -- whole pesos per night
  color       text not null default '#4f8f8a' check (color ~ '^#[0-9a-fA-F]{6}$'),
  is_active   boolean not null default true,
  sort        integer not null default 0,
  created_at  timestamptz not null default now()
);

create table if not exists public.bookings (
  id          bigint generated always as identity primary key,
  ref         text not null unique default ('WDR-' || upper(substr(md5(gen_random_uuid()::text), 1, 6))),
  room_id     text not null references public.rooms(id),
  check_in    date not null,
  check_out   date not null,
  guests      integer not null default 1 check (guests between 1 and 20),
  name        text not null check (length(trim(name)) between 2 and 120),
  email       text not null default '',
  phone       text not null default '',
  notes       text not null default '' check (length(notes) <= 2000),
  total       integer not null default 0 check (total >= 0),    -- centavos
  deposit     integer not null default 0 check (deposit >= 0),  -- centavos
  paid        integer not null default 0 check (paid >= 0),     -- centavos
  -- pending      website checkout holding the dates while the guest pays
  -- confirmed    reserved (deposit paid online, or taken by the team)
  -- checked_in / checked_out
  -- cancelled, expired (hold lapsed), conflict (paid after the hold lapsed: refund)
  status      text not null default 'pending'
              check (status in ('pending', 'confirmed', 'checked_in', 'checked_out', 'cancelled', 'expired', 'conflict')),
  source      text not null default 'web' check (source in ('web', 'walk_in', 'phone', 'facebook', 'other')),
  payment_id  text,
  created_by  uuid references auth.users(id) default auth.uid(),
  created_at  timestamptz not null default now(),
  constraint bookings_dates check (check_out > check_in),
  -- The double-booking guard: two live bookings of one room never overlap (check-out day is free).
  constraint no_double_booking exclude using gist (
    room_id with =,
    daterange(check_in, check_out) with &&
  ) where (status in ('pending', 'confirmed', 'checked_in'))
);
-- Upgrade a bookings table made by the website's own schema (WanderCafe-monset/supabase/schema.sql):
-- same columns, minus the team's ones, and 'paid' where this uses 'confirmed' + the paid amount.
-- Does nothing on a table created above.
alter table public.bookings add column if not exists notes      text not null default '';
alter table public.bookings add column if not exists paid       integer not null default 0;
alter table public.bookings add column if not exists source     text not null default 'web';
alter table public.bookings add column if not exists created_by uuid references auth.users(id) default auth.uid();
alter table public.bookings alter column ref set default ('WDR-' || upper(substr(md5(gen_random_uuid()::text), 1, 6)));
alter table public.bookings alter column email set default '';
alter table public.bookings alter column phone set default '';
alter table public.bookings alter column guests set default 1;
alter table public.bookings alter column total set default 0;
alter table public.bookings alter column deposit set default 0;
do $$
begin
  if exists (select 1 from pg_constraint where conrelid = 'public.bookings'::regclass and conname = 'bookings_status_check'
             and pg_get_constraintdef(oid) like '%''paid''%') then
    alter table public.bookings drop constraint bookings_status_check;
    alter table public.bookings drop constraint if exists no_double_booking;
    update public.bookings set paid = greatest(paid, deposit), status = 'confirmed' where status = 'paid';
    alter table public.bookings add constraint bookings_status_check
      check (status in ('pending', 'confirmed', 'checked_in', 'checked_out', 'cancelled', 'expired', 'conflict'));
    alter table public.bookings add constraint no_double_booking exclude using gist (
      room_id with =, daterange(check_in, check_out) with &&
    ) where (status in ('pending', 'confirmed', 'checked_in'));
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.bookings'::regclass and conname = 'bookings_source_check') then
    alter table public.bookings add constraint bookings_source_check check (source in ('web', 'walk_in', 'phone', 'facebook', 'other'));
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.bookings'::regclass and contype = 'f' and conname = 'bookings_room_id_fkey') then
    -- not valid: older rows aren't re-checked; every new or changed booking must name a real room.
    alter table public.bookings add constraint bookings_room_id_fkey foreign key (room_id) references public.rooms(id) not valid;
  end if;
end $$;

create index if not exists bookings_check_in_idx on public.bookings (check_in);
create index if not exists bookings_check_out_idx on public.bookings (check_out, status);

-- Staff run the bookings day to day; the room, dates, price and cancelling are a manager's call.
-- No signed-in user (the website's server key, the SQL editor) passes through.
create or replace function public.booking_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.is_manager() then
    return new;
  end if;
  if tg_op = 'UPDATE' and (
       new.room_id is distinct from old.room_id or new.check_in is distinct from old.check_in
    or new.check_out is distinct from old.check_out or new.total is distinct from old.total
    or new.deposit is distinct from old.deposit) then
    raise exception 'Only a manager can change the room, dates or price';
  end if;
  if new.status = 'cancelled' and (tg_op = 'INSERT' or old.status <> 'cancelled') then
    raise exception 'Only a manager can cancel a booking';
  end if;
  return new;
end $$;
drop trigger if exists bookings_guard on public.bookings;
create trigger bookings_guard
  before insert or update on public.bookings
  for each row execute function public.booking_guard();

create table if not exists public.booking_changes (
  id          bigint generated always as identity primary key,
  booking_id  bigint not null references public.bookings(id) on delete cascade,
  field       text not null,
  old_value   text,
  new_value   text,
  changed_by  uuid references auth.users(id),
  changed_at  timestamptz not null default now()
);
create index if not exists booking_changes_idx on public.booking_changes (booking_id, changed_at desc);

create or replace function public.log_booking_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  f text;
begin
  if tg_op = 'INSERT' then
    insert into public.booking_changes (booking_id, field, new_value, changed_by)
    values (new.id, 'created', new.status, auth.uid());
    return new;
  end if;
  foreach f in array array['status', 'paid', 'room_id', 'check_in', 'check_out', 'guests', 'total', 'deposit', 'name', 'phone', 'email', 'notes'] loop
    if (to_jsonb(old) ->> f) is distinct from (to_jsonb(new) ->> f) then
      insert into public.booking_changes (booking_id, field, old_value, new_value, changed_by)
      values (new.id, f, to_jsonb(old) ->> f, to_jsonb(new) ->> f, auth.uid());
    end if;
  end loop;
  return new;
end $$;
drop trigger if exists bookings_log_change on public.bookings;
create trigger bookings_log_change
  after insert or update on public.bookings
  for each row execute function public.log_booking_change();

-- ---------------------------------------------------------------------
-- 7. ROW LEVEL SECURITY
-- ---------------------------------------------------------------------
alter table public.profiles        enable row level security;
alter table public.products        enable row level security;
alter table public.product_changes enable row level security;
alter table public.sales           enable row level security;
alter table public.sale_items      enable row level security;
alter table public.stock_movements enable row level security;
alter table public.rooms           enable row level security;
alter table public.bookings        enable row level security;
alter table public.booking_changes enable row level security;

drop policy if exists "profiles read" on public.profiles;
drop policy if exists "profiles admin" on public.profiles;
create policy "profiles read" on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_staff());
create policy "profiles admin" on public.profiles for update to authenticated
  using (public.is_admin()) with check (public.is_admin());
revoke insert, update, delete on public.profiles from anon, authenticated;
grant update (full_name, role) on public.profiles to authenticated;

drop policy if exists "products read" on public.products;
drop policy if exists "products insert" on public.products;
drop policy if exists "products update" on public.products;
create policy "products read" on public.products for select to authenticated using (public.is_staff());
create policy "products insert" on public.products for insert to authenticated with check (public.is_manager());
create policy "products update" on public.products for update to authenticated
  using (public.is_manager()) with check (public.is_manager());
-- stock_qty is never written directly: it only moves through stock_movements.
revoke insert, update, delete on public.products from anon, authenticated;
grant insert (code, name, category, kind, unit, unit_cost, selling_price, reorder_level, is_active, sort) on public.products to authenticated;
grant update (code, name, category, kind, unit, unit_cost, selling_price, reorder_level, is_active, sort, image_path) on public.products to authenticated;

drop policy if exists "product changes read" on public.product_changes;
create policy "product changes read" on public.product_changes for select to authenticated using (public.is_staff());
revoke insert, update, delete on public.product_changes from anon, authenticated;

-- Staff see their own receipts; managers see all. Writes only via record_sale / void_sale.
drop policy if exists "sales read" on public.sales;
create policy "sales read" on public.sales for select to authenticated
  using (public.is_manager() or (public.is_staff() and staff_id = auth.uid()));
revoke insert, update, delete on public.sales from anon, authenticated;

drop policy if exists "sale items read" on public.sale_items;
create policy "sale items read" on public.sale_items for select to authenticated
  using (exists (select 1 from public.sales s where s.id = sale_id));
revoke insert, update, delete on public.sale_items from anon, authenticated;

-- Deliveries and spoilage by hand; sales, voids and counts come from the functions above.
drop policy if exists "stock read" on public.stock_movements;
drop policy if exists "stock insert" on public.stock_movements;
create policy "stock read" on public.stock_movements for select to authenticated using (public.is_staff());
create policy "stock insert" on public.stock_movements for insert to authenticated
  with check (created_by = auth.uid() and sale_id is null and public.is_staff() and movement_type in ('purchase', 'spoilage'));
revoke update, delete on public.stock_movements from anon, authenticated;

drop policy if exists "rooms read" on public.rooms;
drop policy if exists "rooms insert" on public.rooms;
drop policy if exists "rooms update" on public.rooms;
create policy "rooms read" on public.rooms for select to authenticated using (public.is_staff());
create policy "rooms insert" on public.rooms for insert to authenticated with check (public.is_manager());
create policy "rooms update" on public.rooms for update to authenticated using (public.is_manager()) with check (public.is_manager());
revoke delete on public.rooms from anon, authenticated;

-- Bookings are never deleted: cancelled instead, with the change log kept.
drop policy if exists "bookings read" on public.bookings;
drop policy if exists "bookings insert" on public.bookings;
drop policy if exists "bookings update" on public.bookings;
create policy "bookings read" on public.bookings for select to authenticated using (public.is_staff());
create policy "bookings insert" on public.bookings for insert to authenticated
  with check (public.is_staff() and created_by = auth.uid() and source <> 'web');
create policy "bookings update" on public.bookings for update to authenticated using (public.is_staff()) with check (public.is_staff());
-- Column grants: the ref, source, author and payment id are fixed once written.
revoke update, delete on public.bookings from anon, authenticated;
grant update (room_id, check_in, check_out, guests, name, email, phone, notes, total, deposit, paid, status)
  on public.bookings to authenticated;

drop policy if exists "booking changes read" on public.booking_changes;
create policy "booking changes read" on public.booking_changes for select to authenticated using (public.is_staff());
revoke insert, update, delete on public.booking_changes from anon, authenticated;

-- ---------------------------------------------------------------------
-- 8. REPORTS (managers). One call per tab, so the browser never pulls
-- raw rows (Supabase caps those at 1,000 per request).
-- ---------------------------------------------------------------------
create or replace view public.v_sale_totals with (security_invoker = true) as
select
  s.id, s.sale_no, s.sold_at,
  (s.sold_at at time zone 'Asia/Manila')       as sold_at_local,
  (s.sold_at at time zone 'Asia/Manila')::date as sale_date,
  s.payment_method, s.subtotal, s.discount, s.total, s.status, s.staff_id,
  coalesce(sum(si.line_cost), 0)           as cost,
  s.total - coalesce(sum(si.line_cost), 0) as gross_profit,
  coalesce(sum(si.qty), 0)                 as items_count,
  s.order_type
from public.sales s
left join public.sale_items si on si.sale_id = s.id
group by s.id;

create or replace function public.sales_report(p_from date, p_to date)
returns jsonb
language plpgsql stable set search_path = public as $$
declare
  v_days integer;
  v jsonb;
begin
  if not public.is_manager() then
    raise exception 'Only a manager can view reports';
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'Pick a valid date range';
  end if;
  v_days := p_to - p_from + 1;
  if v_days > 732 then
    raise exception 'Pick a range of two years or less';
  end if;

  with
  s    as (select * from public.v_sale_totals where sale_date between p_from and p_to),
  done as (select * from s where status = 'completed'),
  prev as (select * from public.v_sale_totals where status = 'completed' and sale_date between p_from - v_days and p_from - 1),
  li   as (
    select si.product_id, si.product_code, si.product_name, si.qty, si.line_total, si.line_profit,
           p.category, d.sale_date, d.staff_id
      from public.sale_items si
      join done d on d.id = si.sale_id
      join public.products p on p.id = si.product_id
  )
  select jsonb_build_object(
    'from', p_from,
    'to', p_to,
    'totals', (select jsonb_build_object(
        'revenue', coalesce(sum(total), 0), 'cost', coalesce(sum(cost), 0), 'gross_profit', coalesce(sum(gross_profit), 0),
        'receipts', count(*), 'items', coalesce(sum(items_count), 0), 'discounts', coalesce(sum(discount), 0))
      from done),
    'previous', (select jsonb_build_object(
        'revenue', coalesce(sum(total), 0), 'gross_profit', coalesce(sum(gross_profit), 0),
        'receipts', count(*), 'items', coalesce(sum(items_count), 0))
      from prev),
    'voids', (select jsonb_build_object('count', count(*), 'total', coalesce(sum(total), 0)) from s where status = 'voided'),
    'daily', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'date', g.d::date, 'revenue', coalesce(x.revenue, 0), 'profit', coalesce(x.profit, 0), 'receipts', coalesce(x.receipts, 0))
             order by g.d), '[]'::jsonb)
        from generate_series(p_from, p_to, interval '1 day') as g(d)
        left join (select sale_date, sum(total) as revenue, sum(gross_profit) as profit, count(*) as receipts
                     from done group by sale_date) x on x.sale_date = g.d::date),
    'payments', (
      select coalesce(jsonb_agg(jsonb_build_object('method', payment_method, 'total', t, 'receipts', n) order by t desc), '[]'::jsonb)
        from (select payment_method, sum(total) as t, count(*) as n from done group by payment_method) q),
    'types', (
      select coalesce(jsonb_agg(jsonb_build_object('type', order_type, 'total', t, 'receipts', n) order by t desc), '[]'::jsonb)
        from (select order_type, sum(total) as t, count(*) as n from done group by order_type) q),
    'hours', (
      select coalesce(jsonb_agg(jsonb_build_object('dow', dow, 'hour', hr, 'receipts', n, 'revenue', r)), '[]'::jsonb)
        from (select extract(dow from sold_at_local)::int as dow, extract(hour from sold_at_local)::int as hr, count(*) as n, sum(total) as r
                from done group by 1, 2) q),
    'categories', (
      select coalesce(jsonb_agg(jsonb_build_object('category', category, 'revenue', r, 'profit', pr, 'units', u) order by r desc), '[]'::jsonb)
        from (select category, sum(line_total) as r, sum(line_profit) as pr, sum(qty) as u from li group by category) q),
    'products', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'product_id', product_id, 'code', product_code, 'name', product_name, 'category', category,
               'units', u, 'revenue', r, 'profit', pr) order by r desc), '[]'::jsonb)
        from (select product_id, product_code, product_name, category, sum(qty) as u, sum(line_total) as r, sum(line_profit) as pr
                from li group by product_id, product_code, product_name, category) q),
    'staff', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'staff_id', staff_id, 'name', name, 'role', role, 'receipts', n, 'revenue', r, 'profit', pr, 'items', it, 'discounts', dc)
             order by r desc), '[]'::jsonb)
        from (select d.staff_id, coalesce(pf.full_name, 'Unknown') as name, pf.role,
                     count(*) as n, sum(d.total) as r, sum(d.gross_profit) as pr, sum(d.items_count) as it, sum(d.discount) as dc
                from done d left join public.profiles pf on pf.id = d.staff_id
               group by d.staff_id, pf.full_name, pf.role) q)
  ) into v;
  return v;
end $$;

-- Deliveries are cash spent, not a cost (goods become cost when sold).
-- Losses = spoilage and count shortages at cost, taken off net profit.
create or replace function public.stock_report(p_from date, p_to date)
returns jsonb
language plpgsql stable set search_path = public as $$
declare
  v_days integer := p_to - p_from + 1;
begin
  if not public.is_manager() then
    raise exception 'Only a manager can view reports';
  end if;
  return (
    -- ponytail: spoilage and counts carry no cost of their own, so they use the product's current cost.
    with m as (
      select (sm.occurred_at at time zone 'Asia/Manila')::date as d,
             sm.movement_type = 'purchase' as bought,
             sm.qty * coalesce(sm.unit_cost, p.unit_cost) as v
        from public.stock_movements sm
        join public.products p on p.id = sm.product_id
       where sm.movement_type in ('purchase', 'spoilage', 'adjustment')
         and (sm.occurred_at at time zone 'Asia/Manila')::date between p_from - v_days and p_to
    )
    select jsonb_build_object(
      'purchases', coalesce(sum(v) filter (where bought and d >= p_from), 0),
      'losses', coalesce(-sum(v) filter (where not bought and d >= p_from), 0),
      'previous_losses', coalesce(-sum(v) filter (where not bought and d < p_from), 0),
      'daily', (
        select coalesce(jsonb_agg(jsonb_build_object('date', d, 'purchases', pu, 'losses', lo) order by d), '[]'::jsonb)
          from (select d, coalesce(sum(v) filter (where bought), 0) as pu, coalesce(-sum(v) filter (where not bought), 0) as lo
                  from m where d >= p_from group by d) q))
    from m
  );
end $$;

-- Rooms: nights sold in the range (a stay is counted for each night inside it),
-- occupancy, room revenue spread evenly over a stay's nights, average rate, by room and source.
create or replace function public.bookings_report(p_from date, p_to date)
returns jsonb
language plpgsql stable set search_path = public as $$
declare
  v_days integer := p_to - p_from + 1;
begin
  if not public.is_manager() then
    raise exception 'Only a manager can view reports';
  end if;
  if p_from is null or p_to is null or p_to < p_from or v_days > 732 then
    raise exception 'Pick a valid date range of two years or less';
  end if;
  return (
    with
    sold as (
      select b.*, (b.check_out - b.check_in) as stay_nights
        from public.bookings b
       where b.status in ('confirmed', 'checked_in', 'checked_out')
         and b.check_in <= p_to and b.check_out > p_from
    ),
    nights as (  -- one row per booked night inside the range
      select s.id, s.room_id, s.source, g.d::date as night, s.total::numeric / s.stay_nights as rev
        from sold s, generate_series(greatest(s.check_in, p_from), least(s.check_out - 1, p_to), interval '1 day') g(d)
    ),
    rooms as (select count(*) as n from public.rooms where is_active)
    select jsonb_build_object(
      'from', p_from, 'to', p_to,
      'rooms', (select n from rooms),
      'nights_sold', (select count(*) from nights),
      'nights_available', (select n from rooms) * v_days,
      'revenue', (select coalesce(round(sum(rev)), 0) from nights),             -- centavos
      'bookings', (select count(*) from sold where check_in between p_from and p_to),
      'cancelled', (select count(*) from public.bookings where status = 'cancelled' and check_in between p_from and p_to),
      'daily', (
        select coalesce(jsonb_agg(jsonb_build_object('date', g.d::date, 'occupied', coalesce(x.n, 0), 'revenue', coalesce(x.r, 0)) order by g.d), '[]'::jsonb)
          from generate_series(p_from, p_to, interval '1 day') g(d)
          left join (select night, count(*) as n, round(sum(rev)) as r from nights group by night) x on x.night = g.d::date),
      'by_room', (
        select coalesce(jsonb_agg(jsonb_build_object('room_id', r.id, 'name', r.name, 'color', r.color, 'nights', coalesce(x.n, 0), 'revenue', coalesce(x.r, 0)) order by r.sort, r.name), '[]'::jsonb)
          from public.rooms r
          left join (select room_id, count(*) as n, round(sum(rev)) as r from nights group by room_id) x on x.room_id = r.id
         where r.is_active or x.n > 0),
      'by_source', (
        select coalesce(jsonb_agg(jsonb_build_object('source', source, 'bookings', n) order by n desc), '[]'::jsonb)
          from (select source, count(*) as n from sold where check_in between p_from and p_to group by source) q)
    )
  );
end $$;

revoke all on function public.record_sale(jsonb, text, numeric, numeric, text, text, uuid, text, text) from public, anon;
revoke all on function public.void_sale(uuid, text) from public, anon;
revoke all on function public.set_stock_count(uuid, numeric, text) from public, anon;
revoke all on function public.sales_report(date, date) from public, anon;
revoke all on function public.stock_report(date, date) from public, anon;
revoke all on function public.bookings_report(date, date) from public, anon;
revoke all on function public.staff_list() from public, anon;
grant execute on function public.record_sale(jsonb, text, numeric, numeric, text, text, uuid, text, text) to authenticated;
grant execute on function public.void_sale(uuid, text) to authenticated;
grant execute on function public.set_stock_count(uuid, numeric, text) to authenticated;
grant execute on function public.sales_report(date, date) to authenticated;
grant execute on function public.stock_report(date, date) to authenticated;
grant execute on function public.bookings_report(date, date) to authenticated;
grant execute on function public.staff_list() to authenticated;

-- ---------------------------------------------------------------------
-- 8b. ORDER BOARD. Everyone on shift sees every open order (staff can't
-- read each other's receipts, so this hands out only what the kitchen
-- needs: no money). Voided sales drop off the board.
-- ---------------------------------------------------------------------
create or replace function public.order_board()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  return (
    select coalesce(jsonb_agg(o order by o.sold_at), '[]'::jsonb) from (
      select s.id, s.sale_no, s.sold_at, s.order_type, s.order_status, s.completed_at, s.customer_name, s.note,
             s.total,
             coalesce(pf.full_name, case when s.source = 'web' then 'Website' end, 'Unknown') as staff_name,
             s.source, s.ready_at,
             -- website orders only: 'to_verify' | 'paid' | 'cash' (old orders), the payment method, the mode, the rider leaving
             case when w.id is null then null
                  when w.status = 'paid' then 'paid'
                  when w.payment_method = 'cash' then 'cash'
                  else 'to_verify' end as web_payment,
             w.payment_method as web_method, w.mode as web_mode, w.dispatched_at,
             w.ref as web_ref, w.created_at as web_placed_at,
             w.seen_at is not null as web_seen, sb.full_name as web_seen_by,
             -- for the staff and the rider
             w.phone as web_phone, nullif(w.notes, '') as web_notes,
             w.delivery_address as web_address, w.delivery_lat as web_lat, w.delivery_lng as web_lng,
             (select (i->>'unit')::numeric from jsonb_array_elements(w.items) i where i->>'code' like 'DL%' limit 1) as web_fee,
             -- for checking a payment
             w.total as web_total,
             w.proof_path as web_proof,
             (select coalesce(jsonb_agg(jsonb_build_object('name', si.product_name, 'qty', si.qty) order by si.product_name), '[]'::jsonb)
                from public.sale_items si where si.sale_id = s.id) as items
        from public.sales s
        left join public.profiles pf on pf.id = s.staff_id
        left join public.orders w on w.sale_id = s.id
        left join public.profiles sb on sb.id = w.seen_by
       where s.status = 'completed'
         and (s.ready_at is null or (s.ready_at at time zone 'Asia/Manila')::date <= (now() at time zone 'Asia/Manila')::date)
         and (s.order_status = 'preparing'
              or (s.completed_at at time zone 'Asia/Manila')::date = (now() at time zone 'Asia/Manila')::date)
       order by s.sold_at desc
       limit 120
    ) o
  );
end $$;

-- Pre-orders due after today, soonest first. Anyone on shift.
create or replace function public.upcoming_web_orders()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  return (
    select coalesce(jsonb_agg(o order by o.ready_at), '[]'::jsonb) from (
      select s.id, s.sale_no, s.sold_at, s.ready_at, s.order_type, s.customer_name, s.total, nullif(s.note, '') as note,
             w.ref as web_ref, w.mode as web_mode, w.payment_method as web_method,
             case when w.status = 'paid' then 'paid' when w.payment_method = 'cash' then 'cash' else 'to_verify' end as web_payment,
             w.seen_at is not null as web_seen, sb.full_name as web_seen_by,
             w.created_at as web_placed_at,
             (select (i->>'unit')::numeric from jsonb_array_elements(w.items) i where i->>'code' like 'DL%' limit 1) as web_fee,
             w.total as web_total,
             w.proof_path as web_proof,
             w.phone as web_phone, nullif(w.notes, '') as web_notes,
             w.delivery_address as web_address, w.delivery_lat as web_lat, w.delivery_lng as web_lng,
             (select coalesce(jsonb_agg(jsonb_build_object('name', si.product_name, 'qty', si.qty) order by si.product_name), '[]'::jsonb)
                from public.sale_items si where si.sale_id = s.id) as items
        from public.sales s
        join public.orders w on w.sale_id = s.id
        left join public.profiles sb on sb.id = w.seen_by
       where s.status = 'completed'
         and (s.ready_at at time zone 'Asia/Manila')::date > (now() at time zone 'Asia/Manila')::date
       order by s.ready_at
       limit 200
    ) o
  );
end $$;

-- The website order behind one sale, for the Sales receipt: null for a register sale. Anyone on shift.
create or replace function public.web_order_info(p_sale_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  return (
    select jsonb_build_object(
             'ref', w.ref, 'mode', w.mode, 'method', w.payment_method,
             'payment', case when w.status = 'paid' then 'paid' when w.payment_method = 'cash' then 'cash' else 'to_verify' end,
             'placed_at', w.created_at, 'paid_at', w.paid_at, 'dispatched_at', w.dispatched_at,
             'ready_at', s.ready_at, 'phone', w.phone, 'email', nullif(w.email, ''), 'notes', nullif(w.notes, ''),
             'address', w.delivery_address, 'lat', w.delivery_lat, 'lng', w.delivery_lng,
             'fee', (select (i->>'unit')::numeric from jsonb_array_elements(w.items) i where i->>'code' like 'DL%' limit 1),
             'total', w.total)
      from public.orders w
      join public.sales s on s.id = w.sale_id
     where w.sale_id = p_sale_id
  );
end $$;

-- Preparing → completed, or back again (undo). Anyone on shift.
create or replace function public.set_order_status(p_sale_id uuid, p_status text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  if p_status not in ('preparing', 'completed') then
    raise exception 'Unknown order status';
  end if;
  update public.sales
     set order_status = p_status,
         completed_at = case when p_status = 'completed' then now() end,
         completed_by = case when p_status = 'completed' then auth.uid() end
   where id = p_sale_id and status = 'completed';
  if not found then
    raise exception 'That order was voided or no longer exists';
  end if;
end $$;

revoke all on function public.order_board() from public, anon;
revoke all on function public.set_order_status(uuid, text) from public, anon;
grant execute on function public.order_board() to authenticated;
revoke all on function public.upcoming_web_orders() from public, anon;
revoke all on function public.web_order_info(uuid) from public, anon;
grant execute on function public.upcoming_web_orders() to authenticated;
grant execute on function public.web_order_info(uuid) to authenticated;
grant execute on function public.set_order_status(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 8c. STAFF SCHEDULE. Everyone sees the roster; managers make it.
-- One person can't be on two overlapping shifts. A shift belongs to a
-- login account (staff_id) or to a name-only crew member (crew_id).
-- ---------------------------------------------------------------------
create table if not exists public.crew (
  id          uuid primary key default gen_random_uuid(),
  full_name   text not null check (length(trim(full_name)) between 1 and 80),
  created_at  timestamptz not null default now()
);
alter table public.crew enable row level security;
drop policy if exists "crew read" on public.crew;
drop policy if exists "crew write" on public.crew;
create policy "crew read" on public.crew for select to authenticated using (public.is_staff());
create policy "crew write" on public.crew for all to authenticated using (public.is_manager()) with check (public.is_manager());
grant select, insert, update, delete on public.crew to authenticated;

create table if not exists public.shifts (
  id          uuid primary key default gen_random_uuid(),
  staff_id    uuid references public.profiles(id) on delete cascade,
  crew_id     uuid references public.crew(id) on delete cascade,
  shift_date  date not null,
  start_time  time not null,
  end_time    time not null,
  station     text not null default 'Counter' check (length(trim(station)) between 1 and 40),
  note        text not null default '' check (length(note) <= 300),
  created_by  uuid references auth.users(id) default auth.uid(),
  created_at  timestamptz not null default now(),
  constraint shifts_times check (end_time > start_time)
);
-- Upgrade older installs: staff_id optional, crew_id added, one of the two set.
alter table public.shifts alter column staff_id drop not null;
alter table public.shifts add column if not exists crew_id uuid references public.crew(id) on delete cascade;
alter table public.shifts drop constraint if exists shifts_one_person;
alter table public.shifts add constraint shifts_one_person check (num_nonnulls(staff_id, crew_id) = 1);
alter table public.shifts drop constraint if exists shifts_no_overlap;
alter table public.shifts add constraint shifts_no_overlap exclude using gist (
  coalesce(staff_id, crew_id) with =,
  tsrange(shift_date + start_time, shift_date + end_time) with &&
);
create index if not exists shifts_date_idx on public.shifts (shift_date);

alter table public.shifts enable row level security;
drop policy if exists "shifts read" on public.shifts;
drop policy if exists "shifts insert" on public.shifts;
drop policy if exists "shifts update" on public.shifts;
drop policy if exists "shifts delete" on public.shifts;
create policy "shifts read" on public.shifts for select to authenticated using (public.is_staff());
create policy "shifts insert" on public.shifts for insert to authenticated with check (public.is_manager());
create policy "shifts update" on public.shifts for update to authenticated using (public.is_manager()) with check (public.is_manager());
create policy "shifts delete" on public.shifts for delete to authenticated using (public.is_manager());
grant select, insert, update, delete on public.shifts to authenticated;

-- ---------------------------------------------------------------------
-- 8d. UPDATES from the admin. 'all' reaches everyone on the team,
-- 'managers' only managers and admins. Only admins post.
-- ---------------------------------------------------------------------
create table if not exists public.announcements (
  id          uuid primary key default gen_random_uuid(),
  title       text not null check (length(trim(title)) between 1 and 120),
  body        text not null default '' check (length(body) <= 4000),
  audience    text not null default 'all' check (audience in ('all', 'managers')),
  pinned      boolean not null default false,
  created_by  uuid references auth.users(id) default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists announcements_created_idx on public.announcements (created_at desc);
drop trigger if exists announcements_updated_at on public.announcements;
create trigger announcements_updated_at
  before update on public.announcements
  for each row execute function public.set_updated_at();

alter table public.announcements enable row level security;
drop policy if exists "announcements read" on public.announcements;
drop policy if exists "announcements insert" on public.announcements;
drop policy if exists "announcements update" on public.announcements;
drop policy if exists "announcements delete" on public.announcements;
create policy "announcements read" on public.announcements for select to authenticated
  using (public.is_manager() or (audience = 'all' and public.is_staff()));
create policy "announcements insert" on public.announcements for insert to authenticated
  with check (public.is_admin() and created_by = auth.uid());
create policy "announcements update" on public.announcements for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "announcements delete" on public.announcements for delete to authenticated using (public.is_admin());
grant select, insert, update, delete on public.announcements to authenticated;

-- ---------------------------------------------------------------------
-- 8e. PUSH NOTIFICATIONS: one row per phone/computer that turned them
-- on. The browser only saves or removes its own; the server (service key)
-- reads them to send. A device that changes hands moves to the new login.
-- ---------------------------------------------------------------------
create table if not exists public.push_subscriptions (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles(id) on delete cascade,
  endpoint    text not null unique,
  p256dh      text not null,
  auth        text not null,
  user_agent  text,
  created_at  timestamptz not null default now()
);
alter table public.push_subscriptions enable row level security;
drop policy if exists "push read own" on public.push_subscriptions;
create policy "push read own" on public.push_subscriptions for select to authenticated using (user_id = auth.uid());
grant select on public.push_subscriptions to authenticated;

create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text, p_user_agent text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  if p_endpoint !~ '^https://' or coalesce(p_p256dh, '') = '' or coalesce(p_auth, '') = '' then
    raise exception 'That notification subscription is incomplete';
  end if;
  insert into public.push_subscriptions (user_id, endpoint, p256dh, auth, user_agent)
  values (auth.uid(), p_endpoint, p_p256dh, p_auth, left(p_user_agent, 300))
  on conflict (endpoint) do update set user_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth, user_agent = excluded.user_agent;
end $$;

create or replace function public.remove_push_subscription(p_endpoint text)
returns void language sql security definer set search_path = public as $$
  delete from public.push_subscriptions where endpoint = p_endpoint and user_id = auth.uid();
$$;
revoke all on function public.save_push_subscription(text, text, text, text) from public, anon;
revoke all on function public.remove_push_subscription(text) from public, anon;
grant execute on function public.save_push_subscription(text, text, text, text) to authenticated;
grant execute on function public.remove_push_subscription(text) to authenticated;

-- ---------------------------------------------------------------------
-- 9. API ACCESS. New Supabase projects don't expose tables to the API
-- until granted. Signed-in users get exactly this; row-level security
-- (section 7) then decides which rows. Visitors (anon) get nothing.
-- ---------------------------------------------------------------------
grant usage on schema public to anon, authenticated;
grant select on public.profiles, public.products, public.product_changes, public.sales, public.sale_items,
                public.stock_movements, public.rooms, public.bookings, public.booking_changes, public.v_sale_totals
  to authenticated;
grant insert on public.stock_movements, public.bookings, public.rooms to authenticated;
grant update on public.rooms to authenticated;
-- products and profiles: column-level insert/update grants in section 7; bookings: update columns in section 7.
grant execute on function public.my_role(), public.is_admin(), public.is_manager(), public.is_staff() to authenticated;

-- ---------------------------------------------------------------------
-- 10. LIVE UPDATES (Sales log and Bookings refresh by themselves)
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['sales', 'bookings', 'shifts', 'announcements'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 11. STARTING DATA: the printed menu and the website's placeholder rooms.
-- Food costs start at 0: set each item's cost in Inventory so profit is real.
-- ---------------------------------------------------------------------
insert into public.rooms (id, name, bed, max_guests, rate, color, sort) values
  ('room-a', 'Sample Room A', 'Queen bed',   2, 1800, '#4f8f8a', 1),
  ('room-b', 'Sample Room B', 'Family room', 4, 3200, '#b0703c', 2)
on conflict (id) do nothing;

insert into public.products (code, name, category, kind, selling_price, sort) values
  ('CC01', 'Wander Signature Breakfast', 'Classic Comforts', 'made', 295, 1),
  ('CC02', 'Rise & Shine Breakfast',     'Classic Comforts', 'made', 295, 2),
  ('CC03', 'Ramen',                      'Classic Comforts', 'made', 120, 3),
  ('SW01', 'Waffle Hearts',              'Sweet Treats',     'made', 165, 1),
  ('SW02', 'Pancake Haven',              'Sweet Treats',     'made', 165, 2),
  ('SW03', 'Yogurt Parfait',             'Sweet Treats',     'made', 145, 3),
  ('FP01', 'Corned Beef Plate',          'Filipino Plates',  'made', 195, 1),
  ('FP02', 'Tocino Plate',               'Filipino Plates',  'made', 195, 2),
  ('FP03', 'Spam Plate',                 'Filipino Plates',  'made', 195, 3),
  ('FP04', 'Hotdog Plate',               'Filipino Plates',  'made', 195, 4),
  ('FP05', 'Ham Plate',                  'Filipino Plates',  'made', 195, 5),
  ('FP06', 'Chorizo Plate',              'Filipino Plates',  'made', 195, 6),
  ('FP07', 'Sardines Run Plate',         'Filipino Plates',  'made', 195, 7),
  ('CM01', 'Bacon + Longaniza',          'Combo Meals',      'made', 245, 1),
  ('CM02', 'Sausage + Ham',              'Combo Meals',      'made', 245, 2),
  ('SN01', 'Spam & Jam',                 'Sandwiches',       'made', 159, 1),
  ('SN02', 'Mango Cream Cheese',         'Sandwiches',       'made', 159, 2),
  ('SN03', 'Tuna Melt',                  'Sandwiches',       'made', 149, 3),
  ('SN04', 'Ham & Egg',                  'Sandwiches',       'made', 145, 4),
  ('SN05', 'Egg & Cheese',               'Sandwiches',       'made', 129, 5),
  ('PA01', 'Creamy Carbonara',           'Pasta',            'made', 229, 1),
  ('PA02', 'Pasta Sardines',             'Pasta',            'made', 185, 2),
  ('PA03', 'Bolognese',                  'Pasta',            'made', 259, 3),
  ('PA04', 'Asian Beef Pasta',           'Pasta',            'made', 259, 4),
  ('PA05', 'Beef Penne',                 'Pasta',            'made', 259, 5),
  ('PA06', 'Sotanghon',                  'Pasta',            'made', 249, 6),
  ('BW01', 'Special Ramen',              'Comfort Bowls',    'made', 159, 1),
  ('BW02', 'Special Pancit Canton',      'Comfort Bowls',    'made', 135, 2),
  ('BW03', 'Vietnamese Pho',             'Comfort Bowls',    'made', 315, 3),
  ('HH01', 'Classic Halo Halo',          'Halo Halo',        'made', 120, 1),
  ('CF01', 'Espresso',                   'Coffee',           'made',  90, 1),
  ('CF02', 'Americano',                  'Coffee',           'made', 105, 2),
  ('CF03', 'Pour Over',                  'Coffee',           'made', 145, 3),
  ('CF04', 'Latte',                      'Coffee',           'made', 130, 4),
  ('CF05', 'Cappuccino',                 'Coffee',           'made', 139, 5),
  ('CF06', 'Caramel Macchiato',          'Coffee',           'made', 159, 6),
  ('CF07', 'Spanish Latte',              'Coffee',           'made', 139, 7),
  ('CF08', 'Hazelnut Latte',             'Coffee',           'made', 145, 8),
  ('CF09', 'Vanilla Latte',              'Coffee',           'made', 195, 9),
  ('CF10', 'Vietnamese Coffee',          'Coffee',           'made', 159, 10),
  ('CF11', 'Mocha',                      'Coffee',           'made', 145, 11),
  ('SG01', 'Sunrise Spice',              'Signatures',       'made', 165, 1),
  ('SG02', 'Orange Americano',           'Signatures',       'made', 155, 2),
  ('SG03', 'Coconut Americano',          'Signatures',       'made', 165, 3),
  ('SG04', 'Strawberry Latte',           'Signatures',       'made', 165, 4),
  ('SG05', 'Rose Latte',                 'Signatures',       'made', 165, 5),
  ('SG06', 'Mango Latte',                'Signatures',       'made', 165, 6),
  ('NC01', 'Fruit Shake',                'Non-Coffee',       'made', 115, 1),
  ('NC02', 'Oreo Smoothie',              'Non-Coffee',       'made', 115, 2),
  ('NC03', 'Money Business',             'Non-Coffee',       'made', 125, 3),
  ('NC04', 'Strawberry Daydream',        'Non-Coffee',       'made', 125, 4),
  ('NC05', 'Red Velvet Crush',           'Non-Coffee',       'made', 125, 5),
  ('NC06', 'Matcha Latte',               'Non-Coffee',       'made', 135, 6),
  ('NC07', 'Strawberry Matcha',          'Non-Coffee',       'made', 165, 7),
  ('NC08', 'Golden Milk / Pink Milk',    'Non-Coffee',       'made',  99, 8),
  ('AD01', 'Add black coffee or juice',  'Add-ons',          'made',  50, 1),
  ('AD02', 'Add cheese slice',           'Add-ons',          'made',  20, 2),
  -- What's New posters (Nov 2026); the website sells these by the same codes
  ('NW01', 'Homestyle Chicken',          'What''s New',      'made', 165, 1),
  ('NW02', 'Crispy Pata (ala carte)',    'What''s New',      'made', 665, 2),
  ('NW03', 'Crispy Pata Group Meal',     'What''s New',      'made', 799, 3),
  ('NW04', 'Vietnamese Salad',           'What''s New',      'made', 249, 4),
  ('NW05', 'Crispy Lumpia',              'What''s New',      'made', 129, 5),
  -- delivery fees by distance (the website's DELIVERY.tiers): see migration 20261209000000_delivery_fees.sql
  ('DL01', 'Delivery fee (up to 1 km)',  'Delivery',         'made',  40, 1),
  ('DL02', 'Delivery fee (1–3 km)',      'Delivery',         'made',  55, 2),
  ('DL03', 'Delivery fee (3 km and beyond)', 'Delivery',   'made',  80, 3)
on conflict (code) do nothing;

-- ---------------------------------------------------------------------
-- 12. WEBSITE: online room bookings and cafe pre-orders
-- The website (WanderCafe-monset) runs on this project: it reads products (code, selling_price, is_active)
-- for its menu and prices, and writes with the service key. It saves an unpaid
-- booking / order at checkout, then on PayMongo's "paid" webhook calls ONE function:
--   bookings: confirm_web_booking(ref, payment_id)        -> 'confirmed' | 'conflict' | 'unchanged'
--   orders:   record_web_order(ref, payment_id, method)   -> the POS sale id (shows on the order board)
-- Orders paid by GCash QR, bank transfer or cash skip PayMongo: the website calls
--   record_web_order(ref, null, method, p_verified => false, p_extra => ...) at once; the note says PAYMENT TO VERIFY.
-- Both are safe to retry (PayMongo retries) and only the service key may call them.
-- Website-side steps: integrations/website/README.md.
-- ---------------------------------------------------------------------
create table if not exists public.orders (
  id          bigint generated always as identity primary key,
  ref         text not null unique,                 -- WDO-...
  items       jsonb not null,                       -- [{ code, label, unit, qty, extras: [code] }], unit in pesos
  total       int  not null,                        -- centavos, what PayMongo charged
  mode        text not null,                        -- 'pickup' | 'dine-in'
  ready_date  date not null,
  ready_time  text not null,                        -- "10:30", Manila
  name        text not null,
  email       text not null,
  phone       text not null,
  notes       text not null default '',
  status      text not null default 'pending',      -- pending -> paid; the kitchen status lives on the sale
  payment_id  text,
  created_at  timestamptz not null default now()
);
alter table public.orders add column if not exists sale_id uuid references public.sales(id);
alter table public.orders enable row level security; -- no policies: only the service key reads or writes it

-- Paid by hand (GCash QR, bank transfer, cash) and delivery: migrations/20261207000000_manual_payments_delivery.sql
alter table public.orders add column if not exists payment_method    text;             -- 'gcash' | 'cash' | 'bank_transfer' (null: PayMongo)
alter table public.orders add column if not exists proof_path        text;             -- payment-proofs/<path>, the receipt screenshot
alter table public.orders add column if not exists proof_token       text unique;      -- the key in the website's /api/proof?t= link
alter table public.orders add column if not exists delivery_lat      double precision; -- mode 'delivery': the guest's exact pin
alter table public.orders add column if not exists delivery_lng      double precision;
alter table public.orders add column if not exists delivery_address  text;             -- house, street, landmark for the rider
alter table public.orders add column if not exists paid_at           timestamptz;      -- staff confirmed a GCash / bank payment
alter table public.orders add column if not exists dispatched_at     timestamptz;      -- delivery: the rider has left
-- migrations/20261222000000_order_alerts.sql
-- When someone tapped "Got it" on the new-order alert, and who. Orders from before this existed count as
-- seen, but only the first time this runs: running it again must not silence an order nobody has seen.
do $$
begin
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'orders' and column_name = 'seen_at') then
    alter table public.orders add column seen_at timestamptz;
    update public.orders set seen_at = now() where sale_id is not null;
  end if;
end $$;
alter table public.orders add column if not exists seen_by uuid references public.profiles(id) on delete set null;
-- migrations/20261222020000_deny_orders.sql
-- Denied on the order board: what the guest reads on the website's tracking page. A manager's reason for
-- voiding in Sales is not copied here, so it stays private.
alter table public.orders add column if not exists denied_at     timestamptz;
alter table public.orders add column if not exists denied_reason text;
alter table public.orders add column if not exists denied_note   text;
alter table public.sales add column if not exists denied boolean not null default false; -- voided from the order board (deny_order)
-- orders.mode: 'pickup' | 'dine-in' | 'delivery'
-- orders.status: pending -> paid (PayMongo) | to_verify -> paid (checked by hand on the order board)
alter table public.orders drop constraint if exists orders_mode_check;
alter table public.orders add constraint orders_mode_check check (mode in ('pickup', 'dine-in', 'delivery'));
alter table public.orders drop constraint if exists orders_status_check;
alter table public.orders add constraint orders_status_check
  check (status in ('pending', 'to_verify', 'paid', 'preparing', 'ready', 'completed', 'cancelled', 'expired'));

-- Receipt screenshots. Private, no policies: only the service key (the website) reads or writes them.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('payment-proofs', 'payment-proofs', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;
-- anyone on shift reads receipts (signed links) to check payments: migrations/20261222020000_deny_orders.sql
drop policy if exists "Managers read payment receipts" on storage.objects;
drop policy if exists "Staff read payment receipts" on storage.objects;
create policy "Staff read payment receipts" on storage.objects
  for select to authenticated
  using (bucket_id = 'payment-proofs' and public.is_staff());

-- Menu photos (Inventory › Details): public, so the website menu can show them; only managers change them.
-- The dashboard shrinks each photo before upload. migrations/20261207040000_menu_photos.sql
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

-- New arguments: drop the old signature so PostgREST calls are never ambiguous.
drop function if exists public.record_web_order(text, text, text);

create or replace function public.record_web_order(
  p_ref text, p_payment_id text default null, p_method text default null,
  p_verified boolean default true, p_extra text default null)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  o       public.orders%rowtype;
  v_items jsonb := '[]'::jsonb;
  v_miss  text[] := '{}';
  v_line  jsonb;
  v_code  text;
  v_pid   uuid;
  v_sale  uuid;
  v_total numeric;
  v_ready timestamptz;
  v_note  text;
  v_pay   text;
begin
  if not public.is_service() then
    raise exception 'Not authorized';
  end if;
  select * into o from public.orders where ref = p_ref for update;
  if not found then
    raise exception 'No website order %', p_ref;
  end if;
  if o.sale_id is not null then
    return o.sale_id; -- a retry
  end if;

  -- Website lines carry the POS product code (plus paid extras' codes). Anything unknown goes in the note.
  for v_line in select * from jsonb_array_elements(o.items) loop
    foreach v_code in array array_prepend(v_line->>'code', coalesce(array(select jsonb_array_elements_text(v_line->'extras')), '{}')) loop
      v_pid := (select id from public.products where code = v_code and is_active);
      if v_pid is null then
        v_miss := v_miss || format('%s x%s', coalesce(v_line->>'label', v_code, '?'), v_line->>'qty');
        exit; -- the item itself is unknown: don't add its extras alone
      end if;
      v_items := v_items || jsonb_build_object('product_id', v_pid, 'qty', (v_line->>'qty')::int);
    end loop;
  end loop;
  if jsonb_array_length(v_items) = 0 then
    raise exception 'Website order % has no items the POS knows (add product codes to the website menu)', p_ref;
  end if;

  v_pay := case p_method when 'gcash' then 'gcash' when 'paymaya' then 'maya' when 'maya' then 'maya' when 'card' then 'card'
                         when 'cash' then 'cash' when 'bank_transfer' then 'bank_transfer' else 'other' end;
  v_ready := (o.ready_date + o.ready_time::time) at time zone 'Asia/Manila';
  v_note := concat_ws(' · ',
    nullif(o.notes, ''),
    nullif(p_extra, ''),
    case when cardinality(v_miss) > 0 then 'NOT ON THE POS MENU: ' || array_to_string(v_miss, ', ') end);

  -- Same path as the register (prices, stock, sale items), keyed so a retry never doubles it.
  v_sale := public.record_sale(v_items, 'other', 0, null, o.name, nullif(v_note, ''), md5(o.ref)::uuid, null,
                               case o.mode when 'dine-in' then 'dine_in' when 'delivery' then 'delivery' else 'take_out' end);
  select total into v_total from public.sales where id = v_sale;
  if round(v_total * 100) <> o.total then
    v_note := concat_ws(' · ', nullif(v_note, ''), format('%s P%s, POS PRICE P%s', case when p_verified then 'PAID ONLINE' else 'WEBSITE TOTAL' end,
                               to_char(o.total / 100.0, 'FM999990.00'), to_char(v_total, 'FM999990.00')));
  end if;
  update public.sales
     set source = 'web', web_ref = o.ref, ready_at = v_ready, note = nullif(v_note, ''),
         payment_method = v_pay,
         payment_ref = p_payment_id,
         order_status = 'preparing', completed_at = null -- someone hands it over, even if it's all bottled
   where id = v_sale;
  update public.orders
     set status = case when p_verified then 'paid' else 'to_verify' end,
         payment_id = coalesce(p_payment_id, payment_id), sale_id = v_sale
   where id = o.id;
  return v_sale;
end $$;

create or replace function public.confirm_web_booking(p_ref text, p_payment_id text default null)
returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_service() then
    raise exception 'Not authorized';
  end if;
  -- A pending hold, or one that lapsed while the guest paid. A cancelled booking stays cancelled.
  update public.bookings set status = 'confirmed', paid = greatest(paid, deposit), payment_id = p_payment_id
   where ref = p_ref and status in ('pending', 'expired');
  return case when found then 'confirmed' else 'unchanged' end;
exception when exclusion_violation then
  -- Paid after the hold lapsed and the nights were taken meanwhile: flag it for a refund.
  update public.bookings set status = 'conflict', paid = greatest(paid, deposit), payment_id = p_payment_id where ref = p_ref;
  return 'conflict';
end $$;

-- A GCash / bank payment checked against the guest's receipt: the order is paid. Anyone on shift. Safe to repeat.
create or replace function public.verify_web_payment(p_sale_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  o public.orders%rowtype;
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  select * into o from public.orders where sale_id = p_sale_id for update;
  if not found then
    raise exception 'That is not a website order';
  end if;
  if o.status = 'cancelled' or exists (select 1 from public.sales where id = p_sale_id and status = 'voided') then
    raise exception 'That order was denied or voided';
  end if;
  if o.status = 'paid' then
    return;
  end if;
  update public.orders set status = 'paid', paid_at = now() where id = o.id;
  update public.sales
     set note = regexp_replace(note, '^PAYMENT TO VERIFY \(([^)]*)\)', 'PAID (\1, verified)')
   where id = p_sale_id;
end $$;

-- Delivery orders: the rider has left (p_out true), or not yet after all (false). Anyone on shift.
create or replace function public.set_web_dispatched(p_sale_id uuid, p_out boolean)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  update public.orders
     set dispatched_at = case when p_out then coalesce(dispatched_at, now()) end
   where sale_id = p_sale_id and mode = 'delivery';
  if not found then
    raise exception 'That is not a website delivery order';
  end if;
end $$;

revoke all on function public.verify_web_payment(uuid), public.set_web_dispatched(uuid, boolean) from public, anon;
grant execute on function public.verify_web_payment(uuid), public.set_web_dispatched(uuid, boolean) to authenticated;

-- An order that can't go ahead (bad receipt, wrong amount, sold out...). Anyone on shift, while it's still
-- preparing. Final: the sale is voided with the reason and who, and a website guest sees the reason and note.
create or replace function public.deny_order(p_sale_id uuid, p_reason text, p_note text default null)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_reason text := trim(coalesce(p_reason, ''));
  v_note   text := nullif(trim(coalesce(p_note, '')), '');
  s        public.sales%rowtype;
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  if v_reason = '' or length(v_reason) > 100 then
    raise exception 'Pick a reason';
  end if;
  if v_reason = 'Other' and v_note is null then
    raise exception 'Write what is wrong with the order';
  end if;
  if length(v_note) > 300 then
    raise exception 'Keep the note under 300 characters';
  end if;
  -- the website order first, then the sale: the same order as verify_web_payment, so the two can't deadlock
  perform 1 from public.orders where sale_id = p_sale_id for update;
  select * into s from public.sales where id = p_sale_id for update;
  if not found then
    raise exception 'Order not found';
  end if;
  if s.status = 'voided' then
    raise exception 'This order was already denied or voided';
  end if;
  if s.order_status <> 'preparing' then
    raise exception 'This order is already done. Move it back to preparing first';
  end if;
  perform public.void_sale_core(p_sale_id, case when v_reason = 'Other' then v_note else concat_ws(': ', v_reason, v_note) end);
  update public.sales set denied = true where id = p_sale_id;
  update public.orders
     set status = 'cancelled', denied_at = now(), denied_reason = v_reason, denied_note = v_note
   where sale_id = p_sale_id;
end $$;

-- Orders denied today, newest first, for the bottom of the board. Anyone on shift.
create or replace function public.denied_orders()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  return (
    select coalesce(jsonb_agg(o order by o.denied_at desc), '[]'::jsonb) from (
      select s.id, s.sale_no, s.customer_name, s.order_type, s.voided_at as denied_at, s.void_reason as reason,
             pf.full_name as denied_by
        from public.sales s
        left join public.profiles pf on pf.id = s.voided_by
       where s.denied and (s.voided_at at time zone 'Asia/Manila')::date = (now() at time zone 'Asia/Manila')::date
       order by s.voided_at desc
       limit 50
    ) o
  );
end $$;

revoke all on function public.deny_order(uuid, text, text), public.denied_orders() from public, anon;
grant execute on function public.deny_order(uuid, text, text), public.denied_orders() to authenticated;

-- The new-order alert: website orders nobody has acknowledged yet, pre-orders for later days included.
-- Voided and finished orders drop out by themselves. Anyone on shift.
create or replace function public.new_web_orders()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  return (
    select coalesce(jsonb_agg(o order by o.placed_at), '[]'::jsonb) from (
      select s.id, s.sale_no, s.customer_name, s.order_type, s.total, s.ready_at, w.created_at as placed_at,
             -- the delivery fee is a sale item too, but nobody has to make it
             (select coalesce(sum(si.qty), 0) from public.sale_items si
                left join public.products p on p.id = si.product_id
               where si.sale_id = s.id and coalesce(p.code, '') not like 'DL%') as item_count
        from public.orders w
        join public.sales s on s.id = w.sale_id
       where w.seen_at is null and s.status = 'completed' and s.order_status = 'preparing'
       order by w.created_at
       limit 50
    ) o
  );
end $$;

-- "Got it": quiets the alert on every device. The first person to tap is the one recorded. Anyone on shift.
create or replace function public.ack_web_orders(p_sale_ids uuid[])
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_staff() then
    raise exception 'Not authorized';
  end if;
  update public.orders set seen_at = now(), seen_by = auth.uid()
   where sale_id = any(p_sale_ids) and seen_at is null;
end $$;

revoke all on function public.new_web_orders(), public.ack_web_orders(uuid[]) from public, anon;
grant execute on function public.new_web_orders(), public.ack_web_orders(uuid[]) to authenticated;

-- The website's service key (Data API): this project doesn't auto-grant tables to API roles.
-- migrations/20261207010000_website_service_grants.sql
grant usage on schema public to service_role;
grant select on public.products, public.sales, public.rooms to service_role;
grant select, insert, update on public.orders, public.bookings to service_role;
-- The dashboard's server routes (server/notify.js, server/staff.js): migrations/20261222010000_server_grants.sql
grant select on public.profiles, public.announcements, public.push_subscriptions to service_role;
grant update (full_name, role) on public.profiles to service_role;
grant delete on public.push_subscriptions to service_role;

revoke all on function public.record_web_order(text, text, text, boolean, text), public.confirm_web_booking(text, text) from public, anon, authenticated;
grant execute on function public.record_web_order(text, text, text, boolean, text), public.confirm_web_booking(text, text) to service_role;

notify pgrst, 'reload schema';

-- =====================================================================
-- AFTER RUNNING
-- 1. Authentication › Sign In / Providers: turn OFF "Allow new users to sign up".
-- 2. Authentication › Users › Add user (yourself, auto-confirm), then make yourself admin:
--      update public.profiles set role = 'admin'
--      where id = (select id from auth.users where email = 'you@example.com');
-- Everyone after that is added from the dashboard's Staff page.
-- =====================================================================
