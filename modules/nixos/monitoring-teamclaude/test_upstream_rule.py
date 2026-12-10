"""Feed edi's actual "TeamClaude cannot reach upstream" query to Prometheus.

argv: <rules json> <out tests json>. Scenarios: the 2026-12-10 outage shape
pages, a normal hour, a quiet night with a few 502s, and a stale exporter
file do not.
"""
import json
from pathlib import Path
import sys

raw = json.loads(Path(sys.argv[1]).read_text())
rule = {r['uid']: r for r in raw}['teamclaude-upstream-failing']
assert rule['labels'] == {'severity': 'critical'} and rule['for'] == '10m'
assert rule['noDataState'] == 'OK' and rule['execErrState'] == 'Error'
assert rule['data'][1]['model']['conditions'][0]['evaluator'] == {'params': [0], 'type': 'gt'}
expr = rule['data'][0]['model']['expr']


def status(code, n, instance='som'):
    return {'series': f'teamclaude_requests_recent{{instance="{instance}",job="integrations/unix",status="{code}"}}',
            'values': f'{n}x59'}


def collected(at, instance='som'):
    return {'series': f'teamclaude_requests_recent_collected_timestamp_seconds{{instance="{instance}",job="integrations/unix"}}',
            'values': f'{at}x59'}


def test(inputs, fires):
    return {'interval': '1m', 'input_series': inputs,
            'promql_expr_test': [{'expr': expr, 'eval_time': '1h',
                                  'exp_samples': [{'labels': '{instance="som"}', 'value': fires}] if fires is not None else []}]}


tests = [
    # 09:40-09:50 on 2026-12-10: 65 of 89 requests 502.
    test([status(502, 65), status(200, 20), status(404, 4), collected(3500)], 65),
    # A busy normal window: a handful of 502s among hundreds.
    test([status(502, 7), status(200, 880), collected(3500)], None),
    # Quiet night: few requests, most failing, below the floor of 20.
    test([status(502, 10), status(200, 2), collected(3500)], None),
    # Stale file re-scraped by Alloy (collected 20 min before eval).
    test([status(502, 65), status(200, 20), collected(2400)], None),
    # Another gateway's series never count.
    test([status(502, 65, 'other'), status(200, 1, 'other'), collected(3500, 'other')], None),
]
Path(sys.argv[2]).write_text(json.dumps({'evaluation_interval': '1m', 'tests': tests}))
print(f'Assembled {len(tests)} upstream-failing scenarios from the actual edi rule')
