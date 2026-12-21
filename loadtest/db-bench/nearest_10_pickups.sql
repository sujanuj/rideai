select id from trips order by pickup <-> ST_SetSRID(ST_MakePoint(-73.9855, 40.7580), 4326)::geography limit 10;
