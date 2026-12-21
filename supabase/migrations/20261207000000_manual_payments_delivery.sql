-- Website orders paid by GCash QR, bank transfer or cash, checked by hand; delivery to a map pin.
-- The website saves the order, uploads the receipt screenshot to the private payment-proofs bucket,
-- then calls record_web_order(..., p_verified => false, p_extra => '<payment, receipt link, delivery>').
-- The order goes straight onto the order board, its note starting "PAYMENT TO VERIFY" (or "CASH ON ...").
-- PayMongo's webhook keeps calling record_web_order(ref, payment_id, method): the defaults keep it as before.

alter table public.orders add column if not exists payment_method    text;             -- 'gcash' | 'cash' | 'bank_transfer' (null: PayMongo)
alter table public.orders add column if not exists proof_path        text;             -- payment-proofs/<path>, the receipt screenshot
alter table public.orders add column if not exists proof_token       text unique;      -- the key in the website's /api/proof?t= link
alter table public.orders add column if not exists delivery_lat      double precision; -- mode 'delivery': the guest's exact pin
alter table public.orders add column if not exists delivery_lng      double precision;
alter table public.orders add column if not exists delivery_address  text;             -- house, street, landmark for the rider
alter table public.orders add column if not exists paid_at           timestamptz;      -- staff confirmed a GCash / bank payment
alter table public.orders add column if not exists dispatched_at     timestamptz;      -- delivery: the rider has left
-- orders.mode: 'pickup' | 'dine-in' | 'delivery'
-- orders.status: pending -> paid (PayMongo) | to_verify -> paid (checked by hand on the order board)

-- Receipt screenshots. Private, no policies: only the service key (the website) reads or writes them.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('payment-proofs', 'payment-proofs', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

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
    case
      when p_verified then null
      when v_pay = 'cash' then 'CASH ' || case o.mode when 'delivery' then 'ON DELIVERY' when 'dine-in' then 'AT THE TABLE' else 'ON PICKUP' end
      else 'PAYMENT TO VERIFY (' || case v_pay when 'gcash' then 'GCash' when 'bank_transfer' then 'bank transfer' else v_pay end || ')'
    end,
    'Website ' || o.ref,
    case o.mode when 'delivery' then 'Deliver ' else 'Ready ' end || to_char(v_ready at time zone 'Asia/Manila', 'Dy Mon FMDD, FMHH12:MI AM'),
    o.phone,
    nullif(o.notes, ''),
    nullif(p_extra, ''),
    case when cardinality(v_miss) > 0 then 'NOT ON THE POS MENU: ' || array_to_string(v_miss, ', ') end);

  -- Same path as the register (prices, stock, sale items), keyed so a retry never doubles it.
  v_sale := public.record_sale(v_items, 'other', 0, null, o.name, v_note, md5(o.ref)::uuid, null,
                               case o.mode when 'dine-in' then 'dine_in' when 'delivery' then 'delivery' else 'take_out' end);
  select total into v_total from public.sales where id = v_sale;
  if round(v_total * 100) <> o.total then
    v_note := v_note || format(' · %s P%s, POS PRICE P%s', case when p_verified then 'PAID ONLINE' else 'WEBSITE TOTAL' end,
                               to_char(o.total / 100.0, 'FM999990.00'), to_char(v_total, 'FM999990.00'));
  end if;
  update public.sales
     set source = 'web', web_ref = o.ref, ready_at = v_ready, note = v_note,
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

revoke all on function public.record_web_order(text, text, text, boolean, text) from public, anon, authenticated;
grant execute on function public.record_web_order(text, text, text, boolean, text) to service_role;

-- ---------------------------------------------------------------------
-- Order board: website orders show how they're paid and whether the rider has left; staff confirm
-- payments and mark deliveries from there. The website's /api/track reads the same columns.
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
             coalesce(pf.full_name, case when s.source = 'web' then 'Website' end, 'Unknown') as staff_name,
             s.source, s.ready_at,
             -- website orders only: 'to_verify' | 'paid' | 'cash', the payment method, the mode, the rider leaving
             case when w.id is null then null
                  when w.status = 'paid' then 'paid'
                  when w.payment_method = 'cash' then 'cash'
                  else 'to_verify' end as web_payment,
             w.payment_method as web_method, w.mode as web_mode, w.dispatched_at,
             (select coalesce(jsonb_agg(jsonb_build_object('name', si.product_name, 'qty', si.qty) order by si.product_name), '[]'::jsonb)
                from public.sale_items si where si.sale_id = s.id) as items
        from public.sales s
        left join public.profiles pf on pf.id = s.staff_id
        left join public.orders w on w.sale_id = s.id
       where s.status = 'completed'
         and (s.ready_at is null or (s.ready_at at time zone 'Asia/Manila')::date <= (now() at time zone 'Asia/Manila')::date)
         and (s.order_status = 'preparing'
              or (s.completed_at at time zone 'Asia/Manila')::date = (now() at time zone 'Asia/Manila')::date)
       order by s.sold_at desc
       limit 120
    ) o
  );
end $$;

-- A GCash / bank payment checked in the GCash app or bank: the order is paid. Anyone on shift. Safe to repeat.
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

notify pgrst, 'reload schema';
