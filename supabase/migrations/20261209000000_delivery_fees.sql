-- Delivery fees, by straight-line distance from the cafe to the guest's map pin (up to 5 km).
-- The website adds the matching fee line to every delivery order's items, so record_web_order
-- rings it up like any product and the sale total matches what the guest paid.
-- Change a fee's price in Inventory and the website follows. The distance bands live in the
-- website's src/lib/order.js (DELIVERY.tiers). Staff can also ring these up on the Register.
insert into public.products (code, name, category, kind, selling_price, sort) values
  ('DL01', 'Delivery fee (up to 1 km)',   'Delivery', 'made', 40, 1),
  ('DL02', 'Delivery fee (1–3 km)',       'Delivery', 'made', 55, 2),
  ('DL03', 'Delivery fee (town proper)',  'Delivery', 'made', 80, 3)
on conflict (code) do nothing;
