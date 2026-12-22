"""Rough PowerShell structure check: balanced brackets, strings, here-strings, and PS7-only tokens.
This is NOT a parser. It catches missing braces/quotes and PowerShell 7 syntax that 5.1 rejects."""
import sys

def lint(text, name):
    problems = []
    i, n, line = 0, len(text), 1
    stack = []          # frames: ('code', closer, line) or ('dq', None, line)
    pairs = {'{': '}', '(': ')', '[': ']'}
    stack.append(('code', None, 1))
    def prev_ws(pos):
        return pos == 0 or text[pos - 1] in ' \t\r\n;{(|'
    while i < n:
        c = text[i]
        top = stack[-1]
        if c == '\n':
            line += 1
        if top[0] == 'dq':
            if c == '`':
                i += 2
                continue
            if c == '"':
                if i + 1 < n and text[i + 1] == '"':
                    i += 2
                    continue
                stack.pop()
                i += 1
                continue
            if c == '$' and i + 1 < n and text[i + 1] == '(':
                stack.append(('code', ')', line))
                i += 2
                continue
            if c == '$' and i + 1 < n and text[i + 1] == '{':
                j = text.find('}', i)
                i = j + 1 if j > 0 else n
                continue
            i += 1
            continue
        # code
        if c == '`':
            i += 2
            continue
        if c == '<' and text.startswith('<#', i):
            j = text.find('#>', i + 2)
            if j < 0:
                problems.append('%s:%d: unterminated block comment' % (name, line)); break
            line += text.count('\n', i, j)
            i = j + 2
            continue
        if c == '#' and prev_ws(i):
            j = text.find('\n', i)
            i = j if j >= 0 else n
            continue
        if c == '@' and i + 1 < n and text[i + 1] in '\'"' and text[i + 2:i + 3] in ('\n', '\r'):
            q = text[i + 1]
            end = text.find('\n' + q + '@', i)
            if end < 0:
                problems.append('%s:%d: unterminated here-string' % (name, line)); break
            line += text.count('\n', i, end + 1)
            i = end + 3
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            if j >= n:
                problems.append('%s:%d: unterminated single-quoted string' % (name, line)); break
            line += text.count('\n', i, j)
            i = j + 1
            continue
        if c == '"':
            stack.append(('dq', None, line))
            i += 1
            continue
        if c in pairs:
            stack.append(('code', pairs[c], line))
            i += 1
            continue
        if c in '}])':
            if top[1] != c:
                problems.append('%s:%d: unexpected %r (expected %r, opened at line %d)' % (name, line, c, top[1], top[2]))
                if len(stack) > 1:
                    stack.pop()
            else:
                stack.pop()
            i += 1
            continue
        if text.startswith('&&', i) or text.startswith('||', i):
            problems.append('%s:%d: PowerShell 7 only operator %s' % (name, line, text[i:i + 2]))
        if text.startswith('??', i) or text.startswith('?.', i):
            problems.append('%s:%d: PowerShell 7 only operator %s' % (name, line, text[i:i + 2]))
        i += 1
    if len(stack) != 1:
        for f in stack[1:]:
            problems.append('%s: unclosed %s opened at line %d' % (name, f[1] or 'string', f[2]))
    return problems

if __name__ == '__main__':
    bad = 0
    for p in sys.argv[1:]:
        t = open(p, encoding='utf-8', newline='').read().replace('\r\n', '\n')
        nonascii = [(l + 1, ch) for l, ln in enumerate(t.split('\n')) for ch in ln if ord(ch) > 127]
        pr = lint(t, p)
        if nonascii:
            pr.append('%s: non-ASCII at %s' % (p, nonascii[:3]))
        for x in pr:
            print(x)
        bad += len(pr)
        print('%s: %d problem(s)' % (p, len(pr)))
    sys.exit(1 if bad else 0)
