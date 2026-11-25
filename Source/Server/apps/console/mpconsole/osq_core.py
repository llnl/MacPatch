"""
osquery inventory: the rules both sides must agree on. Standard library only.

An identical copy lives in console/mpconsole/osq_core.py (the console and the API are separate
packages); api/tests/test_osq_core.py fails when the two differ. Change both together.

Hashing (the agent must produce the same values, see api/tests/fixtures/hash_parity.json)
	row_hash     SHA-256 (hex) of the canonical JSON of the row: ignore_columns removed, every value a
	             string (null becomes ''), keys sorted by code point, separators ',' and ':', no
	             whitespace, non-ASCII written as is (not \\uXXXX), '/' not escaped.
	result_hash  SHA-256 (hex) of the sorted, distinct row_hash values joined with '\\n'
	             (the empty result hashes the empty string).
"""
import hashlib
import json
import re

__all__ = ['SqlError', 'PayloadError', 'canonical_row', 'row_hash', 'result_hash', 'validate_sql',
           'sql_tables', 'validate_result', 'validate_capabilities', 'pack_hash']

HEX64 = re.compile(r'^[0-9a-f]{64}$')
NAME = re.compile(r'^[A-Za-z0-9_.-]{1,64}$')
TABLE = re.compile(r'^[a-z_][a-z0-9_]{0,127}$')
MODES = ('snapshot', 'diff')


class SqlError(ValueError):
	pass


class PayloadError(ValueError):
	pass


# --------------------------------------------------------------------------- hashing

def _text(value):
	return '' if value is None else value if isinstance(value, str) else str(value)


def canonical_row(row, ignore_columns=()):
	ignore = set(ignore_columns or ())
	data = {str(k): _text(v) for k, v in row.items() if k not in ignore}
	return json.dumps(data, sort_keys=True, separators=(',', ':'), ensure_ascii=False)


def row_hash(row, ignore_columns=()):
	return hashlib.sha256(canonical_row(row, ignore_columns).encode('utf-8')).hexdigest()


def result_hash(row_hashes):
	return hashlib.sha256('\n'.join(sorted(set(row_hashes))).encode('utf-8')).hexdigest()


def pack_hash(body):
	"""ETag value of a pack response body (a JSON-able dict)."""
	return hashlib.sha256(json.dumps(body, sort_keys=True, separators=(',', ':')).encode('utf-8')).hexdigest()


# --------------------------------------------------------------------------- SQL

_TOKEN = re.compile(r"'(?:[^']|'')*'|\"(?:[^\"]|\"\")*\"|`[^`]*`|--[^\n]*|/\*.*?\*/", re.S)
_FORBIDDEN = re.compile(r'\b(insert|update|delete|drop|create|alter|attach|detach|pragma|vacuum|reindex)\b')
_WORD = re.compile(r'[a-z_][a-z0-9_.]*|\(|\)|,|\S')
_FROM_END = {'where', 'group', 'order', 'limit', 'having', 'union', 'intersect', 'except', 'on', 'using', 'window',
			 'join', 'natural', 'left', 'right', 'inner', 'cross', 'outer', 'full', 'select', 'from'}
_CTE = re.compile(r'(?:\bwith(?:\s+recursive)?|,)\s*([a-z_][a-z0-9_]*)\s*(?:\([^)]*\))?\s+as\s*(?:not\s+materialized\s*|materialized\s*)?\(')


def _mask(sql):
	"""Lower case copy without comments; string literals become 0 and quoted identifiers bare words."""
	def sub(m):
		t = m.group(0)
		if t.startswith("'"):
			return ' 0 '
		if t[0] in '"`':
			return t[1:-1]
		return ' '
	out = _TOKEN.sub(sub, sql).lower()
	if "'" in out or '"' in out or '`' in out or '/*' in out:
		raise SqlError('Unterminated quote or comment.')
	return out


def validate_sql(sql):
	"""Check a query is one SELECT (or WITH ... SELECT) statement that reads no event table.
	Returns (sql without a trailing ';', sorted table names). Raises SqlError."""
	if not isinstance(sql, str) or not sql.strip():
		raise SqlError('SQL is empty.')
	sql = sql.strip()
	masked = _mask(sql)
	stripped = masked.rstrip()
	if stripped.endswith(';'):
		stripped = stripped[:-1]
		sql = sql.rstrip()[:-1].rstrip()
	if ';' in stripped:
		raise SqlError('Only one statement is allowed.')
	if not re.match(r'\s*(select|with)\b', stripped):
		raise SqlError('Only SELECT statements are allowed.')
	if _FORBIDDEN.search(stripped):
		raise SqlError('Only read-only statements are allowed.')
	tables = _tables(stripped)
	for t in tables:
		if t.endswith('_events'):
			raise SqlError('Event tables (%s) are not available to the agent.' % t)
	if not tables:
		raise SqlError('The query does not read from a table.')
	return sql, tables


