/* OsquerySql - builds the SQL text of the visual inventory query builder. No DOM, no jQuery, so it can be tested
 * on its own (console/_tests/osquery_sql.test.js).
 *
 *   OsquerySql.build({ table: 'apps', columns: ['name', 'path'], where: <QueryBuilder rules or null>,
 *                      orderBy: 'name', orderDir: 'ASC', limit: 100, columnTypes: {name: 'text'} }) -> 'SELECT ...;'
 *   OsquerySql.quoteIdent(name)   -> name, or "name" when it is not a plain lower case identifier
 *   OsquerySql.literal(value, type)
 *
 * Values are written as SQL literals: osquery runs the text as is on the client, there is no parameter binding.
 * Strings are single quoted with ' doubled, numbers only when the column is numeric and the text is a number.
 * The server checks the final text again (osq_core.validate_sql), this only has to produce valid, safe SQL.
 */
(function (root, factory) {
    if (typeof module === 'object' && module.exports) module.exports = factory();
    else root.OsquerySql = factory();
}(typeof self !== 'undefined' ? self : this, function () {
    'use strict';

    var PLAIN = /^[a-z_][a-z0-9_]*$/;
    var RESERVED = /^(abort|all|and|as|asc|between|by|case|cast|check|collate|column|create|cross|default|delete|desc|distinct|drop|else|end|escape|except|exists|from|full|group|having|in|index|inner|insert|intersect|into|is|isnull|join|left|like|limit|match|natural|not|notnull|null|offset|on|or|order|outer|primary|right|select|set|table|then|to|union|unique|update|using|values|when|where|with)$/;

    function quoteIdent(name) {
        name = String(name);
        if (PLAIN.test(name) && !RESERVED.test(name)) return name;
        return '"' + name.replace(/"/g, '""') + '"';
    }

    function isNumeric(type) { return type === 'integer' || type === 'double'; }

    function literal(value, type) {
        if (value === null || value === undefined) return 'NULL';
        var text = String(value);
        // a NUL ends a C string: the client would run a shorter query than the one written here
        if (text.indexOf('\u0000') >= 0) throw new Error('A value can not contain a NUL character.');
        if (isNumeric(type)) {
            var t = text.trim();
            if (/^-?\d+(\.\d+)?$/.test(t)) return t.replace(/^(-?)0+(?=\d)/, '$1');
            // not a number in a numeric column: a text compare keeps the query valid instead of failing on the client
        }
        return "'" + text.replace(/'/g, "''") + "'";
    }

    function likeLiteral(value, pattern) {
        // LIKE: % and _ in what the user typed are literal text, the builder adds the wildcards itself
        if (String(value).indexOf('\u0000') >= 0) throw new Error('A value can not contain a NUL character.');
        var text = String(value).replace(/[\\%_]/g, function (c) { return '\\' + c; });
        return "'" + (pattern.replace('%s', text)).replace(/'/g, "''") + "' ESCAPE '\\'";
    }

    var OPERATORS = {
        equal: function (c, v, t) { return c + ' = ' + literal(v[0], t); },
        not_equal: function (c, v, t) { return c + ' <> ' + literal(v[0], t); },
        less: function (c, v, t) { return c + ' < ' + literal(v[0], t); },
        less_or_equal: function (c, v, t) { return c + ' <= ' + literal(v[0], t); },
        greater: function (c, v, t) { return c + ' > ' + literal(v[0], t); },
        greater_or_equal: function (c, v, t) { return c + ' >= ' + literal(v[0], t); },
        between: function (c, v, t) { return c + ' BETWEEN ' + literal(v[0], t) + ' AND ' + literal(v[1], t); },
        not_between: function (c, v, t) { return c + ' NOT BETWEEN ' + literal(v[0], t) + ' AND ' + literal(v[1], t); },
        begins_with: function (c, v) { return c + ' LIKE ' + likeLiteral(v[0], '%s%'); },
        not_begins_with: function (c, v) { return c + ' NOT LIKE ' + likeLiteral(v[0], '%s%'); },
        contains: function (c, v) { return c + ' LIKE ' + likeLiteral(v[0], '%%s%'); },
        not_contains: function (c, v) { return c + ' NOT LIKE ' + likeLiteral(v[0], '%%s%'); },
        ends_with: function (c, v) { return c + ' LIKE ' + likeLiteral(v[0], '%%s'); },
        not_ends_with: function (c, v) { return c + ' NOT LIKE ' + likeLiteral(v[0], '%%s'); },
        is_empty: function (c) { return "(" + c + " = '' OR " + c + ' IS NULL)'; },
        is_not_empty: function (c) { return "(" + c + " <> '' AND " + c + ' IS NOT NULL)'; },
        is_null: function (c) { return c + ' IS NULL'; },
        is_not_null: function (c) { return c + ' IS NOT NULL'; },
        in: function (c, v, t) { return c + ' IN (' + v.map(function (x) { return literal(x, t); }).join(', ') + ')'; },
        not_in: function (c, v, t) { return c + ' NOT IN (' + v.map(function (x) { return literal(x, t); }).join(', ') + ')'; }
    };

    function values(rule) {
        var v = rule.value;
        if (v === undefined || v === null) return [];
        return Array.isArray(v) ? v : [v];
    }

    /* QueryBuilder's getRules() tree -> a WHERE expression ('' when there is nothing to filter) */
    function where(group, types) {
        if (!group || !group.rules || !group.rules.length) return '';
        var parts = [];
        group.rules.forEach(function (r) {
            if (r.rules) {
                var inner = where(r, types);
                if (inner) parts.push('(' + inner + ')');
                return;
            }
            var op = OPERATORS[r.operator];
            if (!op) throw new Error('Unsupported operator: ' + r.operator);
            var col = quoteIdent(r.field);
            parts.push(op(col, values(r), (types || {})[r.field]));
        });
        var text = parts.join(group.condition === 'OR' ? ' OR ' : ' AND ');
        return group.not ? 'NOT (' + text + ')' : text;
    }

    function build(spec) {
        if (!spec || !spec.table) throw new Error('Choose a table.');
        var cols = (spec.columns && spec.columns.length) ? spec.columns.map(quoteIdent).join(', ') : '*';
        var sql = 'SELECT ' + cols + ' FROM ' + quoteIdent(spec.table);
        var w = where(spec.where, spec.columnTypes);
        if (w) sql += ' WHERE ' + w;
        if (spec.orderBy) sql += ' ORDER BY ' + quoteIdent(spec.orderBy) + (String(spec.orderDir).toUpperCase() === 'DESC' ? ' DESC' : ' ASC');
        if (spec.limit !== undefined && spec.limit !== null && spec.limit !== '') {
            var n = parseInt(spec.limit, 10);
            if (!(n >= 1)) throw new Error('Limit must be a number of 1 or more.');
            sql += ' LIMIT ' + n;
        }
        return sql + ';';
    }

    return { build: build, where: where, quoteIdent: quoteIdent, literal: literal, OPERATORS: Object.keys(OPERATORS) };
}));
