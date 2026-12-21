select date_trunc('hour', requested_at) h, count(*), round(avg(fare_cents)/100.0,2) from trips where requested_at > now() - interval '7 days' group by 1 order by 1;
