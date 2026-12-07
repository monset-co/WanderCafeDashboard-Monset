-- The website (WanderCafe-monset) talks to this project with the service key over the Data API.
-- This project doesn't hand new tables to the API roles automatically, and schema.sql only granted
-- signed-in staff (authenticated), so service_role could read nothing: the website's menu silently fell
-- back to its own hardcoded names and prices, and it couldn't save orders. Grant exactly what it uses:
--   products  read code, name, price, on/off (the menu)              api/_db.js loadMenu
--   orders    save, read, cancel website orders                      api/order.js, api/track.js, api/proof.js
--   sales     read kitchen status (Done, voided) for order tracking  api/track.js
--   bookings, rooms  room booking, for when the B&B goes online      api/checkout.js, api/availability.js
grant usage on schema public to service_role;
grant select on public.products, public.sales, public.rooms to service_role;
grant select, insert, update on public.orders, public.bookings to service_role;
