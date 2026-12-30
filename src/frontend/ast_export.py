"""Writes the syntax tree of a Python file for zpython (docs/ast-format.md).

Usage: ast_export.py <language version, such as 3.15> <file>

The tree goes to stdout. zpython has this script inside and gives it to the
CPython of that version. Until the check below it must run in any Python 3.
"""

import sys

if sys.implementation.name != "cpython" or "%d.%d" % sys.version_info[:2] != sys.argv[1]:
    sys.stderr.write("zpython: needs CPython %s to parse, but %s is %s %d.%d\n" % (
        (sys.argv[1], sys.executable, sys.implementation.name) + sys.version_info[:2]))
    sys.exit(2)

import ast
import gc
import struct

# The number of a class is its place here, from 1. The types of src/frontend/ast.zig have the same order.
GROUPS = """
    Module
    FunctionDef AsyncFunctionDef ClassDef Return Delete Assign TypeAlias AugAssign AnnAssign For AsyncFor While If With AsyncWith Match Raise Try TryStar Assert Import ImportFrom Global Nonlocal Expr Pass Break Continue
    BoolOp NamedExpr BinOp UnaryOp Lambda IfExp Dict Set ListComp SetComp DictComp GeneratorExp Await Yield YieldFrom Compare Call FormattedValue Interpolation JoinedStr TemplateStr Constant Attribute Subscript Starred Name List Tuple Slice
    MatchValue MatchSingleton MatchSequence MatchMapping MatchClass MatchStar MatchAs MatchOr
    TypeVar ParamSpec TypeVarTuple
    comprehension
    ExceptHandler
    arguments
    arg
    keyword
    alias
    withitem
    match_case
    Load Store Del
    And Or
    Add Sub Mult MatMult Div Mod Pow LShift RShift BitOr BitXor BitAnd FloorDiv
    Invert Not UAdd USub
    Eq NotEq Lt LtE Gt GtE Is IsNot In NotIn
"""
NUMBERS = {getattr(ast, name): number
           for group in GROUPS.strip().splitlines()
           for number, name in enumerate(group.split(), 1)}
# ast.parse fills them only when it is asked for type comments.
ABSENT = {"type_comment", "type_ignores"}
FIELDS = {cls: [field for field in cls._fields if field not in ABSENT] for cls in NUMBERS}

out = bytearray()


def write_uint(value):
    while value > 0x7F:
        out.append(value & 0x7F | 0x80)
        value >>= 7
    out.append(value)


def write_bytes(value):
    write_uint(len(value))
    out.extend(value)


def write_literal(value):
    if value is None:
        out.append(1)
    elif value is True:
        out.append(2)
    elif value is False:
        out.append(3)
    elif value is ...:
        out.append(4)
    elif type(value) is int:
        out.append(5)
        write_bytes(value.to_bytes((value.bit_length() + 7) // 8, "little"))
    elif type(value) is float:
        out.append(6)
        out.extend(struct.pack("<d", value))
    elif type(value) is complex:
        out.append(7)
        out.extend(struct.pack("<d", value.imag))
    elif type(value) is str:
        out.append(8)
        write_bytes(value.encode("utf-8", "surrogatepass"))
    elif type(value) is bytes:
        out.append(9)
        write_bytes(value)
    else:
        raise TypeError(type(value))


def write(value):
    if value is None:
        out.append(0)
    elif isinstance(value, ast.AST):
        cls = type(value)
        out.append(NUMBERS[cls])
        for name in cls._attributes:
            write_uint(getattr(value, name))
        for name in FIELDS[cls]:
            field = getattr(value, name)
            if name == "value" and cls in (ast.Constant, ast.MatchSingleton):
                write_literal(field)
            else:
                write(field)
    elif type(value) is list:
        write_uint(len(value))
        for item in value:
            write(item)
    elif type(value) is str:
        data = value.encode()
        write_uint(len(data) + 1)
        out.extend(data)
    else:
        # -1 stands for no conversion.
        write_uint(max(value, 0))


def write_failure(error, line, column):
    out.append(2)
    for text in (type(error).__name__, getattr(error, "msg", None) or str(error)):
        write_bytes(text.encode("utf-8", "backslashreplace"))
    # CPython has None, 0 or -1 for a position that it does not know.
    write_uint(max(line or 0, 0))
    write_uint(max(column or 0, 0))


def main():
    path = sys.argv[2]
    try:
        with open(path, "rb") as file:
            source = file.read()
    except OSError as error:
        sys.stderr.write("zpython: cannot read %s: %s\n" % (path, error.strerror))
        sys.exit(2)
    # The tree has no cycles, and it is all there is.
    gc.disable()
    # A deep tree needs one Python frame for each level, and these are on the heap.
    sys.setrecursionlimit(10**6)
    out.extend(b"ZPYAST\x01")
    try:
        tree = ast.parse(source, path)
    except SyntaxError as error:
        write_failure(error, error.lineno, error.offset)
    except (MemoryError, RecursionError) as error:
        # What CPython says about a source that nests too deeply.
        write_failure(error, 0, 0)
    else:
        out.append(1)
        write(tree)
    sys.stdout.buffer.write(out)


main()
