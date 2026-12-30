"""Every node of CPython 3.15's ast, for test/parser.py. It is parsed, never run."""

import a, b.c as d
from . import e
from ...f.g import (h as i, j)
from k import *
lazy import l
lazy from m import n


@decorator
@other.decorator(1)
def function[T, U: int = str, *Ts = *tuple[int], **P = [int]](
    a, b: int, c=1, /, d=2, e: str = "", *args: *Ts, f, g=3, **kwargs: P.kwargs
) -> None:
    global x, y
    return


async def coroutine(*, a):
    async for x, *y in z:
        await x
    else:
        yield
    async with a as b, c:
        yield 1
    async with (a as b, c as d,):
        pass
    return [x async for x in y if x if y]


class Empty: ...


@decorator
class Class[T](Base, *bases, metaclass=Meta, **keywords):
    def method(self):
        nonlocal a, b
        yield from self

    x: int
    x: int = 1
    (x): int
    x.y: int = 2
    x[0]: "a" = 3


type Alias[T: (int, str)] = list[T]

a = b, *c = d = 1
a += 1; a -= 1; a *= 1; a @= 1; a /= 1; a %= 1; a **= 1
a <<= 1; a >>= 1; a |= 1; a ^= 1; a &= 1; a //= 1
del a, b.c, d[0], (e, [f])

while a:
    break
else:
    continue

for a in b:
    pass
else:
    pass

if a:
    pass
elif b:
    pass
else:
    pass

with a:
    pass

match a:
    case None | True | False:
        pass
    case 1 | -1 | 1.5 | 1 + 2j | -1 - 2j | "a" "b" | b"c" | d.e:
        pass
    case []:
        pass
    case [a, *b, _] | (a, *_, b) if a:
        pass
    case {}:
        pass
    case {1: a, "b": [c], d.e: _, **rest}:
        pass
    case A() | b.C(1, x, y=2, z=[_]):
        pass
    case (a as b):
        pass
    case _:
        pass

raise
raise a
raise a from b

try:
    pass
except:
    pass

try:
    pass
except A:
    pass
except (B, C) as c:
    pass
except D, E:
    pass
else:
    pass
finally:
    pass

try:
    pass
except* A as a:
    pass

assert a
assert a, "b"

(a and b and c) or not d
(a := 1)
a + b - c * d @ e / f % g ** h // i
a << b >> c | d ^ e & f
~a, -b, +c, not d
lambda: 0
lambda a, /, b=1, *c, d, e=2, **f: (yield)
a if b else c
{}
{a: b, **c, d: e}
{a, *b}
[], [a, *b], (), (a,), (a, *b)
[a for a, b in c for d in e if f if g]
{a for a in b}
{a: b for a, b in c}
(a for a in b)
[*a for a in b], {*a for a in b}, (*a for a in b), {**a for a in b}
a < b <= c > d >= e == f != g
a is b, a is not b, a in b, a not in b
a(b, *c, d=e, **f)(g for g in h)
a.b.c[d][e:f][g:h:i][::][:, 1, ...][*j]
f"", f"a", f"{a}{b!r}{c!s:>{d}}{e!a}{f=}{g:%Y-{h}}{{}}" "i" f"{j}"
rf"\d{a:\d}"
t"", t"a{b}{c + 1!r:>{d}}{e = }"

None, True, False, ..., __debug__
0, 1, 0xFF, 0o17, 0b1, 1_000, 340282366920938463463374607431768211455, 340282366920938463463374607431768211456
0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF
0.0, 1.0, 1e15, 1e16, 1e17, 123456789012345678.0, 0.0001, 0.00001, 1e-320, 5e-324, 1.7976931348623157e308, 1e999
0j, 1j, 1.5j, 1e16j, 1e999j
"", 'a', "'", '"', "'\"", u"b", U"c", r"\n", """
""", "\0\x7f\x80\xad\u2028\ud800\ud83d\ude00\U0001f600\U0010ffff", "naïve 日本 🎉"
b"", b'a', b"'", b"\0\n\t\r\\\x7f\xff"
ﬁ = Å  # both change when they are normalized
if 1:
	tab = "é"; after = é
