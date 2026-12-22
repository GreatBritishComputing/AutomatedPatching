"""Parse PowerShell with the tree-sitter PowerShell grammar and list syntax errors.
It is a parser only (nothing is executed). The grammar is not Microsoft's, so a report needs a human look."""
import sys
import tree_sitter_powershell as tsp
from tree_sitter import Language, Parser

parser = Parser(Language(tsp.language()))

def errors(src):
    tree = parser.parse(src)
    out = []
    def walk(n):
        if n.type == 'ERROR' or n.is_missing:
            out.append(n)
            return
        for c in n.children:
            walk(c)
    walk(tree.root_node)
    return tree, out

bad = 0
for path in sys.argv[1:]:
    src = open(path, 'rb').read()
    tree, errs = errors(src)
    print('%s: %d error node(s)' % (path, len(errs)))
    for n in errs[:12]:
        r = n.start_point
        snippet = src[n.start_byte:min(n.end_byte, n.start_byte + 90)].decode('utf8', 'replace').replace('\n', ' | ')
        print('   line %d col %d %s: %s' % (r[0] + 1, r[1], 'MISSING' if n.is_missing else 'ERROR', snippet))
    bad += len(errs)
sys.exit(1 if bad else 0)