def sql_tables(sql):
	"""Table names a query reads (CTE names excluded), lower case and sorted."""
	return _tables(_mask(sql))


def _tables(masked):
	ctes = set(_CTE.findall(masked))
	found = set()
	toks = _WORD.findall(masked)
	n = len(toks)

	def add(i):
		# toks[i] is a name; a following '(' means a table function or a CTE definition
		name = toks[i]
		nxt = toks[i + 1] if i + 1 < n else ''
		if nxt != '(' and re.match(r'^[a-z_]', name) and name not in _FROM_END:
			found.add(name)

	for i, t in enumerate(toks):
		if t == 'join' and i + 1 < n:
			add(i + 1)
		elif t == 'from':
			depth, j, expect = 0, i + 1, True
			while j < n:
				w = toks[j]
				if w == '(':
					depth += 1
				elif w == ')':
					if depth == 0:
						break
					depth -= 1
				elif depth == 0:
					if w in _FROM_END:
						break
					if w == ',':
						expect = True
					elif expect:
						add(j)
						expect = False
				j += 1
	return sorted(found - ctes)


# --------------------------------------------------------------------------- payloads

def _int(value, field, minimum=0):
	if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
		raise PayloadError('%s must be an integer >= %d.' % (field, minimum))
	return value


def validate_result(p, client_id=None, max_rows=200000):
	"""Validate one /results payload and return a clean dict. Raises PayloadError."""
	if not isinstance(p, dict):
		raise PayloadError('Payload must be an object.')
	if not isinstance(p.get('client_id'), str) or not p['client_id'] or len(p['client_id']) > 64:
		raise PayloadError('client_id is missing or invalid.')
	if client_id is not None and p['client_id'] != client_id:
		raise PayloadError('client_id does not match the request.')
	query = p.get('query')
	if not isinstance(query, str) or not NAME.match(query):
		raise PayloadError('query is missing or invalid.')
	mode = p.get('mode')
	if mode not in MODES:
		raise PayloadError('mode must be snapshot or diff.')
	full = p.get('full', False)
	if not isinstance(full, bool):
		raise PayloadError('full must be a boolean.')
	rhash = p.get('result_hash')
	if not isinstance(rhash, str) or not HEX64.match(rhash):
		raise PayloadError('result_hash must be 64 lower case hex characters.')

	out = {'client_id': p['client_id'], 'query': query, 'mode': mode, 'full': full, 'result_hash': rhash,
		   'query_version': _int(p.get('query_version'), 'query_version', 1),
		   'collected_at': _int(p.get('collected_at'), 'collected_at'),
		   'rows': [], 'added': [], 'removed': []}

	if mode == 'snapshot' or full:
		rows = p.get('rows')
		if not isinstance(rows, list):
			raise PayloadError('rows must be a list.')
		if len(rows) > max_rows:
			raise PayloadError('Too many rows (%d, limit %d).' % (len(rows), max_rows))
		for r in rows:
			if not isinstance(r, dict):
				raise PayloadError('Each row must be an object.')
		out['rows'] = [{str(k): _text(v) for k, v in r.items()} for r in rows]
	else:
		added, removed = p.get('added', []), p.get('removed', [])
		if not isinstance(added, list) or not isinstance(removed, list):
			raise PayloadError('added and removed must be lists.')
		if len(added) + len(removed) > max_rows:
			raise PayloadError('Too many rows (limit %d).' % max_rows)
		for a in added:
			if not isinstance(a, dict) or not isinstance(a.get('row_hash'), str) or not HEX64.match(a['row_hash']) \
					or not isinstance(a.get('data'), dict):
				raise PayloadError('Each added entry needs row_hash and data.')
			out['added'].append({'row_hash': a['row_hash'], 'data': {str(k): _text(v) for k, v in a['data'].items()}})
		for h in removed:
			if not isinstance(h, str) or not HEX64.match(h):
				raise PayloadError('removed must be a list of row hashes.')
		out['removed'] = list(removed)
	return out


def validate_capabilities(p, client_id=None, max_tables=2000):
	if not isinstance(p, dict):
		raise PayloadError('Payload must be an object.')
	if client_id is not None and p.get('client_id') not in (None, client_id):
		raise PayloadError('client_id does not match the request.')
	ver = p.get('osquery_version')
	if not isinstance(ver, str) or not 0 < len(ver) <= 32:
		raise PayloadError('osquery_version is missing or invalid.')
	tables = p.get('tables')
	if not isinstance(tables, list) or len(tables) > max_tables:
		raise PayloadError('tables must be a list.')
	clean = sorted({t.lower() for t in tables if isinstance(t, str) and TABLE.match(t.lower())})
	return {'osquery_version': ver, 'tables': clean}
