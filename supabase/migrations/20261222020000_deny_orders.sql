-- Deny an order from the order board, with a reason the guest sees. Anyone on shift can now deny orders,
-- open payment receipts and confirm payments; revenue and analytics stay with managers and admins.
-- Run once in Supabase > SQL Editor, before deploying the dashboard and website that use it. Safe to run again.

-- Denied on the order board: what the guest reads on the website's tracking page. A manager's reason for
-- voiding in Sales is not copied here, so it stays private.
alter table public.orders add column if not exists denied_at     timestamptz;
alter table public.orders add column if not exists denied_reason text;
alter table public.orders add column if not exists denied_note   text;
alter table public.sales add column if not exists denied boolean not null default false; -- voided from the order board (deny_order)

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

-- Receipts and confirming a payment: anyone on shift.
drop policy if exists "Managers read payment receipts" on storage.objects;
drop policy if exists "Staff read payment receipts" on storage.objects;
create policy "Staff read payment receipts" on storage.objects
  for select to authenticated
  using (bucket_id = 'payment-proofs' and public.is_staff());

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

notify pgrst, 'reload schema';
