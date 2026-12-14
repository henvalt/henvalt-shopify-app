DO $$
DECLARE s jsonb;
BEGIN
 s:=henvalt.control_plane_dashboard_summary('fixture-a.myshopify.com','2026-12-01','2026-12-02');
 IF (s#>>'{metrics,revenueRecovered}')::numeric <= 90 THEN
   RAISE EXCEPTION 'baseline fixture did not reproduce tenant-wide reporting';
 END IF;
 RAISE NOTICE 'PASS baseline reproduces tenant-wide reporting defect';
END $$;
