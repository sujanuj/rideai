\set uid random(328, 50327)
select * from trips where rider_id = :uid or driver_id = :uid order by requested_at desc limit 20;
