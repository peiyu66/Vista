#!/usr/bin/env python3
"""Summarize only 258's numeric journal. Absent evidence stays absent."""
from pathlib import Path
import json

def number(row, key):
    n = row.get(key)
    return n if isinstance(n, (float, int)) else None

def between(fields, a, b):
    start, end = number(fields, a), number(fields, b)
    return None if start is None or end is None or end < start else round(end - start, 1)

def report(lines, build="258"):
    seen = {}
    for line in lines:
        try:
            row = json.loads(line)
        except (TypeError, ValueError):
            continue
        if not isinstance(row, dict) or row.get("event") != "seekLatency258" or str(row.get("build")) != build:
            continue
        if not isinstance(row.get("fields"), dict):
            continue
        seen[(row.get("run"), row.get("sequence"))] = row
    for row in sorted(seen.values(), key=lambda r: (r.get("wallTime", 0), r.get("sequence", 0))):
        f = row["fields"]
        yield {
            "run": row.get("run"), "sequence": row.get("sequence"), "wallTime": row.get("wallTime"),
            "source": {1:"local", 2:"smb"}.get(f.get("sourceKind"), "unknown"),
            "container": {1:"mp4", 2:"m4v", 3:"mov", 4:"mkv"}.get(f.get("seekContainer"), "unknown"),
            "route": "snap" if f.get("seekSnapped") == 1 else "fallback",
            "indexAtDragStart": {1:"pending", 2:"unavailable", 3:"ready"}.get(f.get("seekIndexState"), "not-applicable"),
            "outcome": {1:"observed", 2:"superseded", 3:"stopped", 4:"failed", 5:"measurement-window-ended"}.get(f.get("outcome"), "unknown"),
            "rawTarget": f.get("seekRawTarget"), "submittedTarget": f.get("seekTarget"),
            "submittedTick": f.get("seekMediaTick"), "submittedTimescale": f.get("seekMediaTimescale"),
            "firstPTS": f.get("seekFirstPTS"), "nearTargetPTS": f.get("framePTS"),
            "releaseToIssueMS": f.get("seekIssueMS"),
            "issueToFirstDemandMS": between(f,"seekIssueMS","seekFirstReadMS"),
            "firstDemandToFirstResponseMS": between(f,"seekFirstReadMS","seekFirstResponseMS"),
            "callbackToTargetMS": between(f,"seekCallbackMS","seekTargetFrameMS"),
            "callbackToLastResponseMS": between(f,"seekCallbackMS","seekLastResponseMS"),
            "readSpanBeforeCallbackMS": f.get("seekReadSpanBeforeCallbackMS"),
            "readSpanAfterCallbackMS": f.get("seekReadSpanAfterCallbackMS"),
            "noTrackedDemandAfterCallbackMS": f.get("seekNoDemandAfterCallbackMS"),
            "deliveredAfterCallbackBytes": f.get("seekAfterCallbackBytes"),
            "lastResponseToCallbackMS": between(f,"seekLastResponseMS","seekCallbackMS"),
            "callbackToFirstFrameMS": between(f,"seekCallbackMS","seekFirstFrameMS"),
            "releaseToFirstFrameMS": f.get("seekFirstFrameMS"),
            "releaseToNearTargetMS": f.get("seekTargetFrameMS"),
            "releaseToEngineReturnMS": f.get("seekEngineMS"),
            "releaseToRendererNotificationMS": f.get("seekRendererMS"),
            "deliveredBytesFromNewRequests": f.get("seekDeliveredBytes"),
            "droppedRows": row.get("dropped",0),
            "durationMS": f.get("durationMS"),
        }

if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--build", choices=["258","259","260","261","262"], default="258")
    parser.add_argument("paths", nargs="+")
    args = parser.parse_args()
    sources = [q for p in map(Path, args.paths) for q in (p.glob("*.jsonl") if p.is_dir() else [p])]
    rows = report((line for p in sources for line in p.read_bytes().splitlines()), build=args.build)
    print(json.dumps(list(rows),ensure_ascii=False,indent=2,allow_nan=False))
