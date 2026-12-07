-- The owner checks the guest's receipt before confirming a GCash / bank-transfer payment, in the dashboard.
--   * managers and admins can read the private payment-proofs bucket (signed links from the dashboard)
--   * order_board gives managers what they need to check: the receipt's path, the amount due, the ref
--     (staff still see no money, as before)
--   * only managers and admins can confirm a payment

drop policy if exists "Managers read payment receipts" on storage.objects;
create policy "Managers read payment receipts" on storage.objects
  for select to authenticated
  using (bucket_id = 'payment-proofs' and public.is_manager());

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
             coalesce(pf.full_name, case when s.source = 'web' then 'Website' end, 'Unknown') as staff_name,
             s.source, s.ready_at,
             -- website orders only: 'to_verify' | 'paid' | 'cash', the payment method, the mode, the rider leaving
             case when w.id is null then null
                  when w.status = 'paid' then 'paid'
                  when w.payment_method = 'cash' then 'cash'
                  else 'to_verify' end as web_payment,
             w.payment_method as web_method, w.mode as web_mode, w.dispatched_at,
             w.ref as web_ref, w.created_at as web_placed_at,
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

-- A GCash / bank payment checked against the guest's receipt: the order is paid. Managers and admins. Safe to repeat.
create or replace function public.verify_web_payment(p_sale_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  o public.orders%rowtype;
begin
  if not public.is_manager() then
    raise exception 'Only the owner or a manager can confirm a payment';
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

notify pgrst, 'reload schema';
