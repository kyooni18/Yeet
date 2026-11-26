#!/usr/bin/env python3
Regenerate: python3 -I docs/porting/rsmap.py Harness src/harness_ffi.rs src/shell.rs src/shell src/sandbox.rs src/edit.rs src/web_search.rs src/web_search src/mcp_server.rs src/mcp_server src/project_settings.rs > docs/porting/harness-map.txt (keep the 3 header lines)
"""Emit a compact item map of Rust sources for porting.
Format (one file block each):
  @path
  S Name<G>{field:Type,...}      struct (tuple: S Name(T,..); unit: S Name)
  E Name{Var,Var(T),Var{f:T}}    enum
  T Name                         trait   (methods follow as '  .sig')
  A Name=Type                    type alias
  C NAME:Type                    const/static
  F sig                          free fn
  I Type[:Trait]                 impl block (methods follow as '  .sig')
  M mod name
Signatures drop 'pub', bodies, where-clauses whitespace; #[cfg(test)] modules skipped.
"""
import re, sys, os

def strip_comments(s):
    s = re.sub(r'/\*.*?\*/', '', s, flags=re.S)
    out = []
    for line in s.split('\n'):
        # remove // comments not inside strings (approximate)
        i, q = 0, False
        while i < len(line):
            c = line[i]
            if c == '"' and (i == 0 or line[i-1] != '\\'): q = not q
            if not q and line.startswith('//', i): line = line[:i]; break
            i += 1
        out.append(line)
    return '\n'.join(out)

def blank_strings(s):
    s = re.sub(r"b?'(?:\\(?:u\{[0-9a-fA-F]+\}|x..|.)|[^'\\\n])'", "' '", s)
    s = re.sub(r'(?<![\w])b?r(#*)".*?"\1', lambda m: '""' + '\n'*m.group(0).count('\n'), s, flags=re.S)
    s = re.sub(r'"(?:\\.|[^"\\])*"', lambda m: '""' + '\n'*m.group(0).count('\n'), s, flags=re.S)
    return s

def match_brace(s, i):
    d = 0
    for j in range(i, len(s)):
        if s[j] == '{': d += 1
        elif s[j] == '}':
            d -= 1
            if d == 0: return j
    return len(s) - 1

def norm(x):
    x = re.sub(r'\s+', ' ', x).strip()
    x = re.sub(r'\bpub(\([^)]*\))? ', '', x)
    x = re.sub(r' ?([,:;()<>\[\]{}=&]) ?', r'\1', x)
    x = x.replace('->', '->')
    return x

ITEM = re.compile(r'^[ \t]*(?:pub(?:\([^)]*\))?\s+)?(?:(?:async|const|unsafe|extern\s+""|default)\s+)*'
                  r'(fn|struct|enum|trait|impl|type|const|static|mod)\b', re.M)
ATTR_TEST = re.compile(r'#\[cfg\(test\)\]\s*$')

def body_fields(b):
    b = re.sub(r'#\[[^\]]*\]', '', b)
    parts, d, cur = [], 0, ''
    for c in b:
        if c in '<({[': d += 1
        if c in '>)}]': d -= 1
        if c == ',' and d == 0: parts.append(cur); cur = ''
        else: cur += c
    parts.append(cur)
    return ','.join(norm(p) for p in parts if p.strip())

def scan(s, out, indent='', in_block=False):
    pos = 0
    while True:
        m = ITEM.search(s, pos)
        if not m: return
        kind, start = m.group(1), m.start()
        pre = s[max(0, start-200):start]
        skip_test = bool(ATTR_TEST.search(pre.rstrip() + '\n')) or bool(re.search(r'#\[test\]\s*$', pre))
        # find end of header: first '{' or ';' at depth 0 of parens/angles
        j, d = m.end(), 0
        while j < len(s):
            c = s[j]
            if c in '(<[': d += 1
            elif c in ')>]': d = max(0, d-1)
            elif c == '-' and s[j:j+2] == '->': j += 2; continue
            elif (c == '{' or c == ';') and d == 0: break
            elif c == '=' and d == 0 and kind in ('type', 'const', 'static'):
                k = s.find(';', j); j = k; break
            j += 1
        header = s[m.start():j]
        h = norm(header)
        if j >= len(s): return
        end = match_brace(s, j) if s[j] == '{' else j
        if skip_test:
            pos = end + 1; continue
        body = s[j+1:end] if s[j] == '{' else ''
        if kind == 'fn':
            sig = re.sub(r'^(async |const |unsafe )*', lambda x: x.group(0), h)
            sig = re.sub(r'\bwhere\b.*$', lambda x: ' '+x.group(0), sig)
            out.append(f"{indent}{'.' if in_block else 'F '}{sig[3:] if sig.startswith('fn ') else sig}")
        elif kind == 'struct':
            name = h[len('struct '):]
            out.append(f"{indent}S {name}{{{body_fields(body)}}}" if body else f"{indent}S {name}")
        elif kind == 'enum':
            out.append(f"{indent}E {h[5:]}{{{body_fields(body)}}}")
        elif kind == 'trait':
            out.append(f"{indent}T {h[6:]}")
            scan(body, out, indent + '  ', True)
        elif kind == 'impl':
            ih = h[4:]
            ih = re.sub(r'^<[^>]*(?:<[^>]*>[^>]*)*>', '', ih)
            if ' for ' in ih:
                tr, ty = ih.split(' for ', 1); ih = f"{ty}:{tr}"
            out.append(f"{indent}I {ih.strip()}")
            scan(body, out, indent + '  ', True)
        elif kind == 'type':
            out.append(f"{indent}A {norm(s[m.start():j])[5:]}")
        elif kind in ('const', 'static'):
            hh = norm(s[m.start():j]); hh = hh.split('=')[0]
            out.append(f"{indent}C {hh.split(' ',1)[1]}")
        elif kind == 'mod':
            name = h[4:]
            if name == 'tests': pos = end + 1; continue
            out.append(f"{indent}M {name}")
            if body: scan(body, out, indent + '  ', False)
        pos = end + 1

def main(roots):
    files = []
    for r in roots:
        if os.path.isfile(r): files.append(r)
        else:
            for dp, _, fs in os.walk(r):
                files += [os.path.join(dp, f) for f in fs if f.endswith('.rs')]
    for f in sorted(files):
        if f.endswith('tests.rs') or '/tests/' in f: continue
        s = blank_strings(strip_comments(open(f).read()))
        out = []
        scan(s, out)
        if out:
            print('@' + f)
            print('\n'.join(out))

main(sys.argv[1:])
