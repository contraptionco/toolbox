import datetime as dt
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location('bully_scheduler', Path(__file__).with_name('scheduler.py'))
scheduler = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(scheduler)


class SchedulerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.path = Path(self.temp.name) / 'state.sqlite3'
        self.db = scheduler.connect(self.path)
    def tearDown(self):
        self.db.close(); self.temp.cleanup()
    @patch.dict('os.environ', EDITORIAL_JOBS_ENABLED='1')
    def test_editorial_opt_in_primary_and_once(self):
        now = dt.datetime(2027, 1, 1, 12, 5, tzinfo=dt.timezone.utc)
        calls = []
        send = lambda path, _: calls.append(path) or 200
        scheduler.tick(self.db, now, 'parallel', '', send)
        self.assertEqual([], calls)
        for _ in range(2):
            scheduler.tick(self.db, now, 'primary', 'fixture', send)
        self.assertEqual([scheduler.POSTCARD, scheduler.EDITORIAL], calls)
        self.assertEqual([scheduler.EDITORIAL], scheduler.due(now.replace(day=2)))
        with patch.dict('os.environ', EDITORIAL_JOBS_ENABLED='true'):
            self.assertEqual([], scheduler.due(now))

    def test_roster_and_utc_matches(self):
        self.assertEqual({'/api/cron/suppression-sync': '*/15 * * * *', '/api/cron/bell-retention': '17 10 * * *',
                          '/api/cron/subscriber-backup': '0 11 1 * *', '/api/cron/morning-report': '*/15 11,12 * * *',
                          '/api/cron/analytics-report': '*/15 11,12 * * *',
                          '/api/cron/post-report': '20 * * * *'}, scheduler.SCHEDULES)
        self.assertEqual(['/api/cron/bell-retention'], scheduler.due(dt.datetime(2026,11,27,10,17,tzinfo=dt.timezone.utc)))
        self.assertEqual(4, len(scheduler.due(dt.datetime(2026,12,1,11,0,tzinfo=dt.timezone.utc))))
    def test_daily_reports_share_both_dst_safe_morning_windows(self):
        reports = {'/api/cron/morning-report', '/api/cron/analytics-report'}
        for hour in (11, 12):
            for minute in (0, 15, 30, 45):
                with self.subTest(hour=hour, minute=minute):
                    now = dt.datetime(2026,11,27,hour,minute,tzinfo=dt.timezone.utc)
                    self.assertTrue(reports.issubset(scheduler.due(now)))
        for hour, minute in ((10, 45), (11, 1), (12, 59), (13, 0)):
            with self.subTest(hour=hour, minute=minute):
                now = dt.datetime(2026,11,27,hour,minute,tzinfo=dt.timezone.utc)
                self.assertTrue(reports.isdisjoint(scheduler.due(now)))
    def test_post_report_scan_runs_hourly_at_twenty_past(self):
        for hour in range(24):
            with self.subTest(hour=hour):
                now = dt.datetime(2026,12,7,hour,20,tzinfo=dt.timezone.utc)
                self.assertIn('/api/cron/post-report', scheduler.due(now))
        for minute in (0, 15, 19, 21, 45):
            with self.subTest(minute=minute):
                now = dt.datetime(2026,12,7,11,minute,tzinfo=dt.timezone.utc)
                self.assertNotIn('/api/cron/post-report', scheduler.due(now))
    def test_post_report_failure_waits_for_next_hour(self):
        now = dt.datetime(2026,12,7,14,20,tzinfo=dt.timezone.utc)
        sent = []
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda path,_: sent.append(path) or 404)
        self.assertEqual(['/api/cron/post-report'], sent)
        self.assertFalse(scheduler.healthy(self.db, now.timestamp()))
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda *_: self.fail('same-minute retry'))
        # Tick every minute, as the dispatcher does, so other jobs are not missed.
        for minutes in range(1, 61):
            later = now + dt.timedelta(minutes=minutes)
            scheduler.tick(self.db, later, 'primary', 'fixture', lambda path,_: sent.append(path) or 200)
        self.assertEqual(2, sent.count('/api/cron/post-report'))
        self.assertTrue(scheduler.healthy(self.db, later.timestamp()))
    def test_parallel_never_claims_or_sends(self):
        scheduler.tick(self.db, dt.datetime(2026,12,1,11,0,tzinfo=dt.timezone.utc), 'parallel', '', lambda *_: self.fail('parallel send'))
        self.assertEqual(0, self.db.execute('SELECT count(*) FROM attempts').fetchone()[0])
    def test_two_dispatchers_and_restarts_cannot_duplicate_interval(self):
        now = dt.datetime(2026,12,1,11,0,tzinfo=dt.timezone.utc)
        sent=[]
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda path,_: sent.append(path) or 200)
        other=scheduler.connect(self.path)
        try: scheduler.tick(other, now, 'primary', 'fixture', lambda *_: self.fail('duplicate send'))
        finally: other.close()
        self.assertEqual({'/api/cron/suppression-sync', '/api/cron/subscriber-backup',
                          '/api/cron/morning-report', '/api/cron/analytics-report'}, set(sent))
        self.assertEqual(4,len(sent)); self.assertTrue(scheduler.healthy(self.db, now.timestamp()))
    def test_ambiguous_failed_delivery_is_not_retried_and_is_unhealthy(self):
        now=dt.datetime(2026,11,27,13,0,tzinfo=dt.timezone.utc)
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda *_: None)
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda *_: self.fail('retry ambiguous send'))
        self.assertFalse(scheduler.healthy(self.db, now.timestamp()))
    def test_analytics_failure_waits_for_next_scheduled_attempt(self):
        now = dt.datetime(2026,11,27,12,0,tzinfo=dt.timezone.utc)
        sent = []
        def send(path, _secret):
            sent.append(path)
            return 503 if path == '/api/cron/analytics-report' else 200
        scheduler.tick(self.db, now, 'primary', 'fixture', send)
        self.assertEqual(1, sent.count('/api/cron/analytics-report'))
        self.assertFalse(scheduler.healthy(self.db, now.timestamp()))
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda *_: self.fail('same-minute retry'))
        later = now + dt.timedelta(minutes=15)
        scheduler.tick(self.db, later, 'primary', 'fixture', lambda *_: 200)
        self.assertTrue(scheduler.healthy(self.db, later.timestamp()))
    def test_crash_after_claim_never_replays(self):
        now=dt.datetime(2026,11,27,13,0,tzinfo=dt.timezone.utc)
        self.assertTrue(scheduler.claim(self.db, '/api/cron/suppression-sync', int(now.timestamp())//60))
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda *_: self.fail('retry interrupted attempt'))
        self.assertFalse(scheduler.healthy(self.db, now.timestamp()+601))
    def test_downtime_is_recorded_without_backfilling_email(self):
        scheduler.tick(self.db, dt.datetime(2026,12,1,10,59,tzinfo=dt.timezone.utc), 'primary','fixture')
        now=dt.datetime(2026,12,1,11,1,tzinfo=dt.timezone.utc)
        scheduler.tick(self.db, now, 'primary', 'fixture', lambda *_: self.fail('old send'))
        for path in ('/api/cron/subscriber-backup', '/api/cron/morning-report', '/api/cron/analytics-report'):
            self.assertEqual('missed', self.db.execute('SELECT status FROM attempts WHERE path=?', (path,)).fetchone()[0])
        self.assertFalse(scheduler.healthy(self.db, now.timestamp()))


if __name__ == '__main__': unittest.main()
