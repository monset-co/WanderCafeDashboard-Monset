-- Website orders, laid out instead of packed into one note.
--   * order_board: every card gets its total; website orders also get the guest's phone, notes, delivery
--     directions, map pin and delivery fee as their own fields (the board shows them as labelled rows
--     with a tap-to-open Google Maps link).
--   * upcoming_web_orders: pre-orders for a later date, so they're visible before their day comes
--     (order_board only shows what's due today).
--   * web_order_info: the same fields for one sale, for the Sales receipt.
--   * record_web_order: the sale's note keeps only the guest's own notes and warnings; the rest is above.
--   * DL03 renamed: the delivery area moved inland and its last band is now "3 km and beyond".
-- Website orders are GCash or bank transfer only now (no cash); old cash orders still read correctly.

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
      select s.id, s.sale_no, s.ready_at, s.order_type, s.customer_name, s.total, nullif(s.note, '') as note,
             w.ref as web_ref, w.mode as web_mode, w.payment_method as web_method,
             case when w.status = 'paid' then 'paid' when w.payment_method = 'cash' then 'cash' else 'to_verify' end as web_payment,
             w.phone as web_phone, nullif(w.notes, '') as web_notes,
             w.delivery_address as web_address, w.delivery_lat as web_lat, w.delivery_lng as web_lng,
             (select coalesce(jsonb_agg(jsonb_build_object('name', si.product_name, 'qty', si.qty) order by si.product_name), '[]'::jsonb)
                from public.sale_items si where si.sale_id = s.id) as items
        from public.sales s
        join public.orders w on w.sale_id = s.id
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

revoke all on function public.order_board() from public, anon;
revoke all on function public.upcoming_web_orders() from public, anon;
revoke all on function public.web_order_info(uuid) from public, anon;
grant execute on function public.order_board() to authenticated;
grant execute on function public.upcoming_web_orders() to authenticated;
grant execute on function public.web_order_info(uuid) to authenticated;

-- The note now holds only what isn't a field of its own: the guest's notes and any warnings.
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

revoke all on function public.record_web_order(text, text, text, boolean, text) from public, anon, authenticated;
grant execute on function public.record_web_order(text, text, text, boolean, text) to service_role;

update public.products set name = 'Delivery fee (3 km and beyond)' where code = 'DL03' and name = 'Delivery fee (town proper)';
