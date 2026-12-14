"""UTC normalization for Prow timestamps."""

import unittest

from lib.parser import parse_prowjob
from lib.timestamps import utc_timestamp


class TestTimestamps(unittest.TestCase):
    def test_normalization(self):
        cases = {
            '2026-11-17T01:30:45+02:00': '2026-11-16T23:30:45Z',
            '2026-11-17T01:30:45-05:00': '2026-11-17T06:30:45Z',
            '2026-11-17T01:30:45': '2026-11-17T01:30:45Z',
            '2026-11-17 01:30:45 UTC': '2026-11-17T01:30:45Z',
            'unknown': 'unknown',
            '': '',
        }
        for source, expected in cases.items():
            with self.subTest(source=source):
                self.assertEqual(utc_timestamp(source), expected)

    def test_prowjob_times_and_duration(self):
        parsed = parse_prowjob({'status': {
            'startTime': '2026-11-17T01:30:00+02:00',
            'completionTime': '2026-11-17T00:30:00Z',
        }})
        self.assertEqual(parsed['start_time'], '2026-11-16T23:30:00Z')
        self.assertEqual(parsed['completion_time'], '2026-11-17T00:30:00Z')
        self.assertEqual(parsed['duration_seconds'], 3600)
