import json
import unittest
from slow_scrub import report


class SlowScrubTests(unittest.TestCase):
    def setUp(self):
        self.row = {
            "event": "seekLatency258", "build": "258", "run": 1, "sequence": 7,
            "fields": {"sourceKind": 1, "seekContainer": 4, "seekSnapped": 0,
                       "seekIndexState": 1, "seekRawTarget": 30.0, "seekTarget": 30,
                       "seekIssueMS": 5, "seekEngineMS": 360, "seekFirstFrameMS": 371,
                       "seekTargetFrameMS": 390, "outcome": 5, "framePTS": 30.1},
        }

    def test_deduplicates_and_does_not_invent_missing_fields(self):
        line = json.dumps(self.row)
        rows = list(report([b"{partial", line, line, json.dumps(self.row | {"build": "257"})]))
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual((row["container"], row["route"], row["indexAtDragStart"]),
                         ("mkv", "fallback", "pending"))
        self.assertIsNone(row["issueToFirstDemandMS"])
        self.assertIsNone(row["callbackToFirstFrameMS"])

    def test_uses_observed_boundaries_and_not_negative_intervals(self):
        self.row["fields"].update(seekFirstReadMS=12, seekFirstResponseMS=89,
                                  seekLastResponseMS=120, seekCallbackMS=300)
        row = next(report([json.dumps(self.row)]))
        self.assertEqual(row["issueToFirstDemandMS"], 7)
        self.assertEqual(row["lastResponseToCallbackMS"], 180)
        self.assertEqual(row["callbackToFirstFrameMS"], 71)
        self.row["fields"]["seekLastResponseMS"] = 311
        row = next(report([json.dumps(self.row)]))
        self.assertIsNone(row["lastResponseToCallbackMS"])

    def test_keeps_new_post_callback_supply_and_idle_separate(self):
        self.row["build"] = "259"
        self.row["fields"].update(seekCallbackMS=90, seekLastResponseMS=350,
                                  seekReadSpanAfterCallbackMS=200, seekNoDemandAfterCallbackMS=47,
                                  seekAfterCallbackBytes=1024)
        line = json.dumps(self.row)
        self.assertEqual(list(report([line])), [])
        row = next(report([line], build="259"))
        self.assertEqual(row["callbackToTargetMS"], 300)
        self.assertEqual(row["callbackToLastResponseMS"], 260)
        self.assertEqual(row["readSpanAfterCallbackMS"], 200)
        self.assertEqual(row["noTrackedDemandAfterCallbackMS"], 47)
        self.assertEqual(row["deliveredAfterCallbackBytes"], 1024)
        self.assertIsNone(row["lastResponseToCallbackMS"])


if __name__ == "__main__":
    unittest.main()
