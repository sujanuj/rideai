select count(*) from trips where ST_DWithin(pickup, ST_SetSRID(ST_MakePoint(-73.9855, 40.7580), 4326)::geography, 500);
