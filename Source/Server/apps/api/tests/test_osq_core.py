import json, os
from pathlib import Path

import pytest

from mpapi.shared import osq_core as core

HERE = Path(__file__).parent
FIX = json.loads((HERE / 'fixtures' / 'hash_parity.json').read_text(encoding='utf-8'))


@pytest.mark.parametrize('case', FIX['rows'], ids=lambda c: c['name'])
def test_row_hash_fixture(case):
    assert core.canonical_row(case['row'], case['ignore_columns']) == case['canonical']
    assert core.row_hash(case['row'], case['ignore_columns']) == case['row_hash']


@pytest.mark.parametrize('case', FIX['results'], ids=lambda c: c['name'])
def test_result_hash_fixture(case):
    assert core.result_hash(case['row_hashes']) == case['result_hash']


def test_console_copy_is_identical():
    console = HERE.parents[1] / 'console' / 'mpconsole' / 'osq_core.py'
    assert console.read_text() == (HERE.parent / 'mpapi' / 'shared' / 'osq_core.py').read_text()


GOOD = [
    ('SELECT name FROM apps;', ['apps']),
    ('select a.name from apps a join os_version o on 1=1', ['apps', 'os_version']),
    ('SELECT * FROM (SELECT name FROM apps) WHERE name LIKE \'%;%\'', ['apps']),
    ('WITH x AS (SELECT name FROM apps) SELECT * FROM x', ['apps']),
    ('SELECT name FROM apps, system_info', ['apps', 'system_info']),
    ('SELECT name FROM apps -- trailing comment', ['apps']),
    ("SELECT 'drop table x' AS s FROM os_version", ['os_version']),
    ('SELECT n FROM "apps"', ['apps']),
]


@pytest.mark.parametrize('sql,tables', GOOD)
def test_valid_sql(sql, tables):
    assert core.validate_sql(sql)[1] == tables


BAD = ['', '   ', 'DELETE FROM apps', 'SELECT 1; SELECT 2', 'SELECT name FROM apps; DROP TABLE x',
       'SELECT * FROM process_events', 'select * from x join file_events e on 1=1',
       'SELECT 1', 'PRAGMA table_info(apps)', 'WITH x AS (SELECT 1 FROM apps) INSERT INTO t SELECT 1',
       "SELECT 'unterminated FROM apps", 'SELECT * FROM apps /* open', 'ATTACH DATABASE x AS y']


@pytest.mark.parametrize('sql', BAD)
def test_invalid_sql(sql):
    with pytest.raises(core.SqlError):
        core.validate_sql(sql)


def test_trailing_semicolon_removed():
    assert core.validate_sql('SELECT name FROM apps ;  ')[0] == 'SELECT name FROM apps'


H = 'a' * 64


def _result(**kw):
    p = {'client_id': 'C1', 'query': 'apps', 'query_version': 1, 'collected_at': 1, 'mode': 'snapshot',
         'full': False, 'result_hash': H, 'rows': [{'a': 1}]}
    p.update(kw)
    return p


def test_result_ok_and_values_become_strings():
    out = core.validate_result(_result(), 'C1')
    assert out['rows'] == [{'a': '1'}]


@pytest.mark.parametrize('kw', [
    {'client_id': 'other'}, {'query': 'bad name!'}, {'mode': 'x'}, {'result_hash': 'zz'}, {'query_version': 0},
    {'collected_at': -1}, {'rows': 'no'}, {'rows': [1]}, {'full': 'yes'}, {'query_version': True}])
def test_result_rejected(kw):
    with pytest.raises(core.PayloadError):
        core.validate_result(_result(**kw), 'C1')


def test_result_diff_shape():
    p = _result(mode='diff', rows=None, added=[{'row_hash': H, 'data': {'a': 'b'}}], removed=[H])
    out = core.validate_result(p, 'C1')
    assert out['rows'] == [] and out['removed'] == [H]
    with pytest.raises(core.PayloadError):
        core.validate_result(_result(mode='diff', added=[{'row_hash': 'x', 'data': {}}]), 'C1')


def test_row_cap():
    with pytest.raises(core.PayloadError):
        core.validate_result(_result(rows=[{}] * 3), 'C1', max_rows=2)


def test_capabilities():
    out = core.validate_capabilities({'osquery_version': '5.1', 'tables': ['Apps', 'apps', 'bad name', 7]})
    assert out == {'osquery_version': '5.1', 'tables': ['apps']}
    with pytest.raises(core.PayloadError):
        core.validate_capabilities({'tables': []})
