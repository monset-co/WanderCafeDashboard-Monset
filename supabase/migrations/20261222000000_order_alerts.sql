-- Loud alerts for new website orders. Run once in Supabase > SQL Editor, before deploying the dashboard
-- that uses it. Safe to run again. (supabase/schema.sql has the same.)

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

-- The board and the pre-orders list also say whether an order was seen, and by whom.
create or replace function public.order_board()
returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  v_mgr boolean := public.is_manager();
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
             -- for checking a payment: managers and admins only
             case when v_mgr then w.total end as web_total,
             case when v_mgr then w.proof_path end as web_proof,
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
declare
  v_mgr boolean := public.is_manager();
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
             case when v_mgr then w.total end as web_total,
             case when v_mgr then w.proof_path end as web_proof,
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
