/* OsqueryBuilder - the visual query builder of the inventory query page.
 *
 *   OsqueryBuilder.init({ root: '#vqb', catalogUrl: '...', onUse: function (sql) {...} })
 *
 * table -> columns -> filters (jQuery-QueryBuilder) -> order / limit -> SQL preview. The SQL text is made by
 * OsquerySql (osquery-sql.js); "Use this SQL" hands it to onUse, the page then validates and saves it as it
 * does for typed SQL. The table list comes from osquery-catalog.json, generated from osquery's own specs by
 * console/tools/gen_osquery_catalog.py. Nothing here talks to the server.
 */
(function (w, $) {
    'use strict';
    if (w.OsqueryBuilder) return;

    var STRING_OPS = ['equal', 'not_equal', 'contains', 'not_contains', 'begins_with', 'not_begins_with', 'ends_with', 'not_ends_with', 'is_empty', 'is_not_empty', 'in', 'not_in'];
    var NUMBER_OPS = ['equal', 'not_equal', 'less', 'less_or_equal', 'greater', 'greater_or_equal', 'between', 'not_between', 'in', 'not_in'];
    var QB_TYPE = { text: 'string', integer: 'integer', double: 'double' };

    function el(tag, props, text) {
        var e = document.createElement(tag);
        Object.keys(props || {}).forEach(function (k) { e[k] = props[k]; });
        if (text !== undefined) e.textContent = text;
        return e;
    }

    function init(opts) {
        var $root = $(opts.root);
        var catalog = null, table = null, filtersOn = false;
        var q = function (sel) { return $root.find(sel); };

        function types() {
            var t = {};
            (table ? table.columns : []).forEach(function (c) { t[c.name] = c.type; });
            return t;
        }

        function selectedColumns() {
            return q('.vqb-col:checked').map(function () { return this.value; }).get();
        }

        function rules() {
            if (!filtersOn) return null;
            var r = q('.vqb-builder').queryBuilder('getRules', { skip_empty: true });
            return r && r.rules && r.rules.length ? r : null;
        }

        function currentSql() {
            return w.OsquerySql.build({
                table: q('.vqb-table').val(), columns: selectedColumns(), where: rules(), columnTypes: types(),
                orderBy: q('.vqb-order').val(), orderDir: q('.vqb-dir').val(), limit: q('.vqb-limit').val()
            });
        }

        function refresh() {
            var $out = q('.vqb-sql'), $err = q('.vqb-error');
            $err.text('');
            if (!table) { $out.val(''); q('.vqb-use').prop('disabled', true); return; }
            try {
                $out.val(currentSql());
                q('.vqb-use').prop('disabled', false);
            } catch (e) {
                $out.val('');
                $err.text(e.message);
                q('.vqb-use').prop('disabled', true);
            }
        }

        function fillColumns() {
            var box = q('.vqb-cols').empty();
            var order = q('.vqb-order').empty().append(el('option', { value: '' }, '(none)'));
            table.columns.forEach(function (c, i) {
                if (c.hidden) return;
                var id = 'vqbc' + i;
                var div = el('div', { className: 'form-check' });
                var cb = el('input', { type: 'checkbox', className: 'form-check-input vqb-col', value: c.name, id: id });
                var lb = el('label', { className: 'form-check-label', htmlFor: id });
                lb.appendChild(el('b', {}, c.name));
                lb.appendChild(el('span', { className: 'text-muted small' }, '  ' + c.type + (c.required ? ', required filter' : '') + (c.description ? ' - ' + c.description : '')));
                div.appendChild(cb); div.appendChild(lb); box.append(div);
                order.append(el('option', { value: c.name }, c.name));
            });
        }

        function fillFilters() {
            var $b = q('.vqb-builder');
            if (filtersOn) { $b.queryBuilder('destroy'); filtersOn = false; }
            $b.empty();
            var filters = table.columns.filter(function (c) { return !c.hidden; }).map(function (c) {
                var numeric = c.type === 'integer' || c.type === 'double';
                var f = { id: c.name, label: c.name, type: QB_TYPE[c.type] || 'string', operators: numeric ? NUMBER_OPS : STRING_OPS };
                if (c.type === 'double') f.validation = { step: 'any' };
                return f;
            });
            $b.queryBuilder({ plugins: ['not-group'], filters: filters, allow_empty: true, display_empty_filter: false });
            filtersOn = true;
            $b.on('afterAddRule.queryBuilder afterDeleteRule.queryBuilder afterUpdateRuleValue.queryBuilder afterUpdateRuleFilter.queryBuilder afterUpdateRuleOperator.queryBuilder afterUpdateGroupCondition.queryBuilder afterReset.queryBuilder afterAddGroup.queryBuilder afterDeleteGroup.queryBuilder', refresh);
        }

        function pick(name) {
            table = name ? catalog.tables[name] : null;
            q('.vqb-detail').toggle(!!table);
            if (!table) { refresh(); return; }
            q('.vqb-desc').text(table.description || '');
            var req = table.columns.filter(function (c) { return c.required; }).map(function (c) { return c.name; });
            q('.vqb-required').toggle(req.length > 0).text(req.length ? 'osquery needs a filter on: ' + req.join(', ') + ' (add it under Filters, or the query returns an error).' : '');
            fillColumns();
            fillFilters();
            refresh();
        }

        function fillTables(filter) {
            var sel = q('.vqb-table'), keep = sel.val();
            sel.empty().append(el('option', { value: '' }, '- choose a table -'));
            var f = (filter || '').toLowerCase();
            Object.keys(catalog.tables).forEach(function (n) {
                var t = catalog.tables[n];
                if (f && n.toLowerCase().indexOf(f) < 0 && (t.description || '').toLowerCase().indexOf(f) < 0 &&
                    !t.columns.some(function (c) { return c.name.toLowerCase().indexOf(f) >= 0; })) return;
                sel.append(el('option', { value: n }, n));
            });
            if (keep && sel.find('option[value="' + keep + '"]').length) sel.val(keep);
        }

        // The plugin copies a rule's value into the rule only when the field fires `change` (on blur). Without this the
        // preview, and "Use this SQL", would be behind what is typed. Firing `change` on each keystroke makes the plugin
        // do its normal update; the plugin ignores it when the value did not change.
        $root.on('input', '.vqb-builder input[type="text"], .vqb-builder input[type="number"], .vqb-builder textarea', function () {
            $(this).trigger('change');
        });
        $root.on('input', '.vqb-find', function () { fillTables(this.value); });
        $root.on('change', '.vqb-table', function () { pick(this.value); });
        $root.on('change', '.vqb-col, .vqb-order, .vqb-dir', refresh);
        $root.on('input', '.vqb-limit', refresh);
        $root.on('click', '.vqb-none', function () { q('.vqb-col').prop('checked', false); refresh(); });
        $root.on('click', '.vqb-all', function () { q('.vqb-col').prop('checked', true); refresh(); });
        $root.on('click', '.vqb-use', function () {
            var sql;
            try { sql = currentSql(); } catch (e) { q('.vqb-error').text(e.message); return; }
            q('.vqb-sql').val(sql);
            opts.onUse(sql, q('.vqb-table').val());
        });

        return fetch(opts.catalogUrl, { credentials: 'same-origin' })
            .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
            .then(function (c) {
                catalog = c;
                fillTables('');
                q('.vqb-count').text(Object.keys(c.tables).length + ' tables' + (c.osquery_version ? ' (osquery ' + c.osquery_version + ')' : ''));
                return { pick: function (n) { q('.vqb-table').val(n); pick(n); }, sql: currentSql };
            })
            .catch(function (err) { q('.vqb-error').text('Could not load the table list: ' + err.message); throw err; });
    }

    w.OsqueryBuilder = { init: init };
}(window, window.jQuery));
