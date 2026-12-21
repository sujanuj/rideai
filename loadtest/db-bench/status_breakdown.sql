select status, count(*), round(avg(fare_cents)/100.0,2) from trips group by 1;
