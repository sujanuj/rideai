\set tid random(1004, 1001003)
select * from trip_events where trip_id = :tid order by created_at, id;
