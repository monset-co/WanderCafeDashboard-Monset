-- The live orders table carries check constraints from the website's earlier schema (not in schema.sql):
--   mode in (pickup, dine-in);  status in (pending, paid, preparing, ready, completed, cancelled)
-- Widen them for delivery orders and payments checked by hand (to_verify), keeping every old value.
alter table public.orders drop constraint if exists orders_mode_check;
alter table public.orders add constraint orders_mode_check check (mode in ('pickup', 'dine-in', 'delivery'));
alter table public.orders drop constraint if exists orders_status_check;
alter table public.orders add constraint orders_status_check
  check (status in ('pending', 'to_verify', 'paid', 'preparing', 'ready', 'completed', 'cancelled', 'expired'));
