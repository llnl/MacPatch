#!/usr/bin/env python3
"""
Build the osquery table catalogue the visual query builder uses, from an osquery source tree's specs.

    python3 tools/gen_osquery_catalog.py /path/to/osquery/specs > mpconsole/static/static_components/macpatch/osquery-catalog.json

The .table files are Python-syntax; they are parsed with ast and never executed. Only tables osquery's build
(specs/CMakeLists.txt) compiles for macOS are kept (the agent embeds the macOS build), with the columns for macOS; event tables are left out because the
agent can not use them (see osq_core.validate_sql). The agent's own /capabilities list still decides what a client
runs, this catalogue only feeds the builder's pick lists.
"""
import ast
import json
import os
import re
import sys

PLATFORMS = {'DARWIN': {'darwin'}, 'LINUX': {'linux'}, 'WINDOWS': {'windows'}, 'POSIX': {'darwin', 'linux'}, 'FREEBSD': {'freebsd'}}
TYPES = {'TEXT': 'text', 'INTEGER': 'integer', 'BIGINT': 'integer', 'UNSIGNED_BIGINT': 'integer', 'DOUBLE': 'double', 'BLOB': 'text'}


def names(node):
    """DARWIN, LINUX + DARWIN, POSIX ... -> set of platform names a spec line applies to."""
    if isinstance(node, ast.Name):
        return {node.id}
    if isinstance(node, ast.BinOp):
        return names(node.left) | names(node.right)
    return set()


def parse(path):
    tree = ast.parse(open(path, encoding='utf-8').read())
    out = {'name': None, 'description': '', 'columns': [], 'extra': [], 'event': False, 'darwin': True}
    for stmt in tree.body:
        if not (isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call) and isinstance(stmt.value.func, ast.Name)):
            continue
        call, fn = stmt.value, stmt.value.func.id
        if fn == 'table_name':
            out['name'] = ast.literal_eval(call.args[0])
        elif fn == 'description':
            out['description'] = ast.literal_eval(call.args[0])
        elif fn == 'schema':
            out['columns'] += columns(call.args[0])
        elif fn == 'extended_schema':
            plats = names(call.args[0])
            if 'DARWIN' in plats or 'POSIX' in plats:
                out['extra'] += columns(call.args[1])
        elif fn == 'attributes':
            for kw in call.keywords:
                if kw.arg == 'event_subscriber' and ast.literal_eval(kw.value):
                    out['event'] = True
    return out


def columns(node):
    cols = []
    for el in node.elts:
        if not (isinstance(el, ast.Call) and isinstance(el.func, ast.Name) and el.func.id == 'Column'):
            continue
        name = ast.literal_eval(el.args[0])
        kind = el.args[1].id if isinstance(el.args[1], ast.Name) else 'TEXT'
        desc = ast.literal_eval(el.args[2]) if len(el.args) > 2 else ''
        opts = {kw.arg: ast.literal_eval(kw.value) for kw in el.keywords if isinstance(kw.value, ast.Constant)}
        col = {'name': name, 'type': TYPES.get(kind, 'text'), 'description': desc}
        if opts.get('required'):
            col['required'] = True        # osquery refuses the query without a constraint on this column
        if opts.get('index'):
            col['index'] = True
        if opts.get('hidden'):
            col['hidden'] = True
        cols.append(col)
    return cols


def macos_spec_files(specs):
    """Spec files osquery's own build compiles for macOS, read from specs/CMakeLists.txt: the platform
    independent list, plus the platform dependent entries tagged "file:linux,macos,..."."""
    cmake = open(os.path.join(specs, 'CMakeLists.txt'), encoding='utf-8').read()
    files = []
    m = re.search(r'set\(platform_independent_spec_files(.*?)\n\s*\)', cmake, re.S)
    if m:
        files += [l.strip() for l in m.group(1).splitlines() if l.strip().endswith('.table')]
    for f, plats in re.findall(r'"([\w/]+\.table):([a-z,]+)"', cmake):
        if 'macos' in plats.split(','):
            files.append(f)
    return sorted(set(files))


def main(specs):
    tables = {}
    for rel in macos_spec_files(specs):
        path = os.path.join(specs, rel)
        if not os.path.isfile(path):
            continue
        t = parse(path)
        if not t['name'] or t['event'] or t['name'].endswith('_events'):
            continue
        tables[t['name']] = {'description': t['description'], 'columns': t['columns'] + t['extra']}
    tables = {k: v for k, v in tables.items() if v['columns']}
    for v in tables.values():
        seen, cols = set(), []
        for c in v['columns']:
            if c['name'] not in seen:
                seen.add(c['name']); cols.append(c)
        v['columns'] = cols
    json.dump({'osquery_version': os.environ.get('OSQUERY_VERSION', ''), 'platform': 'darwin',
               'tables': dict(sorted(tables.items()))}, sys.stdout, indent=1, sort_keys=False)
    sys.stdout.write('\n')


if __name__ == '__main__':
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
