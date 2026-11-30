// Run: node --test _tests/osquery_sql.test.js   (no dependencies)
const test = require('node:test');
const assert = require('node:assert');
const S = require('../mpconsole/static/static_components/macpatch/osquery-sql.js');

const rule = (field, operator, value) => ({ field, operator, value });
const group = (condition, rules, not) => ({ condition, rules, not: !!not });
const sql = (where, extra) => S.build(Object.assign({ table: 'apps', where }, extra));

test('select * when no column is picked, no where when no rule', () => {
  assert.strictEqual(S.build({ table: 'processes' }), 'SELECT * FROM processes;');
  assert.strictEqual(S.build({ table: 'processes', columns: ['pid', 'name'] }), 'SELECT pid, name FROM processes;');
  assert.strictEqual(sql(group('AND', [])), 'SELECT * FROM apps;');
});

test('a table is required', () => {
  assert.throws(() => S.build({}), /Choose a table/);
});

test('strings are quoted and a quote is doubled: an injected value stays a value', () => {
  const out = sql(group('AND', [rule('name', 'equal', "x'; DROP TABLE apps; --")]));
  assert.strictEqual(out, "SELECT * FROM apps WHERE name = 'x''; DROP TABLE apps; --';");
  const out2 = sql(group('AND', [rule('name', 'equal', "'' OR 1=1 --")]));
  assert.strictEqual(out2, "SELECT * FROM apps WHERE name = ''''' OR 1=1 --';");
});

test('numbers are bare only in numeric columns and only when they are numbers', () => {
  const t = { pid: 'integer', name: 'text', cpu: 'double' };
  assert.strictEqual(sql(group('AND', [rule('pid', 'greater', '100')]), { columnTypes: t }), 'SELECT * FROM apps WHERE pid > 100;');
  assert.strictEqual(sql(group('AND', [rule('cpu', 'less', '1.5')]), { columnTypes: t }), 'SELECT * FROM apps WHERE cpu < 1.5;');
  assert.strictEqual(sql(group('AND', [rule('name', 'equal', '100')]), { columnTypes: t }), "SELECT * FROM apps WHERE name = '100';");
  // not a number in a numeric column: stays a quoted string, never raw text in the query
  assert.strictEqual(sql(group('AND', [rule('pid', 'equal', '1 OR 1=1')]), { columnTypes: t }), "SELECT * FROM apps WHERE pid = '1 OR 1=1';");
  assert.strictEqual(sql(group('AND', [rule('pid', 'equal', '007')]), { columnTypes: t }), 'SELECT * FROM apps WHERE pid = 7;');
});

test('LIKE operators escape % and _ in what the user typed', () => {
  assert.strictEqual(sql(group('AND', [rule('name', 'contains', '50%_off')])), "SELECT * FROM apps WHERE name LIKE '%50\\%\\_off%' ESCAPE '\\';");
  assert.strictEqual(sql(group('AND', [rule('name', 'begins_with', 'Goo')])), "SELECT * FROM apps WHERE name LIKE 'Goo%' ESCAPE '\\';");
  assert.strictEqual(sql(group('AND', [rule('name', 'not_ends_with', '.app')])), "SELECT * FROM apps WHERE name NOT LIKE '%.app' ESCAPE '\\';");
  assert.strictEqual(sql(group('AND', [rule('name', 'contains', "o'neil")])), "SELECT * FROM apps WHERE name LIKE '%o''neil%' ESCAPE '\\';");
});

test('every operator the builder offers produces SQL', () => {
  const need2 = ['between', 'not_between'], many = ['in', 'not_in'], none = ['is_empty', 'is_not_empty', 'is_null', 'is_not_null'];
  S.OPERATORS.forEach((op) => {
    const v = need2.includes(op) ? ['1', '2'] : many.includes(op) ? ['a', 'b'] : none.includes(op) ? null : 'x';
    const out = sql(group('AND', [rule('name', op, v)]));
    assert.match(out, /^SELECT \* FROM apps WHERE .+;$/, op);
  });
  assert.strictEqual(sql(group('AND', [rule('pid', 'between', ['1', '5'])]), { columnTypes: { pid: 'integer' } }), 'SELECT * FROM apps WHERE pid BETWEEN 1 AND 5;');
  assert.strictEqual(sql(group('AND', [rule('name', 'in', ['a', "b'c"])])), "SELECT * FROM apps WHERE name IN ('a', 'b''c');");
  assert.strictEqual(sql(group('AND', [rule('name', 'is_empty', null)])), "SELECT * FROM apps WHERE (name = '' OR name IS NULL);");
});

test('and / or / nested groups / not keep their meaning (parentheses where needed)', () => {
  const out = sql(group('OR', [rule('name', 'equal', 'a'), group('AND', [rule('path', 'begins_with', '/A'), rule('name', 'not_equal', 'b')])]));
  assert.strictEqual(out, "SELECT * FROM apps WHERE name = 'a' OR (path LIKE '/A%' ESCAPE '\\' AND name <> 'b');");
  assert.strictEqual(sql(group('AND', [rule('name', 'equal', 'a')], true)), "SELECT * FROM apps WHERE NOT (name = 'a');");
  assert.strictEqual(sql(group('AND', [group('AND', [])])), 'SELECT * FROM apps;');   // an empty nested group adds nothing
});

test('identifiers: plain names stay bare, odd or reserved ones are quoted', () => {
  assert.strictEqual(S.quoteIdent('bundle_identifier'), 'bundle_identifier');
  assert.strictEqual(S.quoteIdent('group'), '"group"');
  assert.strictEqual(S.quoteIdent('order'), '"order"');
  assert.strictEqual(S.quoteIdent('a b'), '"a b"');
  assert.strictEqual(S.quoteIdent('x"; DROP TABLE y; --'), '"x""; DROP TABLE y; --"');
  assert.strictEqual(S.build({ table: 'users', columns: ['uid', 'group'] }), 'SELECT uid, "group" FROM users;');
});

test('order by and limit', () => {
  assert.strictEqual(S.build({ table: 'apps', orderBy: 'name', orderDir: 'desc', limit: 25 }), 'SELECT * FROM apps ORDER BY name DESC LIMIT 25;');
  assert.strictEqual(S.build({ table: 'apps', orderBy: 'name', orderDir: 'whatever' }), 'SELECT * FROM apps ORDER BY name ASC;');
  assert.strictEqual(S.build({ table: 'apps', limit: '' }), 'SELECT * FROM apps;');
  assert.throws(() => S.build({ table: 'apps', limit: 0 }), /Limit/);
  assert.throws(() => S.build({ table: 'apps', limit: 'x; DROP' }), /Limit/);
});

test('an operator it does not know is an error, not silently dropped', () => {
  assert.throws(() => sql(group('AND', [rule('name', 'regex', 'x')])), /Unsupported operator/);
});

test('a NUL character in a value is refused, not written into the query', () => {
  assert.throws(() => sql(group('AND', [rule('name', 'equal', 'a\u0000b')])), /NUL/);
  assert.throws(() => sql(group('AND', [rule('name', 'contains', 'a\u0000b')])), /NUL/);
  assert.throws(() => sql(group('AND', [rule('name', 'in', ['ok', 'a\u0000b'])])), /NUL/);
});
