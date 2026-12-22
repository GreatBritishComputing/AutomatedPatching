"""Parse the C# with tree-sitter and flag syntax newer than C# 5 (the compiler that ships with Windows)."""
import re, sys
import tree_sitter_c_sharp as tscs
from tree_sitter import Language, Parser

src = open(sys.argv[1], 'rb').read()
parser = Parser(Language(tscs.language()))
tree = parser.parse(src)
problems = []

def walk(node):
    if node.type == 'ERROR' or node.is_missing:
        r = node.start_point
        problems.append('syntax error near line %d col %d: %r' % (r[0] + 1, r[1], src[node.start_byte:node.start_byte + 40].decode('utf8', 'replace')))
    # C# 6+ node types
    if node.type in ('interpolated_string_expression', 'conditional_access_expression', 'arrow_expression_clause',
                     'is_pattern_expression', 'declaration_pattern', 'tuple_expression', 'throw_expression',
                     'switch_expression', 'record_declaration', 'with_expression', 'local_function_statement',
                     'file_scoped_namespace_declaration', 'range_expression', 'implicit_object_creation_expression'):
        r = node.start_point
        problems.append('C# 6+ construct %s at line %d' % (node.type, r[0] + 1))
    for ch in node.children:
        walk(ch)
walk(tree.root_node)

text = src.decode('utf8')
for ln, line in enumerate(text.split('\n'), 1):
    if re.search(r'\$"|\?\.|\?\[|nameof\s*\(|out\s+var\b|\bvar\s*\(|\?\?=', line):
        problems.append('C# 6+ text at line %d: %s' % (ln, line.strip()[:80]))
    if re.search(r'[^\x00-\x7f]', line):
        problems.append('non-ASCII at line %d' % ln)

for p in problems:
    print(p)
print('%d problem(s)' % len(problems))
sys.exit(1 if problems else 0)
